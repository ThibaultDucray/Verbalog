// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How the sidebar organizes meetings: one level of folders and free tags. A meeting's folder
/// and tags live in its session.json; library.json only remembers folders, so that an empty one
/// survives. New meetings have no folder: they show at the root.
extension SessionStore {
    private var libraryURL: URL { home.appendingPathComponent("library.json") }

    private struct Library: Codable {
        var folders: [String] = []
    }

    /// Saved folders, plus any a meeting names that the list lost, sorted by name.
    public func folders(for sessions: [SessionMeta]) -> [String] {
        var names = Set(savedFolders())
        for session in sessions {
            if let folder = session.folder { names.insert(folder) }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func savedFolders() -> [String] {
        guard let data = try? Data(contentsOf: libraryURL) else { return [] }
        return (try? JSONDecoder().decode(Library.self, from: data))?.folders ?? []
    }

    private func saveFolders(_ folders: [String]) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let unique = Array(Set(folders)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let data = try JSONEncoder().encode(Library(folders: unique))
        try data.write(to: libraryURL, options: .atomic)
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
        try saveFolders(savedFolders().filter { $0 != old } + [new])
    }

    /// Its meetings go back to the root; none is deleted.
    public func deleteFolder(_ name: String) throws {
        for session in list() where session.folder == name {
            try update(id: session.id, ["folder": NSNull()])
        }
        try saveFolders(savedFolders().filter { $0 != name })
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
