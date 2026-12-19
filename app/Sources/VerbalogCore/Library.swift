// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How the sidebar organizes meetings: one level of folders and free tags. A meeting's folder
/// and tags live in its session.json; library.json remembers the folders, so that an empty one
/// survives, and each folder's glossary, which the backend reads when it transcribes a meeting
/// filed there. New meetings have no folder: they show at the root.
extension SessionStore {
    private var libraryURL: URL { home.appendingPathComponent("library.json") }

    private struct Library: Codable {
        var folders: [String] = []
        /// Folder name to glossary text, in the global glossary's format.
        var glossaries: [String: String] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
            glossaries = try container.decodeIfPresent([String: String].self, forKey: .glossaries) ?? [:]
        }
    }

    /// Saved folders, plus any a meeting names that the list lost, sorted by name.
    public func folders(for sessions: [SessionMeta]) -> [String] {
        var names = Set(savedFolders())
        for session in sessions {
            if let folder = session.folder { names.insert(folder) }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func loadLibrary() -> Library {
        guard let data = try? Data(contentsOf: libraryURL) else { return Library() }
        return (try? JSONDecoder().decode(Library.self, from: data)) ?? Library()
    }

    private func savedFolders() -> [String] { loadLibrary().folders }

    private func saveLibrary(_ library: Library) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var library = library
        library.folders = Array(Set(library.folders)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(library).write(to: libraryURL, options: .atomic)
    }

    /// Keeps the glossaries.
    private func saveFolders(_ folders: [String]) throws {
        var library = loadLibrary()
        library.folders = folders
        try saveLibrary(library)
    }

    /// The folder's glossary text, empty when it has none.
    public func folderGlossary(_ folder: String) -> String {
        loadLibrary().glossaries[folder] ?? ""
    }

    /// Text with no term left (blank or comments only) removes it. Also saves the folder.
    public func setFolderGlossary(_ folder: String, _ text: String) throws {
        var library = loadLibrary()
        let hasTerms = text.split(whereSeparator: \.isNewline).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !line.hasPrefix("#")
        }
        library.glossaries[folder] = hasTerms ? text : nil
        if !library.folders.contains(folder) { library.folders.append(folder) }
        try saveLibrary(library)
    }

    /// Trimmed, single-line, at most 80 characters; nil when nothing is left.
    public static func cleanName(_ name: String) -> String? {
        let cleaned = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(80))
    }

    public func createFolder(_ name: String) throws {
        guard let name = Self.cleanName(name) else { return }
        try saveFolders(savedFolders() + [name])
    }

    /// Renames it on every meeting it holds. Renaming onto an existing folder merges the two.
    public func renameFolder(_ old: String, to new: String) throws {
        guard let new = Self.cleanName(new), new != old else { return }
        for session in list() where session.folder == old {
            try update(id: session.id, ["folder": new])
        }
        var library = loadLibrary()
        library.folders = library.folders.filter { $0 != old } + [new]
        if let moved = library.glossaries.removeValue(forKey: old) {
            let kept = library.glossaries[new]
            library.glossaries[new] = kept.map { $0 + "\n" + moved } ?? moved
        }
        try saveLibrary(library)
    }

    /// Its meetings go back to the root; none is deleted.
    public func deleteFolder(_ name: String) throws {
        for session in list() where session.folder == name {
            try update(id: session.id, ["folder": NSNull()])
        }
        var library = loadLibrary()
        library.folders = library.folders.filter { $0 != name }
        library.glossaries[name] = nil
        try saveLibrary(library)
    }

    /// nil moves the meeting back to the root.
    public func move(id: String, to folder: String?) throws {
        let folder = folder.flatMap(Self.cleanName)
        if let folder, !savedFolders().contains(folder) {
            try saveFolders(savedFolders() + [folder])
        }
        try update(id: id, ["folder": folder ?? NSNull()])
    }

    /// Cleaned, without duplicates whatever their case, in the order given.
    public func setTags(id: String, _ tags: [String]) throws {
        var seen = Set<String>()
        let cleaned = tags.compactMap(Self.cleanName).filter { seen.insert($0.lowercased()).inserted }
        try update(id: id, ["tags": cleaned])
    }

    /// Everything a meeting can be found by in the sidebar's search: its transcript, notes and
    /// summary. Title, folder, tags and participants come from the session itself.
    public func searchableContent(id: String, summaryPath: String?) -> String {
        var parts: [String] = []
        if let transcript = transcript(id: id) {
            parts += transcript.turns.map(\.text)
            parts += transcript.notes.filter { $0.kind != .speaker }.map(\.text)
            parts += transcript.speakers.values.map(\.display)
        }
        if let summaryPath, let summary = try? String(contentsOfFile: summaryPath, encoding: .utf8) {
            parts.append(summary)
        }
        return parts.joined(separator: "\n")
    }

    /// Changes when the searchable content may have: the transcript or the summary was written.
    public func contentStamp(id: String, summaryPath: String?) -> Date? {
        let paths = [directory(id).appendingPathComponent("transcript.json").path] + (summaryPath.map { [$0] } ?? [])
        return paths
            .compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
            .max()
    }
}
