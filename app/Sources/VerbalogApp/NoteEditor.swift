// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VerbalogCore

/// A note being added or changed: its text with the meeting's prefixes, and its time.
struct NoteDraft: Identifiable {
    let id = UUID()
    /// The finished meeting's note being changed.
    var original: TranscriptNote?
    var text: String
    var time: Double
    /// The notes.jsonl note being changed, before processing.
    var localID: String?

    var isEditing: Bool { original != nil || localID != nil }

    static func adding(at time: Double) -> NoteDraft {
        NoteDraft(original: nil, text: "", time: time)
    }

    static func editing(_ note: TranscriptNote) -> NoteDraft {
        NoteDraft(original: note, text: note.kind.prefix + note.text, time: note.t)
    }
}

/// The prefixes, as a reminder wherever notes are typed.
struct NoteSyntaxLegend: View {
    var compact = false
    /// "@Jim" names a speaker only before processing: after that it's plain text.
    var includesNaming = false

    var body: some View {
        let items: [(String, LocalizedStringKey)] = [("!", "action"), ("#", "decision"), ("?", "question"), ("~", "private")]
            + (includesNaming ? [("@Jim", "Jim speaks")] : [])
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { ForEach(items, id: \.0) { item($0.0, $0.1) } }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 12) { ForEach(items.prefix(3), id: \.0) { item($0.0, $0.1) } }
                HStack(spacing: 12) { ForEach(items.dropFirst(3), id: \.0) { item($0.0, $0.1) } }
            }
        }
        .font(compact ? .caption : .callout)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func item(_ prefix: String, _ meaning: LocalizedStringKey) -> some View {
        HStack(spacing: 3) {
            Text(prefix).font(.system(compact ? .caption : .callout, design: .monospaced).weight(.semibold)).foregroundStyle(.primary)
            Text(meaning)
        }
        .fixedSize()
    }
}

struct NoteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: NoteDraft
    /// Where the note can't go past: the meeting's duration.
    let duration: Double
    var includesNaming = false
    let onSave: (NoteDraft) -> Void
    let onDelete: ((NoteDraft) -> Void)?

    @State private var timeText = ""
    @FocusState private var textFocused: Bool

    private var parsedTime: Double? {
        TimeFormat.seconds(from: timeText).map { min($0, max(duration, 0)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isEditing ? "Edit Note" : "Add Note").font(.title3.weight(.semibold))
            TextField("Note", text: $draft.text, prompt: Text("Leave empty for a bookmark"), axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .focused($textFocused)
            NoteSyntaxLegend(compact: true, includesNaming: includesNaming)
            HStack {
                Text("Time")
                TextField("Time", text: $timeText, prompt: Text("00:00:00"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .monospacedDigit()
                if parsedTime == nil {
                    Text("Use hours:minutes:seconds").font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                if let onDelete, draft.isEditing {
                    Button("Delete Note", role: .destructive) {
                        onDelete(draft)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let time = parsedTime else { return }
                    var saved = draft
                    saved.time = time
                    onSave(saved)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(parsedTime == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            timeText = TimeFormat.hms(draft.time)
            textFocused = true
        }
    }
}
