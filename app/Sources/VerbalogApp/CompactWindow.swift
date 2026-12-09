// SPDX-FileCopyrightText: 2026 Thibault Ducray
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VerbalogCore

/// A red, amber or green light, with what it means.
struct StatusLight: Equatable {
    enum Level { case green, amber, red }

    let level: Level
    let label: String
    var detail: String?

    var color: Color {
        switch level {
        case .green: .green
        case .amber: .orange
        case .red: .red
        }
    }
}

extension RecordingController {
    /// Without a sound for this long, the mic light turns amber: silence is normal while others
    /// speak on a call, but a long one is worth a look.
    static let quietMicSeconds = 60.0
    /// Sound without any live text for this long: the live transcript has fallen behind.
    static let stalledLiveSeconds = 90.0

    var micLight: StatusLight {
        if isMicLost {
            return StatusLight(level: .red, label: L("Mic lost"), detail: L("Your mic isn't recording anything: your voice is missing."))
        }
        if isMicMuted {
            return StatusLight(level: .amber, label: L("Mic muted"), detail: L("Mic muted: what's said into it isn't being recorded."))
        }
        let quiet = elapsed - lastMicSound
        if !isPaused, quiet >= Self.quietMicSeconds {
            return StatusLight(level: .amber, label: L("Mic silent"), detail: L("No sound on the mic for \(Int(quiet / 60)) min. Check that the right microphone is selected."))
        }
        return StatusLight(level: .green, label: L("Mic OK"))
    }

    var recordingLight: StatusLight {
        switch phase {
        case .idle, .stopping:
            return StatusLight(level: .amber, label: L("Ending…"))
        case .paused:
            return StatusLight(level: .amber, label: L("Paused"), detail: L("Nothing is recorded until you resume."))
        case .recording:
            break
        }
        if isMicLost && !capturesSystem {
            return StatusLight(level: .red, label: L("Not recording"), detail: L("No microphone is recording anything."))
        }
        if let liveStatus {
            return StatusLight(level: .amber, label: L("Recording, no live text"), detail: liveStatus)
        }
        if let lastLiveText, elapsed - lastLiveText >= Self.stalledLiveSeconds, elapsed - lastAnySound < 20 {
            return StatusLight(level: .amber, label: L("Recording, live text behind"), detail: L("The live transcript is falling behind. The recording and the final transcript aren't affected."))
        }
        return StatusLight(level: .green, label: L("Recording, transcribing"))
    }
}

/// The meeting in a small window that floats over the call: two status lights, the clock, the
/// main controls and a note field. The full window hides meanwhile, and comes back with
/// Full Window or when the meeting ends.
@MainActor
final class CompactWindow {
    static let shared = CompactWindow()
    private var panel: NSPanel?
    private let focus = CompactFocus()

    var isVisible: Bool { panel?.isVisible == true }

    func open() {
        guard AppModel.shared.recorder.isActive else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        QuickNotePanel.shared.hide()
        MainWindow.hide()
        // A non-activating panel takes the keyboard without pulling the call out of the foreground.
        panel.makeKeyAndOrderFront(nil)
        fit()
        focus.request()
    }

    /// Exactly as tall as its content, keeping its top edge where the user put it.
    func fit() {
        guard let panel, let view = panel.contentView else { return }
        let target = panel.frameRect(forContentRect: NSRect(origin: .zero, size: view.fittingSize))
        var frame = panel.frame
        frame.origin.y += frame.height - target.height
        frame.size = target.size
        panel.setFrame(frame, display: true)
    }

    func close(showingMainWindow: Bool) {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        if showingMainWindow { MainWindow.show() }
    }

    /// ⌃⌥N while the compact window is open: type there rather than in a second panel.
    func focusNote() {
        panel?.makeKeyAndOrderFront(nil)
        focus.request()
    }

    private func makePanel() -> NSPanel {
        let panel = CompactPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 120),
            // No title bar: the view draws its own rounded background, and drags by it.
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = L("Verbalog")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: CompactRecordingView(recorder: AppModel.shared.recorder, focus: focus))
        place(panel)
        panel.setFrameAutosaveName("VerbalogCompact")
        return panel
    }

    /// Where the user last put it, as long as that's still on a screen. Otherwise the top right
    /// corner of the screen the full window is on, rather than whichever macOS calls main.
    private func place(_ panel: NSPanel) {
        if panel.setFrameUsingName("VerbalogCompact"),
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            return
        }
        guard let screen = (MainWindow.screen ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 20, y: screen.maxY - 20))
    }
}

private final class CompactPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override var canBecomeMain: Bool { false }
}

/// Lets AppKit ask the SwiftUI note field to take the keyboard.
@MainActor
final class CompactFocus: ObservableObject {
    @Published var token = 0
    func request() { token += 1 }
}

enum MainWindow {
    @MainActor
    private static var window: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
            ?? NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
    }

    @MainActor
    static var screen: NSScreen? { window?.screen }

    @MainActor
    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    static func hide() {
        window?.orderOut(nil)
    }
}

private struct CompactRecordingView: View {
    @ObservedObject var recorder: RecordingController
    @ObservedObject var focus: CompactFocus
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
                    .overlay(WindowDragArea(showsHand: true))
                    .help("Drag to move")
                light(recorder.micLight)
                light(recorder.recordingLight)
                Spacer(minLength: 4)
                Text(TimeFormat.hms(recorder.elapsed))
                    .font(.system(.callout, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            HStack(spacing: 8) {
                TextField("Note — Return to save, empty = bookmark", text: $recorder.draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($noteFocused)
                    .onSubmit { recorder.submitDraft() }
                controls
            }
            if let last = recorder.notes.last {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark").foregroundStyle(.green)
                    Text(TimeFormat.hms(last.t)).monospacedDigit()
                    Text(last.body.isEmpty ? last.kind.title : last.body).lineLimit(1).truncationMode(.tail)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 480)
        // Without a title bar, any empty part of the window drags it.
        .background(WindowDragArea())
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        .onChange(of: focus.token) { noteFocused = true }
        // The last-note line appears with the first note.
        .onChange(of: recorder.notes.isEmpty) { DispatchQueue.main.async { CompactWindow.shared.fit() } }
        .onAppear { noteFocused = true }
    }

    private func light(_ status: StatusLight) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(status.color)
                .frame(width: 10, height: 10)
                .shadow(color: status.color.opacity(0.7), radius: 3)
            Text(status.label)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .fixedSize()
        }
        .help(status.detail ?? status.label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.detail ?? status.label)
    }

    private var controls: some View {
        HStack(spacing: 4) {
            Button {
                recorder.setMicMuted(!recorder.isMicMuted)
            } label: {
                Image(systemName: recorder.isMicMuted ? "mic.slash.fill" : "mic.fill")
                    .foregroundStyle(recorder.isMicMuted ? .orange : .primary)
            }
            .help(recorder.isMicMuted ? Text("Unmute Mic (⌃⌥M)") : Text("Mute Mic (⌃⌥M). This doesn't mute you in the call."))
            .accessibilityLabel(recorder.isMicMuted ? Text("Unmute Mic") : Text("Mute Mic"))
            Button {
                recorder.togglePause(!recorder.isPaused)
            } label: {
                Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
            }
            .help(recorder.isPaused ? Text("Resume") : Text("Pause"))
            .accessibilityLabel(recorder.isPaused ? Text("Resume") : Text("Pause"))
            Button {
                Task { await recorder.stop() }
            } label: {
                Image(systemName: "stop.fill").foregroundStyle(.red)
            }
            .help("End the meeting")
            .accessibilityLabel("End Meeting")
            .disabled(recorder.phase == .stopping)
            Button {
                CompactWindow.shared.close(showingMainWindow: true)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .help("Back to the full window")
            .accessibilityLabel("Full Window")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
    }
}

/// Moves the window when dragged: what a title bar would do.
private struct WindowDragArea: NSViewRepresentable {
    var showsHand = false

    final class DragView: NSView {
        var showsHand = false

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        override var mouseDownCanMoveWindow: Bool { true }

        override func resetCursorRects() {
            if showsHand { addCursorRect(bounds, cursor: .openHand) }
        }
    }

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.showsHand = showsHand
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {}
}
