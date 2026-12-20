// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VerbalogCore

/// LLM websites the text can be pasted into: the built-in ones, then the user's own.
struct LLMDestination: Identifiable, Hashable {
    let name: String
    let url: String
    var id: String { name }

    static let builtIn = [
        LLMDestination(name: "Claude", url: "https://claude.ai/new"),
        LLMDestination(name: "ChatGPT", url: "https://chatgpt.com/"),
        LLMDestination(name: "Gemini", url: "https://gemini.google.com/app"),
        LLMDestination(name: "Mistral", url: "https://chat.mistral.ai/chat"),
    ]

    /// customName and customURL are the "customLLMName" and "customLLMURL" settings.
    static func all(customName: String, customURL: String) -> [LLMDestination] {
        var list = builtIn
        if !customName.isEmpty, URL(string: customURL)?.scheme != nil {
            list.append(LLMDestination(name: customName, url: customURL))
        }
        return list
    }
}

/// Who answers questions during a meeting, and how a copied question leaves Verbalog: the
/// website opened in the default browser, or only copied, for a chat already open (in the
/// Claude app, say).
enum AskSettings {
    static let answerWithKey = "askAnswerWith"
    static let destinationKey = "askDestination"
    static let opensBrowserKey = "askOpensBrowser"

    enum Mode: String, CaseIterable, Identifiable {
        /// Copied with the meeting, to paste into an LLM's website or app.
        case website
        /// Answered here by a model on this Mac (Ollama, LM Studio…): nothing leaves the Mac.
        case local
        /// Answered here by Claude, through the user's API key.
        case api
        var id: String { rawValue }
    }

    /// The stored choice; before there was one, Claude with a key and the website without. The
    /// API without a key falls back to the website.
    static func mode(_ stored: String, hasKey: Bool) -> Mode {
        let mode = Mode(rawValue: stored) ?? (hasKey ? .api : .website)
        return mode == .api && !hasKey ? .website : mode
    }

    static func mode(hasKey: Bool) -> Mode { mode(UserDefaults.standard.string(forKey: answerWithKey) ?? "", hasKey: hasKey) }

    static var opensBrowser: Bool { UserDefaults.standard.object(forKey: opensBrowserKey) as? Bool ?? true }

    static var destination: LLMDestination {
        let defaults = UserDefaults.standard
        let sites = LLMDestination.all(customName: defaults.string(forKey: "customLLMName") ?? "", customURL: defaults.string(forKey: "customLLMURL") ?? "")
        return sites.first { $0.name == defaults.string(forKey: destinationKey) } ?? sites[0]
    }
}

/// A question asked about a meeting: sent to a website for the user to paste, or answered right
/// here by a local model or by Claude through an API key.
struct MeetingQuestion: Identifiable {
    enum State: Equatable {
        case running, done, stopped
        case failed(String)
        /// Copied with the meeting, and opened in that website if one is named.
        case copied(String?)
    }

    let id = UUID()
    let question: String
    var answer = ""
    var state = State.running
    /// What each alias in the copied text stands for. Shown here only, never sent.
    var aliases: [(alias: String, name: String)] = []
}

/// Questions per meeting. In memory only: they last until Verbalog quits, are never written to
/// disk and never become notes.
@MainActor
final class QuestionBook: ObservableObject {
    @Published private var bySession: [String: [MeetingQuestion]] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    func items(_ sessionID: String) -> [MeetingQuestion] { bySession[sessionID] ?? [] }

    func isRunning(_ sessionID: String) -> Bool { tasks[sessionID] != nil }

    /// Copies the question with the meeting so far, masked as configured, then opens the
    /// website if there is one: nil only copies.
    func send(_ question: String, sessionID: String, to destination: LLMDestination?, model: AppModel) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isRunning(sessionID) else { return }
        let url = destination.flatMap { URL(string: $0.url) }
        let item = MeetingQuestion(question: question)
        bySession[sessionID, default: []].append(item)
        let itemID = item.id
        let backend = model.backend
        let request = Self.json(["question": question])
        tasks[sessionID] = Task {
            do {
                let result = try await backend.run(["ask", sessionID, "--prepare"], stdin: request)
                guard let payload = result["payload"] as? String else { throw CancellationError() }
                model.copyToClipboard(payload)
                if let url { NSWorkspace.shared.open(url) }
                let aliases = (result["aliases"] as? [[String: Any]] ?? []).compactMap { entry -> (String, String)? in
                    guard let alias = entry["alias"] as? String, let name = entry["name"] as? String else { return nil }
                    return (alias, name)
                }
                update(sessionID, itemID) {
                    $0.aliases = aliases
                    $0.state = .copied(url == nil ? nil : destination?.name)
                }
            } catch is CancellationError {
                update(sessionID, itemID) { $0.state = .stopped }
            } catch {
                update(sessionID, itemID) { $0.state = .failed(error.localizedDescription) }
            }
            tasks[sessionID] = nil
        }
    }

    /// Answered here, by a local model or by Claude through the user's own API key.
    func ask(_ question: String, sessionID: String, local: Bool, model: AppModel) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isRunning(sessionID) else { return }
        // Earlier answers, for follow-up questions ("and who agreed?").
        let history = items(sessionID).filter { $0.state == .done }.map { ["question": $0.question, "answer": $0.answer] }
        let item = MeetingQuestion(question: question)
        bySession[sessionID, default: []].append(item)
        let itemID = item.id
        let request = Self.json(["question": question, "history": history, "engine": local ? "local" : "claude"])
        let backend = model.backend
        tasks[sessionID] = Task {
            do {
                let result = try await backend.run(["ask", sessionID], stdin: request) { event in
                    guard event.name == "delta", let text = event.fields["text"] as? String else { return }
                    Task { @MainActor in self.update(sessionID, itemID) { $0.answer += text } }
                }
                let answer = result["answer"] as? String
                update(sessionID, itemID) {
                    if let answer { $0.answer = answer }
                    $0.state = .done
                }
            } catch is CancellationError {
                update(sessionID, itemID) { $0.state = .stopped }
            } catch {
                update(sessionID, itemID) { $0.state = Task.isCancelled ? .stopped : .failed(error.localizedDescription) }
            }
            tasks[sessionID] = nil
        }
    }

    func stop(_ sessionID: String) {
        tasks[sessionID]?.cancel()
    }

    func clear(_ sessionID: String) {
        stop(sessionID)
        bySession[sessionID] = nil
    }

    private func update(_ sessionID: String, _ itemID: UUID, _ change: (inout MeetingQuestion) -> Void) {
        guard let index = bySession[sessionID]?.firstIndex(where: { $0.id == itemID }) else { return }
        change(&bySession[sessionID]![index])
    }

    private static func json(_ value: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// The question field under a live transcript, with earlier questions above it.
struct AskPanel: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: QuestionBook
    let sessionID: String
    @State private var draft = ""
    @AppStorage(AskSettings.answerWithKey) private var answerWith = ""
    @AppStorage(AskSettings.destinationKey) private var destinationName = "Claude"
    @AppStorage(AskSettings.opensBrowserKey) private var opensBrowser = true
    @AppStorage("customLLMName") private var customName = ""
    @AppStorage("customLLMURL") private var customURL = ""

    private var items: [MeetingQuestion] { book.items(sessionID) }
    private var running: Bool { book.isRunning(sessionID) }
    private var masked: Bool { model.configValue("privacy", "pseudonymize", default: true) }
    private var hasKey: Bool { model.hasSecret(.anthropicKey) }
    private var mode: AskSettings.Mode { AskSettings.mode(answerWith, hasKey: hasKey) }
    private var destinations: [LLMDestination] { LLMDestination.all(customName: customName, customURL: customURL) }
    private var destination: LLMDestination { destinations.first { $0.name == destinationName } ?? LLMDestination.builtIn[0] }
    private var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            if !items.isEmpty {
                questions
                Divider()
            }
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary).frame(width: 18)
                TextField(placeholder, text: $draft)
                    .textFieldStyle(.plain)
                    .onSubmit(submit)
                    .disabled(running)
                if running {
                    ProgressView().controlSize(.small)
                    Button("Stop", systemImage: "stop.fill") { book.stop(sessionID) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Stop")
                }
                Menu {
                    Picker("Answer With", selection: Binding(get: { mode.rawValue }, set: { answerWith = $0 })) {
                        Text("Website (Copy)").tag(AskSettings.Mode.website.rawValue)
                        Text("Local Model").tag(AskSettings.Mode.local.rawValue)
                        if hasKey {
                            Text("Claude API").tag(AskSettings.Mode.api.rawValue)
                        }
                    }
                    if mode != .website {
                        Button(opensBrowser ? "Ask in \(destination.name) Instead" : "Copy Instead") { submit(as: .website) }
                            .disabled(!hasDraft)
                    }
                    Divider()
                    Toggle("Open in Browser", isOn: $opensBrowser)
                    Picker("Website", selection: $destinationName) {
                        ForEach(destinations) { Text($0.name).tag($0.name) }
                    }
                    .disabled(!opensBrowser)
                    Divider()
                    Button("Clear Questions") { book.clear(sessionID) }
                        .disabled(items.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Who answers, and more")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            // A line limit, not fixedSize: a text free to grow made the whole window's minimum
            // height explode in a narrow column, and the window then drew nothing.
            Text(footer)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .help(footer)
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 10)
        }
    }

    private var placeholder: String {
        switch mode {
        case .local: return L("Ask the local model about this meeting…")
        case .api: return L("Ask about this meeting…")
        case .website: return opensBrowser ? L("Ask \(destination.name) about this meeting…") : L("Ask about this meeting…")
        }
    }

    private var footer: String {
        let names = masked ? L("Names are masked.") : L("Names are sent as they are.")
        if mode == .local {
            return L("A model on your Mac answers here from the transcript so far and your notes, private ones excepted. Nothing leaves your Mac. Answers aren't saved.")
        }
        if mode == .api {
            return L("Claude answers here from the transcript so far and your notes, private ones excepted, through your API key. \(names) Answers aren't saved.")
        }
        if !opensBrowser {
            return L("Return copies your question with the transcript so far and your notes, private ones excepted: paste it into your chat with ⌘V. \(names)")
        }
        return L("Return copies your question with the transcript so far and your notes, private ones excepted, and opens \(destination.name): paste with ⌘V. \(names)")
    }

    private var questions: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(items) { item in
                        QuestionRow(item: item).id(item.id)
                    }
                }
                .padding(12)
            }
            .frame(minHeight: 90, maxHeight: 260)
            .onChange(of: items.count) { scrollToEnd(proxy) }
            .onChange(of: items.last?.answer) { scrollToEnd(proxy) }
            .onAppear { scrollToEnd(proxy) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        if let last = items.last { proxy.scrollTo(last.id, anchor: .bottom) }
    }

    private func submit() { submit(as: mode) }

    private func submit(as mode: AskSettings.Mode) {
        let question = draft
        guard !question.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        draft = ""
        switch mode {
        case .website: book.send(question, sessionID: sessionID, to: opensBrowser ? destination : nil, model: model)
        case .local: book.ask(question, sessionID: sessionID, local: true, model: model)
        case .api: book.ask(question, sessionID: sessionID, local: false, model: model)
        }
    }
}

private struct QuestionRow: View {
    let item: MeetingQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.question)
                .font(.callout.weight(.semibold))
                .textSelection(.enabled)
            if !item.answer.isEmpty {
                MarkdownText(text: item.answer).font(.callout)
            } else if item.state == .running {
                Text("Reading the meeting…").font(.callout).foregroundStyle(.secondary)
            }
            switch item.state {
            case .copied(let site):
                Group {
                    if let site {
                        Label("Copied, and \(site) opened: paste with ⌘V.", systemImage: "doc.on.clipboard")
                    } else {
                        Label("Copied: paste it into your chat with ⌘V.", systemImage: "doc.on.clipboard")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !item.aliases.isEmpty {
                    aliasTable
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            case .stopped:
                Text("Stopped.").font(.caption).foregroundStyle(.secondary)
            case .running, .done:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy Answer") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.answer, forType: .string)
            }
            .disabled(item.answer.isEmpty)
        }
    }

    /// For reading the website's answer: it only knows the aliases.
    private var aliasTable: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("In the answer:").font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 1) {
                ForEach(item.aliases, id: \.alias) { entry in
                    GridRow {
                        Text(entry.alias).font(.system(.caption, design: .monospaced))
                        Text(entry.name).font(.caption)
                    }
                }
            }
            .textSelection(.enabled)
        }
        .padding(.leading, 18)
    }
}
