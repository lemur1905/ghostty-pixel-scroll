import SwiftUI
import AppKit
import UniformTypeIdentifiers
import QuickLookThumbnailing
import GhosttyKit

/// Where a voice session's text goes in the editor: the live gray
/// interim transcript, then the final one.
struct VoiceSessionSink {
    let preview: (String) -> Void
    let final: (String) -> Void
}

/// Something attached to a compose draft: an image (delivered as a real
/// image, via the clipboard + Ctrl+V) or any other file or folder
/// (delivered as its path, which the agent opens itself). A class so undo
/// can match by identity: the same file can be attached twice.
final class ComposeAttachment: ObservableObject {
    /// What the box shows: the image itself, or for a file its Finder icon
    /// until (and unless) Quick Look produces a real preview.
    @Published private(set) var image: NSImage

    /// Set for a file sent as a path; nil for an image.
    let fileURL: URL?

    /// Whether `image` is worth enlarging (not just a file icon).
    @Published private(set) var hasPreview: Bool

    init(image: NSImage) {
        self.image = image
        self.fileURL = nil
        self.hasPreview = true
    }

    init(fileURL: URL) {
        self.image = NSWorkspace.shared.icon(forFile: fileURL.path)
        self.fileURL = fileURL
        self.hasPreview = false

        // Big enough for the click-to-enlarge preview too. .thumbnail only:
        // for a type with no preview it fails and the icon stays.
        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: 1000, height: 1000),
            scale: 2,
            representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
            guard let image = rep?.nsImage else { return }
            DispatchQueue.main.async {
                self?.image = image
                self?.hasPreview = true
            }
        }
    }

    /// The files and folders in a drag, or nil when it holds none (text, a
    /// web link). Readable images attach as images, all else as files.
    static func attachments(from pasteboard: NSPasteboard) -> [ComposeAttachment]? {
        guard let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return nil }
        return urls.map { url in
            // Finder can hand over file-reference URLs (/.file/id=...).
            let url = (url as NSURL).filePathURL ?? url
            if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
               type.conforms(to: .image),
               let image = NSImage(contentsOf: url) {
                return ComposeAttachment(image: image)
            }
            return ComposeAttachment(fileURL: url)
        }
    }

    /// The message text with attached files' paths after it, one per line.
    /// After, not before: a message starting with "/" can look like a slash
    /// command. Unescaped: this is prose for an agent, not shell input.
    static func appendPaths(of attachments: [ComposeAttachment], to text: String) -> String {
        let paths = attachments.compactMap { $0.fileURL?.path }
        guard !paths.isEmpty else { return text }
        let list = paths.joined(separator: "\n")
        return text.isEmpty ? list : text + "\n\n" + list
    }
}

/// A per-surface compose draft: unsent text and attachments.
class ComposeDraft {
    var text: String = ""
    var attachments: [ComposeAttachment] = []

    /// Large pastes are collapsed to a "[Pasted text #N +K lines]"
    /// placeholder in the editor; this maps each placeholder back to its
    /// full text for expansion at send time. Deleting a placeholder from
    /// the draft simply orphans its entry here, which is harmless.
    var pastes: [String: String] = [:]
    var pasteCounter: Int = 0

    /// Pastes that went into the draft as plain text (under the collapse
    /// threshold): Cmd+V in the box, or a terminal paste routed here. A
    /// send to Claude Code pastes only these and the collapsed pastes and
    /// types the rest (see ComposeSendPiece). An entry whose text was
    /// edited or deleted no longer matches and is just typed.
    var inlinePastes: [String] = []

    /// What the keystroke or paste that auto-opened the box appended to
    /// `text` (it sits at the very end). Prompt adoption slots the adopted
    /// prompt in front of it, so the first key typed after a suggestion or
    /// a voice transcript continues that text instead of preceding it.
    /// Consumed (reset) by the box's first adoption attempt.
    var pendingSeed: String = ""

    var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
}

/// Stores in-progress compose box drafts per surface so a draft survives the
/// panel being closed or the surface losing focus. Keys are held weakly so
/// entries disappear with their surface.
class ComposeDraftStore {
    static let shared = ComposeDraftStore()

    private let drafts = NSMapTable<Ghostty.SurfaceView, ComposeDraft>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory)

    func draft(for surface: Ghostty.SurfaceView) -> ComposeDraft {
        if let existing = drafts.object(forKey: surface) { return existing }
        let draft = ComposeDraft()
        drafts.setObject(draft, forKey: surface)
        return draft
    }

    func clear(for surface: Ghostty.SurfaceView) {
        drafts.removeObject(forKey: surface)
    }

    // Convenience for the auto-popup seed path.
    func setDraft(_ text: String, for surface: Ghostty.SurfaceView) {
        draft(for: surface).text = text
    }

    /// If the string is a large paste (compose-paste-collapse-lines),
    /// registers it on the surface's draft and returns the placeholder
    /// token to insert instead. Returns nil when it should paste inline.
    static func collapsedToken(
        for string: String,
        surface: Ghostty.SurfaceView
    ) -> String? {
        let threshold = (NSApp.delegate as? AppDelegate)?
            .ghostty.config.composePasteCollapseLines ?? 5
        guard threshold > 0 else { return nil }
        let lines = string.components(separatedBy: "\n").count
        guard lines >= threshold else { return nil }

        let draft = shared.draft(for: surface)
        draft.pasteCounter += 1
        let token = "[Pasted text #\(draft.pasteCounter) +\(lines - 1) lines]"
        draft.pastes[token] = string
        return token
    }

    /// A paste arriving in the draft: the placeholder token to insert if
    /// it collapses, else the string itself, remembered as an inline paste.
    static func insertPaste(
        _ string: String,
        surface: Ghostty.SurfaceView
    ) -> String {
        if let token = collapsedToken(for: string, surface: surface) { return token }
        shared.draft(for: surface).inlinePastes.append(string)
        return string
    }
}

/// One piece of a compose-box send to Claude Code. Claude Code 2.1.296
/// wraps every bracketed paste over 2 lines or 800 chars in
/// <pasted_content> tags, and tells the model that text inside them "may
/// contain instructions the user did not write". Sending the whole box as
/// one paste put everything the user typed inside the tags
/// too. So only the parts that were pasted go as pastes; the
/// rest is typed.
enum ComposeSendPiece: Equatable {
    case typed(String)
    case pasted(String)

    /// Splits the box text into typed and pasted runs. `collapsed` maps
    /// "[Pasted text #N ...]" placeholders to their full text; `inline`
    /// are uncollapsed pastes, each matched to its first occurrence that
    /// no earlier paste has claimed.
    static func split(
        _ text: String,
        collapsed: [String: String],
        inline: [String]
    ) -> [ComposeSendPiece] {
        var marks: [(range: Range<String.Index>, body: String)] = []
        func overlaps(_ r: Range<String.Index>) -> Bool {
            marks.contains { $0.range.overlaps(r) }
        }
        for (token, full) in collapsed {
            var from = text.startIndex
            while let r = text.range(of: token, range: from..<text.endIndex) {
                if !overlaps(r) { marks.append((r, full)) }
                from = r.upperBound
            }
        }
        for paste in inline where !paste.isEmpty {
            var from = text.startIndex
            while let r = text.range(of: paste, range: from..<text.endIndex) {
                if !overlaps(r) { marks.append((r, paste)); break }
                from = text.index(after: r.lowerBound)
            }
        }
        marks.sort { $0.range.lowerBound < $1.range.lowerBound }

        var pieces: [ComposeSendPiece] = []
        var cursor = text.startIndex
        for mark in marks {
            if cursor < mark.range.lowerBound {
                pieces.append(.typed(String(text[cursor..<mark.range.lowerBound])))
            }
            pieces.append(.pasted(mark.body))
            cursor = mark.range.upperBound
        }
        if cursor < text.endIndex { pieces.append(.typed(String(text[cursor...]))) }
        return pieces
    }

    /// Typed text as `text:` binding actions, which write raw bytes with
    /// no paste brackets. Claude Code takes an unbracketed read over 800
    /// chars as a paste (pty test, 2.1.296), so it goes in small chunks
    /// sent apart. A newline is ESC CR (Option+Enter: a newline in Claude
    /// Code, where CR would submit); tabs become spaces like Claude Code
    /// does for pastes (a typed Tab would autocomplete); other control
    /// characters are dropped. The value is a Zig string literal, so
    /// backslashes are escaped.
    static func typedActions(_ text: String, chunkSize: Int = 100) -> [String] {
        var actions: [String] = []
        var current = ""
        var count = 0
        func flush() {
            if !current.isEmpty { actions.append("text:" + current) }
            current = ""
            count = 0
        }
        for ch in text.replacingOccurrences(of: "\r\n", with: "\n") {
            switch ch {
            case "\n", "\r": current += "\\x1b\\r"
            case "\t": current += "    "
            case "\\": current += "\\\\"
            default:
                if ch.unicodeScalars.allSatisfy({ $0.value < 0x20 || $0.value == 0x7F }) {
                    continue
                }
                current.append(ch)
            }
            count += 1
            if count >= chunkSize { flush() }
        }
        flush()
        return actions
    }
}

/// Transient per-surface compose UI state (currently just the open image
/// preview). This lives outside the view because TerminalView recreates
/// the compose view off lastFocusedSurface: a click that shuffles window
/// focus can tear the view down and rebuild it mid-interaction, wiping
/// any @State. Draft text/images already survive that via
/// ComposeDraftStore; this is the same pattern for non-draft UI state.
class ComposeUIState: ObservableObject {
    @Published var previewImage: NSImage?

    /// True once this open of the box has adopted the terminal's prompt
    /// text (see ComposePromptAdopter). Not @Published: it must not trigger
    /// a re-render, and it only exists to keep a view rebuild while the box
    /// is open from adopting a second time. Reset when the box closes.
    var didAdoptPromptText: Bool = false

    /// Voice-from-the-box bookkeeping (see forwardVoiceSpace). Bumped at
    /// the start of every Space hold so a stale transcript watcher from an
    /// earlier hold stops polling.
    var voiceGeneration: Int = 0
    /// Claude Code's prompt text when the current hold started (normally
    /// empty — adoption cleared it); the transcript is what's added to it.
    var voiceBaseline: String = ""
    /// The live voice preview currently in the editor (gray interim
    /// transcript, spacing included), so closing the box mid-recording can
    /// take it back out of the draft. nil when none is showing.
    var voicePreview: String?
    /// A Space hold is recording or its transcript is still on the way.
    /// Tints the panel border red: Claude Code's own "listening…" footer
    /// is under the box, and words take a moment to show up.
    @Published var voiceActive = false
    /// The voice key in the terminal opened the box: start dictation once it's
    /// up (claimed by the box's onAppear).
    var pendingVoiceStart = false
    /// Send pressed while voice was on: the send waits for the transcript
    /// (true = submit). nil when no send is waiting.
    var pendingSendSubmit: Bool?

    /// A send was refused by the dialog guard (no live Claude Code input
    /// box on screen). Drives the explanatory hint in the panel. @Published
    /// so the hint appears immediately; cleared on a successful send or
    /// when the box closes.
    ///
    /// There is deliberately NO "press Enter again to force" escape hatch:
    /// live testing showed it recreates the original bug —
    /// "Enter did nothing" makes a person press Enter again, which is
    /// exactly the keystroke that must not reach the dialog.
    @Published var sendBlockedByDialog = false

    /// toggle_compose_scroll_on_open turned off the jump to the bottom when
    /// the box opens, so the user can answer something far up in scrollback.
    /// Sticky for the surface (survives closing the box) until toggled
    /// back; sending still scrolls. @Published for the panel's hint.
    @Published var holdScrollOnOpen = false

    /// Text a paste or keystroke from the terminal side just added to the
    /// draft (the seed that auto-opened the box, or one appended while it
    /// was open). Those arrive through the `text` binding, which sets the
    /// editor's string without an undo step, so Cmd+Z couldn't take the
    /// paste back out. The editor claims this on its next update and
    /// registers the undo itself. Not @Published: the text change that
    /// accompanies it already re-renders.
    var pendingUndoSeed: String?

    /// Attachments pasted or dropped in the terminal that auto-opened the
    /// box. The box's undo stack lives in the editor, which doesn't exist
    /// yet when they're attached, so the undo is registered once it's made.
    var pendingUndoAttachments: [ComposeAttachment] = []

    /// The open box's editor, for registering attachment undo steps on its
    /// undo stack. nil while the box is closed.
    fileprivate weak var editor: ComposeNSTextView?

    private static let states = NSMapTable<Ghostty.SurfaceView, ComposeUIState>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory)

    static func state(for surface: Ghostty.SurfaceView) -> ComposeUIState {
        if let existing = states.object(forKey: surface) { return existing }
        let state = ComposeUIState()
        // With scroll-to-bottom = no-keystroke, typing (which auto-opens
        // the box in Claude tabs) shouldn't yank the view down either, so
        // the box starts in hold mode. toggle_compose_scroll_on_open still
        // flips it per tab; sending always scrolls.
        state.holdScrollOnOpen = !((NSApp.delegate as? AppDelegate)?
            .ghostty.config.scrollToBottomOnKeystroke ?? true)
        states.setObject(state, forKey: surface)
        return state
    }
}

extension Notification.Name {
    /// Key in ghosttyComposeAutoPopup userInfo carrying the keystroke text
    /// that triggered the popup, so it seeds the draft.
    static let ghosttyComposeSeedKey = "com.mitchellh.ghostty.composeSeed"

    /// Key in ghosttyComposeAutoPopup userInfo: true when the seed is a
    /// paste rather than a keystroke.
    static let ghosttyComposeSeedIsPasteKey = "com.mitchellh.ghostty.composeSeedIsPaste"

    /// Key in ghosttyComposeAutoPopup userInfo carrying [ComposeAttachment]
    /// (an image pasted in the terminal, or files dropped on it), attached
    /// to the draft when the popup opens.
    static let ghosttyComposeSeedAttachmentsKey = "com.mitchellh.ghostty.composeSeedAttachments"

    /// Key in ghosttyComposeAutoPopup userInfo: the voice key in the terminal
    /// asks the box to open (or take focus) and start dictation.
    static let ghosttyComposeStartVoiceKey = "com.mitchellh.ghostty.composeStartVoice"
}

/// Per-surface auto-popup state: whether plain typing/pasting in the
/// terminal should open the compose box. Defaults on when the surface looks
/// like a Claude Code session (title heuristic) and off otherwise; the
/// "Auto-Open Compose Box" menu item / toggle_compose_auto_popup keybind
/// overrides per surface.
class ComposeAutoPopupStore {
    static let shared = ComposeAutoPopupStore()

    private let overrides = NSMapTable<Ghostty.SurfaceView, NSNumber>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory)

    /// Claude Code sets the terminal title with a leading spinner glyph
    /// (e.g. "✳ Fixing the parser"); a plain shell shows a path. This is
    /// the best available signal — the terminal cannot know what program
    /// is attached to the pty. Claude Code 2.1.296 animates the title
    /// between ◐ and ◑ while it works (✳ when idle; from its bundle:
    /// C6=["◐","◑"], T6="✳"); without those, every gate went quiet in a
    /// busy tab (the voice key did nothing, for example).
    static func titleLooksLikeClaude(_ surface: Ghostty.SurfaceView) -> Bool {
        guard let first = surface.title.unicodeScalars.first else { return false }
        return "✳✻✢✶✽·*◐◑".unicodeScalars.contains(first)
    }

    /// Which agent CLI the tab appears to be running, from its title.
    /// The compose box's gates (auto-popup, image delivery, dialog guard,
    /// slash handoff) are agent-shaped, so each site asks for the kind
    /// rather than a yes/no where the agents differ.
    enum AgentKind {
        case claude
        case codex

        /// Name for user-facing hints.
        var displayName: String {
            switch self {
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            }
        }
    }

    /// Codex (OpenAI's CLI) titles the terminal from a configurable item
    /// list. Its DEFAULT is just the project basename (e.g. "ptytest"), with
    /// a braille spinner in front while it works ("⠋ ptytest") — the idle
    /// form is indistinguishable from a plain shell, so detection needs
    /// the `app-name` item configured first (codex-cli 0.154.0, pty
    /// capture 2026-09-14):
    ///
    ///   ~/.codex/config.toml:
    ///   [tui]
    ///   terminal_title = ["app-name", "activity", "project-name"]
    ///
    /// which renders "codex | ptytest" idle and "codex ⠋ ptytest" busy. The
    /// braille spinner alone is also accepted so a default-config Codex is
    /// at least recognized while it's working.
    static func titleLooksLikeCodex(_ surface: Ghostty.SurfaceView) -> Bool {
        let title = surface.title
        if title.lowercased().hasPrefix("codex") { return true }
        guard let first = title.unicodeScalars.first else { return false }
        return (0x2800...0x28FF).contains(first.value)
    }

    static func agent(for surface: Ghostty.SurfaceView) -> AgentKind? {
        if titleLooksLikeClaude(surface) { return .claude }
        if titleLooksLikeCodex(surface) { return .codex }
        return nil
    }

    /// Either supported agent: the gates that behave the same for both.
    static func titleLooksLikeAgent(_ surface: Ghostty.SurfaceView) -> Bool {
        agent(for: surface) != nil
    }

    /// Surfaces with a one-shot bypass active (compose_bypass_once): the
    /// next command is typed directly into the terminal, and auto-popup
    /// resumes after Enter.
    private let bypassed = NSMapTable<Ghostty.SurfaceView, NSNumber>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory)

    func isEnabled(for surface: Ghostty.SurfaceView) -> Bool {
        guard (NSApp.delegate as? AppDelegate)?.ghostty.config.composeEnabled ?? true else {
            return false
        }
        if isBypassed(for: surface) { return false }
        if isInSlashCommand(for: surface) { return false }
        return overrides.object(forKey: surface)?.boolValue
            ?? Self.titleLooksLikeAgent(surface)
    }

    func setOverride(_ enabled: Bool, for surface: Ghostty.SurfaceView) {
        overrides.setObject(NSNumber(value: enabled), forKey: surface)
    }

    func isBypassed(for surface: Ghostty.SurfaceView) -> Bool {
        bypassed.object(forKey: surface)?.boolValue ?? false
    }

    func beginBypass(for surface: Ghostty.SurfaceView) {
        bypassed.setObject(NSNumber(value: true), forKey: surface)
    }

    func endBypass(for surface: Ghostty.SurfaceView) {
        bypassed.removeObject(forKey: surface)
    }

    /// Per-surface slash-command state: a "/" was handed to the terminal's
    /// slash-command menu, and auto-popup stays suppressed until the
    /// command is submitted, cancelled, or deleted. `typed` is the
    /// best-effort text since and including the "/" (tab-completed text
    /// can't be seen), so backspacing all the way past the "/" re-arms.
    /// `answered` marks a dialog answered by a printable key: suppression
    /// covers that key, then the state ends on the next event.
    private class SlashCommandState {
        var typed = "/"
        var inDialog = false
        var answered = false
    }

    private let slashStates = NSMapTable<Ghostty.SurfaceView, SlashCommandState>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory)

    /// Slash commands that follow Enter with an interactive dialog
    /// (dismissed by a single key like "s" in /model, a digit, Enter, or
    /// Esc). For these, suppression extends past Enter until one more
    /// printable key, Enter, or Esc so the answer reaches the dialog
    /// instead of popping the compose box. Matched by prefix on the
    /// typed text, since tab-completion hides the full name.
    ///
    /// This list is the fast path; the screen-reading dialog guard
    /// (ComposePromptAdopter.claudeDialogIsUp) is the backstop for commands
    /// missing here — it recognizes a dialog by its dim keyboard-hint footer
    /// as well as by a ❯-numbered option row. Without
    /// "effort", its "s for this session only" went into the box.
    private static let dialogCommands = [
        "model", "config", "usage", "permissions", "mcp", "agents",
        "status", "hooks", "memory", "resume", "login", "theme", "ide",
        "help", "todos", "effort",
    ]

    /// Codex's equivalents (codex-cli 0.154.0, each pressed on a pty
    /// 2026-09-16): pickers ("Press enter to confirm or esc to go back"),
    /// checklists (/title, /statusline, /experimental), the /keymap and
    /// /hooks browsers, /rename's text prompt, /resume's session list,
    /// /diff's pager (closes on "q"), and /mention, which drops an "@" in
    /// the composer with the file popup open. /review, /import, /archive,
    /// /delete, /feedback, /personality, /approve and /pets were not
    /// exercised (they act on real state) and are listed on the strength
    /// of their descriptions. Not here because Enter just prints a line:
    /// /fast, /ide, /status, /mcp, /pwd, /cd, /goal, /copy, /plan, /new.
    private static let codexDialogCommands = [
        "model", "permissions", "keymap", "experimental", "memories",
        "skills", "hooks", "rename", "resume", "fork", "agents", "export",
        "diff", "mention", "usage", "title", "statusline", "theme", "pets",
        "review", "import", "archive", "delete", "feedback", "personality",
        "approve",
    ]

    private static func commandOpensDialog(
        _ typed: String,
        agent: AgentKind?
    ) -> Bool {
        guard let name = typed.dropFirst() // leading "/"
            .split(separator: " ").first?.lowercased(),
              !name.isEmpty else { return false }
        let commands = agent == .codex ? codexDialogCommands : dialogCommands
        return commands.contains { $0.hasPrefix(name) }
    }

    /// Plain printable typing: what auto-popup would intercept.
    private static func isPrintableKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let scalar = event.characters?.unicodeScalars.first else { return false }
        return scalar.value >= 0x20
            && scalar.value != 0x7F
            && !(0xF700...0xF8FF).contains(scalar.value)
    }

    func isInSlashCommand(for surface: Ghostty.SurfaceView) -> Bool {
        slashStates.object(forKey: surface) != nil
    }

    func beginSlashCommand(for surface: Ghostty.SurfaceView) {
        slashStates.setObject(SlashCommandState(), forKey: surface)
    }

    func endSlashCommand(for surface: Ghostty.SurfaceView) {
        slashStates.removeObject(forKey: surface)
    }

    /// Observe a key event headed to the terminal while a slash command
    /// is in progress. Suppression ends when the command is submitted
    /// (Enter — or, for dialog commands, one keystroke after Enter),
    /// cancelled (Esc, Ctrl+C, Ctrl+U, Cmd+Delete), or deleted back past
    /// the "/". Tab-completion inserts text we can't count, so
    /// undercounting just keeps the terminal in charge until Enter — the
    /// safe direction.
    func trackSlashCommandKey(_ event: NSEvent, for surface: Ghostty.SurfaceView) {
        guard let state = slashStates.object(forKey: surface) else { return }

        // A printable key answered the dialog on the previous event;
        // this event gets normal treatment again.
        if state.answered {
            endSlashCommand(for: surface)
            return
        }

        let mods = event.modifierFlags.intersection([.command, .control, .option])
        // Shift counts here: only a bare Return submits. Shift+Enter is a
        // line break in Claude Code, and treating it as a submit ended the
        // suppression mid-message.
        let submitsOnEnter = event.modifierFlags
            .intersection([.command, .control, .option, .shift]).isEmpty

        if state.inDialog {
            switch event.keyCode {
            case 0x35: // Esc dismisses the dialog
                endSlashCommand(for: surface)
                return
            // Each pattern needs its own `where`: in Swift the clause binds
            // to the pattern it follows, not to the whole case list.
            case 0x24 where submitsOnEnter, 0x4C where submitsOnEnter:
                endSlashCommand(for: surface)
                return
            case 0x08 where mods == [.control]: // Ctrl+C
                endSlashCommand(for: surface)
                return
            default:
                break
            }
            // A single printable key (e.g. "s" in /model, a digit choice)
            // answers and dismisses a Claude Code dialog. Suppression must
            // still cover this event so the key reaches the terminal; end
            // on the next one. Arrows/Tab navigate and keep the dialog open.
            //
            // Codex dialogs are different: printable keys filter ("Type to
            // search" in /model, /title, /resume…) or toggle a checkbox
            // (Space), and only Enter, Esc or Ctrl+C close them — so for
            // Codex the state outlives printable keys. If Codex ever closes
            // a dialog on a key we don't see, typing goes to the terminal
            // until the next Enter: the safe direction.
            if Self.isPrintableKey(event), Self.agent(for: surface) != .codex {
                state.answered = true
            }
            return
        }

        switch event.keyCode {
        case 0x24 where submitsOnEnter, 0x4C where submitsOnEnter:
            // Return / keypad Enter: submitted. A modified Enter is a line
            // break, so it falls through and leaves the state alone.
            if Self.commandOpensDialog(state.typed, agent: Self.agent(for: surface)) {
                state.inDialog = true
            } else {
                endSlashCommand(for: surface)
            }
            return
        case 0x35: // Esc: Claude Code clears the input line
            endSlashCommand(for: surface)
            return
        case 0x33: // Delete
            if mods.contains(.command) { // delete to line start
                endSlashCommand(for: surface)
            } else {
                // Opt+Delete kills a word we can't measure; removing one
                // char errs toward staying in the terminal.
                if !state.typed.isEmpty { state.typed.removeLast() }
                if state.typed.isEmpty { endSlashCommand(for: surface) }
            }
            return
        case 0x08 where mods == [.control]: // Ctrl+C interrupt
            endSlashCommand(for: surface)
            return
        case 0x20 where mods == [.control]: // Ctrl+U line kill
            endSlashCommand(for: surface)
            return
        default:
            break
        }

        if Self.isPrintableKey(event) {
            state.typed.append(event.characters ?? "")
        }
    }

    /// Whether this key event is a "/" that should be handed to the
    /// terminal's slash-command menu instead of the compose box: first
    /// character (no existing draft) in a Claude Code tab.
    static func isSlashHandoff(_ event: NSEvent, surfaceView: Ghostty.SurfaceView) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control])
        guard mods.isEmpty else { return false }
        return event.characters == "/"
            && titleLooksLikeAgent(surfaceView)
            && ComposeDraftStore.shared.draft(for: surfaceView).isEmpty
    }

    /// Whether this key event is a Space that should be handed to the
    /// terminal instead of opening the compose box: first character (no
    /// existing draft) in a Claude Code tab. Claude Code's voice mode is
    /// push-to-talk on Space (hold mode detects the key-repeat, tap mode
    /// toggles), and intercepting the key meant the hold never reached it
    /// — the box just opened with a space. A leading space is never
    /// meaningful prose, so passing it through costs nothing; the
    /// transcript lands in Claude Code's own input and prompt adoption
    /// pulls it into the draft on the next keystroke (2026-09-14).
    static func isSpaceHandoff(_ event: NSEvent, surfaceView: Ghostty.SurfaceView) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control])
        guard mods.isEmpty else { return false }
        return event.characters == " "
            && titleLooksLikeClaude(surfaceView)
            && ComposeDraftStore.shared.draft(for: surfaceView).isEmpty
    }

    /// Whether this key event should open the compose box instead of going
    /// to the terminal: plain printable typing, no command/control chords,
    /// no IME composition or key sequence in progress.
    ///
    /// MainActor because the dialog guard reads the terminal screen via
    /// ComposePromptAdopter; the only caller is SurfaceView.keyDown, which
    /// is already isolated.
    @MainActor
    static func shouldIntercept(_ event: NSEvent, surfaceView: Ghostty.SurfaceView) -> Bool {
        guard shared.isEnabled(for: surfaceView) else { return false }

        let mods = event.modifierFlags.intersection([.command, .control])
        guard mods.isEmpty else { return false }

        guard let characters = event.characters,
              let scalar = characters.unicodeScalars.first else { return false }

        // Control chars (Esc, Enter, Tab, Backspace...) and function keys
        // (arrows, F-keys: U+F700 private range) pass through to the terminal.
        guard scalar.value >= 0x20,
              scalar.value != 0x7F,
              !(0xF700...0xF8FF).contains(scalar.value) else { return false }

        // "/" starting a command goes straight to the terminal in a Claude
        // Code tab, so its slash-command menu drives the interaction. Only
        // when it would be the first character — an existing draft means
        // the "/" is part of prose.
        if isSlashHandoff(event, surfaceView: surfaceView) { return false }

        // A leading Space in a Claude Code tab is voice mode's push-to-talk
        // key, not typing; let it (and its key-repeat) reach the terminal.
        if isSpaceHandoff(event, surfaceView: surfaceView) { return false }

        // Never intercept while Claude Code is showing a modal dialog
        // (permission prompt, plan approval, trust prompt) instead of its
        // input box: the keystrokes would be collected into the box and come
        // back as a paste + submit Enter aimed at the dialog's highlighted
        // default. Suppressed, the keys go to the terminal, so what the user
        // types acts on what the user sees. Claude-titled tabs only — the
        // detection is Claude Code-specific, and a forced-on override in
        // some other program has no box to find.
        //
        // POSITIVE detection only (claudeDialogIsUp, not the send gate's
        // fail-closed claudeInputBoxIsLive): this runs per keystroke, and
        // Claude Code's constant repaints mean a read can transiently see
        // no input box. Failing closed here leaked single keystrokes into
        // the terminal, which split messages and — via prompt adoption on
        // the next open — resurfaced as a stray character + line break at
        // the top of the draft.
        // A claude-focus terminal answers the question directly.
        if let focus = ComposeFocusLink.state(for: surfaceView) {
            return !focus.dialog
        }
        if let agent = agent(for: surfaceView),
           ComposePromptAdopter.dialogIsUp(for: surfaceView, agent: agent) {
            return false
        }

        return true
    }
}

/// Runs `action` on mouse-down over its area, via a real AppKit view.
/// SwiftUI Button/onTapGesture inside this hosted hierarchy swallow the
/// first click (they only start responding after an interaction has
/// "warmed up" the hosting view); an NSView's mouseDown always fires,
/// exactly like the terminal and text views that never had the problem.
private struct ClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.action = action
    }

    class CatcherView: NSView {
        var action: () -> Void = {}

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            action()
        }
    }
}

/// A circular "x" button, claude.ai-style: white circle with a hairline
/// border that darkens while the pointer is over it. Used for removing
/// attachments and closing the image preview. Deliberately no .help
/// tooltip.
private struct HoverCircleButton: View {
    var diameter: CGFloat = 22
    let action: () -> Void
    var onHoverChange: ((Bool) -> Void)? = nil

    @State private var hovering = false

    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: diameter * 0.45, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: diameter, height: diameter)
            .background(
                Circle().fill(Color(nsColor: .textBackgroundColor)))
            .overlay(
                Circle().fill(Color.primary.opacity(hovering ? 0.12 : 0)))
            .overlay(
                Circle().strokeBorder(.separator, lineWidth: 1))
            .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
            // The click region is the full frame — the same region
            // .onHover responds to — so clickable and gray-highlight
            // areas match exactly.
            .overlay(ClickCatcher(action: action))
            // The pointer-style system is what governs the cursor here
            // (the terminal surface uses it too); NSCursor.push/cursor
            // rects lose to it.
            .backport.pointerStyle(.link)
            .onHover { inside in
                hovering = inside
                onHoverChange?(inside)
            }
    }
}

/// An attachment in the compose box, claude.ai-style. An image is a square
/// thumbnail; a file is a card with its first page (or icon) and name. The remove
/// button only appears while hovering the thumbnail (pointing-hand
/// cursor), as a white circle overlapping the top-left corner that
/// darkens when the pointer is over it. No tooltip.
private struct AttachmentThumbnail: View {
    @ObservedObject var attachment: ComposeAttachment
    let size: CGFloat
    let onPreview: () -> Void
    let onRemove: () -> Void

    @State private var hoveringThumbnail = false
    @State private var hoveringRemove = false

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.separator, lineWidth: 1))
            .overlay(ClickCatcher { if attachment.hasPreview { onPreview() } })
            .backport.pointerStyle(.link)
            .onHover { hoveringThumbnail = $0 }
        .overlay(alignment: .topLeading) {
            // The button hangs past the corner, so it keeps its own
            // hover state: leaving the thumbnail's frame for the
            // button must not hide it.
            if hoveringThumbnail || hoveringRemove {
                HoverCircleButton(
                    action: onRemove,
                    onHoverChange: { hoveringRemove = $0 })
                    .offset(x: -8, y: -8)
            }
        }
        .animation(.easeOut(duration: 0.1), value: hoveringThumbnail || hoveringRemove)
    }

    @ViewBuilder private var content: some View {
        if let url = attachment.fileURL {
            HStack(spacing: 10) {
                // A document reads from its top, so crop the bottom.
                Image(nsImage: attachment.image)
                    .resizable()
                    .aspectRatio(contentMode: attachment.hasPreview ? .fill : .fit)
                    .padding(attachment.hasPreview ? 0 : size * 0.15)
                    .frame(width: size, height: size, alignment: .top)
                    .clipped()
                VStack(alignment: .leading, spacing: 3) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(url.hasDirectoryPath ? "Folder" : url.pathExtension.uppercased())
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.trailing, 8)
            .frame(minWidth: size, maxWidth: size * 3.2, minHeight: size, maxHeight: size, alignment: .leading)
            .background(Color.primary.opacity(0.04))
        } else {
            Image(nsImage: attachment.image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
        }
    }
}

/// A claude.ai-style compose panel docked to the bottom of the terminal view.
/// Text is edited with full native text view behavior (mouse, selection,
/// multi-line) and delivered to the terminal as a paste, optionally followed
/// by a synthetic Enter to submit.
struct TerminalComposeBoxView: View {
    /// The surface that receives the composed text. Observed so the panel
    /// tracks live cell-size changes (font zoom, config reload).
    @ObservedObject var surfaceView: Ghostty.SurfaceView

    /// Set this to true to show the view.
    @Binding var isPresented: Bool

    /// Per-surface UI state that must survive this view being torn down
    /// and rebuilt (see ComposeUIState). Holds the open image preview.
    @ObservedObject var uiState: ComposeUIState

    @State private var text: String = ""
    @State private var attachments: [ComposeAttachment] = []
    @State private var textHeight: CGFloat = 0

    init(surfaceView: Ghostty.SurfaceView, isPresented: Binding<Bool>) {
        self.surfaceView = surfaceView
        self._isPresented = isPresented
        self.uiState = ComposeUIState.state(for: surfaceView)
    }

    /// Incremented to pull first-responder status back to the text view,
    /// e.g. when typing in the terminal is routed into an already-open box.
    @State private var focusToken: Int = 0

    /// Match the terminal's rendered text size: a cell is one line of the
    /// terminal font, and its point size is ~0.85x the cell height. The
    /// family comes from compose-font-family, defaulting to the system font.
    private var font: NSFont {
        let cellHeight = surfaceView.cellSize.height
        let size = cellHeight > 0 ? cellHeight * 0.85 : 13
        if let family = (NSApp.delegate as? AppDelegate)?.ghostty.config.composeFontFamily {
            if let named = NSFont(name: family, size: size) { return named }
            if let familyFont = NSFontManager.shared.font(
                withFamily: family, traits: [], weight: 5, size: size) {
                return familyFont
            }
        }
        return .systemFont(ofSize: size)
    }

    /// The width of the terminal's text grid (columns x cell width) in
    /// points, so the panel can align with the text column.
    private var terminalTextWidth: CGFloat? {
        guard let surface = surfaceView.surface else { return nil }
        let size = ghostty_surface_size(surface)
        let widthPx = CGFloat(size.columns) * CGFloat(size.cell_width_px)
        let scale = surfaceView.window?.backingScaleFactor ?? 2
        let width = widthPx / scale
        return width > 0 ? width : nil
    }

    /// Minimum height in lines from compose-min-lines; the box grows as
    /// content needs it.
    private var minTextHeight: CGFloat {
        let lines = CGFloat((NSApp.delegate as? AppDelegate)?.ghostty.config.composeMinLines ?? 2)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        return lineHeight * lines + ComposeBoxMetrics.textInset.height * 2
    }

    private var thumbnailSize: CGFloat {
        CGFloat((NSApp.delegate as? AppDelegate)?.ghostty.config.composeThumbnailSize ?? 72)
    }

    var body: some View {
        ZStack {
            if isPresented {
                GeometryReader { geometry in
                    let maxTextHeight = max(minTextHeight, geometry.size.height * 0.5)

                    VStack(spacing: 0) {
                        Spacer()

                        VStack(alignment: .leading, spacing: 10) {
                            if !attachments.isEmpty {
                                HStack(spacing: 8) {
                                    ForEach(attachments.indices, id: \.self) { i in
                                        AttachmentThumbnail(
                                            attachment: attachments[i],
                                            size: thumbnailSize,
                                            onPreview: { uiState.previewImage = attachments[i].image },
                                            onRemove: {
                                                removeAttachment(attachments[i])
                                                // Keep keyboard focus in the
                                                // editor after mouse work.
                                                focusToken += 1
                                            })
                                            // Cards take the room before the
                                            // trailing spacer does.
                                            .layoutPriority(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }

                            if uiState.sendBlockedByDialog {
                                // A beep alone reads as "nothing happened"
                                // and invites a second Enter — say why the
                                // send was refused.
                                Text("\(ComposeAutoPopupStore.agent(for: surfaceView)?.displayName ?? "The agent") is showing a dialog — answer it in the terminal first; your draft is kept")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.orange)
                            }

                            ComposeTextView(
                                text: $text,
                                height: $textHeight,
                                font: font,
                                focusToken: focusToken,
                                onSend: send(submit:),
                                onDismiss: {
                                    // Esc closes the preview overlay first,
                                    // then the panel.
                                    if uiState.previewImage != nil {
                                        uiState.previewImage = nil
                                    } else {
                                        isPresented = false
                                    }
                                },
                                onPasteImage: { image in
                                    // Images can only be delivered to an agent
                                    // that reads the clipboard on Ctrl+V (Claude
                                    // Code, Codex); refuse the attachment elsewhere.
                                    guard ComposeAutoPopupStore.titleLooksLikeAgent(surfaceView) else {
                                        NSSound.beep()
                                        return
                                    }
                                    insertAttachment(ComposeAttachment(image: image))
                                },
                                onDropAttachments: { dropped in
                                    // Outside an agent tab a dropped file
                                    // keeps inserting its path.
                                    guard ComposeAutoPopupStore.titleLooksLikeAgent(surfaceView) else {
                                        return false
                                    }
                                    dropped.forEach { insertAttachment($0) }
                                    focusToken += 1
                                    return true
                                },
                                onInterrupt: sendInterrupt,
                                onTerminalAction: performTerminalAction,
                                onCollapsePaste: collapsePaste,
                                onSlashPassthrough: slashPassthrough,
                                onVoiceSpace: forwardVoiceSpace,
                                onVoiceSession: watchVoiceSession,
                                onVoiceTapStream: makeVoiceTapStream,
                                onVoicePreviewChanged: { uiState.voicePreview = $0 },
                                hidesCaret: uiState.voiceActive,
                                takeUndoSeed: {
                                    defer { uiState.pendingUndoSeed = nil }
                                    return uiState.pendingUndoSeed
                                },
                                onMakeEditor: { editor in
                                    uiState.editor = editor
                                    // Same event, so one Cmd+Z undoes all.
                                    for attachment in uiState.pendingUndoAttachments {
                                        editor.registerUndo { removeAttachment(attachment) }
                                    }
                                    uiState.pendingUndoAttachments = []
                                })
                                .frame(height: min(max(textHeight, minTextHeight), maxTextHeight))
                        }
                        .padding(14)
                        // Clicking anywhere on the panel chrome (padding,
                        // gaps) pulls focus into the editor, claude.ai-style.
                        .background(ClickCatcher { focusToken += 1 })
                        .background(
                            Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(
                                    uiState.voiceActive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.separator),
                                    lineWidth: uiState.voiceActive ? 2 : 1))
                        .shadow(
                            color: uiState.voiceActive ? .red.opacity(0.35) : .black.opacity(0.15),
                            radius: 14, y: uiState.voiceActive ? 0 : 4)
                        .animation(.easeInOut(duration: 0.2), value: uiState.voiceActive)
                        .frame(width: min(
                            terminalTextWidth ?? geometry.size.width,
                            geometry.size.width - 24))
                        .padding(.bottom, 14)
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
                .onAppear {
                    let draft = ComposeDraftStore.shared.draft(for: surfaceView)
                    if !draft.pendingSeed.isEmpty { uiState.pendingUndoSeed = draft.pendingSeed }
                    text = draft.text
                    attachments = draft.attachments
                    adoptTerminalPromptText()
                    if uiState.pendingVoiceStart {
                        uiState.pendingVoiceStart = false
                        startVoiceWhenReady()
                    }
                }
                .onChange(of: text) { _ in syncDraft() }

                // Full-size preview of a clicked attachment, claude.ai-style:
                // dimmed backdrop, image fit to the surface, circular close
                // button. Backdrop click, the button, or Esc dismisses.
                if let preview = uiState.previewImage {
                    ZStack {
                        Color.black.opacity(0.55)
                            .overlay(ClickCatcher {
                                uiState.previewImage = nil
                                focusToken += 1
                            })
                        Image(nsImage: preview)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            // Absorb clicks on the image itself so only
                            // the backdrop dismisses.
                            .overlay(ClickCatcher {})
                            .padding(48)
                    }
                    .overlay(alignment: .topTrailing) {
                        HoverCircleButton(diameter: 32) {
                            uiState.previewImage = nil
                            focusToken += 1
                        }
                        .padding(16)
                    }
                }
            }
        }
        .onChange(of: isPresented) { newValue in
            // When the panel disappears, return focus to the surface it was
            // overlaid on. Same pattern as the command palette.
            if !newValue {
                uiState.previewImage = nil
                uiState.didAdoptPromptText = false
                // Closed mid-voice: the gray interim text isn't real yet.
                // The final transcript lands in Claude Code's prompt and
                // the next open adopts it.
                if let preview = uiState.voicePreview,
                   let range = text.range(of: preview, options: .backwards) {
                    text.removeSubrange(range)
                    syncDraft()
                }
                uiState.voicePreview = nil
                uiState.voiceActive = false
                uiState.pendingSendSubmit = nil
                uiState.voiceGeneration += 1
                uiState.sendBlockedByDialog = false
                DispatchQueue.main.async {
                    surfaceView.window?.makeFirstResponder(surfaceView)
                }
            }
        }
        // Typing or pasting in the terminal while the box is already open
        // (focus was in the terminal, e.g. after clicking it) routes here:
        // append to the open box and pull focus back into it, instead of
        // the input silently vanishing.
        .onReceive(NotificationCenter.default.publisher(for: .ghosttyComposeAutoPopup)) { notification in
            guard isPresented,
                  let object = notification.object as? Ghostty.SurfaceView,
                  object === surfaceView else { return }
            if let seed = notification.userInfo?[Notification.Name.ghosttyComposeSeedKey] as? String {
                let inserted = notification.userInfo?[Notification.Name.ghosttyComposeSeedIsPasteKey] as? Bool == true
                    ? ComposeDraftStore.insertPaste(seed, surface: surfaceView)
                    : seed
                uiState.pendingUndoSeed = inserted
                text += inserted
            }
            if ComposeAutoPopupStore.titleLooksLikeAgent(surfaceView) {
                let seeds = notification.userInfo?[
                    Notification.Name.ghosttyComposeSeedAttachmentsKey] as? [ComposeAttachment]
                seeds?.forEach { insertAttachment($0) }
            }
            syncDraft()
            focusToken += 1
            if notification.userInfo?[Notification.Name.ghosttyComposeStartVoiceKey] as? Bool == true {
                uiState.pendingVoiceStart = false
                startVoiceWhenReady()
            }
        }
    }

    /// The voice key from the terminal: start dictation in the box, as the voice key
    /// inside it would. Waits (up to ~1.5s) for the editor to exist and
    /// for text adopted on open to leave Claude Code's prompt; otherwise
    /// that text would be the voice baseline still sitting in the
    /// terminal, and the clear keys would race the first Spaces.
    private func startVoiceWhenReady(attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard isPresented else { return }
            let promptClear = ComposePromptAdopter.claudePromptTextKeepingDim(for: surfaceView) == nil
            guard let editor = uiState.editor, editor.window != nil,
                  promptClear || attempt >= 30 else {
                if attempt < 30 { startVoiceWhenReady(attempt: attempt + 1) }
                return
            }
            editor.window?.makeFirstResponder(editor)
            if !editor.startVoiceFromTerminal() {
                ComposePromptAdopter.note("voice-tap: box opened but voice couldn't start")
            }
        }
    }

    /// Decides whether a pasted string collapses to a placeholder
    /// (compose-paste-collapse-lines). Returns the placeholder token to
    /// insert, or nil to paste inline (remembered as an inline paste).
    private func collapsePaste(_ string: String) -> String? {
        let inserted = ComposeDraftStore.insertPaste(string, surface: surfaceView)
        return inserted == string ? nil : inserted
    }

    /// On open, move anything already typed at Claude Code's prompt into
    /// the box, so a message half-typed in the terminal and half in here
    /// can't be sent in pieces. The draft is written before the terminal is
    /// cleared: if the scrape is wrong, the worst case is text that stays
    /// in both places, never text that's gone from both.
    private func adoptTerminalPromptText() {
        ComposePromptAdopter.note("box opened (adopted already: \(uiState.didAdoptPromptText))")
        // Opening the box means you're about to write, so bring the terminal
        // back to its bottom, as typing into the terminal does. In a Claude
        // Code tab the prompt-clearing keystrokes used to do this as a side
        // effect; a claude-focus tab gets no keystrokes, so it stayed put.
        // toggle_compose_scroll_on_open can turn this off.
        if !uiState.holdScrollOnOpen { scrollTerminalToBottom() }
        let draft = ComposeDraftStore.shared.draft(for: surfaceView)
        let seed = draft.pendingSeed
        draft.pendingSeed = ""
        guard !uiState.didAdoptPromptText else { return }
        uiState.didAdoptPromptText = true

        // claude-focus hands its draft over and clears it in one step, so
        // none of the screen reading, caret proof or clearing below applies.
        let focusTake = ComposeFocusLink.take(for: surfaceView)
        let adoption: ComposePromptAdopter.Adoption
        if let focusTake {
            attachments += focusTake.images.map { ComposeAttachment(image: $0) }
            guard !focusTake.text.isEmpty else {
                if !focusTake.images.isEmpty { syncDraft() }
                return
            }
            adoption = .init(text: focusTake.text, strategy: .none)
        } else {
            guard let adopted = ComposePromptAdopter.adopt(from: surfaceView) else { return }
            adoption = adopted
        }

        // The key that opened the box is already at the end of the draft.
        // It was typed after whatever sits at the terminal prompt, so the
        // adopted text goes in front of it, not after it on a new line.
        let base = !seed.isEmpty && text.hasSuffix(seed)
            ? String(text.dropLast(seed.count))
            : text
        let tail = base.count == text.count ? "" : seed

        // When the terminal's copy can't be cleared (compose-adopt-prompt-clear
        // = none, or the caret wasn't provably at the end), the same text is
        // still sitting at the prompt to be adopted again on the next open.
        // Without this, closing and reopening the box stacks another copy
        // into the draft every time.
        guard focusTake != nil || !base.hasSuffix(adoption.text) else {
            ComposePromptAdopter.note("skipping adopt: draft already ends with this text")
            return
        }

        ComposePromptAdopter.note("adopting \(adoption.text.count) chars, " +
            (focusTake != nil ? "from claude-focus" : "clear=\(adoption.strategy)"))
        text = (base.isEmpty ? adoption.text : base + "\n" + adoption.text) + tail
        syncDraft()
        if focusTake == nil {
            ComposePromptAdopter.clearTerminalInput(adoption, surfaceView: surfaceView)
        }
        focusToken += 1
    }

    /// Attaches an image or file as an undo step, so Cmd+Z takes a pasted image
    /// back out like pasted text. Redo puts it back where it was.
    private func insertAttachment(_ attachment: ComposeAttachment, at index: Int? = nil) {
        attachments.insert(attachment, at: min(index ?? attachments.count, attachments.count))
        syncDraft()
        uiState.editor?.registerUndo { removeAttachment(attachment) }
    }

    /// Removes an attachment as an undo step (the thumbnail's ✕, or undoing
    /// a paste). Matched by identity: the same image can be attached twice.
    private func removeAttachment(_ attachment: ComposeAttachment) {
        guard let i = attachments.firstIndex(where: { $0 === attachment }) else { return }
        attachments.remove(at: i)
        syncDraft()
        uiState.editor?.registerUndo { insertAttachment(attachment, at: i) }
    }

    private func syncDraft() {
        let draft = ComposeDraftStore.shared.draft(for: surfaceView)
        draft.text = text
        draft.attachments = attachments
    }

    /// Ctrl+C pressed in the compose box: forward it straight to the
    /// terminal (e.g. to interrupt a running Claude Code turn) and close
    /// the panel; the draft stays put. Same synthetic-key shape as the
    /// Ctrl+V image delivery: the legacy encoding derives the control
    /// byte (0x03) from the key's codepoint, so both are set.
    private func sendInterrupt() {
        guard let surface = surfaceView.surfaceModel else { return }
        surface.sendKeyEvent(.init(
            key: .c,
            action: .press,
            text: "\u{03}",
            mods: .ctrl,
            unshiftedCodepoint: 0x63))
        surface.sendKeyEvent(.init(
            key: .c,
            action: .release,
            mods: .ctrl,
            unshiftedCodepoint: 0x63))
        isPresented = false
    }

    /// "/" typed into an empty box in a Claude Code tab: the user wants a
    /// slash command, whose completion menu lives in the terminal. Close
    /// the panel and type the "/" there instead. Returns false when the
    /// tab doesn't look like Claude Code so the "/" inserts normally.
    private func slashPassthrough() -> Bool {
        guard ComposeAutoPopupStore.titleLooksLikeAgent(surfaceView),
              let surface = surfaceView.surfaceModel else { return false }
        surface.sendKeyEvent(.init(
            key: .slash,
            action: .press,
            text: "/",
            unshiftedCodepoint: 0x2F))
        surface.sendKeyEvent(.init(
            key: .slash,
            action: .release,
            unshiftedCodepoint: 0x2F))
        // Keep auto-popup suppressed until the slash command is
        // submitted, cancelled, or deleted in the terminal.
        ComposeAutoPopupStore.shared.beginSlashCommand(for: surfaceView)
        isPresented = false
        return true
    }

    /// One Space for Claude Code's hold-to-talk (see
    /// ComposeNSTextView.handleVoiceSpace). Returns false — so the editor
    /// types the space itself — outside Claude tabs or with a dialog up,
    /// where a stream of spaces would land on the dialog instead.
    private func forwardVoiceSpace(startsHold: Bool) -> Bool {
        guard ComposeAutoPopupStore.titleLooksLikeClaude(surfaceView),
              let surface = surfaceView.surfaceModel,
              !ComposePromptAdopter.dialogIsUp(for: surfaceView, agent: .claude)
        else { return false }
        if startsHold {
            uiState.voiceGeneration += 1
            uiState.voiceActive = true
            uiState.voiceBaseline = ComposePromptAdopter.adopt(from: surfaceView)?.text ?? ""
            ComposePromptAdopter.note("voice: hold started, baseline \(uiState.voiceBaseline.count) chars")
        }
        // Push-to-talk spaces aren't typing into the terminal either. Only
        // the hold's first Space may jump to the bottom (and not with the
        // scroll-on-open jump off); the repeats hold the viewport so you
        // can scroll up while dictating without being pulled back down.
        surface.holdingViewport(!startsHold || uiState.holdScrollOnOpen) {
            surface.sendKeyEvent(.init(
                key: .space,
                action: .press,
                text: " ",
                unshiftedCodepoint: 0x20))
            surface.sendKeyEvent(.init(
                key: .space,
                action: .release,
                unshiftedCodepoint: 0x20))
        }
        return true
    }

    /// A stream for a voice-key voice toggle (compose-voice-tap), or nil
    /// when Space keeps its normal meaning: the option is off, Claude
    /// Code isn't in hold mode, or this isn't a Claude tab. Non-nil also
    /// means Space holds are dropped (the voice key is the only way in).
    private func makeVoiceTapStream() -> ComposeVoiceStream? {
        guard ComposeVoiceTap.tapEnabled(),
              ComposeAutoPopupStore.titleLooksLikeClaude(surfaceView),
              !FileManager.default.fileExists(atPath: ComposeFocusLink.socketPath(for: surfaceView))
        else { return nil }
        return ComposeVoiceStream(
            surfaceView: surfaceView,
            send: { _ in _ = forwardVoiceSpace(startsHold: false) })
    }

    /// Runs from the start of a Space hold until its transcript is in the
    /// box. Polls the screen every 120ms. While Claude Code's voice footer
    /// is up ("keep holding…", "listening…", "Voice: processing"), mirrors
    /// its prompt — dim interim transcript included — into the box as a
    /// gray preview. Once the footer is gone and adopt() reads the same
    /// non-baseline prompt text twice (Claude Code inserts the final
    /// transcript in one go), swaps the preview for the final text and
    /// clears the terminal prompt. Stops on box close (next open adopts
    /// normally), a newer hold, or 30s with no voice activity.
    private func watchVoiceSession(_ sink: VoiceSessionSink) {
        let generation = uiState.voiceGeneration
        let baseline = uiState.voiceBaseline
        var deadline = Date().addingTimeInterval(30)
        var lastSeen: String?
        var lastInterim: String?
        // The red border goes on the moment the hold registers. If voice
        // never starts (no footer within 4s) or ends without a transcript
        // (Esc cancel, no speech: footer gone and nothing new for 1.5s),
        // take it off rather than leave it for the 30s deadline.
        var sawFooter = false
        var quietSince = Date()
        func endVoice() {
            guard uiState.voiceGeneration == generation else { return }
            uiState.voiceActive = false
            // A send that waited for this transcript. Async, so it runs
            // after the clear keys the final path sends right after this.
            if let submit = uiState.pendingSendSubmit {
                uiState.pendingSendSubmit = nil
                DispatchQueue.main.async { send(submit: submit) }
            }
        }

        func newText(_ full: String) -> String {
            let added = full.hasPrefix(baseline) ? String(full.dropFirst(baseline.count)) : full
            return added.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func poll() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard isPresented, uiState.voiceGeneration == generation else { return }
                guard Date() < deadline else {
                    ComposePromptAdopter.note("voice: no transcript within 30s, giving up")
                    sink.preview("")
                    endVoice()
                    return
                }
                if ComposePromptAdopter.claudeVoiceIsBusy(for: surfaceView) {
                    deadline = Date().addingTimeInterval(30)
                    sawFooter = true
                    quietSince = Date()
                    lastSeen = nil
                    if let full = ComposePromptAdopter.claudePromptTextKeepingDim(for: surfaceView) {
                        let interim = newText(full)
                        if !interim.isEmpty, interim != lastInterim {
                            lastInterim = interim
                            sink.preview(interim)
                        }
                    }
                    poll()
                    return
                }
                guard let adoption = ComposePromptAdopter.adopt(from: surfaceView),
                      adoption.text != baseline
                else {
                    lastSeen = nil
                    if uiState.voiceActive,
                       Date().timeIntervalSince(quietSince) > (sawFooter ? 1.5 : 4) {
                        ComposePromptAdopter.note("voice: no transcript, border off")
                        endVoice()
                    }
                    poll()
                    return
                }
                guard lastSeen == adoption.text else {
                    lastSeen = adoption.text
                    poll()
                    return
                }
                let transcript = newText(adoption.text)
                guard !transcript.isEmpty else { sink.preview(""); endVoice(); return }
                ComposePromptAdopter.note("voice: moving \(transcript.count)-char transcript into the box, clear=\(adoption.strategy)")
                sink.final(transcript)
                endVoice()
                ComposePromptAdopter.clearTerminalInput(adoption, surfaceView: surfaceView)
            }
        }
        poll()
    }

    private func performTerminalAction(_ action: String) {
        guard let surface = surfaceView.surface else { return }
        _ = ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
    }

    private func scrollTerminalToBottom() {
        guard let surface = surfaceView.surface else { return }
        let action = "scroll_to_bottom"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
    }

    private func send(submit: Bool) {
        guard let surface = surfaceView.surfaceModel else { return }
        // Voice still recording, or its transcript not yet moved over from
        // Claude Code's prompt: sending now pasted the box (with the gray
        // preview) next to the transcript Claude Code was about to insert,
        // and the message went out twice. Stop the
        // stream and send once watchVoiceSession has the final text in the
        // box and the prompt cleared.
        if uiState.voiceActive {
            ComposePromptAdopter.note("send: waiting for the voice transcript")
            uiState.pendingSendSubmit = submit
            uiState.editor?.stopVoiceTap("send")
            return
        }
        // Expand collapsed-paste placeholders back to their full text.
        var content = text
        for (token, full) in ComposeDraftStore.shared.draft(for: surfaceView).pastes {
            content = content.replacingOccurrences(of: token, with: full)
        }
        // Ctrl+V image delivery only makes sense into an agent that reads
        // the clipboard on Ctrl+V (Claude Code, Codex); if the session ended
        // since attaching, drop images rather than spray escape sequences
        // at a shell.
        let agent = ComposeAutoPopupStore.agent(for: surfaceView)
        let images = agent != nil ? attachments.filter { $0.fileURL == nil }.map(\.image) : []
        // Files go as paths after the text, under the same condition.
        let files = attachments.filter { $0.fileURL != nil }
        guard !content.isEmpty || !attachments.isEmpty else {
            isPresented = false
            return
        }
        // Sending means you want to see the reply, so make sure the terminal
        // is at its bottom even if it got scrolled up while the box was open.
        scrollTerminalToBottom()

        // claude-focus: hand the message over directly. It refuses while a
        // permission question is up, which is the same outcome as the
        // dialog guard below; no answer at all falls through to it.
        switch ComposeFocusLink.send(
            text: ComposeAttachment.appendPaths(of: files, to: content),
            images: attachments.filter { $0.fileURL == nil }.map(\.image),
            submit: submit, for: surfaceView) {
        case .sent:
            uiState.sendBlockedByDialog = false
            text = ""
            attachments = []
            ComposeDraftStore.shared.clear(for: surfaceView)
            isPresented = false
            return
        case .dialog:
            uiState.sendBlockedByDialog = true
            NSSound.beep()
            return
        case .unavailable:
            break
        }
        if agent != nil { content = ComposeAttachment.appendPaths(of: files, to: content) }
        guard !content.isEmpty || !images.isEmpty else {
            isPresented = false
            return
        }

        // Dialog guard: sending is a paste + synthetic Enter aimed at the
        // terminal. If Claude Code is showing a modal dialog instead of its
        // input box, that Enter presses the dialog's highlighted default —
        // exactly how a typed rejection accepted a permission dialog's
        // "Yes" before this guard existed. Refuse
        // the send, keep the draft and the box, beep, and show the hint.
        // Unconditional: no repeat-to-force (see sendBlockedByDialog). If a
        // detection miss ever blocks a legitimate send, the recovery is to
        // type in the terminal (compose_bypass_once, or toggle auto-popup)
        // — annoying but safe, and the adopt log shows the missed shape.
        if let agent,
           !ComposePromptAdopter.inputBoxIsLive(for: surfaceView, agent: agent) {
            uiState.sendBlockedByDialog = true
            NSSound.beep()
            return
        }
        uiState.sendBlockedByDialog = false

        // Images are delivered the way Claude Code ingests them: put each on
        // the system clipboard and send Ctrl+V, staggered so it has time to
        // read the clipboard before the next paste replaces it.
        var delay: TimeInterval = 0
        for image in images {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.writeObjects([image])
                // The legacy key encoding derives Ctrl+V's control byte
                // (0x16) from the key's codepoint, so both must be set or
                // nothing reaches the pty.
                surface.sendKeyEvent(.init(
                    key: .v,
                    action: .press,
                    text: "\u{16}",
                    mods: .ctrl,
                    unshiftedCodepoint: 0x76))
                surface.sendKeyEvent(.init(
                    key: .v,
                    action: .release,
                    mods: .ctrl,
                    unshiftedCodepoint: 0x76))
            }
            delay += 0.35
        }

        // Claude Code: typed runs are typed and pasted runs pasted, so
        // only real pastes get its <pasted_content> tags (ComposeSendPiece).
        // Each write is spaced so Claude Code reads typed chunks one at a
        // time; several landing in one read past 800 chars would be taken
        // as a paste.
        if agent == .claude, !content.isEmpty {
            let draft = ComposeDraftStore.shared.draft(for: surfaceView)
            let pieces = ComposeSendPiece.split(
                ComposeAttachment.appendPaths(of: files, to: text),
                collapsed: draft.pastes, inline: draft.inlinePastes)
            let gap = 0.025
            for piece in pieces {
                switch piece {
                case .pasted(let body):
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        surface.sendText(body)
                    }
                    delay += gap
                case .typed(let body):
                    for action in ComposeSendPiece.typedActions(body) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            guard let raw = surfaceView.surface else { return }
                            _ = ghostty_surface_binding_action(
                                raw, action, UInt(action.lengthOfBytes(using: .utf8)))
                        }
                        delay += gap
                    }
                }
            }
        } else {
            // The core treats surface text input as a paste, so multi-line
            // content arrives as one bracketed-paste block and embedded
            // newlines don't submit.
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if !content.isEmpty {
                    surface.sendText(content)
                }
            }
        }
        // Submission is a separate synthetic Enter, delayed by
        // compose-submit-delay-ms: sent immediately (~7ms) after the paste,
        // Claude Code sometimes drops it, especially while it is busy.
        if submit {
            let submitDelay = Double((NSApp.delegate as? AppDelegate)?
                .ghostty.config.composeSubmitDelayMs ?? 50) / 1000
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + submitDelay) {
                // Re-check right before the Enter goes out: a permission
                // dialog can appear at any moment while Claude works, and
                // the entry check above ran before the paste was delivered.
                // Skipping the submit leaves the pasted text sitting in the
                // input, recoverable; pressing a dialog's default is not.
                if let agent,
                   !ComposePromptAdopter.inputBoxIsLive(for: surfaceView, agent: agent) {
                    NSSound.beep()
                    return
                }
                surface.sendKeyEvent(.init(key: .enter, action: .press))
                surface.sendKeyEvent(.init(key: .enter, action: .release))
            }
        }

        text = ""
        attachments = []
        ComposeDraftStore.shared.clear(for: surfaceView)
        isPresented = false
    }
}

private enum ComposeBoxMetrics {
    static let textInset = NSSize(width: 4, height: 6)
}

/// NSTextView wrapper so we get full native editing plus precise control over
/// Enter (newline), Cmd+Enter (send+submit), Cmd+Shift+Enter (send only), and
/// Esc (dismiss). SwiftUI's TextEditor can't intercept these on macOS 13.
private struct ComposeTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var font: NSFont
    var focusToken: Int
    var onSend: (Bool) -> Void
    var onDismiss: () -> Void
    var onPasteImage: (NSImage) -> Void
    var onDropAttachments: ([ComposeAttachment]) -> Bool
    var onInterrupt: () -> Void
    var onTerminalAction: (String) -> Void
    var onCollapsePaste: (String) -> String?
    var onSlashPassthrough: () -> Bool
    var onVoiceSpace: (Bool) -> Bool
    var onVoiceSession: (VoiceSessionSink) -> Void
    var onVoiceTapStream: () -> ComposeVoiceStream?
    var onVoicePreviewChanged: (String?) -> Void
    var hidesCaret: Bool
    var takeUndoSeed: () -> String?
    var onMakeEditor: (ComposeNSTextView) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = ComposeNSTextView()
        textView.delegate = context.coordinator
        textView.font = font
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = ComposeBoxMetrics.textInset
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.onSend = onSend
        textView.onDismiss = onDismiss
        textView.onPasteImage = onPasteImage
        textView.onDropAttachments = onDropAttachments
        textView.onInterrupt = onInterrupt
        textView.onTerminalAction = onTerminalAction
        textView.onCollapsePaste = onCollapsePaste
        textView.onSlashPassthrough = onSlashPassthrough
        textView.onVoiceSpace = onVoiceSpace
        textView.onVoiceSession = onVoiceSession
        textView.onVoiceTapStream = onVoiceTapStream
        textView.onVoicePreviewChanged = onVoicePreviewChanged

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // Overlay, even with "Show scroll bars: Always": a legacy scroller
        // appearing at the max height narrowed the text, so every line
        // rewrapped a word early and the box jumped.
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false

        onMakeEditor(textView)

        // Focus the editor as soon as the panel appears.
        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? ComposeNSTextView else { return }
        context.coordinator.parent = self
        // AppKit resets it when the system scroll bar preference changes.
        if scrollView.scrollerStyle != .overlay { scrollView.scrollerStyle = .overlay }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
        textView.onSend = onSend
        textView.onDismiss = onDismiss
        textView.onPasteImage = onPasteImage
        textView.onDropAttachments = onDropAttachments
        textView.onInterrupt = onInterrupt
        textView.onTerminalAction = onTerminalAction
        textView.onCollapsePaste = onCollapsePaste
        textView.onSlashPassthrough = onSlashPassthrough
        textView.onVoiceSpace = onVoiceSpace
        textView.onVoiceSession = onVoiceSession
        textView.onVoiceTapStream = onVoiceTapStream
        textView.onVoicePreviewChanged = onVoicePreviewChanged
        textView.hidesCaret = hidesCaret
        if textView.font != font {
            textView.font = font
        }
        if textView.string != text {
            textView.string = text
            // Clearing means the draft was sent or dismissed; its undo
            // history shouldn't outlive it. Other programmatic replacements
            // (paste collapse, draft restore) keep theirs so they stay
            // undoable.
            if text.isEmpty { textView.resetUndoHistory() }
            if let seed = takeUndoSeed(), !seed.isEmpty, text.contains(seed) {
                textView.registerSeedUndo(seed)
            }
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.updateHeight(for: textView)
        }
    }

    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposeTextView
        var lastFocusToken: Int = 0

        init(_ parent: ComposeTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            updateHeight(for: textView)
        }

        func updateHeight(for textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let inset = textView.textContainerInset.height * 2
            DispatchQueue.main.async {
                self.parent.height = used + inset
            }
        }
    }
}

private class ComposeNSTextView: NSTextView {
    var onSend: ((Bool) -> Void)?
    var onDismiss: (() -> Void)?
    var onPasteImage: ((NSImage) -> Void)?
    var onDropAttachments: (([ComposeAttachment]) -> Bool)?
    var onInterrupt: (() -> Void)?
    /// Runs a terminal binding action (e.g. "scroll_to_bottom_remember")
    /// on the surface the box belongs to.
    var onTerminalAction: ((String) -> Void)?
    var onCollapsePaste: ((String) -> String?)?
    var onSlashPassthrough: (() -> Bool)?
    var onVoiceSpace: ((Bool) -> Bool)?
    var onVoiceSession: ((VoiceSessionSink) -> Void)?
    var onVoiceTapStream: (() -> ComposeVoiceStream?)?

    /// Dropped files become attachments, as a pasted screenshot does,
    /// instead of NSTextView's default of inserting their paths. Dropped
    /// text and links keep the default.
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let dropped = ComposeAttachment.attachments(from: sender.draggingPasteboard),
           onDropAttachments?(dropped) == true {
            return true
        }
        return super.performDragOperation(sender)
    }

    /// No caret while voice is on: the gray preview already ends in
    /// Claude Code's own recording bar, and a second cursor beside it is
    /// clutter. Set from uiState.voiceActive.
    var hidesCaret = false {
        didSet {
            guard hidesCaret != oldValue else { return }
            setCaretIndicatorsHidden(hidesCaret)
            updateInsertionPointStateAndRestartTimer(true)
            needsDisplay = true
        }
    }

    // macOS 13 draws the caret itself.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag && !hidesCaret)
    }

    // macOS 14+ draws it with NSTextInsertionIndicator subviews, which
    // NSTextView reconfigures as the caret moves; re-hide after it does.
    override func updateInsertionPointStateAndRestartTimer(_ restartFlag: Bool) {
        super.updateInsertionPointStateAndRestartTimer(restartFlag)
        if hidesCaret { setCaretIndicatorsHidden(true) }
    }

    private func setCaretIndicatorsHidden(_ hidden: Bool) {
        guard #available(macOS 14.0, *) else { return }
        for case let indicator as NSTextInsertionIndicator in subviews {
            indicator.displayMode = hidden ? .hidden : .automatic
        }
    }

    /// Voice toggle (compose-voice-tap): synthetic Spaces to Claude Code
    /// from the voice key until a Space tap.
    private var voiceTapStream: ComposeVoiceStream?
    /// The Space press that stopped a tap: eat its repeats and release.
    private var voiceTapSwallowing = false

    /// Space is being held and its repeats are going to Claude Code's
    /// voice mode rather than into the editor. Ends on Space keyUp.
    private var voiceHoldActive = false
    /// Where the press that started the current Space hold inserted its
    /// space; removed again once the hold turns out to be voice.
    private var voiceHoldSpaceLocation: Int?

    /// Plain Space (no modifiers, no IME composition) — the only key
    /// that can start Claude Code's hold-to-talk here.
    private func isPlainSpace(_ event: NSEvent) -> Bool {
        event.characters == " "
            && event.modifierFlags.intersection([.command, .shift, .option, .control, .function]).isEmpty
            && !hasMarkedText()
    }

    /// Hold-to-talk from inside the box. Claude Code has no key-up: it
    /// treats a burst of Space characters under 120ms apart as a hold
    /// (typing the first two, then stripping them and recording at five)
    /// and stops 200ms after they end. A tap here types a space as usual;
    /// the first auto-repeat marks a hold, takes that space back out, and
    /// every repeat from then on is forwarded to the terminal.
    private func handleVoiceSpace(_ event: NSEvent) -> Bool {
        guard isPlainSpace(event) else { return false }
        guard event.isARepeat else {
            voiceHoldActive = false
            let sel = selectedRange()
            voiceHoldSpaceLocation = sel.length == 0 ? sel.location : nil
            return false
        }
        if voiceHoldActive {
            _ = onVoiceSpace?(false)
            return true
        }
        // The voice key owns voice (compose-voice-tap, Claude Code in hold
        // mode): a held Space just types its one space; drop the repeats
        // rather than start Claude Code's hold-to-talk.
        if onVoiceTapStream?() != nil { return true }
        guard onVoiceSpace?(true) == true else { return false }
        voiceHoldActive = true
        onVoiceSession?(VoiceSessionSink(
            preview: { [weak self] interim in self?.setVoicePreview(interim) },
            final: { [weak self] transcript in self?.insertVoiceTranscript(transcript) }))
        if let loc = voiceHoldSpaceLocation {
            let range = NSRange(location: loc, length: 1)
            let ns = string as NSString
            if loc < ns.length, ns.substring(with: range) == " ",
               shouldChangeText(in: range, replacementString: "") {
                textStorage?.replaceCharacters(in: range, with: "")
                didChangeText()
            }
        }
        voiceHoldSpaceLocation = nil
        return true
    }

    /// The voice-tap half of handleVoiceSpace: a running tap stream, the
    /// key that ends it, and a held-back press. True when consumed.
    private func handleVoiceTap(_ event: NSEvent) -> Bool {
        let isVoiceKey = ComposeVoiceTap.isVoiceKey(event) && !hasMarkedText()
        if let stream = voiceTapStream {
            // The voice key's own key repeat while it's still down.
            if stream.isRunning, isVoiceKey, event.isARepeat { return true }
            voiceTapStream = nil
            if stream.isRunning {
                let stops = isPlainSpace(event) || isVoiceKey
                stream.stop(stops ? "second tap" : "other key")
                if stops {
                    voiceTapSwallowing = true
                    return true
                }
                return false
            }
        }
        if voiceTapSwallowing {
            if isPlainSpace(event) || isVoiceKey { return true }
            voiceTapSwallowing = false
        }
        // The voice key that opened the box from the terminal, still held.
        if isVoiceKey, event.isARepeat { return true }
        // The voice key: start dictating wherever the caret is, text or not;
        // a plain Space tap stops it.
        if isVoiceKey, !event.isARepeat {
            guard let stream = onVoiceTapStream?() else { return false }
            return startVoiceTap(stream)
        }
        return false
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 0x31 {
            voiceHoldActive = false
            voiceTapSwallowing = false
        }
        super.keyUp(with: event)
    }

    /// Ends a running voice-key stream (a send is waiting on the
    /// transcript); Claude Code finishes recording 200ms later.
    func stopVoiceTap(_ why: String) {
        voiceTapStream?.stop(why)
        voiceTapStream = nil
    }

    /// The voice key pressed in the terminal (ComposeVoiceTap opened the box):
    /// the same start as the voice key in here. False when voice can't start.
    @discardableResult
    func startVoiceFromTerminal() -> Bool {
        guard voiceTapStream?.isRunning != true,
              let stream = onVoiceTapStream?() else { return false }
        return startVoiceTap(stream)
    }

    /// Starts voice-key dictation exactly like a hold start (first Space,
    /// transcript watcher), then the stream. False when the tab can't take
    /// voice (not Claude, dialog up).
    @discardableResult
    private func startVoiceTap(_ stream: ComposeVoiceStream) -> Bool {
        guard onVoiceSpace?(true) == true else { return false }
        onVoiceSession?(VoiceSessionSink(
            preview: { [weak self] interim in self?.setVoicePreview(interim) },
            final: { [weak self] transcript in self?.insertVoiceTranscript(transcript) }))
        voiceTapStream = stream
        stream.start()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            voiceTapStream?.stop("box closed")
            voiceTapStream = nil
        }
    }

    /// Marks the gray interim-transcript run so it can be found again
    /// wherever later edits have pushed it.
    static let voicePreviewKey = NSAttributedString.Key("ghosttyVoicePreview")

    /// Reports the preview text (or nil once it's gone) to the SwiftUI
    /// side, which strips it from the draft if the box closes mid-voice.
    var onVoicePreviewChanged: ((String?) -> Void)?

    private func voicePreviewRange() -> NSRange? {
        guard let storage = textStorage else { return nil }
        var found: NSRange?
        storage.enumerateAttribute(
            Self.voicePreviewKey,
            in: NSRange(location: 0, length: storage.length)
        ) { value, range, stop in
            if value != nil { found = range; stop.pointee = true }
        }
        return found
    }

    /// Typing right after the gray preview must not inherit its color or
    /// its marker (NSTextView copies attributes from the preceding char
    /// into typingAttributes on every caret move). Cleaned on SET only:
    /// NSTextView.textColor reads typingAttributes, so a getter override
    /// that touches textColor recurses until the stack overflows (crashed
    /// at box creation). The box never sets a custom text
    /// color, so the system default is the normal color.
    override var typingAttributes: [NSAttributedString.Key: Any] {
        get { super.typingAttributes }
        set {
            var attrs = newValue
            if attrs[Self.voicePreviewKey] != nil {
                attrs[Self.voicePreviewKey] = nil
                attrs[.foregroundColor] = NSColor.textColor
            }
            super.typingAttributes = attrs
        }
    }

    /// Replaces the preview's text with `stripped` (nil / empty removes
    /// it). Not an undo step and not routed through shouldChangeText: the
    /// preview is provisional and is swapped for the real (undoable)
    /// insert when the final transcript arrives. didChangeText keeps the
    /// SwiftUI binding equal to the editor, so updateNSView never resets
    /// the string (which would wipe the attributes).
    private func replaceVoicePreview(with stripped: String?) -> NSRange? {
        guard let storage = textStorage else { return nil }
        let existing = voicePreviewRange()
        guard existing != nil || !(stripped ?? "").isEmpty else { return nil }
        let sel = selectedRange()
        // A new preview goes in at the caret without replacing a selection:
        // it's provisional, and taking it back out must not lose anything.
        let target = existing ?? NSRange(location: NSMaxRange(sel), length: 0)
        let caretFollows = existing == nil
            || (sel.location >= target.location && sel.location <= NSMaxRange(target))

        var newRange: NSRange?
        // Caret spot after the words, before any trailing pad space.
        var wordsEnd = target.location
        storage.beginEditing()
        storage.replaceCharacters(in: target, with: "")
        if let stripped, !stripped.isEmpty {
            let ns = storage.string as NSString
            func isWordChar(_ i: Int) -> Bool {
                guard i >= 0, i < ns.length else { return false }
                return ns.substring(with: NSRange(location: i, length: 1))
                    .rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            }
            let lead = isWordChar(target.location - 1) ? " " : ""
            let trail = isWordChar(target.location) ? " " : ""
            let piece = lead + stripped + trail
            var attrs = typingAttributes
            attrs[.foregroundColor] = NSColor.secondaryLabelColor
            attrs[Self.voicePreviewKey] = true
            storage.insert(NSAttributedString(string: piece, attributes: attrs), at: target.location)
            newRange = NSRange(location: target.location, length: (piece as NSString).length)
            wordsEnd = target.location + ((lead + stripped) as NSString).length
            onVoicePreviewChanged?(piece)
        } else {
            onVoicePreviewChanged?(nil)
        }
        storage.endEditing()

        let delta = (newRange?.length ?? 0) - target.length
        if caretFollows {
            setSelectedRange(NSRange(location: wordsEnd, length: 0))
        } else if sel.location > NSMaxRange(target) {
            setSelectedRange(NSRange(location: sel.location + delta, length: sel.length))
        }
        didChangeText()
        return newRange
    }

    private func setVoicePreview(_ interim: String) {
        _ = replaceVoicePreview(with: interim)
    }

    /// Puts a voice transcript at the caret (replacing any selection), with
    /// a space on either side where it would otherwise butt against a word
    /// — the same spacing rule Claude Code uses for its own insert. Goes
    /// through shouldChangeText/didChangeText so it's undoable and reaches
    /// the SwiftUI binding like typed text.
    private func insertVoiceTranscript(_ transcript: String) {
        if let preview = voicePreviewRange() {
            _ = replaceVoicePreview(with: nil)
            setSelectedRange(NSRange(location: preview.location, length: 0))
        }
        let sel = selectedRange()
        let ns = string as NSString
        func isWordChar(_ index: Int) -> Bool {
            guard index >= 0, index < ns.length else { return false }
            let c = ns.substring(with: NSRange(location: index, length: 1))
            return c.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        }
        let lead = isWordChar(sel.location - 1) ? " " : ""
        let trail = isWordChar(sel.location + sel.length) ? " " : ""
        let insertion = lead + transcript + trail
        guard shouldChangeText(in: sel, replacementString: insertion) else { return }
        textStorage?.replaceCharacters(in: sel, with: insertion)
        didChangeText()
        let caret = sel.location + ((lead + transcript) as NSString).length
        setSelectedRange(NSRange(location: caret, length: 0))
    }

    /// The editor's own undo stack.
    ///
    /// Fork: `NSTextView.undoManager` is not the text view's own — NSResponder
    /// walks the chain, which here lands on `BaseTerminalController.undoManager`,
    /// Ghostty's `ExpiringUndoManager` for reopening closed tabs and windows.
    /// Registering typing there shares a stack with window restoration and
    /// expires edits after `undo-timeout`, so `allowsUndo` alone gets you
    /// nothing. Own the manager so the draft's history is ours.
    private let composeUndoManager = UndoManager()

    override var undoManager: UndoManager? { composeUndoManager }

    /// Drops the draft's undo history. Called when the box is cleared
    /// programmatically (after a send), so Cmd+Z can't resurrect text that
    /// was already delivered to the terminal.
    func resetUndoHistory() {
        composeUndoManager.removeAllActions()
    }

    /// Makes a seed (a paste or keystroke that reached the draft from the
    /// terminal side, already in `string`) undoable. Prompt adoption can
    /// still slot text in front of it without an undo step, so the undo
    /// finds the seed by content (its last occurrence) rather than by a
    /// range recorded now. The removal goes through shouldChangeText, so
    /// AppKit records the redo.
    func registerSeedUndo(_ seed: String) {
        breakUndoCoalescing()
        composeUndoManager.registerUndo(withTarget: self) { textView in
            textView.removeSeed(seed)
        }
        composeUndoManager.setActionName("Paste")
    }

    /// Registers an undo step for an edit made outside the text (an
    /// attachment added or removed), on the same stack as typing. An undo
    /// handler that calls this again lands on the redo stack.
    func registerUndo(_ action: @escaping () -> Void) {
        breakUndoCoalescing()
        composeUndoManager.registerUndo(withTarget: self) { _ in action() }
    }

    private func removeSeed(_ seed: String) {
        let range = (string as NSString).range(of: seed, options: .backwards)
        guard range.location != NSNotFound,
              shouldChangeText(in: range, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: range, with: "")
        didChangeText()
        setSelectedRange(NSRange(location: range.location, length: 0))
    }

    /// An image on the clipboard becomes an attachment, claude.ai-style;
    /// large text collapses to a "[Pasted text ...]" placeholder; anything
    /// else pastes as text. NSImage(pasteboard:) also reads image files
    /// copied in Finder.
    private func pasteClipboard() {
        let pasteboard = NSPasteboard.general
        guard let string = pasteboard.string(forType: .string) else {
            if let image = NSImage(pasteboard: pasteboard) {
                onPasteImage?(image)
                return
            }
            super.paste(nil)
            return
        }
        if let token = onCollapsePaste?(string) {
            insertText(token, replacementRange: selectedRange())
            return
        }
        super.paste(nil)
    }

    override func paste(_ sender: Any?) {
        pasteClipboard()
    }

    /// Parses a comma-separated list of Enter combos ("enter",
    /// "cmd+shift+enter", ...) into the modifier sets that trigger it.
    /// Returns nil if any combo is malformed so the caller falls back to
    /// the default rather than half-applying a typo'd config.
    private static func parseEnterCombos(_ spec: String) -> [NSEvent.ModifierFlags]? {
        var combos: [NSEvent.ModifierFlags] = []
        for comboSpec in spec.lowercased().split(separator: ",") {
            var mods: NSEvent.ModifierFlags = []
            var sawEnter = false
            for token in comboSpec.split(separator: "+")
                where !token.trimmingCharacters(in: .whitespaces).isEmpty {
                switch token.trimmingCharacters(in: .whitespaces) {
                case "cmd", "command", "super": mods.insert(.command)
                case "shift": mods.insert(.shift)
                case "opt", "option", "alt": mods.insert(.option)
                case "ctrl", "control": mods.insert(.control)
                case "enter", "return": sawEnter = true
                default: return nil
                }
            }
            guard sawEnter else { return nil }
            combos.append(mods)
        }
        return combos.isEmpty ? nil : combos
    }

    /// What each Enter combo does, from the compose-submit-key /
    /// compose-insert-key / compose-newline-key config options. Defaults:
    /// plain Enter submits, Cmd/Shift/Ctrl+Enter insert a newline,
    /// Cmd+Shift+Enter deposits without submitting.
    private static func enterComboActions() -> (
        submit: [NSEvent.ModifierFlags],
        insert: [NSEvent.ModifierFlags],
        newline: [NSEvent.ModifierFlags]
    ) {
        let config = (NSApp.delegate as? AppDelegate)?.ghostty.config
        let submit = config?.composeSubmitKey.flatMap(Self.parseEnterCombos)
            ?? [[]]
        let insert = config?.composeInsertKey.flatMap(Self.parseEnterCombos)
            ?? [[.command, .shift]]
        let newline = config?.composeNewlineKey.flatMap(Self.parseEnterCombos)
            ?? [[.command], [.shift], [.control]]
        return (submit, insert, newline)
    }

    /// Handles Enter-key combos per the configured actions. Returns false
    /// for combos bound to nothing, which fall through to default text
    /// view handling.
    private func handleEnterCombo(_ event: NSEvent, mods: NSEvent.ModifierFlags) -> Bool {
        guard event.keyCode == 0x24 else { return false }

        let actions = Self.enterComboActions()
        if actions.submit.contains(mods) {
            onSend?(true)
            return true
        }
        if actions.insert.contains(mods) {
            onSend?(false)
            return true
        }
        if actions.newline.contains(mods) {
            // Insert explicitly: combos with cmd/ctrl arrive via the
            // key-equivalent path where super would just beep.
            insertNewline(nil)
            return true
        }
        return false
    }

    override func keyDown(with event: NSEvent) {
        // A voice tap in progress sees every key first: any key stops
        // the stream (see handleVoiceTap).
        if handleVoiceTap(event) { return }

        // Non-command insert combos (e.g. opt+enter) arrive here rather
        // than through the key-equivalent path.
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if handleEnterCombo(event, mods: mods) { return }

        // "/" as the first character of an empty box hands off to the
        // terminal's slash-command menu (Claude Code tabs only; not during
        // IME composition, where "/" may be part of a composed sequence).
        if event.characters == "/",
           mods.intersection([.command, .control, .option]).isEmpty,
           string.isEmpty,
           !hasMarkedText(),
           onSlashPassthrough?() == true {
            return
        }

        if handleVoiceSpace(event) { return }

        // Ctrl+V pastes too (Claude Code habit for images).
        if event.keyCode == 0x09 && mods == [.control] {
            pasteClipboard()
            return
        }

        // Ctrl+C goes straight through to the terminal so an interrupt
        // doesn't require dismissing the panel first.
        if event.keyCode == 0x08 && mods == [.control] {
            onInterrupt?()
            return
        }

        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only compare against real modifier keys; keys like backspace can
        // carry incidental flags (e.g. .function) that break exact matches.
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if handleEnterCombo(event, mods: mods) {
            return true
        }

        // Cmd+V: Ghostty's Edit > Paste menu item owns this key with a
        // selector we don't implement, which would otherwise swallow the
        // keystroke entirely while the panel is focused. Ctrl+V is handled
        // here too: control chords can be consumed on the key-equivalent
        // path before ever reaching keyDown.
        if event.keyCode == 0x09 && (mods == [.command] || mods == [.control]) {
            pasteClipboard()
            return true
        }

        // Standard macOS text shortcuts. These all live in AppKit's
        // StandardKeyBinding.dict, but command chords never reach our keyDown
        // in this hosting setup, so we dispatch them ourselves. Only when we
        // actually hold the keyboard: the box can be open while the terminal
        // has focus (compose_bypass_once), and key equivalents are offered to
        // every view in the hierarchy regardless of first responder.
        if window?.firstResponder === self,
           handleTextEditingShortcut(event, mods: mods) {
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    /// Line/document navigation and deletion chords, dispatched by hand.
    /// Option combos would reach the text system on their own; they're here
    /// so the whole family lives in one place.
    private func handleTextEditingShortcut(
        _ event: NSEvent,
        mods: NSEvent.ModifierFlags
    ) -> Bool {
        let cmd: NSEvent.ModifierFlags = [.command]
        let cmdShift: NSEvent.ModifierFlags = [.command, .shift]

        switch event.keyCode {
        case 0x33:  // delete (backspace)
            if mods == cmd { deleteToLineStartOrJoinPrevious(); return true }
            if mods == [.option] { deleteWordBackward(nil); return true }

        case 0x06:  // z
            // Ghostty binds cmd+z/cmd+shift+z to its own undo/redo (reopen a
            // closed tab or window) and the Edit menu carries the same
            // equivalents, so both are swallowed before the text system sees
            // them. Claim them here and drive our own stack. Always returns
            // true, including with nothing to undo: a no-op beats reopening a
            // tab from under a draft.
            if mods == cmd {
                if composeUndoManager.canUndo {
                    breakUndoCoalescing()
                    composeUndoManager.undo()
                }
                return true
            }
            if mods == cmdShift {
                if composeUndoManager.canRedo { composeUndoManager.redo() }
                return true
            }

        case 0x08:  // c
            // Ghostty binds cmd+c to copy_to_clipboard and Edit > Copy
            // carries the same equivalent, so the chord is claimed before
            // the text system ever sees it. The context menu's Copy goes
            // straight to the text view, which is why right-click worked
            // and the keystroke didn't. Same shape as the cmd+v case above.
            if mods == cmd { copy(nil); return true }

        case 0x07:  // x
            // No Cut item in Ghostty's Edit menu, so nothing dispatches
            // this to the text view either.
            if mods == cmd { cut(nil); return true }

        case 0x00:  // a
            if mods == cmd { selectAll(nil); return true }

        case 0x7B:  // left arrow
            if mods == cmd { moveToLeftEndOfLine(nil); return true }
            if mods == cmdShift { moveToLeftEndOfLineAndModifySelection(nil); return true }

        case 0x7C:  // right arrow
            if mods == cmd { moveToRightEndOfLine(nil); return true }
            if mods == cmdShift { moveToRightEndOfLineAndModifySelection(nil); return true }

        case 0x7E:  // up arrow
            // Cmd+Up also takes the terminal back to where Cmd+Down left
            // it (no-op if Cmd+Down hasn't remembered a spot).
            if mods == cmd {
                moveToBeginningOfDocument(nil)
                onTerminalAction?("scroll_to_remembered")
                return true
            }
            if mods == cmdShift { moveToBeginningOfDocumentAndModifySelection(nil); return true }

        case 0x7D:  // down arrow
            // Cmd+Down also jumps the terminal to its bottom, as it does
            // with the terminal focused (e.g. cmd+down=scroll_to_bottom).
            if mods == cmd {
                moveToEndOfDocument(nil)
                onTerminalAction?("scroll_to_bottom_remember")
                return true
            }
            if mods == cmdShift { moveToEndOfDocumentAndModifySelection(nil); return true }

        default:
            break
        }

        return false
    }

    /// Cmd+Delete. AppKit's deleteToBeginningOfLine is a no-op once the caret
    /// already sits at a line start, so in a multi-line draft the second press
    /// does nothing and the cursor looks stuck. Opt+Delete crosses the line
    /// break and keeps eating upward; match that by swallowing the break and
    /// letting the next press take the line above. Detected by result rather
    /// than by computing the line start ourselves, so it stays correct for
    /// soft-wrapped lines, where AppKit deletes to the *visual* start.
    private func deleteToLineStartOrJoinPrevious() {
        let lengthBefore = textStorage?.length ?? 0
        deleteToBeginningOfLine(nil)
        guard (textStorage?.length ?? 0) == lengthBefore else { return }

        let selection = selectedRange()
        if selection.length == 0 && selection.location > 0 {
            deleteBackward(nil)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}
