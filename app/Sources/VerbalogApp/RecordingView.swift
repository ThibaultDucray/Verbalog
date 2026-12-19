// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VerbalogCore

struct RecordingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var recorder: RecordingController
    @FocusState private var inputFocused: Bool
    @State private var showsLegend = false
    @State private var editingTitle = false
    @State private var titleDraft = ""

    private var meta: SessionMeta? {
        recorder.sessionID.flatMap { model.meta($0) }
    }

    private var capturesSystem: Bool {
        meta?.mode.capturesSystem ?? true
    }

    private var detailsSummary: String {
        meta?.detailsSummary ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if recorder.isMicMuted {
                mutedBanner
                Divider()
            } else if recorder.isMicLost {
                micLostBanner
                Divider()
            }
            if !recorder.warnings.isEmpty {
                WarningList(warnings: recorder.warnings).padding(10)
            }
            HSplitView {
                liveColumn.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                notesColumn.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(recorder.title)
        .onAppear { inputFocused = true }
        .alert("Meeting Title", isPresented: $editingTitle) {
            TextField("Title", text: $titleDraft)
            Button("Rename") { recorder.rename(titleDraft) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $recorder.editingDetails) {
            if let meta {
                MeetingDetailsSheet(form: MeetingForm(details: meta), context: .recording(capturesSystem: recorder.capturesSystem)) {
                    recorder.updateDetails($0)
                }
            }
        }
    }

    /// Two rows: the controls never shrink, so sharing a row with them squeezed the title and
    /// details down to "…" in a narrow window, and the details editor with them.
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            controlsRow
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Button {
                        titleDraft = recorder.title
                        editingTitle = true
                    } label: {
                        Text(recorder.title).lineLimit(1).truncationMode(.middle).font(.headline)
                    }
                    .buttonStyle(.plain)
                    .help("Rename")
                    Button {
                        recorder.showDetails()
                    } label: {
                        Label(detailsSummary, systemImage: "person.2")
                            .lineLimit(2)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Change the meeting type, languages and participants")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Edit Details…", systemImage: "slider.horizontal.3") {
                    recorder.showDetails()
                }
                .help("Meeting type, languages, number and names of participants (⇧⌘D, or /details)")
                .fixedSize()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// The first layout that fits the window: one line, then the buttons on a line of their
    /// own, then without "REC" and with icon-only buttons. Never words squeezed letter by letter.
    private var controlsRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) {
                clock(showsLabel: true)
                Spacer(minLength: 12)
                meters
                buttons
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 18) {
                    clock(showsLabel: true)
                    Spacer(minLength: 12)
                    meters
                }
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    buttons
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    clock(showsLabel: false)
                    Spacer(minLength: 8)
                    meters
                }
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    buttons.labelStyle(.iconOnly)
                }
            }
        }
    }

    private func clock(showsLabel: Bool) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(recorder.isPaused ? Color.orange : Color.red)
                .frame(width: 11, height: 11)
                .help(recorder.isPaused ? "PAUSE" : "REC")
            if showsLabel {
                Text(recorder.isPaused ? "PAUSE" : "REC")
                    .font(.callout.weight(.semibold))
                    .fixedSize()
            }
            Text(TimeFormat.hms(recorder.elapsed))
                .font(.system(.title3, design: .monospaced))
                .monospacedDigit()
                .fixedSize()
        }
    }

    private var meters: some View {
        HStack(spacing: 18) {
            if recorder.isMicMuted {
                Label("Muted", systemImage: "mic.slash.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                    .fixedSize()
            } else {
                LevelMeter(title: L("Mic"), level: recorder.levels.mic)
            }
            if capturesSystem {
                LevelMeter(title: L("System"), level: recorder.levels.system)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            Button(recorder.isMicMuted ? "Unmute Mic" : "Mute Mic", systemImage: recorder.isMicMuted ? "mic.fill" : "mic.slash") {
                recorder.setMicMuted(!recorder.isMicMuted)
            }
            .help("Stop recording your mic only (⌃⌥M from any app). This doesn't mute you in the call.")
            Button(recorder.isPaused ? "Resume" : "Pause", systemImage: recorder.isPaused ? "play.fill" : "pause.fill") {
                recorder.togglePause(!recorder.isPaused)
            }
            Button("Compact", systemImage: "arrow.down.right.and.arrow.up.left") {
                CompactWindow.shared.open()
            }
            .help("Shrink Verbalog to a small window over your call, to take notes (⇧⌘K)")
            .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("End", systemImage: "stop.fill") {
                Task { await recorder.stop() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(recorder.phase == .stopping)
        }
        .fixedSize()
    }

    private var mutedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.slash.fill")
            Text("Mic muted: what's said into it isn't being recorded.")
                .font(.callout.weight(.semibold))
            Spacer()
            Button("Unmute Mic") { recorder.setMicMuted(false) }
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.25))
    }

    private var micLostBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.badge.xmark")
            VStack(alignment: .leading, spacing: 2) {
                Text("Your mic isn't recording anything: your voice is missing.")
                    .font(.callout.weight(.semibold))
                Text("Verbalog keeps trying to reconnect it. If it doesn't come back, end this meeting and start a new one, choosing your headset as the microphone.")
                    .font(.caption)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.25))
    }

    private var liveColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Live").font(.headline)
                Text("provisional, no speakers").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            if let status = recorder.liveStatus {
                Text(status).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)
            }
            LiveTranscriptList(segments: recorder.live, follow: true)
        }
    }

    private var notesColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Notes").font(.headline)
                Spacer()
                Button {
                    showsLegend.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.borderless)
                .help("All the note shortcuts")
                .popover(isPresented: $showsLegend, arrowEdge: .bottom) {
                    legend.padding(14).frame(width: 420)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            // Always in sight: the prefixes are easy to forget mid-meeting.
            NoteSyntaxLegend(compact: true, includesNaming: true)
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if recorder.notes.isEmpty {
                            legend
                        }
                        ForEach(recorder.notes) { note in
                            NoteRow(t: note.t, kind: note.kind, text: note.body).id(note.id)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .onChange(of: recorder.notes.count) {
                    if let last = recorder.notes.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: NoteKind.classify(recorder.draft, namingPatterns: model.configValue("speakers", "naming_patterns", default: [])).symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                TextField("Note, then Return", text: $recorder.draft)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .onSubmit {
                        recorder.submitDraft()
                        inputFocused = true
                    }
            }
            .padding(12)
        }
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("The timestamp is taken at the first keystroke. Return on an empty line creates a bookmark. ⌃⌥N opens the note field from any app.")
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                legendRow("!", "action")
                legendRow("#", "decision")
                legendRow("?", "question")
                legendRow("~", "private note, never exported")
                legendRow("@Jim", "the person speaking is Jim")
                legendRow("@Jim+", "the next person to speak is Jim")
                legendRow("/mute", "stop recording the mic, /unmute to resume (⌃⌥M from any app)")
                legendRow("/details", "change the type, languages and participants (⇧⌘D)")
                legendRow("/pause", "also /resume, /stop, /title, /participants")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
    }

    private func legendRow(_ prefix: String, _ meaning: LocalizedStringKey) -> some View {
        GridRow {
            Text(prefix).font(.system(.callout, design: .monospaced))
            Text(meaning)
        }
    }
}

/// The File menu entry: observes the recorder so it enables itself when a meeting starts.
struct RecordingDetailsCommand: View {
    @ObservedObject var recorder: RecordingController

    var body: some View {
        Button("Edit Meeting Details…") { recorder.showDetails() }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!recorder.isActive)
    }
}

extension SessionMeta {
    /// Kept in sight, so a wrong type or count from the start form gets noticed.
    var detailsSummary: String {
        var parts = [imported == true ? L("Imported recording") : mode.title,
                     MeetingLanguage.normalized(languages ?? []).map { $0.uppercased() }.joined(separator: "+")]
        if mode != .visio, let count = room_count {
            parts.append(imported == true ? L("\(count) speaking") : L("\(count) in the room"))
        }
        if mode != .presentiel, let count = remote_count { parts.append(L("\(count) remote")) }
        let names = participants ?? []
        parts.append(names.isEmpty ? L("no names") : names.joined(separator: ", "))
        return parts.joined(separator: " · ")
    }
}

/// Type, languages, counts and names: editable while recording (the title has its own editor
/// there), and before processing, title included.
struct MeetingDetailsSheet: View {
    enum Context {
        case recording(capturesSystem: Bool)
        case recorded(hasSystemAudio: Bool, imported: Bool)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var form: MeetingForm
    private let original: MeetingForm
    private let context: Context
    private let save: (MeetingForm) -> Void

    init(form: MeetingForm, context: Context, save: @escaping (MeetingForm) -> Void) {
        _form = State(initialValue: form)
        original = form
        self.context = context
        self.save = save
    }

    private var isRecorded: Bool {
        if case .recorded = context { return true }
        return false
    }

    private var isImported: Bool {
        if case .recorded(_, true) = context { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if isRecorded {
                        TextField("Title", text: $form.title)
                    }
                    if !isImported {
                        MeetingTypePicker(mode: $form.mode)
                    }
                    LanguagesPicker(title: "Languages spoken", languages: $form.languages)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("These values apply to the whole recording when it's processed.")
                        LanguagesHint()
                        if let notice = modeNotice {
                            Label(notice, systemImage: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                ParticipantsSection(form: $form)
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    save(form)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(form == original || form.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 480, height: 540)
    }

    private var modeNotice: String? {
        switch context {
        case .recording(let capturesSystem):
            if form.mode.capturesSystem && !capturesSystem {
                return L("System audio starts when you save: remote voices before that weren't recorded.")
            }
            if form.mode == .presentiel && original.mode != .presentiel {
                return L("In Person ignores the system audio, including what's already been recorded.")
            }
        case .recorded(let hasSystemAudio, let imported):
            guard !imported else { return nil }
            if form.mode.capturesSystem && !hasSystemAudio {
                return L("No system audio was recorded for this meeting: only the mic will be transcribed.")
            }
            if form.mode == .presentiel && hasSystemAudio {
                return L("In Person ignores the recorded system audio: remote voices won't be transcribed.")
            }
        }
        return nil
    }
}

struct NoteRow: View {
    let t: Double
    let kind: NoteKind
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TimeFormat.hms(t))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Image(systemName: kind.symbol)
                .foregroundStyle(kind.tint)
                .accessibilityLabel(kind.title)
            Text(text.isEmpty ? kind.title : text)
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

struct LiveTranscriptList: View {
    let segments: [LiveSegment]
    var follow = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if segments.isEmpty {
                        Text("Text appears here as soon as someone speaks.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(segments) { segment in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(TimeFormat.hms(segment.start))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Image(systemName: segment.track == "mic" ? "mic" : "speaker.wave.2")
                                .font(.caption)
                                .foregroundStyle(segment.track == "mic" ? Color.blue : Color.teal)
                                .accessibilityLabel(segment.track == "mic" ? "Mic" : "System")
                            Text(segment.text).textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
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
    }
}
