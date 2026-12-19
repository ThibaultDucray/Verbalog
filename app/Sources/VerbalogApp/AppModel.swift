// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Foundation
import SwiftUI
import VerbalogCaptureKit
import VerbalogCore

enum Selection: Hashable {
    case newMeeting
    case importRecording
    case setup
    case session(String)
}

/// A job's progress. A class observed only by the processing screen: progress events arrive
/// many times a second, and publishing them through AppModel redrew the whole window each time.
@MainActor
final class JobProgress: ObservableObject {
    @Published var label: String
    @Published var fraction: Double
    /// Stopped with SIGSTOP: frees the processor, keeps its memory, and holds up the queue.
    @Published var paused = false
    /// Known once the backend process has started: only then can the job be paused.
    @Published var pid: Int32?
    var task: Task<Void, Never>?

    init(label: String, fraction: Double = 0) {
        self.label = label
        self.fraction = fraction
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let store = SessionStore()
    let recorder = RecordingController()
    let support = SupportModel()
    let questions = QuestionBook()

    @Published var sessions: [SessionMeta] = []
    /// The sidebar's folders, empty ones included.
    @Published private(set) var folders: [String] = []
    /// Set when a sidebar search result is opened: the meeting filters its transcript the same way.
    var transcriptSearchHint: (id: String, text: String)?
    @Published var selection: Selection?
    @Published var jobs: [String: JobProgress] = [:]
    /// Meetings waiting to be processed, the first one running: one at a time, since each
    /// needs Whisper and pyannote in memory.
    private var processQueue: [String] = []
    @Published var doctor: DoctorReport?
    @Published var config: [String: Any] = [:]
    @Published var defaultPrompt = ""
    @Published var errorMessage: String?
    @Published var setupRunning = false
    @Published var setupLog = ""
    @Published var setupFailures: [String: String] = [:]

    private var cachedSecrets: [Keychain.Item: String] = [:]
    private var secretsLoaded = false
    private var unsavedConfig: [String: [String: Any]] = [:]
    private var configSaver: Task<Void, Never>?

    private init() {
        recorder.model = self
    }

    // MARK: Lifecycle

    func launch() {
        store.recoverInterrupted(activeIDs: [])
        reloadSessions()
        // Not the new-meeting form: its level test would switch the mic on just by opening the app.
        selection = sessions.first.map { .session($0.id) }
        if backend.isInstalled {
            Task {
                await refreshConfig()
                syncBackendLanguage()
                await refreshDoctor()
                // Then every hour, for "Delete audio after" a number of days.
                while true {
                    sweepAudio()
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
        } else {
            selection = .setup
        }
    }

    func prepareForQuit() async {
        if recorder.isActive { await recorder.stop(processAfterwards: false) }
        for (id, job) in jobs {
            job.task?.cancel()
            try? store.update(id: id, ["status": SessionStatus.recorded.rawValue])
        }
    }

    func reloadSessions() {
        sessions = store.list()
        folders = store.folders(for: sessions)
    }

    func meta(_ id: String) -> SessionMeta? {
        sessions.first { $0.id == id }
    }

    // MARK: Backend

    nonisolated static func repoRoot() -> URL {
        if let path = ProcessInfo.processInfo.environment["VERBALOG_ROOT"] {
            return URL(fileURLWithPath: path)
        }
        if let path = Bundle.main.object(forInfoDictionaryKey: "VerbalogRepoRoot") as? String {
            return URL(fileURLWithPath: path)
        }
        // `swift run`: walk up from the executable to the repository.
        var url = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("pyproject.toml").path) {
                return url
            }
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    /// A release carries the backend and uv; a development build runs the repository's.
    nonisolated static let backendLayout: BackendLayout = {
        let bundle = Bundle.main.bundleURL
        let backend = bundle.appendingPathComponent("Contents/Resources/backend")
        let uv = bundle.appendingPathComponent("Contents/Helpers/uv")
        guard
            ProcessInfo.processInfo.environment["VERBALOG_ROOT"] == nil,
            FileManager.default.fileExists(atPath: backend.appendingPathComponent("uv.lock").path),
            FileManager.default.isExecutableFile(atPath: uv.path)
        else { return .development(root: repoRoot()) }
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return .bundled(
            backend: backend,
            uv: uv,
            support: library.appendingPathComponent("Application Support/Verbalog"),
            caches: library.appendingPathComponent("Caches/Verbalog")
        )
    }()

    var backend: BackendClient {
        loadSecretsIfNeeded()
        var environment: [String: String] = [:]
        for (item, value) in cachedSecrets { environment[item.environmentName] = value }
        return BackendClient(layout: Self.backendLayout, environment: environment)
    }

    private func loadSecretsIfNeeded() {
        guard !secretsLoaded else { return }
        secretsLoaded = true
        for item in Keychain.Item.allCases where Keychain.has(item) {
            cachedSecrets[item] = Keychain.get(item)
        }
    }

    func setSecret(_ item: Keychain.Item, value: String) {
        do {
            try Keychain.set(item, value: value)
            cachedSecrets[item] = value.isEmpty ? nil : value
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func hasSecret(_ item: Keychain.Item) -> Bool {
        loadSecretsIfNeeded()
        return cachedSecrets[item] != nil
    }

    func ensureVoiceprintKey() {
        guard !hasSecret(.voiceprintKey) else { return }
        do {
            cachedSecrets[.voiceprintKey] = try Keychain.ensureVoiceprintKey()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Language

    /// What this launch is actually showing, as resolved by macOS from the bundle's localizations.
    nonisolated static var interfaceLanguage: String {
        Bundle.main.preferredLocalizations.first?.hasPrefix("fr") == true ? "fr" : "en"
    }

    /// macOS reads AppleLanguages once per launch, hence the restart. The backend follows through the config.
    func setInterfaceLanguage(_ language: String) {
        UserDefaults.standard.set([language], forKey: "AppleLanguages")
        setConfig("general", "language", language)
    }

    /// Backend messages and exports must match the interface, even if macOS picked the language.
    private func syncBackendLanguage() {
        if configValue("general", "language", default: "") != Self.interfaceLanguage {
            setConfig("general", "language", Self.interfaceLanguage)
        }
    }

    func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }

    func refreshDoctor() async {
        guard backend.isInstalled else { return }
        if let fields = try? await backend.run(["doctor"]) {
            doctor = DoctorReport(fields)
        }
    }

    // MARK: Config

    func refreshConfig() async {
        guard let result = try? await backend.run(["config"]) else { return }
        config = result["config"] as? [String: Any] ?? [:]
        defaultPrompt = result["default_prompt"] as? String ?? ""
    }

    func configValue<T>(_ section: String, _ key: String, default fallback: T) -> T {
        (config[section] as? [String: Any])?[key] as? T ?? fallback
    }

    func setConfig(_ section: String, _ key: String, _ value: Any) {
        var values = config[section] as? [String: Any] ?? [:]
        values[key] = value
        config[section] = values
        unsavedConfig[section, default: [:]][key] = value
        guard configSaver == nil else { return }
        configSaver = Task {
            await saveConfig()
            configSaver = nil
        }
    }

    /// One save at a time, so the last value typed is the one kept. Changes made during a save
    /// are grouped into the next one: text fields report every keystroke.
    private func saveConfig() async {
        while !unsavedConfig.isEmpty {
            let changes = unsavedConfig
            unsavedConfig = [:]
            guard
                let data = try? JSONSerialization.data(withJSONObject: changes),
                let json = String(data: data, encoding: .utf8)
            else { continue }
            do {
                _ = try await backend.run(["config", "--set", json])
                await refreshDoctor()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Processing

    /// A recording made elsewhere: copied into a new meeting as its only track, then processed
    /// like an in-person meeting, every voice told apart by diarization. The file itself is only read.
    func importRecording(_ file: URL, form: MeetingForm, date: Date) async throws {
        let trimmed = form.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let meta = try store.create(
            title: trimmed.isEmpty ? file.deletingPathExtension().lastPathComponent : trimmed,
            mode: .presentiel,
            headset: false,
            roomCount: form.roomCount,
            remoteCount: nil,
            participants: [String].participants(from: form.participants),
            languages: form.languages,
            micDevice: nil,
            systemSource: nil,
            now: date
        )
        do {
            let duration = try await AudioImporter.convert(from: file, to: store.audioURL(id: meta.id, track: "mic"))
            try store.update(id: meta.id, [
                "status": SessionStatus.recorded.rawValue,
                "duration": duration,
                "imported": true,
                "started_epoch_ms": Int64(date.timeIntervalSince1970 * 1000),
            ])
        } catch {
            // Only the meeting folder just created: never the file being imported.
            try? FileManager.default.removeItem(at: store.directory(meta.id))
            throw error
        }
        reloadSessions()
        selection = .session(meta.id)
        process(meta.id)
    }

    func process(_ id: String) {
        guard jobs[id] == nil else { return }
        processQueue.append(id)
        runJob(id, label: processQueue.count > 1 ? L("Waiting for the other meetings to be processed…") : L("Preparing…"),
               arguments: ["process", id], failureStatus: .failed, queued: true)
    }

    /// Saves what the details sheet edits, during the meeting or before processing.
    func updateDetails(_ id: String, form: MeetingForm, includingTitle: Bool) throws {
        let roomCount = form.mode == .visio ? nil : form.roomCount
        let remoteCount = form.mode == .presentiel ? nil : form.remoteCount
        var fields: [String: Any] = [
            "mode": form.mode.rawValue,
            "headset": form.headset,
            "room_count": roomCount.map { $0 as Any } ?? NSNull(),
            "remote_count": remoteCount.map { $0 as Any } ?? NSNull(),
            "participants": [String].participants(from: form.participants),
            "languages": MeetingLanguage.normalized(form.languages),
        ]
        let title = form.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if includingTitle, !title.isEmpty { fields["title"] = title }
        try store.update(id: id, fields)
        reloadSessions()
    }

    /// Recorded meetings that were never transcribed, oldest first, except the one recording now.
    var waitingMeetings: [SessionMeta] {
        sessions
            .filter { $0.status == .recorded && jobs[$0.id] == nil && recorder.sessionID != $0.id }
            .sorted { $0.created_at < $1.created_at }
    }

    func processAll() {
        for meeting in waitingMeetings { process(meeting.id) }
    }

    func pauseJob(_ id: String) {
        guard let job = jobs[id], let pid = job.pid, !job.paused, kill(pid, SIGSTOP) == 0 else { return }
        job.paused = true
    }

    func resumeJob(_ id: String) {
        guard let job = jobs[id], let pid = job.pid, job.paused else { return }
        kill(pid, SIGCONT)
        job.paused = false
    }

    /// The naming screen after export: every label it shows, an empty name for a placeholder.
    func saveNames(_ id: String, names: [String: String], merges: [[String]]) {
        guard
            let data = try? JSONSerialization.data(withJSONObject: ["names": names, "merges": merges]),
            let decisions = String(data: data, encoding: .utf8)
        else { return }
        runJob(id, label: L("Saving names…"), arguments: ["names", id, "--decisions", decisions], failureStatus: nil)
    }

    /// Meetings waiting in the review status from before naming became optional.
    func finalize(_ id: String, names: [String: String], merges: [[String]]) {
        guard
            let data = try? JSONSerialization.data(withJSONObject: ["names": names, "merges": merges]),
            let decisions = String(data: data, encoding: .utf8)
        else { return }
        runJob(id, label: L("Export…"), arguments: ["finalize", id, "--decisions", decisions], failureStatus: nil)
    }

    private func runJob(_ id: String, label: String, arguments: [String], failureStatus: SessionStatus?, queued: Bool = false) {
        let client = backend
        jobs[id] = JobProgress(label: label)
        let task = Task { [weak self] in
            defer { if queued { self?.processQueue.removeAll { $0 == id } } }
            do {
                if queued {
                    // Cancelling while waiting throws out of the sleep.
                    while let self, self.processQueue.first != id {
                        try await Task.sleep(for: .milliseconds(300))
                    }
                    self?.jobs[id].map { $0.label = L("Preparing…") }
                }
                _ = try await client.run(arguments, onStart: { [weak self] pid in
                    Task { @MainActor [weak self] in self?.jobs[id]?.pid = pid }
                }) { [weak self] event in
                    guard event.name == "progress" else { return }
                    let label = event.fields["label"] as? String ?? ""
                    let fraction = event.fields["fraction"] as? Double ?? 0
                    Task { @MainActor [weak self] in
                        // Through a local: assigning via the dictionary would publish `jobs` again.
                        guard let job = self?.jobs[id] else { return }
                        job.label = label
                        job.fraction = fraction
                    }
                }
                if queued, self?.store.load(id: id)?.status == .done {
                    self?.support.meetingCompleted(id)
                }
            } catch is CancellationError {
                try? self?.store.update(id: id, ["status": SessionStatus.recorded.rawValue])
            } catch {
                self?.handleJobFailure(id, error, failureStatus)
            }
            self?.jobs[id] = nil
            self?.reloadSessions()
        }
        jobs[id].map { $0.task = task }
    }

    private func handleJobFailure(_ id: String, _ error: Error, _ status: SessionStatus?) {
        if let status {
            // Usually already recorded by the backend; not if the process itself crashed.
            try? store.update(id: id, ["status": status.rawValue, "error": error.localizedDescription])
        } else {
            errorMessage = error.localizedDescription
        }
    }

    func cancelJob(_ id: String) {
        jobs[id]?.task?.cancel()
    }

    // MARK: Session actions

    func runSimple(_ arguments: [String]) {
        let client = backend
        Task {
            do {
                _ = try await client.run(arguments)
            } catch {
                errorMessage = error.localizedDescription
            }
            reloadSessions()
        }
    }

    func delete(_ id: String) {
        let alert = NSAlert()
        alert.messageText = L("Permanently delete this meeting?")
        alert.informativeText = L("The transcript, notes, summary and any audio will be erased. This can't be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Delete"))
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        selection = nil
        runSimple(["delete", id])
    }

    func purgeAudio(_ id: String) {
        let alert = NSAlert()
        alert.messageText = L("Delete this meeting's audio?")
        alert.informativeText = L("You will no longer be able to listen to the transcript or transcribe this meeting again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Delete Audio"))
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runSimple(["purge-audio", id])
    }

    // MARK: Folders and tags

    var allTags: [String] {
        var seen = Set<String>()
        return sessions.flatMap { $0.tags ?? [] }
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func organize(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            errorMessage = error.localizedDescription
        }
        reloadSessions()
    }

    /// nil puts the meeting back at the root.
    func move(_ ids: [String], to folder: String?) {
        organize { for id in ids { try store.move(id: id, to: folder) } }
    }

    func setTags(_ id: String, _ tags: [String]) {
        organize { try store.setTags(id: id, tags) }
    }

    func createFolder(_ name: String) {
        organize { try store.createFolder(name) }
    }

    func renameFolder(_ old: String, to new: String) {
        organize { try store.renameFolder(old, to: new) }
    }

    func setFolderGlossary(_ folder: String, _ text: String) {
        organize { try store.setFolderGlossary(folder, text) }
    }

    func deleteFolder(_ name: String) {
        let alert = NSAlert()
        alert.messageText = L("Delete the folder “\(name)”?")
        alert.informativeText = L("Its meetings aren't deleted: they go back to Meetings.")
        alert.addButton(withTitle: L("Delete Folder"))
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        organize { try store.deleteFolder(name) }
    }

    // MARK: Audio

    var audioPolicy: AudioPolicy {
        AudioPolicy(rawValue: configValue("general", "delete_audio", default: "transcription")) ?? .transcription
    }

    func setAudioPolicy(_ policy: AudioPolicy) {
        setConfig("general", "delete_audio", policy.rawValue)
        let saving = configSaver
        Task {
            await saving?.value
            sweepAudio()
        }
    }

    /// Deletes the audio that "Delete audio after" says is due. With `copied`, that meeting's
    /// transcript just left the app: copied, exported or sent to an LLM.
    func sweepAudio(copied id: String? = nil) {
        guard backend.isInstalled else { return }
        if let id, audioPolicy != .copy || !store.hasAudio(id: id) { return }
        let client = backend
        Task {
            let result = try? await client.run(["purge-expired"] + (id.map { ["--copied", $0] } ?? []))
            if let purged = result?["purged"] as? [String], !purged.isEmpty { reloadSessions() }
        }
    }

    // MARK: Setup

    func installBackend() {
        setupRunning = true
        setupLog = ""
        let client = BackendClient(layout: Self.backendLayout)
        Task {
            do {
                try await client.install { line in
                    Task { @MainActor in self.appendSetupLog(line) }
                }
                await refreshConfig()
                await refreshDoctor()
            } catch {
                errorMessage = error.localizedDescription
            }
            setupRunning = false
        }
    }

    func downloadModels() {
        setupRunning = true
        setupFailures = [:]
        setupLog = ""
        let client = backend
        Task {
            do {
                let result = try await client.run(["setup"]) { event in
                    guard event.name == "progress", let label = event.fields["label"] as? String else { return }
                    Task { @MainActor in self.appendSetupLog(label + "\n") }
                }
                setupFailures = result["failures"] as? [String: String] ?? [:]
                doctor = DoctorReport(result)
            } catch {
                errorMessage = error.localizedDescription
            }
            setupRunning = false
        }
    }

    private func appendSetupLog(_ text: String) {
        setupLog += text
        if setupLog.count > 20_000 { setupLog = String(setupLog.suffix(15_000)) }
    }

    // MARK: Files

    func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// True once written.
    @discardableResult
    func saveFile(suggestedName: String, write: (URL) throws -> Void) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try write(url)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
