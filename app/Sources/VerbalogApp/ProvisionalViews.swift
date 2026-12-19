// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VerbalogCore

/// A note of a meeting not processed yet, as typed.
struct LocalNote: Identifiable, Hashable {
    let id: String
    let t: Double
    let text: String
    let kind: NoteKind
    let track: String?

    /// What to show: the text without its type prefix.
    var body: String {
        switch kind {
        case .action, .decision, .question, .private:
            String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        default:
            text
        }
    }

    /// "@Jim" or "@Jim+" -> "Jim".
    var speakerName: String? {
        guard kind == .speaker else { return nil }
        let name = text.trimmingCharacters(in: .whitespaces).dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: "+ "))
        return name.isEmpty ? nil : name
    }
}

/// The notes and word fixes of a meeting that isn't processed yet: during the meeting and
/// while it waits. Everything goes straight to its files, which processing reads.
@MainActor
final class MeetingNotes: ObservableObject {
    let sessionID: String
    private let store: SessionStore
    private let file: NotesFile
    private let patterns: [String]
    private let onError: (String) -> Void

    @Published private(set) var notes: [LocalNote] = []
    @Published private(set) var fixes: [WordFix] = []

    init(sessionID: String, store: SessionStore, patterns: [String], onError: @escaping (String) -> Void) {
        self.sessionID = sessionID
        self.store = store
        self.file = store.notesFile(id: sessionID)
        self.patterns = patterns
        self.onError = onError
        reload()
    }

    func reload() {
        notes = file.load().map(local)
        fixes = store.load(id: sessionID)?.corrections ?? []
    }

    private func local(_ note: JournalNote) -> LocalNote {
        LocalNote(id: note.id, t: note.t, text: note.text, kind: NoteKind.classify(note.text, namingPatterns: patterns), track: note.track)
    }

    /// False if it couldn't be saved, so the caller keeps what was typed.
    @discardableResult
    func add(_ text: String, at t: Double, track: String? = nil, epochMs: Int64? = nil) -> Bool {
        save(JournalNote(t: max(0, t), text: text, track: track), epochMs: epochMs)
    }

    func update(_ note: LocalNote, text: String, t: Double) {
        // A hint keeps its sentence's track only while it still names someone.
        let track = NoteKind.classify(text, namingPatterns: patterns) == .speaker ? note.track : nil
        save(JournalNote(id: note.id, t: max(0, t), text: text, track: track))
    }

    /// Re-times a note typed late onto the sentence it was about.
    func move(_ note: LocalNote, to t: Double) {
        update(note, text: note.text, t: t)
    }

    func delete(_ note: LocalNote) {
        do {
            try file.delete(id: note.id)
            notes.removeAll { $0.id == note.id }
        } catch {
            onError(L("Note not deleted: \(error.localizedDescription)"))
        }
    }

    /// "This sentence is Jim": a naming hint pinned to the sentence's track.
    func name(_ segment: LiveSegment, as name: String) {
        // Replaces an earlier name on the same sentence rather than contradicting it.
        if let earlier = hint(for: segment) { delete(earlier) }
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        add("@" + clean, at: segment.start + min(1, (segment.end - segment.start) / 2), track: segment.track)
    }

    func hint(for segment: LiveSegment) -> LocalNote? {
        notes.last { $0.kind == .speaker && $0.track == segment.track && segment.start <= $0.t && $0.t <= segment.end }
    }

    func addFix(heard: String, write: String) {
        let heard = heard.trimmingCharacters(in: .whitespaces)
        let write = write.trimmingCharacters(in: .whitespaces)
        guard !heard.isEmpty, !write.isEmpty, heard != write else { return }
        var updated = fixes.filter { $0.heard.caseInsensitiveCompare(heard) != .orderedSame }
        updated.append(WordFix(heard: heard, write: write))
        saveFixes(updated)
    }

    func removeFix(_ fix: WordFix) {
        saveFixes(fixes.filter { $0 != fix })
    }

    private func saveFixes(_ updated: [WordFix]) {
        do {
            try store.setWordFixes(id: sessionID, updated)
            fixes = updated
        } catch {
            onError(L("Word fix not saved: \(error.localizedDescription)"))
        }
    }

    private func save(_ note: JournalNote, epochMs: Int64? = nil) -> Bool {
        do {
            try file.save(note, epochMs: epochMs)
        } catch {
            onError(L("Note not saved: \(error.localizedDescription)"))
            return false
        }
        var updated = notes.filter { $0.id != note.id }
        updated.append(local(note))
        notes = updated.enumerated().sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }.map(\.element)
        return true
    }
}

/// The notes column of a meeting not processed yet: edit, delete, drag onto a sentence.
struct ProvisionalNotesList: View {
    @ObservedObject var notes: MeetingNotes
    let duration: Double
    var follow = false
    var emptyHint: AnyView?
    @State private var draft: NoteDraft?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if notes.notes.isEmpty, let emptyHint {
                        emptyHint
                    }
                    ForEach(notes.notes) { note in
                        NoteRow(t: note.t, kind: note.kind, text: note.body, onSentence: note.track != nil)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { draft = edit(note) }
                            .draggable(note.id) {
                                Label(note.body.isEmpty ? note.kind.title : note.body, systemImage: note.kind.symbol)
                                    .padding(6)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .contextMenu {
                                Button("Edit Note…") { draft = edit(note) }
                                Button("Delete Note", role: .destructive) { notes.delete(note) }
                            }
                            .help("Double-click to edit. Drag onto a sentence of the transcript to move it there.")
                            .id(note.id)
                    }
                    if !notes.fixes.isEmpty {
                        WordFixList(notes: notes).padding(.top, 8)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .onChange(of: notes.notes.count) {
                if follow, let last = notes.notes.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .sheet(item: $draft) { draft in
            NoteEditorSheet(draft: draft, duration: duration, includesNaming: true, onSave: save, onDelete: delete)
        }
    }

    private func edit(_ note: LocalNote) -> NoteDraft {
        NoteDraft(original: nil, text: note.text, time: note.t, localID: note.id)
    }

    private func save(_ draft: NoteDraft) {
        if let id = draft.localID, let note = notes.notes.first(where: { $0.id == id }) {
            notes.update(note, text: draft.text, t: draft.time)
        } else {
            notes.add(draft.text, at: draft.time)
        }
    }

    private func delete(_ draft: NoteDraft) {
        if let id = draft.localID, let note = notes.notes.first(where: { $0.id == id }) {
            notes.delete(note)
        }
    }
}

struct WordFixList: View {
    @ObservedObject var notes: MeetingNotes

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Word fixes").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(notes.fixes, id: \.self) { fix in
                HStack(spacing: 6) {
                    Text(fix.heard).strikethrough().foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                    Text(fix.write)
                    Spacer(minLength: 0)
                    Button {
                        notes.removeFix(fix)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Remove this fix")
                }
                .font(.callout)
            }
        }
        .help("Applied to the final transcript, which is transcribed again from the audio, and suggested to the transcription for this meeting")
    }
}

/// The provisional transcript, from live.jsonl. With `notes`, each sentence takes notes,
/// names and word fixes for processing to use.
struct LiveTranscriptList: View {
    let segments: [LiveSegment]
    var follow = false
    var notes: MeetingNotes?
    /// The user's own voice in a video call is already known: nothing to name there.
    var canName: (LiveSegment) -> Bool = { _ in true }
    var participants: [String] = []
    var duration: Double = 0

    var body: some View {
        if let notes {
            EditableLiveList(segments: segments, follow: follow, notes: notes, canName: canName, participants: participants, duration: duration)
        } else {
            EditableLiveList(segments: segments, follow: follow, notes: nil, canName: { _ in false }, participants: [], duration: duration)
        }
    }
}

private struct EditableLiveList: View {
    let segments: [LiveSegment]
    let follow: Bool
    let notes: MeetingNotes?
    let canName: (LiveSegment) -> Bool
    let participants: [String]
    let duration: Double

    @State private var noteDraft: NoteDraft?
    @State private var naming: LiveSegment?
    @State private var fixing: LiveSegment?
    @State private var dropTarget: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if segments.isEmpty {
                        Text("Text appears here as soon as someone speaks.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if notes != nil {
                        Text("Right-click a sentence to add a note, say who's speaking or fix a word. Drag a note onto a sentence to move it there.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    let attached = attachedNotes
                    ForEach(segments) { segment in
                        row(segment, attached: attached[segment.id] ?? [])
                            .id(segment.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .onChange(of: segments.count) {
                if follow, let last = segments.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .sheet(item: $noteDraft) { draft in
            NoteEditorSheet(draft: draft, duration: max(duration, segments.last?.end ?? 0), includesNaming: true, onSave: { draft in
                notes?.add(draft.text, at: draft.time)
            }, onDelete: nil)
        }
        .sheet(item: $naming) { segment in
            NameSentenceSheet(segment: segment, current: notes?.hint(for: segment)?.speakerName, suggestions: suggestions) { name in
                notes?.name(segment, as: name)
            }
        }
        .sheet(item: $fixing) { segment in
            FixWordSheet(text: displayed(segment)) { heard, write in
                notes?.addFix(heard: heard, write: write)
            }
        }
    }

    /// Each note shown under the sentence it falls in: the last one started before it.
    private var attachedNotes: [String: [LocalNote]] {
        guard let notes else { return [:] }
        let ordered = segments.sorted { $0.start < $1.start }
        var result: [String: [LocalNote]] = [:]
        for note in notes.notes where note.kind != .speaker {
            if let owner = ordered.last(where: { $0.start <= note.t + 0.001 }) {
                result[owner.id, default: []].append(note)
            }
        }
        return result
    }

    private var suggestions: [String] {
        var names = participants
        for note in notes?.notes ?? [] {
            if let name = note.speakerName, !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                names.append(name)
            }
        }
        return names
    }

    private func displayed(_ segment: LiveSegment) -> String {
        WordFix.apply(notes?.fixes ?? [], to: segment.text)
    }

    @ViewBuilder
    private func row(_ segment: LiveSegment, attached: [LocalNote]) -> some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(TimeFormat.hms(segment.start))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Image(systemName: segment.track == "mic" ? "mic" : "speaker.wave.2")
                    .font(.caption)
                    .foregroundStyle(segment.track == "mic" ? Color.blue : Color.teal)
                    .accessibilityLabel(segment.track == "mic" ? "Mic" : "System")
                if let name = notes?.hint(for: segment)?.speakerName {
                    Text(name)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.purple)
                }
                Text(displayed(segment)).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            ForEach(attached) { note in
                HStack(spacing: 6) {
                    Image(systemName: note.kind.symbol).foregroundStyle(note.kind.tint)
                    Text(note.body.isEmpty ? note.kind.title : note.body)
                }
                .font(.caption)
                .padding(.leading, 70)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(dropTarget == segment.id ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))

        if let notes {
            content
                .contextMenu {
                    Button("Add Note Here…") { noteDraft = .adding(at: segment.start) }
                    if let last = notes.notes.last(where: { $0.kind != .speaker }) {
                        Button("Move Last Note Here (\(last.body.isEmpty ? last.kind.title : String(last.body.prefix(30))))") {
                            notes.move(last, to: segment.start)
                        }
                    }
                    if canName(segment) {
                        Button("Who's Speaking…") { naming = segment }
                    }
                    Button("Fix a Word…") { fixing = segment }
                    Divider()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(displayed(segment), forType: .string)
                    }
                }
                .dropDestination(for: String.self) { ids, _ in
                    guard let id = ids.first, let note = notes.notes.first(where: { $0.id == id }) else { return false }
                    notes.move(note, to: segment.start)
                    return true
                } isTargeted: { targeted in
                    if targeted { dropTarget = segment.id } else if dropTarget == segment.id { dropTarget = nil }
                }
        } else {
            content
        }
    }
}

/// "Who's speaking in this sentence?": a hint processing uses to name that voice.
private struct NameSentenceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let segment: LiveSegment
    let current: String?
    let suggestions: [String]
    let onSave: (String) -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Who's Speaking?").font(.title3.weight(.semibold))
            Text("“\(segment.text)”")
                .foregroundStyle(.secondary)
                .lineLimit(4)
            if !suggestions.isEmpty {
                FlowButtons(items: suggestions) { name = $0 }
            }
            TextField("Name", text: $name, prompt: Text("Name"))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            Text("Used when processing to name this voice everywhere in the meeting. You can still change it afterwards.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if current != nil {
                    Button("Remove Name", role: .destructive) {
                        onSave("")
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            name = current ?? ""
            focused = true
        }
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        onSave(name)
        dismiss()
    }
}

/// "Heard X, write Y": click the misheard words, type what should be written.
private struct FixWordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    let onSave: (String, String) -> Void
    @State private var heard = ""
    @State private var write = ""
    @State private var range: ClosedRange<Int>?
    @FocusState private var writeFocused: Bool

    private var words: [String] {
        text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fix a Word").font(.title3.weight(.semibold))
            Text("Click the misheard word, or the first and last of several.").font(.callout).foregroundStyle(.secondary)
            WordPicker(words: words, range: range) { index in
                if let current = range, current.lowerBound == current.upperBound, index != current.lowerBound {
                    range = min(index, current.lowerBound)...max(index, current.upperBound)
                } else {
                    range = index...index
                }
                heard = range.map { words[$0].joined(separator: " ") } ?? ""
                writeFocused = true
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Heard")
                    TextField("Heard", text: $heard).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Write")
                    TextField("Write", text: $write).textFieldStyle(.roundedBorder).focused($writeFocused).onSubmit(save)
                }
            }
            Text("Applies to this whole meeting: the final transcript, transcribed again from the audio, gets the right word wherever it hears this one. To fix it in every meeting, add the word to your glossary.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var valid: Bool {
        let h = heard.trimmingCharacters(in: .whitespaces), w = write.trimmingCharacters(in: .whitespaces)
        return !h.isEmpty && !w.isEmpty && h != w
    }

    private func save() {
        guard valid else { return }
        onSave(heard, write)
        dismiss()
    }
}

private struct WordPicker: View {
    let words: [String]
    let range: ClosedRange<Int>?
    let onTap: (Int) -> Void

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                let selected = range?.contains(index) == true
                Text(word)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(selected ? Color.accentColor : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .onTapGesture { onTap(index) }
            }
        }
    }
}

private struct FlowButtons: View {
    let items: [String]
    let onTap: (String) -> Void

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(items, id: \.self) { item in
                Button(item) { onTap(item) }.controlSize(.small)
            }
        }
    }
}
