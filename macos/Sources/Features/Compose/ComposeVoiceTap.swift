import AppKit
import GhosttyKit

/// Voice-key toggle for Claude Code's hold-to-talk voice mode
/// (compose-voice-tap). The voice key is whatever start_compose_voice is
/// bound to (default Option+Space). Claude Code's own tap mode (`/voice
/// tap`) submits the prompt the moment the second tap stops recording,
/// with no setting to turn that off. Its hold mode leaves the transcript
/// in the input to edit, but needs Space held down the whole time. The
/// compose box gives hold mode a toggle (ComposeNSTextView +
/// ComposeVoiceStream): the voice key starts a stream of synthetic Spaces
/// that Claude Code can't tell from key repeat, a Space tap (or the voice
/// key again) stops it, and the transcript lands in the box.
///
/// This is the terminal side. The voice key in a Claude tab opens the compose
/// box and starts dictation there (rather than straight into Claude
/// Code's own prompt), adopting anything already
/// typed at the prompt first, as any box open does.
///
/// The voice key is the ONLY way to start voice while this is active: Space
/// key repeats are dropped in Claude tabs, so holding Space no longer
/// triggers Claude Code's own hold-to-talk (it types one space).
/// Active only when Claude Code's settings say voice is on in hold mode;
/// in tap mode, or with voice off, Space is left alone entirely.
///
/// Claude Code's hold detection (2.1.292), which the stream's timing has
/// to fit: Spaces less than 120ms apart count as one run, the 5th starts
/// recording (the earlier ones are stripped back out of the input), and
/// recording finishes 200ms after the last Space. The stream sends one
/// every 50ms.
@MainActor
final class ComposeVoiceTap {
    private static let spaceKeyCode: UInt16 = 0x31

    private weak var surfaceView: Ghostty.SurfaceView?
    /// The voice key opened the box: eat its repeats until it's released or
    /// focus moves into the box.
    private var swallowingUntilUp = false
    /// The voice key's own key code, whose key-up also ends the swallowing.
    private var swallowKeyCode: UInt16?

    init(surfaceView: Ghostty.SurfaceView) {
        self.surfaceView = surfaceView
    }

    /// Returns true when the key was consumed and must not reach the
    /// terminal.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let isSpace = Self.isPlainSpace(event)
        let isVoiceKey = Self.isVoiceKey(event)
        if swallowingUntilUp {
            if isSpace || isVoiceKey { return true }
            swallowingUntilUp = false
        }
        if isVoiceKey, !event.isARepeat, startFromKey() {
            swallowKeyCode = event.keyCode
            return true
        }
        // The voice key is the only way in: a held Space's repeats would
        // start Claude Code's own hold-to-talk, so they're dropped
        // (the press itself still types its one space).
        if isSpace, event.isARepeat, blocksHold() { return true }
        return false
    }

    func handleKeyUp(_ event: NSEvent) -> Bool {
        guard swallowingUntilUp,
              event.keyCode == Self.spaceKeyCode || event.keyCode == swallowKeyCode
        else { return false }
        swallowingUntilUp = false
        return true
    }

    /// The voice key (start_compose_voice binding): open the compose box
    /// and start dictation there. Also reached through the core binding
    /// (Ghostty.App) when the key wasn't matched here. False, so the key
    /// passes through, outside a Claude tab ready for voice.
    @discardableResult
    func startFromKey() -> Bool {
        guard let surfaceView, voiceKeyQualifies() else { return false }
        swallowingUntilUp = true
        ComposePromptAdopter.note("voice-tap: voice key in terminal, opening box")
        NotificationCenter.default.post(
            name: .ghosttyComposeAutoPopup,
            object: surfaceView,
            userInfo: [Foundation.Notification.Name.ghosttyComposeStartVoiceKey: true])
        return true
    }

    /// Focus loss (the box taking it, usually) ends the swallowing.
    func reset(_ why: String) {
        swallowingUntilUp = false
    }

    // MARK: Gate

    private static func isPlainSpace(_ event: NSEvent) -> Bool {
        event.keyCode == spaceKeyCode
            && event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty
    }

    static let voiceAction = "start_compose_voice"

    /// The key bound to start_compose_voice (default alt+space; set with
    /// `keybind = <key>=start_compose_voice`, live on config reload):
    /// starts dictation wherever the caret is, text or not; a plain Space
    /// tap stops it. Matched here, ahead of the terminal and inside the
    /// box, because the box's editor never sees Ghostty bindings and the
    /// terminal's auto-popup would otherwise grab the key's character.
    /// Exact match on Cmd/Ctrl/Option/Shift. A `performable:` binding
    /// never matches: Ghostty leaves those out of the action -> trigger
    /// lookup.
    static func isVoiceKey(_ event: NSEvent) -> Bool {
        guard let cfg = (NSApp.delegate as? AppDelegate)?.ghostty.config.config else { return false }
        let trigger = ghostty_config_trigger(cfg, voiceAction, UInt(voiceAction.utf8.count))
        let mask: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard event.modifierFlags.intersection(mask)
                == Ghostty.eventModifierFlags(mods: trigger.mods).intersection(mask)
        else { return false }
        switch trigger.tag {
        case GHOSTTY_TRIGGER_PHYSICAL:
            return Ghostty.Input.Key(keyCode: event.keyCode)?.cKey == trigger.key.physical
        case GHOSTTY_TRIGGER_UNICODE:
            guard let scalar = event.charactersIgnoringModifiers?.lowercased().unicodeScalars.first
            else { return false }
            return scalar.value == trigger.key.unicode
        default:
            return false
        }
    }

    /// The voice key's gate. The prompt may hold text
    /// (Claude Code inserts the transcript at its cursor). Still needs a
    /// live input box, so the Spaces can't land on a dialog.
    private func voiceKeyQualifies() -> Bool {
        guard let surfaceView,
              Self.tapEnabled(),
              ComposeAutoPopupStore.titleLooksLikeClaude(surfaceView),
              !FileManager.default.fileExists(atPath: ComposeFocusLink.socketPath(for: surfaceView)),
              ComposePromptAdopter.claudeInputBoxIsLive(for: surfaceView),
              !ComposePromptAdopter.dialogIsUp(for: surfaceView, agent: .claude)
        else { return false }
        return true
    }

    /// Space repeats are dropped in Claude tabs while the voice key owns
    /// voice (compose-voice-tap on, Claude Code in hold mode). No screen
    /// read: this runs on every repeat.
    private func blocksHold() -> Bool {
        guard let surfaceView,
              ComposeAutoPopupStore.titleLooksLikeClaude(surfaceView),
              !FileManager.default.fileExists(atPath: ComposeFocusLink.socketPath(for: surfaceView))
        else { return false }
        return Self.tapEnabled()
    }

    /// compose-voice-tap is on and Claude Code's voice is in hold mode.
    /// The compose box's tap uses this gate too.
    static func tapEnabled() -> Bool {
        ((NSApp.delegate as? AppDelegate)?.ghostty.config.composeVoiceTap ?? true)
            && claudeVoiceMode() == "hold"
    }

    /// Claude Code's voice mode from its user settings: "hold", "tap", or
    /// nil when voice is off or unreadable. Read on each qualifying tap so
    /// a /voice change applies at once. Project-level settings overriding
    /// the mode aren't seen.
    static func claudeVoiceMode() -> String? {
        let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        let path = (dir as NSString).appendingPathComponent("settings.json")
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let voice = json["voice"] as? [String: Any]
        let enabled = voice?["enabled"] as? Bool ?? json["voiceEnabled"] as? Bool ?? false
        guard enabled else { return nil }
        return voice?["mode"] as? String ?? "hold"
    }
}

/// The synthetic-Space stream behind a voice tap, shared by the terminal
/// (ComposeVoiceTap) and the compose box (ComposeNSTextView). `send`
/// delivers one Space to Claude Code (its argument is true for the first
/// one only); it runs every 50ms until stop(),
/// or until the watchdog ends it: no recording footer within 2s, footer
/// gone for 0.75s, or 120s. `onEnd` runs when the watchdog stops it.
@MainActor
final class ComposeVoiceStream {
    private static let interval: TimeInterval = 0.05
    private static let checkEvery = 5               // ticks: a screen read every 250ms
    private static let startGrace: TimeInterval = 2
    private static let footerGoneAfter: TimeInterval = 0.75
    private static let maxDuration: TimeInterval = 120

    private weak var surfaceView: Ghostty.SurfaceView?
    private let send: (_ first: Bool) -> Void
    private let onEnd: () -> Void
    private var timer: Timer?
    private var startedAt = Date()
    private var lastRecording: Date?
    private var ticks = 0

    var isRunning: Bool { timer != nil }

    init(surfaceView: Ghostty.SurfaceView,
         send: @escaping (_ first: Bool) -> Void,
         onEnd: @escaping () -> Void = {}) {
        self.surfaceView = surfaceView
        self.send = send
        self.onEnd = onEnd
    }

    func start() {
        guard timer == nil else { return }
        startedAt = Date()
        lastRecording = nil
        ticks = 0
        ComposePromptAdopter.note("voice-tap: start")
        send(true)
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop(_ why: String) {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        ComposePromptAdopter.note("voice-tap: stop (\(why)) after \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
    }

    private func end(_ why: String) {
        stop(why)
        onEnd()
    }

    private func tick() {
        guard let surfaceView else {
            end("surface gone")
            return
        }
        let now = Date()
        if now.timeIntervalSince(startedAt) > Self.maxDuration {
            end("max duration")
            return
        }
        ticks += 1
        if ticks % Self.checkEvery == 0 {
            if ComposePromptAdopter.claudeVoiceIsRecording(for: surfaceView) {
                lastRecording = now
            } else if let last = lastRecording {
                if now.timeIntervalSince(last) > Self.footerGoneAfter {
                    end("recording ended")
                    return
                }
            } else if now.timeIntervalSince(startedAt) > Self.startGrace {
                end("recording never started")
                return
            }
        }
        send(false)
    }
}
