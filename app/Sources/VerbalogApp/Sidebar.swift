// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VerbalogCore

enum MeetingSort: String, CaseIterable, Identifiable {
    case newest, oldest, title, longest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newest: L("Newest First")
        case .oldest: L("Oldest First")
        case .title: L("Title")
        case .longest: L("Longest First")
        }
    }

    func sorted(_ sessions: [SessionMeta]) -> [SessionMeta] {
        switch self {
        case .newest: sessions.sorted { $0.created_at > $1.created_at }
        case .oldest: sessions.sorted { $0.created_at < $1.created_at }
        case .title: sessions.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .longest: sessions.sorted { ($0.duration ?? 0, $0.created_at) > ($1.duration ?? 0, $1.created_at) }
        }
    }
}

/// Case and accents ignored, as people type in a search field.
func searchFold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

/// The text of every meeting, read off the main thread when a search starts, then kept until
/// its transcript or summary changes.
@MainActor
final class MeetingSearchIndex: ObservableObject {
    struct Entry: Sendable {
        var stamp: Date?
        var text: String
        var folded: String
    }

    @Published private(set) var entries: [String: Entry] = [:]
    @Published private(set) var building = false
    private var task: Task<Void, Never>?

    func refresh(_ sessions: [SessionMeta], store: SessionStore) {
        let ids = Set(sessions.map(\.id))
        entries = entries.filter { ids.contains($0.key) }
        let stale = sessions.compactMap { session -> (String, String?, Date?)? in
            let stamp = store.contentStamp(id: session.id, summaryPath: session.outputs?.summary)
            if let entry = entries[session.id], entry.stamp == stamp { return nil }
            return (session.id, session.outputs?.summary, stamp)
        }
        guard !stale.isEmpty else { return }
        task?.cancel()
        building = true
        task = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) {
                stale.map { id, summary, stamp in
                    let text = store.searchableContent(id: id, summaryPath: summary)
                    return (id, Entry(stamp: stamp, text: text, folded: searchFold(text)))
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            for (id, entry) in read { self.entries[id] = entry }
            self.building = false
        }
    }

    /// A line of the meeting's text around the first word found, for the result row.
    func snippet(_ id: String, words: [String]) -> String? {
        guard let text = entries[id]?.text else { return nil }
        for word in words {
            guard let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let start = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(range.upperBound, offsetBy: 70, limitedBy: text.endIndex) ?? text.endIndex
            let line = text[start..<end].replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            return (start > text.startIndex ? "…" : "") + line + (end < text.endIndex ? "…" : "")
        }
        return nil
    }
}

/// Asking for a folder's name: a new one, possibly for meetings to move into it, or a rename.
enum FolderPrompt: Identifiable {
    case create(moving: [String])
    case rename(String)

    var id: String {
        switch self {
        case .create(let ids): "create-\(ids.joined(separator: ","))"
        case .rename(let name): "rename-\(name)"
        }
    }
}

extension View {
    /// The alert behind New Folder… and Rename…, wherever they are.
    func folderPrompt(_ prompt: Binding<FolderPrompt?>, model: AppModel, onCreate: @escaping (String) -> Void = { _ in }) -> some View {
        modifier(FolderPromptModifier(prompt: prompt, model: model, onCreate: onCreate))
    }
}

private struct FolderPromptModifier: ViewModifier {
    @Binding var prompt: FolderPrompt?
    let model: AppModel
    let onCreate: (String) -> Void
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: prompt?.id) {
                if case .rename(let old) = prompt { name = old } else { name = "" }
            }
            .alert(
                promptIsRename ? "Rename Folder" : "New Folder",
                isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })
            ) {
                TextField("Name", text: $name)
                Button(promptIsRename ? "Rename" : "Create") { commit() }
                Button("Cancel", role: .cancel) {}
            }
    }

    private var promptIsRename: Bool {
        if case .rename = prompt { return true }
        return false
    }

    private func commit() {
        guard let cleaned = SessionStore.cleanName(name), let prompt else { return }
        switch prompt {
        case .create(let ids):
            model.createFolder(cleaned)
            if !ids.isEmpty { model.move(ids, to: cleaned) }
            onCreate(cleaned)
        case .rename(let old):
            model.renameFolder(old, to: cleaned)
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var recorder: RecordingController
    @StateObject private var index = MeetingSearchIndex()
    @State private var search = ""
    @AppStorage("sidebar.sort") private var sort: MeetingSort = .newest
    @AppStorage("sidebar.expandedFolders") private var expandedList = ""
    @State private var tagFilter: Set<String> = []
    @State private var folderPrompt: FolderPrompt?
    @State private var tagging: SessionMeta?
    @State private var glossaryFolder: FolderRef?
    @State private var dropTarget: String?

    private static let rootDropTarget = "\u{0}root"

    private var words: [String] {
        searchFold(search).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private var isFiltering: Bool { !words.isEmpty || !tagFilter.isEmpty }

    private var results: [SessionMeta] {
        let words = words
        let tags = Set(tagFilter.map { $0.lowercased() })
        return sort.sorted(model.sessions.filter { session in
            let own = Set((session.tags ?? []).map { $0.lowercased() })
            guard tags.isSubset(of: own) else { return false }
            guard !words.isEmpty else { return true }
            let details = searchFold(([session.title, session.folder ?? ""] + (session.tags ?? []) + (session.participants ?? [])).joined(separator: "\n"))
            let content = index.entries[session.id]?.folded ?? ""
            return words.allSatisfy { details.contains($0) || content.contains($0) }
        })
    }

    private var rootSessions: [SessionMeta] {
        sort.sorted(model.sessions.filter { $0.folder == nil })
    }

    private func sessions(in folder: String) -> [SessionMeta] {
        sort.sorted(model.sessions.filter { $0.folder == folder })
    }

    private var expanded: Set<String> {
        Set(expandedList.split(separator: "\n").map(String.init))
    }

    private func isExpanded(_ folder: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(folder) },
            set: { open in
                var set = expanded
                if open { set.insert(folder) } else { set.remove(folder) }
                expandedList = set.sorted().joined(separator: "\n")
            }
        )
    }

    var body: some View {
        List(selection: $model.selection) {
            Label("New Meeting", systemImage: "plus.circle.fill")
                .tag(Selection.newMeeting)
                .selectionDisabled(recorder.isActive)
                .foregroundStyle(recorder.isActive ? .secondary : .primary)
            Label("Import Recording", systemImage: "square.and.arrow.down")
                .tag(Selection.importRecording)

            if isFiltering {
                filteredSection
            } else {
                librarySection
            }
        }
        .searchable(text: $search, placement: .sidebar, prompt: "Search meetings and transcripts")
        .onChange(of: search) { old, new in
            if old.isEmpty, !new.isEmpty { index.refresh(model.sessions, store: model.store) }
        }
        .onChange(of: model.sessions) {
            if !search.isEmpty { index.refresh(model.sessions, store: model.store) }
            tagFilter.formIntersection(model.allTags)
        }
        .onChange(of: model.selection) { passSearchToMeeting() }
        .folderPrompt($folderPrompt, model: model) { isExpanded($0).wrappedValue = true }
        .sheet(item: $tagging) { session in
            TagEditor(sessionID: session.id)
                .padding(20)
                .frame(width: 360)
        }
        .sheet(item: $glossaryFolder) { ref in
            FolderGlossaryEditor(folder: ref.name)
                .padding(20)
                .frame(width: 420)
        }
    }

    // MARK: Sections

    private var librarySection: some View {
        Section {
            ForEach(model.folders, id: \.self) { folder in
                folderGroup(folder)
            }
            ForEach(rootSessions) { session in
                row(session)
            }
            if model.sessions.isEmpty {
                Text("No meetings yet")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        } header: {
            header(Text("Meetings"))
                .dropDestination(for: String.self) { ids, _ in
                    drop(ids, into: nil)
                } isTargeted: { dropTarget = $0 ? Self.rootDropTarget : (dropTarget == Self.rootDropTarget ? nil : dropTarget) }
                .background(dropTarget == Self.rootDropTarget ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .help("Drop a meeting here to take it out of its folder")
        }
    }

    private var filteredSection: some View {
        let results = results
        return Section {
            if results.isEmpty {
                Text(index.building ? "Searching…" : "No results")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            ForEach(results) { session in
                row(session, showFolder: true, snippet: snippet(for: session))
            }
        } header: {
            header(Text("\(results.count) result(s)"))
        }
    }

    /// Only when the words weren't all found in what the row already shows.
    private func snippet(for session: SessionMeta) -> String? {
        let words = words
        guard !words.isEmpty else { return nil }
        let shown = searchFold(([session.title, session.folder ?? ""] + (session.tags ?? [])).joined(separator: "\n"))
        let hidden = words.filter { !shown.contains($0) }
        return hidden.isEmpty ? nil : index.snippet(session.id, words: hidden)
    }

    private func header(_ title: Text) -> some View {
        HStack(spacing: 8) {
            title
            Spacer()
            let waiting = model.waitingMeetings.count
            if waiting > 0 {
                Button {
                    model.processAll()
                } label: {
                    Image(systemName: "waveform.badge.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Process all waiting meetings (\(waiting))")
                .accessibilityLabel("Process All Waiting Meetings")
            }
            Button {
                folderPrompt = .create(moving: [])
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .buttonStyle(.borderless)
            .help("New Folder")
            .accessibilityLabel("New Folder")
            sortAndFilterMenu
        }
    }

    private var sortAndFilterMenu: some View {
        Menu {
            Picker("Sort By", selection: $sort) {
                ForEach(MeetingSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            let tags = model.allTags
            if !tags.isEmpty {
                Section("Show Only Meetings Tagged") {
                    ForEach(tags, id: \.self) { tag in
                        Toggle(tag, isOn: Binding(
                            get: { tagFilter.contains(tag) },
                            set: { if $0 { tagFilter.insert(tag) } else { tagFilter.remove(tag) } }
                        ))
                    }
                }
                if !tagFilter.isEmpty {
                    Button("Show All Meetings") { tagFilter = [] }
                }
            }
        } label: {
            Image(systemName: tagFilter.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort and filter")
        .accessibilityLabel("Sort and filter")
    }

    /// Flat rows rather than a DisclosureGroup: with a collapsed DisclosureGroup above it, the sidebar
    /// list loses track of a selection made in code (the newest meeting at launch) and leaves it
    /// highlighted next to the one clicked afterwards.
    @ViewBuilder
    private func folderGroup(_ folder: String) -> some View {
        let contents = sessions(in: folder)
        let open = isExpanded(folder)
        folderRow(folder, count: contents.count, open: open)
        if open.wrappedValue {
            ForEach(contents) { session in
                row(session)
                    .padding(.leading, Self.folderIndent)
            }
            if contents.isEmpty {
                Text("Drag meetings here")
                    .foregroundStyle(.tertiary)
                    .font(.callout)
                    .padding(.leading, Self.folderIndent)
            }
        }
    }

    private static let folderIndent: CGFloat = 18

    private func folderRow(_ folder: String, count: Int, open: Binding<Bool>) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                .frame(width: 14)
            Label(folder, systemImage: "folder")
        }
        .badge(count)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { open.wrappedValue.toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(open.wrappedValue ? Text("Expanded") : Text("Collapsed"))
        .accessibilityAction { open.wrappedValue.toggle() }
        .help(open.wrappedValue ? "Collapse" : "Expand")
        .background(dropTarget == folder ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .dropDestination(for: String.self) { ids, _ in
            drop(ids, into: folder)
        } isTargeted: { dropTarget = $0 ? folder : (dropTarget == folder ? nil : dropTarget) }
        .contextMenu {
            Button("Rename…") { folderPrompt = .rename(folder) }
            Button("Folder Glossary…") { glossaryFolder = FolderRef(name: folder) }
            Button("Delete Folder…") { model.deleteFolder(folder) }
        }
    }

    private func row(_ session: SessionMeta, showFolder: Bool = false, snippet: String? = nil) -> some View {
        SessionRow(session: session, folder: showFolder ? session.folder : nil, snippet: snippet)
            .tag(Selection.session(session.id))
            .draggable(session.id)
            .contextMenu { meetingMenu(session) }
    }

    @ViewBuilder
    private func meetingMenu(_ session: SessionMeta) -> some View {
        MoveToFolderMenu(session: session) { folderPrompt = .create(moving: [session.id]) }
        Button("Tags…") { tagging = session }
        Divider()
        Button("Delete Meeting…", role: .destructive) { model.delete(session.id) }
            .disabled(recorder.sessionID == session.id || model.jobs[session.id] != nil)
    }

    private func drop(_ ids: [String], into folder: String?) -> Bool {
        let known = ids.filter { model.meta($0) != nil }
        guard !known.isEmpty else { return false }
        model.move(known, to: folder)
        if let folder { isExpanded(folder).wrappedValue = true }
        return true
    }

    private func passSearchToMeeting() {
        guard case .session(let id) = model.selection, !search.isEmpty,
              index.entries[id]?.text.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        else { return }
        model.transcriptSearchHint = (id, search)
    }
}

/// "Move To" with every folder, the root, and a new folder.
struct MoveToFolderMenu: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionMeta
    let newFolder: () -> Void

    var body: some View {
        Menu("Move To") {
            Button("Meetings (No Folder)") { model.move([session.id], to: nil) }
                .disabled(session.folder == nil)
            if !model.folders.isEmpty { Divider() }
            ForEach(model.folders, id: \.self) { folder in
                Button(folder) { model.move([session.id], to: folder) }
                    .disabled(session.folder == folder)
            }
            Divider()
            Button("New Folder…", action: newFolder)
        }
    }
}

struct SessionRow: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionMeta
    var folder: String?
    var snippet: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.title)
                .lineLimit(1)
            HStack(spacing: 6) {
                badge
                if let date = session.createdDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                }
                if let duration = session.duration, duration > 0 {
                    Text("· \(TimeFormat.minutes(duration))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if folder != nil || !(session.tags ?? []).isEmpty {
                HStack(spacing: 6) {
                    if let folder {
                        Label(folder, systemImage: "folder")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.secondary)
                    }
                    if let tags = session.tags, !tags.isEmpty {
                        Text(tags.map { "#\($0)" }.joined(separator: " "))
                            .foregroundStyle(.tint)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            if let snippet {
                Text(snippet)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var badge: some View {
        if model.recorder.sessionID == session.id {
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
        } else if let job = model.jobs[session.id] {
            JobBadge(job: job)
        } else {
            switch session.status {
            case .review: Image(systemName: "person.crop.circle.badge.questionmark").foregroundStyle(.orange)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            case .recorded, .recording, .processing: Image(systemName: "hourglass").foregroundStyle(.orange)
            case .done:
                if session.names_pending == true {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                        .help("Some speakers aren't named yet")
                }
            }
        }
    }
}

/// Running or paused: observes the job, which the row itself doesn't.
private struct JobBadge: View {
    @ObservedObject var job: JobProgress

    var body: some View {
        if job.paused {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(.orange)
                .help("Processing paused")
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

/// A meeting's tags: remove one, type a new one, or pick one already used elsewhere.
struct FolderRef: Identifiable {
    let name: String
    var id: String { name }
}

/// Terms Whisper should know for the meetings of one folder, used before the global glossary.
struct FolderGlossaryEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let folder: String
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Glossary for “\(folder)”").font(.headline)
            TextEditor(text: $text)
                .font(.system(.callout, design: .monospaced))
                .frame(height: 140)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
            Text("One term per line or separated by commas. Used, before your Business Glossary, for meetings in this folder processed from now on. Like it, these terms go into the exported Markdown's header: keep confidential names in Sensitive Terms.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.setFolderGlossary(folder, text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { text = model.store.folderGlossary(folder) }
    }
}

struct TagEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    @State private var draft = ""

    private var tags: [String] { model.meta(sessionID)?.tags ?? [] }

    private var suggestions: [String] {
        let own = Set(tags.map { $0.lowercased() })
        let typed = searchFold(draft.trimmingCharacters(in: .whitespaces))
        return model.allTags.filter { !own.contains($0.lowercased()) && (typed.isEmpty || searchFold($0).contains(typed)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tags").font(.headline)
            if tags.isEmpty {
                Text("No tags yet.").foregroundStyle(.secondary).font(.callout)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        Button {
                            model.setTags(sessionID, tags.filter { $0 != tag })
                        } label: {
                            HStack(spacing: 3) {
                                Text(tag)
                                Image(systemName: "xmark").font(.caption2)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove this tag")
                    }
                }
            }
            TextField("Add a tag", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { add(draft) }
            if !suggestions.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(suggestions, id: \.self) { tag in
                        Button {
                            add(tag)
                        } label: {
                            Label(tag, systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") {
                    if !draft.trimmingCharacters(in: .whitespaces).isEmpty { add(draft) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func add(_ tag: String) {
        guard SessionStore.cleanName(tag) != nil else { return }
        model.setTags(sessionID, tags + [tag])
        draft = ""
    }
}

/// Lays its views out in rows, wrapping like words.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map { $0.map(\.size.width).reduce(0, +) + spacing * CGFloat(max(0, $0.count - 1)) }.max() ?? 0
        let height = rows.map { $0.map(\.size.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            let height = row.map(\.size.height).max() ?? 0
            for item in row {
                subviews[item.index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += height + spacing
        }
    }

    private struct Item {
        let index: Int
        let size: CGSize
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [[Item]] {
        var rows: [[Item]] = [[]]
        var x: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append(Item(index: index, size: size))
            x += size.width + spacing
        }
        return rows.filter { !$0.isEmpty }
    }
}
