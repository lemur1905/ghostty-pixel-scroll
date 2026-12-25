import AppKit
import GhosttyKit

/// Moves text already typed at Claude Code's prompt into the compose box
/// when the box opens.
///
/// Without this, typing in the terminal (auto-popup off, bypassed with
/// compose_bypass_once, or focus simply sitting in the terminal) and then
/// opening the compose box leaves the same message split across two
/// editors: whichever one gets sent is missing the other half.
///
/// The terminal cannot know what program is attached to the pty, so this
/// works by scraping the visible screen for Claude Code's input box. The
/// parse is deliberately narrow — a bordered box whose first content row
/// starts with `> ` — so a plain shell prompt never matches and never gets
/// cleared. Nothing is removed from the terminal until the scraped text is
/// safely in the draft store.
///
/// Set GHOSTTY_COMPOSE_ADOPT_DEBUG=1 to append every read and its parse
/// result to /tmp/ghostty-compose-adopt.log (NSLog is invisible for this
/// app, so file logging is the only usable channel).
@MainActor
enum ComposePromptAdopter {
    /// How the terminal's copy of the text is removed once adopted.
    enum ClearStrategy: Equatable {
        /// Ctrl+C. Claude Code treats this as "clear the input" when the
        /// prompt has text in it. The default.
        case interrupt

        /// One Backspace per adopted character. Deterministic with respect
        /// to what we scraped, but only correct when the cursor is at the
        /// end of the input.
        case backspace

        /// Leave the terminal alone (adopt is then a copy, not a move).
        case none

        /// The caret is inside the input but not at its end (the user
        /// clicked or arrowed back into it): Down once per screen row below
        /// the caret, Ctrl+E to the end of that last row, then one Backspace
        /// per adopted character. Never configured, only chosen by
        /// clearStrategy. Claude Code's Down moves by screen row, wrapped
        /// lines included, so the count is exact (pty-tested, CC 2.1.285,
        /// both renderers). Before this, a mid-text caret meant no clear at
        /// all, and the next send typed the box's text into the middle of
        /// the terminal's copy ("adopti<edited text>ng.").
        case moveToEndThenBackspace(rowsBelowCaret: Int)

        static func parse(_ raw: String?) -> ClearStrategy {
            switch raw?.lowercased() {
            case "backspace": return .backspace
            case "none", "off", "false": return .none
            default: return .interrupt
            }
        }
    }

    struct Adoption {
        let text: String
        let strategy: ClearStrategy
    }

    // MARK: - Entry point

    /// Reads the terminal and returns the text to pull into the compose
    /// box, or nil when there's nothing to adopt. Does not touch the
    /// terminal; call `clearTerminalInput` once the text is in the draft.
    static func adopt(from surfaceView: Ghostty.SurfaceView) -> Adoption? {
        note("adopt: called")
        let config = (NSApp.delegate as? AppDelegate)?.ghostty.config
        guard config?.composeAdoptPromptText ?? true else {
            note("adopt: disabled by compose-adopt-prompt-text")
            return nil
        }
        let agent = ComposeAutoPopupStore.agent(for: surfaceView) ?? .claude
        guard let read = liveScreenText(for: surfaceView) else {
            note("adopt: screen read failed (no surface?)")
            return nil
        }

        // Dialog guard: a modal dialog rendered without borders can parse as
        // a rule-delimited "input box" whose text is the option list
        // ("1. Yes\n2. Yes, and don't ask again..."), which would land in
        // the draft as junk. Same screen read, so this is free.
        let parsed: ParseResult?
        switch agent {
        case .claude:
            guard claudeInputBoxIsLive(in: read.text) else {
                note("adopt: no live input box (dialog up?) — not adopting")
                return nil
            }
            parsed = parseDetailed(read.text)
        case .codex:
            guard codexInputBoxIsLive(in: read.text) else {
                note("adopt (codex): no live composer (dialog up?) — not adopting")
                return nil
            }
            guard let columns = gridColumnCount(for: surfaceView) else {
                note("adopt (codex): no grid size — can't tell wrapped rows from typed newlines")
                return nil
            }
            parsed = parseCodexDetailed(read.text, columns: columns)
        }
        debugLog(viewport: read.text, parsed: parsed?.text, rawVT: read.rawVT)
        guard let parsed, !parsed.text.isEmpty else { return nil }

        // An "[Image #N]" or "[Pasted text #N ...]" at the prompt is a real
        // attachment, not text: copying the token and clearing the prompt
        // deletes the attachment, and the send then types the bare token
        // (a photo dropped on the terminal reached Claude as
        // just "[Image #2]"). Leave the prompt alone; the box's text is
        // typed after it on send, so both go out together.
        guard !holdsAttachmentToken(parsed.text) else {
            note("adopt: prompt holds an attachment token — leaving it in the terminal")
            return nil
        }

        let caret = caretAtEndOfInput(
            parsed: parsed, read: read, surfaceView: surfaceView)
        let text = parsed.text + String(repeating: " ", count: caret?.trailingSpaces ?? 0)

        // Only Claude Code's key behavior was tested for the move; Codex
        // keeps the old fallback.
        let rowsBelowCaret = caret == nil && agent == .claude
            ? caretRowsAboveEndOfInput(parsed: parsed, read: read, surfaceView: surfaceView)
            : nil

        let configured = ClearStrategy.parse(config?.composeAdoptPromptClear)
        let strategy = clearStrategy(
            configured: configured,
            caretIsAtEnd: caret != nil,
            rowsBelowCaret: rowsBelowCaret,
            adoptedLength: text.count)

        return Adoption(text: text, strategy: strategy)
    }

    /// The result of proving the caret sits at the end of Claude Code's input.
    ///
    /// Two things depend on this proof, and they're the same question asked
    /// twice: how many trailing spaces the user typed (the gap between the
    /// drawn text and the caret), and whether Backspace is a safe way to
    /// clear the terminal (it deletes leftwards, so only from the end).
    private struct CaretAtEnd {
        let trailingSpaces: Int
    }

    /// Returns non-nil only when the caret is provably at the end of the
    /// input. Every branch that can't establish that returns nil, because
    /// both callers do something wrong if this is guessed: bogus spaces get
    /// appended, or backspaces eat the wrong characters.
    private static func caretAtEndOfInput(
        parsed: ParseResult,
        read: ViewportRead,
        surfaceView: Ghostty.SurfaceView
    ) -> CaretAtEnd? {
        guard parsed.lastRowEndColumn >= 0 else { return nil }
        guard let cursor = cursorPosition(for: surfaceView, read: read) else {
            note("caret: no cursor position available")
            return nil
        }

        // The caret must be at or past where the drawn text ends, and no
        // further past it than a plausible run of trailing spaces.
        let gap = cursor.column - parsed.lastRowEndColumn
        guard gap >= 0, gap <= maxRecoveredTrailingSpaces else {
            note("caret: column \(cursor.column) vs endCol \(parsed.lastRowEndColumn) (gap=\(gap)) — not at end")
            return nil
        }

        // A single-row input needs no row check: the caret is inside the
        // input box, so on a one-row box it can only be on that row.
        if parsed.rowCount == 1 {
            note("caret: at end of single-row input, \(gap) trailing space(s)")
            return CaretAtEnd(trailingSpaces: gap)
        }

        // Multi-row: the column alone proves nothing, because a caret parked
        // on an earlier row can still report a column past the last row's
        // end. The row has to match too, which means treating emitted line N
        // as viewport row N.
        //
        // That mapping survives the read dropping trailing blank lines (the
        // formatter always trims those, so a full screen routinely yields
        // one fewer line than there are rows) because dropping from the end
        // doesn't move anything above it. It does NOT survive lines being
        // joined mid-screen by soft-wrap unwrapping, which shifts everything
        // below. A join can only pull the input's lines UP relative to their
        // true rows, so the comparison below stops matching and this fails
        // closed rather than clearing the wrong text.
        guard let gridRows = gridRowCount(for: surfaceView) else {
            note("caret: no grid size, can't verify row on multi-row input")
            return nil
        }
        guard parsed.lineCount <= gridRows else {
            note("caret: \(parsed.lineCount) lines exceeds \(gridRows) rows — mapping impossible")
            return nil
        }
        guard cursor.row == parsed.lastRowIndex else {
            note("caret: on row \(cursor.row), input ends on row \(parsed.lastRowIndex) — not at end")
            return nil
        }

        note("caret: at end of \(parsed.rowCount)-row input, \(gap) trailing space(s)")
        return CaretAtEnd(trailingSpaces: gap)
    }

    /// When the caret is provably inside the input but not at its end,
    /// returns how many screen rows below it the input ends (0 = caret is
    /// on the last row). nil when that can't be proven, with the same
    /// fail-closed row mapping as caretAtEndOfInput.
    private static func caretRowsAboveEndOfInput(
        parsed: ParseResult,
        read: ViewportRead,
        surfaceView: Ghostty.SurfaceView
    ) -> Int? {
        guard let cursor = cursorPosition(for: surfaceView, read: read) else { return nil }
        // Single-row input: the caret is inside the input box, so it's on
        // that row.
        if parsed.rowCount == 1 { return 0 }
        guard let gridRows = gridRowCount(for: surfaceView),
              parsed.lineCount <= gridRows else { return nil }
        let firstRow = parsed.lastRowIndex - parsed.rowCount + 1
        guard cursor.row >= firstRow, cursor.row <= parsed.lastRowIndex else {
            note("caret: row \(cursor.row) outside input rows \(firstRow)...\(parsed.lastRowIndex)")
            return nil
        }
        return parsed.lastRowIndex - cursor.row
    }

    /// Picks how to clear the terminal's copy.
    ///
    /// Ctrl+C is the reliable clear but it is also Claude Code's interrupt:
    /// adopting mid-turn kills the turn (confirmed live 2026-07-31). Backspace
    /// never interrupts anything, but it deletes leftwards, so it is only
    /// correct when the caret sits at the end of the input.
    ///
    /// Thanks to the cursor read we can prove that rather than assume it, so
    /// backspace is used whenever the proof holds and the configured strategy
    /// is the fallback for when it doesn't.
    ///
    /// Backspace is used whenever the caret is provably at the end of the
    /// input; the configured strategy is only the fallback for when that
    /// proof fails.
    private static func clearStrategy(
        configured: ClearStrategy,
        caretIsAtEnd: Bool,
        rowsBelowCaret: Int?,
        adoptedLength: Int
    ) -> ClearStrategy {
        // Already backspacing: nothing to decide.
        guard configured != .backspace else { return configured }
        // `none` is deliberately NOT short-circuited here. It means "send
        // nothing when Backspace can't be proven safe" — it is the fallback,
        // not a veto. Treating it as a veto disabled the proof path entirely
        // for anyone who took the advice to set it.

        guard caretIsAtEnd else {
            if let rows = rowsBelowCaret, adoptedLength <= maxBackspaces {
                note("clear: caret inside input, \(rows) Down + Ctrl+E + \(adoptedLength) backspaces")
                return .moveToEndThenBackspace(rowsBelowCaret: rows)
            }
            note("clear: caret not provably at end, using configured \(configured)")
            return configured
        }

        // A very long draft would mean thousands of synthetic key events.
        // Falling back is the lesser evil; with `none` configured that just
        // leaves the text for the user to clear.
        guard adoptedLength <= maxBackspaces else {
            note("clear: \(adoptedLength) chars exceeds backspace cap, using configured \(configured)")
            return configured
        }

        note("clear: caret at end, \(adoptedLength) backspaces instead of \(configured)")
        return .backspace
    }

    /// Maximum number of trailing spaces inferred from the cursor gap.
    private static let maxRecoveredTrailingSpaces = 32

    /// Upper bound on synthetic Backspace presses used to clear the prompt.
    private static let maxBackspaces = 1000

    /// The terminal cursor's cell position, derived from the IME point.
    ///
    /// That point is `cursor.x * cellWidth + padding.left + cellWidth / 2`
    /// horizontally and the BOTTOM of the cursor cell vertically, both
    /// unscaled. The viewport read hands back the pixel origin of its
    /// top-left cell in the same space, so subtracting it cancels the window
    /// padding, which isn't queryable from Swift.
    private static func cursorPosition(
        for surfaceView: Ghostty.SurfaceView,
        read: ViewportRead
    ) -> (column: Int, row: Int)? {
        guard let surface = surfaceView.surface else { return nil }
        let cellWidth = surfaceView.cellSize.width
        let cellHeight = surfaceView.cellSize.height
        guard cellWidth > 0, cellHeight > 0 else { return nil }

        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)

        // Horizontally both points carry the same padding, and the IME point
        // adds half a cell to reach the midpoint: the difference is
        // `cursor.x + 0.5`.
        let column = (x - read.originX) / cellWidth - 0.5

        // Vertically the two differ by more than padding. read_text's origin
        // is a text BASELINE (`+ cellHeight - baseline`) while the IME point
        // is the cell's BOTTOM (`+ cellHeight`), so the cell-height terms
        // cancel and the difference is `cursor.y * cellHeight + baseline`.
        // The baseline always falls inside the cell, so it is strictly less
        // than one row and floor() drops it exactly — no need for the font
        // metric itself, which isn't exposed here.
        let rowFloat = (y - read.originY) / cellHeight
        let row = rowFloat.rounded(.down)
        note(String(
            format: "cursor: imeX=%.1f imeY=%.1f origin=(%.1f,%.1f) cell=%.2fx%.2f -> col=%.2f row=%.2f (raw %.2f)",
            x, y, read.originX, read.originY, cellWidth, cellHeight, column, row, rowFloat))
        guard column.isFinite, column >= 0, column < 10_000 else { return nil }
        guard row.isFinite, row >= 0, row < 10_000 else { return nil }
        return (Int(column.rounded()), Int(row))
    }

    /// Rows in the terminal grid, used to check that the viewport read gave
    /// us exactly one line per row before trusting line indices as rows.
    private static func gridRowCount(for surfaceView: Ghostty.SurfaceView) -> Int? {
        guard let surface = surfaceView.surface else { return nil }
        return Int(ghostty_surface_size(surface).rows)
    }

    /// Columns in the terminal grid: the width Codex word-wraps its composer
    /// at, which is what tells a soft-wrapped row from a typed newline.
    private static func gridColumnCount(for surfaceView: Ghostty.SurfaceView) -> Int? {
        guard let surface = surfaceView.surface else { return nil }
        let columns = Int(ghostty_surface_size(surface).columns)
        return columns > 0 ? columns : nil
    }

    /// Removes the adopted text from Claude Code's input. Only call this
    /// after the text has been written to ComposeDraftStore, so a bad
    /// scrape can never destroy typing that exists nowhere else.
    static func clearTerminalInput(
        _ adoption: Adoption,
        surfaceView: Ghostty.SurfaceView
    ) {
        guard let surface = surfaceView.surfaceModel else { return }
        // Clearing is housekeeping, not you typing: don't undo
        // toggle_compose_scroll_on_open by jumping to the bottom.
        surface.holdingViewport(ComposeUIState.state(for: surfaceView).holdScrollOnOpen) {
            sendClearKeys(adoption, surface: surface)
        }
    }

    private static func sendClearKeys(_ adoption: Adoption, surface: Ghostty.Surface) {
        switch adoption.strategy {
        case .none:
            return

        case .interrupt:
            // Same synthetic-key shape as ComposeBoxView.sendInterrupt: the
            // legacy encoding derives the control byte (0x03) from the key's
            // codepoint, so text and unshiftedCodepoint must both be set.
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

        case .moveToEndThenBackspace(let rows):
            for _ in 0..<rows {
                surface.sendKeyEvent(.init(key: .arrowDown, action: .press))
                surface.sendKeyEvent(.init(key: .arrowDown, action: .release))
            }
            // Ctrl+E, built like the Ctrl+C above.
            surface.sendKeyEvent(.init(
                key: .e,
                action: .press,
                text: "\u{05}",
                mods: .ctrl,
                unshiftedCodepoint: 0x65))
            surface.sendKeyEvent(.init(
                key: .e,
                action: .release,
                mods: .ctrl,
                unshiftedCodepoint: 0x65))
            for _ in 0..<adoption.text.count {
                surface.sendKeyEvent(.init(key: .backspace, action: .press))
                surface.sendKeyEvent(.init(key: .backspace, action: .release))
            }

        case .backspace:
            for _ in 0..<adoption.text.count {
                surface.sendKeyEvent(.init(key: .backspace, action: .press))
                surface.sendKeyEvent(.init(key: .backspace, action: .release))
            }
        }
    }

    // MARK: - Reading the screen

    /// A fresh read of the visible viewport. SurfaceView.cachedVisibleContents
    /// exists but caches for 500ms, which is long enough to miss the last few
    /// characters typed before the box was opened — exactly the text we're
    /// here to adopt.
    /// A viewport read plus the pixel origin of its top-left cell, which is
    /// the reference point for turning the cursor's pixel position back into
    /// a column (it carries the window padding we can't query directly).
    struct ViewportRead {
        let text: String
        let originX: Double
        let originY: Double
        /// The styled read before stripping, kept only for the debug log so a
        /// surviving character can be traced to the SGR run that spared it.
        var rawVT: String? = nil
    }

    /// Reads the screen and answers claudeDialogIsUp(in:). Fails OPEN — an
    /// unreadable surface reports no dialog, so typing intercepts normally.
    /// This is the intercept gate's check; the send gate uses the
    /// fail-closed claudeInputBoxIsLive below. See claudeDialogIsUp(in:)
    /// for why the two must differ.
    ///
    /// Both guard checks read the ACTIVE screen area, not the viewport.
    /// Synthetic keys land in the active screen no matter where the user has
    /// scrolled, so that's the region whose state matters — and the viewport
    /// lies in both directions when scrolled up: the live input box sits
    /// below it (sends were falsely blocked while the user
    /// was scrolled up re-reading a long answer), and transcript text
    /// quoting a dialog ("❯ 1. Yes" in this project's own notes) can land at
    /// the viewport bottom and read as live.
    static func claudeDialogIsUp(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else { return false }
        let up = claudeDialogIsUp(in: read.text, rawVT: read.rawVT)
        if up { note("dialog guard: dialog on screen — typing goes to the terminal") }
        return up
    }

    /// Reads the screen and answers claudeInputBoxIsLive(in:). Fails closed:
    /// an unreadable surface reports no live input box, which suppresses
    /// synthetic keystrokes rather than risking them. Reads the ACTIVE
    /// screen area — see claudeDialogIsUp(for:).
    static func claudeInputBoxIsLive(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else {
            note("dialog guard: screen read failed — treating as not live")
            return false
        }
        let live = claudeInputBoxIsLive(in: read.text)
        if !live {
            // A false block here is the bug being guarded against in the
            // other direction, and the one-line note can't show why the box
            // was missed — dump what the check actually saw.
            note("dialog guard: no live input box — suppressing synthetic keys")
            debugLog(viewport: read.text, parsed: nil, rawVT: read.rawVT,
                     label: "dialog guard block")
        }
        return live
    }

    // MARK: Agent dispatch

    /// Send-gate check for whichever agent the tab runs. Fails closed for
    /// both (see claudeInputBoxIsLive(for:)).
    static func inputBoxIsLive(for surfaceView: Ghostty.SurfaceView,
                               agent: ComposeAutoPopupStore.AgentKind) -> Bool {
        switch agent {
        case .claude: return claudeInputBoxIsLive(for: surfaceView)
        case .codex: return codexInputBoxIsLive(for: surfaceView)
        }
    }

    /// True while Claude Code's voice footer ("keep holding…",
    /// "listening…", "Voice: processing…") is on screen — i.e. a voice
    /// turn is still in flight and its transcript hasn't landed. Checks
    /// only the last few rows of the live screen, so chat text quoting
    /// those words can't match, and reads the raw styled VT because the
    /// first two are drawn dim and would be stripped from the plain text.
    static func claudeVoiceIsBusy(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else { return false }
        let tail = (read.rawVT ?? read.text)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(8)
            .joined(separator: "\n")
        return ["keep holding\u{2026}", "listening\u{2026}", "Voice: processing"]
            .contains { tail.contains($0) }
    }

    /// Claude Code's prompt text with its DIM runs kept — during a voice
    /// recording that's the interim transcript, which it draws dim and
    /// which adopt() therefore never sees. Parsing only (no debug log, no
    /// caret work): called several times a second while the user talks.
    static func claudePromptTextKeepingDim(for surfaceView: Ghostty.SurfaceView) -> String? {
        guard let read = liveScreenText(for: surfaceView), let raw = read.rawVT else { return nil }
        let text = plainText(raw)
        guard claudeInputBoxIsLive(in: text) else { return nil }
        return parseDetailed(text)?.text
    }

    /// True while Claude Code is recording a voice hold ("keep holding…"
    /// or "listening…" in its footer). Unlike claudeVoiceIsBusy(for:),
    /// "Voice: processing" doesn't count: by then the recording is over.
    static func claudeVoiceIsRecording(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else { return false }
        let tail = (read.rawVT ?? read.text)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(8)
            .joined(separator: "\n")
        return ["keep holding\u{2026}", "listening\u{2026}"]
            .contains { tail.contains($0) }
    }

    /// Intercept-gate check for whichever agent the tab runs. Fails open
    /// for both (see claudeDialogIsUp(for:)).
    static func dialogIsUp(for surfaceView: Ghostty.SurfaceView,
                           agent: ComposeAutoPopupStore.AgentKind) -> Bool {
        switch agent {
        case .claude: return claudeDialogIsUp(for: surfaceView)
        case .codex: return codexDialogIsUp(for: surfaceView)
        }
    }

    /// Codex counterpart of claudeDialogIsUp(for:). Fails OPEN.
    static func codexDialogIsUp(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else { return false }
        let up = codexDialogIsUp(in: read.text)
        if up { note("dialog guard (codex): dialog on screen — typing goes to the terminal") }
        return up
    }

    /// Codex counterpart of claudeInputBoxIsLive(for:). Fails CLOSED, and
    /// dumps the screen on a block so a missed composer shape can be
    /// diagnosed from the adopt log.
    static func codexInputBoxIsLive(for surfaceView: Ghostty.SurfaceView) -> Bool {
        guard let read = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE)
        else {
            note("dialog guard (codex): screen read failed — treating as not live")
            return false
        }
        let live = codexInputBoxIsLive(in: read.text)
        if !live {
            note("dialog guard (codex): no live composer — suppressing synthetic keys")
            debugLog(viewport: read.text, parsed: nil, rawVT: read.rawVT,
                     label: "dialog guard block (codex)")
        }
        return live
    }

    /// The live bottom of the screen (where the prompt is) wherever the user
    /// has scrolled, for adoption. With toggle_compose_scroll_on_open off the
    /// box opens, and voice runs, while scrolled up; a viewport read then
    /// misses the prompt, or finds an old one quoted in scrollback. The
    /// pixel origin still comes from the viewport: the IME point the cursor
    /// math pairs it with is active-relative, and the viewport's top-left
    /// sits where the active area's does at the bottom.
    private static func liveScreenText(for surfaceView: Ghostty.SurfaceView) -> ViewportRead? {
        guard let live = viewportText(for: surfaceView, tag: GHOSTTY_POINT_ACTIVE),
              let surface = surfaceView.surface else { return nil }
        let corner = ghostty_point_s(
            tag: GHOSTTY_POINT_VIEWPORT,
            coord: GHOSTTY_POINT_COORD_TOP_LEFT,
            x: 0,
            y: 0)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(
            surface,
            ghostty_selection_s(top_left: corner, bottom_right: corner, rectangle: false),
            &text)
        else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return ViewportRead(
            text: live.text,
            originX: text.tl_px_x,
            originY: text.tl_px_y,
            rawVT: live.rawVT)
    }

    /// `tag` picks the screen region: VIEWPORT follows the user's scroll
    /// position (right for adoption, which reads what's on screen, and for
    /// the pixel-origin math, which is viewport-relative); ACTIVE is the
    /// live bottom of the screen regardless of scroll (right for the dialog
    /// guard — see claudeInputBoxIsLive(for:)).
    private static func viewportText(
        for surfaceView: Ghostty.SurfaceView,
        tag: ghostty_point_tag_e = GHOSTTY_POINT_VIEWPORT
    ) -> ViewportRead? {
        guard let surface = surfaceView.surface else { return nil }
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0),
            bottom_right: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0),
            rectangle: false)
        // Read with SGR sequences so dimSuggestionsStripped() can tell which
        // runs Claude Code drew as suggestions rather than as typed input.
        // If the styled read fails for any reason, fall back to the plain one
        // — adopting with ghost text is worse than not adopting, but not
        // adopting at all is worse still.
        var styled = true
        if !ghostty_surface_read_text_styled(surface, sel, &text) {
            guard ghostty_surface_read_text(surface, sel, &text) else { return nil }
            styled = false
        }
        defer { ghostty_surface_free_text(surface, &text) }
        let raw = String(cString: text.text)
        return ViewportRead(
            text: styled ? dimSuggestionsStripped(raw) : raw,
            originX: text.tl_px_x,
            originY: text.tl_px_y,
            rawVT: styled ? raw : nil)
    }

    /// Removes text Claude Code drew dim, and strips the remaining SGR
    /// sequences so the result is the plain viewport the parser expects.
    ///
    /// Claude Code marks non-input text two different ways, both seen in a raw
    /// pty capture on 2026-07-31, so both have to be recognized:
    ///
    ///   ESC[2m  Try "refactor <filepath>" ESC[22m   — faint, the placeholder
    ///   ESC[38;2;102;102;102m ...  ESC[39m          — truecolor #666666
    ///                                                 (#5f5f5f since CC 2.1.350;
    ///                                                 see isDimForeground)
    ///
    /// The point is the inline completion suggestion, which is drawn INTO the
    /// input row past the caret and is otherwise indistinguishable from typed
    /// text once the styling is thrown away. Dropping it also disposes of the
    /// gray placeholder for free, which matters because isPlaceholder() only
    /// recognizes one specific historical placeholder string.
    ///
    /// Only whole runs are dropped; anything drawn in the default foreground
    /// is kept verbatim, so the user's own text is never at risk.
    static func dimSuggestionsStripped(_ vt: String) -> String {
        styledText(vt, keep: .nonDim)
    }

    /// The opposite cut: ONLY the text Claude Code drew dim, with everything
    /// else dropped (newlines kept, so rows still line up with the plain
    /// read). Dialog footers — "←/→ to adjust · Enter to confirm · s for this
    /// session only · Esc to cancel" — are drawn in #666666, so they vanish
    /// from dimSuggestionsStripped's output; this is where the dialog guard
    /// goes to see them.
    static func dimOnlyText(_ vt: String) -> String {
        styledText(vt, keep: .dimOnly)
    }

    /// Everything, with just the SGR sequences removed.
    static func plainText(_ vt: String) -> String {
        styledText(vt, keep: .all)
    }

    private enum StyledKeep { case nonDim, dimOnly, all }

    private static func styledText(_ vt: String, keep: StyledKeep) -> String {
        // Normalize line endings BEFORE walking the string.
        //
        // Format.vt ends rows with \r\n, and in Swift "\r\n" is a SINGLE
        // Character — one extended grapheme cluster — so comparing against
        // "\r" or "\n" individually never matches it. Without this, the pair
        // fell through to the default branch, got appended whole, and left a
        // trailing \r on every row once the parser split on \n. That added 1
        // to lastRowEndColumn and produced a constant gap=-1 on every input.
        let vt = vt.replacingOccurrences(of: "\r\n", with: "\n")

        var out = ""
        var faint = false
        var dimColor = false
        // Nothing but spaces written to the current row yet. See the dim
        // prompt-marker exception below.
        var atRowStart = true
        // Just kept a dim prompt marker: its gap (also dim) is kept too, or
        // "❯ text" would read as "❯text" and not as a prompt row.
        var afterDimMarker = false
        var i = vt.startIndex

        while i < vt.endIndex {
            let c = vt[i]

            // Pass newlines through regardless of style, but DROP the \r.
            //
            // VT output ends rows with \r\n. The parser splits on \n, so a
            // retained \r becomes the last character of every row — which
            // silently adds 1 to lastRowEndColumn and makes the caret look
            // one column short of the end on EVERY input, ghost text or not.
            // That showed up as a constant gap=-1.
            if c == "\r" {
                i = vt.index(after: i)
                continue
            }
            if c == "\n" {
                out.append(c)
                atRowStart = true
                afterDimMarker = false
                i = vt.index(after: i)
                continue
            }

            // An SGR sequence: ESC [ <params> m. Other CSI sequences are
            // dropped too — they're cursor/erase noise, not content.
            if c == "\u{1B}", vt.index(after: i) < vt.endIndex,
                vt[vt.index(after: i)] == "["
            {
                var j = vt.index(i, offsetBy: 2)
                var params = ""
                while j < vt.endIndex, !("@"..."~").contains(vt[j]) {
                    params.append(vt[j])
                    j = vt.index(after: j)
                }
                let final: Character? = j < vt.endIndex ? vt[j] : nil
                if final == "m" { applySGR(params, faint: &faint, dimColor: &dimColor) }
                i = j < vt.endIndex ? vt.index(after: j) : j
                continue
            }

            // Ordinary character: keep it unless it's inside a dim run.
            //
            // Dim characters are DROPPED, not blanked. Padding with spaces
            // would leave the input row ending at the suggestion's width, so
            // lastRowEndColumn would still sit past the caret and the
            // caret-at-end proof would still fail — the exact bug this is
            // meant to fix. Dropping makes the row end where the user's own
            // typing ends, which is what the caret is compared against.
            //
            // One exception: a dim prompt marker that opens its row. Claude
            // Code draws the input box's `❯` in #666666 while a turn is
            // running (seen 2026-10-12/13, CC with focus-lite), and dropping
            // it left the guard no prompt row to find — every send made
            // mid-turn was refused with "Claude Code is showing a dialog".
            // Suggestions and placeholders sit AFTER the marker, never at
            // row start, so they're still dropped.
            let dim = faint || dimColor
            let isSpace = c == " " || c == "\u{00A0}"
            let keepDimMarker = dim && (atRowStart && promptMarkers.contains(c)
                                        || afterDimMarker && isSpace)
            if !keepDimMarker || !isSpace { afterDimMarker = keepDimMarker }
            if !isSpace { atRowStart = false }
            switch keep {
            case .nonDim: if !dim || keepDimMarker { out.append(c) }
            case .dimOnly: if dim { out.append(c) }
            case .all: out.append(c)
            }
            i = vt.index(after: i)
        }

        return out
    }

    /// Whether a truecolor foreground is one Claude Code uses for non-input
    /// text (hints, footers, the placeholder, inline prompt suggestions).
    ///
    /// A neutral-gray BAND, not one exact value, because the value moves
    /// between Claude Code versions (light theme):
    ///
    ///   #666666 (102)  CC 2.1.220, pty capture 2026-07-31
    ///   #5f5f5f (95)   CC 2.1.350, pty capture 2026-12-16
    ///
    /// Matching only 102 meant that after the change every suggestion and
    /// the placeholder read as typed text and were adopted into the compose
    /// box on open.
    ///
    /// The band must stay BELOW the input box's ─── rules, which are also
    /// gray: #999999 (153) then, #8a8a8a (138) now. Those are structural:
    /// parseRuleDelimited finds the box by matching a rule above and below
    /// the ❯ row, so stripping them would stop the parser recognizing the
    /// box at all. The user's own text is #000000 on the light theme.
    private static func isDimForeground(_ rgb: [Int]) -> Bool {
        rgb.count == 3 && rgb[0] == rgb[1] && rgb[1] == rgb[2]
            && (88...112).contains(rgb[0])
    }

    private static func applySGR(_ params: String, faint: inout Bool, dimColor: inout Bool) {
        // An empty parameter list means SGR 0 (reset). A colon-separated
        // sub-parameter (`4:2` double underline, `4:3` curly) is read by its
        // leading code: Int("4:2") is nil, and the old `?? 0` turned every
        // styled underline into a reset that cleared dim tracking.
        let codes = params.isEmpty ? [0] : params
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { Int($0.split(separator: ":", omittingEmptySubsequences: false).first ?? "") ?? 0 }
        var k = 0
        while k < codes.count {
            switch codes[k] {
            case 0:
                faint = false
                dimColor = false
            case 2:
                faint = true
            case 22:
                // Resets bold AND faint — they share a reset code.
                faint = false
            case 39:
                dimColor = false
            case 38:
                // Extended foreground: 38;2;R;G;B or 38;5;N.
                if k + 4 < codes.count, codes[k + 1] == 2 {
                    dimColor = isDimForeground(Array(codes[(k + 2)...(k + 4)]))
                    k += 4
                } else if k + 2 < codes.count, codes[k + 1] == 5 {
                    // 256-color: 232...243 is the dark end of the gray ramp.
                    let n = codes[k + 2]
                    dimColor = (n >= 232 && n <= 243) || n == 8
                    k += 2
                }
            case 48, 58:
                // Extended background / underline colour: same shape as 38,
                // but says nothing about dimness. The sub-parameters MUST be
                // consumed: `48;2;244;244;244` walked one code at a time hit
                // `case 2` and marked the run faint, so Codex's shaded
                // composer band (bg #f4f4f4 on a light theme, codex-cli
                // 0.154.0) was dropped wholesale — no `›` row survived, the
                // send gate read "no live composer", and every send in a
                // Codex tab was refused with the dialog hint.
                if k + 4 < codes.count, codes[k + 1] == 2 {
                    k += 4
                } else if k + 2 < codes.count, codes[k + 1] == 5 {
                    k += 2
                }
            default:
                break
            }
            k += 1
        }
    }

    // MARK: - Parsing

    /// Left and right box-drawing borders Claude Code has used.
    private static let borderChars: Set<Character> = ["│", "|", "┃", "┆", "┊"]

    /// Corner/edge characters that close the input box.
    private static func isBottomBorder(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        return "╰└┗╚".contains(first)
    }

    /// Pulls the user's in-progress text out of a viewport dump.
    ///
    /// Claude Code renders the input as:
    ///
    ///     ╭──────────────────────────────╮
    ///     │ > some text the user typed   │
    ///     │   that wrapped onto row two  │
    ///     ╰──────────────────────────────╯
    ///
    /// Returns nil when no such box is visible or it holds only placeholder
    /// hint text.
    /// A successful parse, plus the screen column the drawn text ends at on
    /// its last row. That column is the anchor for recovering trailing
    /// whitespace from the cursor; -1 means "don't try" (the bordered box
    /// pads its rows, so its row length says nothing about where text ends).
    struct ParseResult {
        let text: String
        let lastRowEndColumn: Int
        /// Screen rows the input occupies. A single-row input lets the cursor
        /// column alone prove the caret is at the end; more rows need the
        /// cursor's row as well.
        let rowCount: Int
        /// Index of the input's last row within the viewport lines.
        let lastRowIndex: Int
        /// Total viewport lines the read produced. Equal to the terminal's
        /// row count exactly when no line was joined or dropped, which is
        /// what makes a line index usable as a row index.
        let lineCount: Int
    }

    static func parse(_ viewport: String) -> String? {
        parseDetailed(viewport)?.text
    }

    static func parseDetailed(_ viewport: String) -> ParseResult? {
        let raw = normalizeSpaces(unjoinSoftWrappedRows(viewport))
            .components(separatedBy: "\n")
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }

        // Search bottom-up: on a busy screen the newest box is the live one.
        guard let promptIndex = lines.lastIndex(where: isPromptRow) else {
            return parseRuleDelimited(raw: raw, lines: lines)
        }

        // Collect the prompt row plus any bordered continuation rows below
        // it, stopping at the box's bottom edge.
        var rows: [String] = [lines[promptIndex]]
        var i = promptIndex + 1
        while i < lines.count {
            let line = lines[i]
            if isBottomBorder(line) { break }
            guard let first = line.first, borderChars.contains(first) else { break }
            // A blank bordered row means the box is padded, not wrapped.
            if stripBorders(line).trimmingCharacters(in: .whitespaces).isEmpty { break }
            rows.append(line)
            i += 1
        }

        // Require the box to actually close below the rows we took. Without
        // this, a lone "> " line — zsh's continuation prompt, a quoted line
        // in scrollback — would look like a prompt and we'd fire the clear
        // keystroke at whatever is really running.
        let closed = (i < lines.count && isBottomBorder(lines[i]))
            || (i + 1 < lines.count && isBottomBorder(lines[i + 1]))
        guard closed else { return parseRuleDelimited(raw: raw, lines: lines) }

        // Strip borders and the "> " marker. Rows are space-padded out to
        // the border, so the padded inner width is the usable text width and
        // is the same on every row of the box.
        var contents: [String] = []
        var filledToEdge: [Bool] = []
        for (index, row) in rows.enumerated() {
            let innerPadded = stripBorders(row)
            let innerWidth = innerPadded.count
            filledToEdge.append(
                innerWidth > 0 && trimTrailing(innerPadded).count >= innerWidth - 1)

            var inner = innerPadded
            if index == 0 {
                inner = stripPromptMarker(inner)
            } else if inner.hasPrefix("  ") {
                inner = String(inner.dropFirst(2))
            }
            contents.append(trimTrailing(inner))
        }

        // Rejoin. A row whose text ran to the box edge was soft-wrapped by
        // Claude Code, so it continues the same logical line; a short row
        // ended in a newline the user actually typed. One cell of slack
        // tolerates wide glyphs that can't straddle the boundary.
        var result = ""
        for (index, content) in contents.enumerated() {
            if index > 0 {
                result += filledToEdge[index - 1] ? "" : "\n"
            }
            result += content
        }

        result = trimTrailing(result)
        guard !result.isEmpty else { return nil }
        guard !isPlaceholder(result) else { return nil }
        // -1: this box pads its rows out to the border, so there's no honest
        // "where the text ends" column to hang trailing-space recovery on.
        return ParseResult(
            text: result,
            lastRowEndColumn: -1,
            rowCount: rows.count,
            lastRowIndex: promptIndex + rows.count - 1,
            lineCount: lines.count)
    }

    /// Pulls the user's text out of the *rule-delimited* input Claude Code
    /// renders in current versions — no side borders, a `❯` marker, and a
    /// horizontal rule above (often carrying the conversation title) and
    /// below:
    ///
    ///     ─────────────────────── Some conversation title ──
    ///     ❯ text the user typed
    ///       that wrapped onto row two
    ///     ──────────────────────────────────────────────────
    ///
    /// Both rules are required. A bare `❯ ` line is a common shell prompt
    /// (starship, pure, p10k), and adopting from one would fire the clear
    /// keystroke at a shell — the enclosing rules are what make this
    /// unambiguously Claude Code.
    private static func parseRuleDelimited(raw: [String], lines: [String]) -> ParseResult? {
        guard let promptIndex = lines.lastIndex(where: isRulePromptRow) else { return nil }

        // A rule above, allowing one blank row of slack.
        let ruleAbove = (promptIndex >= 1 && isRule(lines[promptIndex - 1]))
            || (promptIndex >= 2 && isRule(lines[promptIndex - 2]))
        guard ruleAbove else { return nil }

        // Content runs to the closing rule; reaching the end of the viewport
        // means this isn't the live input box. Rows in between are either
        // indented continuation rows or EMPTY — Claude Code 2.1.285 draws an
        // empty line of the draft (a trailing newline, a paragraph break) as
        // a row it never writes to (pty-verified 2026-09-29). Treating that
        // as "end of box" made every such draft un-adoptable and blocked the
        // send gate (test case: "line one\nline two\n").
        var rows: [Int] = [promptIndex]
        var i = promptIndex + 1
        while i < lines.count, !isRule(lines[i]) {
            guard isInputContinuationRow(raw[i]) else { return nil }
            rows.append(i)
            i += 1
        }
        guard i < lines.count else { return nil }

        // The closing rule spans the box. Claude Code 2.1.296 word-wraps
        // the input so no row runs past boxWidth - 2 (pty capture
        // 2026-10-11, 60 columns: a long token breaks at column 58).
        let boxWidth = lines[i].count
        let wrapColumn = boxWidth - 2

        // Continuation rows are indented to sit under the text, by however
        // many columns the marker and its trailing space occupy. Measuring it
        // off the marker row beats assuming 2, in case the marker changes.
        let markerIndent = raw[promptIndex].count
            - stripPromptMarker(raw[promptIndex]).count

        // Content comes from the RAW rows. `lines` is trimmed on both ends,
        // which silently ate any trailing spaces the user typed — Ghostty
        // reads the screen with trim=false and Claude Code doesn't pad the
        // row past its text (verified in a viewport dump: an empty prompt row
        // is exactly "❯\u{00A0}"), so trailing spaces here are real input.
        var contents: [String] = []
        var endColumns: [Int] = []
        for (offset, index) in rows.enumerated() {
            var inner = Substring(raw[index])
            if offset == 0 {
                inner = Substring(stripPromptMarker(String(inner)))
            } else {
                var dropped = 0
                while dropped < markerIndent, inner.first == " " {
                    inner = inner.dropFirst()
                    dropped += 1
                }
            }
            endColumns.append(raw[index].count)
            contents.append(String(inner))
        }

        // Rejoin like Codex: a row is a soft wrap when the next row's first
        // word would not have fit after it, and the wrap ate one space.
        // Otherwise the break is a newline the user typed. Treating every
        // short row as a typed newline put Claude Code's word wraps into
        // the box as hard line breaks (worst with voice
        // transcripts). No space between the halves when a token was broken
        // mid-word: a row past the wrap column (up to 2.1.285 Claude Code
        // broke every row at the edge), or one token filling the whole row.
        var result = ""
        for (index, content) in contents.enumerated() {
            if index > 0 {
                let previousEnd = endColumns[index - 1]
                let firstWord = content.prefix { $0 != " " }.count
                let midWord = previousEnd > wrapColumn
                    || (previousEnd == wrapColumn && !contents[index - 1].contains(" "))
                if midWord {
                    // nothing between the halves
                } else if !content.isEmpty, previousEnd + 1 + firstWord > wrapColumn {
                    result += " "
                } else {
                    result += "\n"
                }
            }
            result += content
        }

        // Whitespace-only means the prompt is empty and the spaces are
        // Claude Code's own layout, not typing worth adopting — and adopting
        // it would fire the clear keystroke at an empty prompt.
        guard result.contains(where: { !$0.isWhitespace }) else { return nil }
        guard !isPlaceholder(result) else { return nil }

        // This box starts at column 0 and isn't padded, so the last row's
        // length is exactly the column the drawn text ends at.
        // An empty last row (draft ends in a newline) still has the caret
        // parked at the continuation indent, so the text "ends" there.
        let lastRowIndex = rows[rows.count - 1]
        let lastRowEnd = rows.count > 1 && raw[lastRowIndex].isEmpty
            ? markerIndent : raw[lastRowIndex].count
        return ParseResult(
            text: result,
            lastRowEndColumn: lastRowEnd,
            rowCount: rows.count,
            lastRowIndex: lastRowIndex,
            lineCount: lines.count)
    }

    /// Pulls the user's text out of Codex's composer (codex-cli 0.154.0,
    /// pty captures 2026-09-14/16):
    ///
    ///     › first row of the draft that word-wrapped at the terminal
    ///       edge and continued here
    ///       a second paragraph after Shift+Enter
    ///
    ///       gpt-6-astra medium · ~/repos/proj
    ///
    /// The bottom-most `›` row is the composer (a `›`-numbered row is a
    /// dialog, handled by the caller's codexInputBoxIsLive check).
    /// Continuation rows are indented two columns and run until a blank
    /// row; the status line below is always separated by one. On a light
    /// theme the composer sits on a shaded band with animated braille
    /// "sparkle" dots that overwrite any cell without text — including the
    /// gap after `›` and the SPACES INSIDE the draft (`w08⠂w09` in the
    /// capture) — so braille is mapped back to spaces before anything else.
    ///
    /// Codex wraps at word boundaries at the full terminal width, so a row
    /// is a soft wrap when the next row's first word would not have fit in
    /// its leftover columns; otherwise the break is a newline the user
    /// typed. Two rows joined by a wrap get the space the wrap consumed,
    /// unless the first ran to the very last column (a long token broken
    /// mid-word).
    ///
    /// A draft starting with "/" is NOT adopted: Codex draws its slash-command
    /// menu directly under the composer, exactly where continuation rows
    /// go, and the box's slash handoff owns that flow anyway.
    static func parseCodexDetailed(_ viewport: String, columns: Int) -> ParseResult? {
        let raw = normalizeSpaces(viewport)
            .components(separatedBy: "\n")
            .map(brailleToSpaces)
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }

        guard let promptIndex = lines.lastIndex(where: { $0.first == "›" }),
              !isCodexDialogOptionRow(lines[promptIndex]) else { return nil }
        let firstRow = stripPromptMarker(trimTrailing(raw[promptIndex]))
        // (No note() here: this section is compiled standalone by the
        // dialog-guard harness, which has no logger.)
        guard !firstRow.hasPrefix("/") else { return nil }

        // Continuation rows run to the first blank row or to the status
        // line ("  gpt-6-astra medium · ~/proj"), whichever comes first —
        // an empty composer can sit directly on the status line.
        var rows: [Int] = [promptIndex]
        var i = promptIndex + 1
        while i < lines.count, !lines[i].isEmpty, !isCodexStatusRow(raw[i]) {
            rows.append(i)
            i += 1
        }

        var contents: [String] = []
        var endColumns: [Int] = []
        for (offset, index) in rows.enumerated() {
            let row = trimTrailing(raw[index])
            endColumns.append(row.count)
            if offset == 0 {
                contents.append(stripPromptMarker(row))
            } else {
                var inner = Substring(row)
                var dropped = 0
                while dropped < 2, inner.first == " " {
                    inner = inner.dropFirst()
                    dropped += 1
                }
                contents.append(String(inner))
            }
        }

        var result = ""
        for (index, content) in contents.enumerated() {
            if index > 0 {
                let previousEnd = endColumns[index - 1]
                let firstWord = content.prefix { $0 != " " }.count
                // "+ 1" for the space that would have preceded the word.
                let wrapped = previousEnd + 1 + firstWord > columns
                if !wrapped {
                    result += "\n"
                } else if previousEnd < columns {
                    result += " "
                }
            }
            result += content
        }

        guard result.contains(where: { !$0.isWhitespace }) else { return nil }
        guard !isPlaceholder(result) else { return nil }

        let lastRowIndex = rows[rows.count - 1]
        return ParseResult(
            text: result,
            lastRowEndColumn: endColumns[endColumns.count - 1],
            rowCount: rows.count,
            lastRowIndex: lastRowIndex,
            lineCount: lines.count)
    }

    /// Codex's status line: two-space indent, then "model effort · dir",
    /// where " · " (U+00B7) is the separator between its items.
    private static func isCodexStatusRow(_ row: String) -> Bool {
        row.hasPrefix("  ") && row.contains(" · ")
    }

    /// Codex's sparkle dots are braille (U+2800–U+28FF) drawn over empty
    /// cells; nobody types braille into a coding agent's prompt.
    private static func brailleToSpaces(_ row: String) -> String {
        guard row.unicodeScalars.contains(where: { (0x2800...0x28FF).contains($0.value) }) else { return row }
        return String(String.UnicodeScalarView(row.unicodeScalars.map {
            (0x2800...0x28FF).contains($0.value) ? " " : $0
        }))
    }

    // MARK: - Dialog guard

    /// Whether Claude Code's live input box is the bottom-most interactive
    /// structure on screen — i.e. whether it is safe to aim synthetic
    /// keystrokes (auto-popup interception, the send paste + submit Enter)
    /// at this session.
    ///
    /// Claude Code replaces the input box with a modal dialog for permission
    /// prompts, plan approval, AskUserQuestion, and trust prompts. Those
    /// dialogs confirm their highlighted default on a bare Enter, so a
    /// synthetic Enter sent while one is up presses a button the user never
    /// aimed at. Not theoretical: a rejection typed
    /// as "no" was collected by auto-popup and the send's submit Enter
    /// accepted a permission dialog's highlighted "Yes".
    /// The input box being visible is what proves no dialog is up.
    ///
    /// Shape-only mirror of the adoption parsers: an EMPTY input box still
    /// counts as live, because the question is "who receives keystrokes",
    /// not "is there text". When both an input box and a dialog's selected
    /// option row are found (either can sit in scrollback), the bottom-most
    /// one wins.
    static func claudeInputBoxIsLive(in viewport: String) -> Bool {
        let raw = normalizeSpaces(unjoinSoftWrappedRows(viewport))
            .components(separatedBy: "\n")
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }

        guard let boxRow = liveInputBoxRow(raw: raw, lines: lines) else {
            return false
        }
        // `>=`, not `>`: a dialog rendered without borders can have its
        // selected option (`❯ 1. Yes`) match isRulePromptRow and be taken
        // for the input box itself — the same row testing as a dialog row
        // must veto it.
        if let dialogRow = lines.lastIndex(where: isDialogOptionRow),
           dialogRow >= boxRow {
            return false
        }
        return true
    }

    /// POSITIVE dialog detection, for the per-keystroke intercept gate.
    ///
    /// Asymmetric on purpose. claudeInputBoxIsLive answers "is it safe to
    /// send synthetic keys" and fails CLOSED (box not found = not safe) —
    /// right for the send/submit gate, where a false block is just a beep.
    /// The intercept gate can't afford that: Claude Code erases and
    /// repaints its input box constantly (spinner ticks, echo), and a
    /// viewport read landing mid-repaint sees no box for a moment. Failing
    /// closed there sent single keystrokes to the terminal, splitting
    /// messages around a leaked character ("ok for..." arrived
    /// as "[Image #1]k" + newline + "o for..."). So typing is suppressed
    /// only when a dialog is POSITIVELY on screen: a ❯-selected numbered
    /// option row near the bottom, with no live input box below it. A
    /// mid-repaint blank read then intercepts normally, like pre-guard.
    ///
    /// Two independent signatures, either of which is positive:
    ///
    ///  1. A ❯-selected numbered option row (permission prompts, plan
    ///     approval, trust prompts).
    ///  2. A keyboard-hint FOOTER drawn dim in the bottom rows with no live
    ///     input box anywhere on screen — "←/→ to adjust · Enter to confirm ·
    ///     s for this session only · Esc to cancel". This is what the
    ///     /effort slider, the model picker and the other option-less
    ///     dialogs render (/effort's "s" was intercepted into the
    ///     compose box because the slider has no ❯-numbered row, and
    ///     /effort wasn't in ComposeAutoPopupStore.dialogCommands). Only
    ///     the styled read can see the footer: dimSuggestionsStripped()
    ///     drops #666666 runs, which is exactly what footers are drawn in.
    ///     Requiring the footer to be dim is also what keeps transcript
    ///     text that merely QUOTES a footer (this project's notes) from
    ///     matching — Claude Code prints that in the default foreground.
    static func claudeDialogIsUp(in viewport: String, rawVT: String? = nil) -> Bool {
        let raw = normalizeSpaces(unjoinSoftWrappedRows(viewport))
            .components(separatedBy: "\n")
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }

        let boxRow = liveInputBoxRow(raw: raw, lines: lines)
        if let dialogRow = lines.lastIndex(where: isDialogOptionRow) {
            // A live dialog's options sit at the bottom of the screen; a
            // match higher up is transcript text QUOTING a dialog (this
            // project's own notes contain "❯ 1. Yes"...). Allow a few rows
            // of slack for the dialog's trailing hint lines.
            let lastContent = lines.lastIndex(where: { !$0.isEmpty }) ?? (lines.count - 1)
            // A live input box below the match means the match is scrollback.
            if dialogRow >= lastContent - 8, !(boxRow.map { $0 > dialogRow } ?? false) {
                return true
            }
        }
        if let vt = rawVT, boxRow == nil {
            return claudeDialogFooterIsUp(rawVT: vt)
        }
        return false
    }

    /// Signature 2 of claudeDialogIsUp: a dim keyboard-hint footer within
    /// the last few content rows of the styled read. The caller has already
    /// established that no live input box is on screen (a dialog REPLACES
    /// the box, so a box anywhere means the footer isn't a live dialog's).
    ///
    /// Positional bound is tight (3 rows) because a footer is by definition
    /// the dialog's last line; "(esc to interrupt)" in the spinner line and
    /// "? for shortcuts" under the box are dim too, and are excluded by the
    /// phrase test, not by position.
    static func claudeDialogFooterIsUp(rawVT: String) -> Bool {
        let dimLines = normalizeSpaces(dimOnlyText(rawVT))
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let footer = dimLines.lastIndex(where: isDialogFooterRow) else {
            return false
        }
        let allLines = plainText(rawVT)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let lastContent = allLines.lastIndex(where: { !$0.isEmpty }) ?? (allLines.count - 1)
        return footer >= lastContent - 3
    }

    /// A dialog's keyboard-hint footer: names Esc as the way out AND names
    /// a confirm/navigate key. Both halves are required so a stray "Esc to
    /// cancel" in ordinary dim output (a tool result quoting these notes)
    /// doesn't count. "esc to interrupt" (the working spinner) is
    /// deliberately not in the dismiss list.
    private static func isDialogFooterRow(_ line: String) -> Bool {
        let s = line.lowercased()
        let dismiss = ["esc to cancel", "esc to exit", "esc to close", "esc to go back"]
        guard dismiss.contains(where: { s.contains($0) }) else { return false }
        let confirm = ["enter to ", "enter/space", "space to ", "to navigate",
                       "to adjust", "to select", "to confirm", "to toggle"]
        if confirm.contains(where: { s.contains($0) }) { return true }
        // Any other "<key> to <verb>" hint beside the Esc one. The /btw
        // side-question panel's footer has no confirm/navigate key at all —
        // "⇧←/→ to browse · c to copy · f to fork · x to clear history · Esc
        // to close" (CC 2.1.319: "f" opened the compose box
        // instead of forking). Two or more " · "-separated "to" hints is the
        // footer shape; a prose sentence quoting "esc to close" isn't.
        let hints = s.components(separatedBy: " · ")
            .filter { $0.contains(" to ") }
        return hints.count >= 2
    }

    /// The viewport row of the live input box, or nil. Same structural
    /// requirements as parseDetailed/parseRuleDelimited (a `❯` row between
    /// two rules, or a bordered `> ` row with a closing edge), but no
    /// content requirements, so an empty prompt still matches.
    /// A row that can sit between Claude Code's prompt row and its closing
    /// rule: indented continuation text, or an empty line of the draft
    /// (drawn as a row with nothing written to it). Anything starting at
    /// column 0 with content — conversation text, a ⏺ reply — ends the box.
    private static func isInputContinuationRow(_ row: String) -> Bool {
        row.isEmpty || row.first == " "
    }

    private static func liveInputBoxRow(raw: [String], lines: [String]) -> Int? {
        // Rule-delimited (current Claude Code).
        if let p = lines.lastIndex(where: isRulePromptRow) {
            let ruleAbove = (p >= 1 && isRule(lines[p - 1]))
                || (p >= 2 && isRule(lines[p - 2]))
            if ruleAbove {
                // Content rows run to the closing rule; a truly blank raw
                // row means this isn't the live box (same test as the
                // parser).
                var i = p + 1
                while i < lines.count, !isRule(lines[i]), isInputContinuationRow(raw[i]) { i += 1 }
                if i < lines.count, isRule(lines[i]) { return p }
            }
        }

        // Bordered (older Claude Code).
        if let p = lines.lastIndex(where: isPromptRow) {
            var i = p + 1
            while i < lines.count, let first = lines[i].first,
                  borderChars.contains(first) { i += 1 }
            if i < lines.count, isBottomBorder(lines[i]) { return p }
        }

        return nil
    }

    /// A dialog's SELECTED option row: `❯ 1. Yes`, possibly inside a border
    /// (`│ ❯ 1. Yes │`). The ❯-marked *number* is what separates a live
    /// dialog's highlight from a numbered list in conversation text, and
    /// from the input box's own `❯` marker. Option strings confirmed from
    /// Claude Code 2.1.251: "Do you want to proceed?" / "1. Yes" /
    /// "2. Yes, and don't ask again for..." / "3. No, and tell Claude what
    /// to do differently (esc)".
    private static func isDialogOptionRow(_ line: String) -> Bool {
        var s = Substring(line)
        if let first = s.first, borderChars.contains(first) { s = s.dropFirst() }
        while s.first == " " { s = s.dropFirst() }
        guard s.first == "❯" else { return false }
        s = s.dropFirst()
        while s.first == " " { s = s.dropFirst() }
        guard let digit = s.first, digit.isNumber else { return false }
        while let digit = s.first, digit.isNumber { s = s.dropFirst() }
        return s.first == "."
    }

    // MARK: Codex shapes

    /// Codex draws its composer as a `›` row ("› Ask Codex to do anything"
    /// when empty; the placeholder is faint, so the plain read sees a bare
    /// `›`), and its approval / trust / picker overlays as a list that
    /// REPLACES the composer, highlighted option drawn `› 1. Yes, continue`,
    /// the rest `  2. No, quit`, then "Press enter to continue" — Enter
    /// presses the highlight, the same hazard as Claude Code's dialogs
    /// (codex-cli 0.154.0, pty capture 2026-09-14). Same marker either way,
    /// so the ›-marked NUMBER is what tells a dialog from the composer,
    /// mirroring isDialogOptionRow. The bottom-most `›` row decides:
    /// transcript rows above it are stale. A composer whose first typed
    /// characters happen to be "1." reads as a dialog and blocks the send —
    /// a beep, recoverable; the other direction is not.
    static func codexInputBoxIsLive(in viewport: String) -> Bool {
        let lines = normalizeSpaces(viewport)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let row = lines.lastIndex(where: isCodexMarkerRow) else { return false }
        return !isCodexDialogOptionRow(lines[row])
    }

    /// POSITIVE Codex dialog detection for the per-keystroke intercept
    /// gate: the bottom-most `›` row is a numbered option near the bottom of
    /// the screen. A blank or mid-repaint read is not a dialog.
    static func codexDialogIsUp(in viewport: String) -> Bool {
        let lines = normalizeSpaces(viewport)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let row = lines.lastIndex(where: isCodexMarkerRow),
              isCodexDialogOptionRow(lines[row]) else { return false }
        let lastContent = lines.lastIndex(where: { !$0.isEmpty }) ?? (lines.count - 1)
        return row >= lastContent - 8
    }

    private static func isCodexMarkerRow(_ line: String) -> Bool {
        line.first == "›"
    }

    /// `› 1. Yes, continue`: the › marker followed by a number and a dot.
    private static func isCodexDialogOptionRow(_ line: String) -> Bool {
        guard line.first == "›" else { return false }
        var s = Substring(line).dropFirst()
        while s.first == " " { s = s.dropFirst() }
        guard let digit = s.first, digit.isNumber else { return false }
        while let digit = s.first, digit.isNumber { s = s.dropFirst() }
        return s.first == "."
    }

    /// A row like `❯ text`, with no border. Also accepts `> ` so a version
    /// that drops the fancy marker still adopts; the enclosing rules carry
    /// the real safety burden here.
    private static func isRulePromptRow(_ line: String) -> Bool {
        guard let first = line.first, promptMarkers.contains(first) else { return false }
        let rest = line.dropFirst()
        return rest.isEmpty || rest.first == " "
    }

    /// A full-width horizontal rule, with or without a title baked into it.
    private static func isRule(_ line: String) -> Bool {
        guard let first = line.first, ruleChars.contains(first) else { return false }
        return line.filter { ruleChars.contains($0) }.count >= 8
    }

    private static let promptMarkers: Set<Character> = ["❯", ">", "›", "▶"]
    private static let ruleChars: Set<Character> = ["─", "━", "═", "╌", "┈"]

    /// Border characters that can end a rendered row, and ones that can
    /// start one. When Claude Code's box spans the full terminal width the
    /// rows soft-wrap, and read_text joins soft-wrapped rows into a single
    /// line — so `│ > hello  ││   world  │` arrives as one string and no
    /// line looks like a prompt row. Splitting on a right-edge character
    /// immediately followed by a left-edge one puts the rows back.
    private static let rowEndChars: Set<Character> = ["│", "|", "┃", "╮", "╯", "┐", "┘", "╗", "╝"]
    private static let rowStartChars: Set<Character> = ["│", "|", "┃", "╭", "╰", "┌", "└", "╔", "╚"]

    /// Space-like characters Claude Code uses that aren't U+0020. The gap
    /// after the `❯` marker is a NO-BREAK SPACE (U+00A0) — verified in a
    /// viewport dump — which made every `== " "` test in the parser fail and
    /// took the whole parse to nil. Mapping them to plain spaces is
    /// one-character-for-one, so the padded-width math that infers soft wrap
    /// from row length is unaffected.
    private static let spaceLikeChars: Set<Character> = [
        "\u{00A0}",  // no-break space
        "\u{2007}",  // figure space
        "\u{202F}",  // narrow no-break space
        "\u{2009}",  // thin space
        "\u{200A}",  // hair space
    ]

    private static func normalizeSpaces(_ text: String) -> String {
        guard text.contains(where: { spaceLikeChars.contains($0) }) else { return text }
        return String(text.map { spaceLikeChars.contains($0) ? " " : $0 })
    }

    private static func unjoinSoftWrappedRows(_ text: String) -> String {
        var out = ""
        var previous: Character?
        for ch in text {
            if let previous, rowEndChars.contains(previous), rowStartChars.contains(ch) {
                out.append("\n")
            }
            out.append(ch)
            previous = ch
        }
        return out
    }

    /// A row like `│ > text`. The border is required: an unboxed `> ` line
    /// is far more likely to be a shell continuation prompt or quoted text
    /// than Claude Code's input.
    private static func isPromptRow(_ line: String) -> Bool {
        var s = Substring(line)
        guard let first = s.first, borderChars.contains(first) else { return false }
        s = s.dropFirst()
        while s.first == " " { s = s.dropFirst() }
        return s.hasPrefix(">")
    }

    private static func stripBorders(_ line: String) -> String {
        var s = Substring(line)
        if let first = s.first, borderChars.contains(first) { s = s.dropFirst() }
        if let last = s.last, borderChars.contains(last) { s = s.dropLast() }
        // Every content row is indented one space inside the border.
        if s.first == " " { s = s.dropFirst() }
        return String(s)
    }

    /// Drops the `❯ ` / `> ` marker. Leading spaces are skipped first so this
    /// works on a raw screen row, where the box may be indented — the
    /// rule-delimited parser measures its continuation indent from what this
    /// removes, so returning the row unchanged there would be a silent miss.
    private static func stripPromptMarker(_ inner: String) -> String {
        var s = Substring(inner)
        while s.first == " " { s = s.dropFirst() }
        guard let first = s.first, promptMarkers.contains(first) else { return inner }
        s = s.dropFirst()
        if s.first == " " { s = s.dropFirst() }
        return String(s)
    }

    private static func trimTrailing(_ s: String) -> String {
        var out = Substring(s)
        while let last = out.last, last == " " || last == "\t" { out = out.dropLast() }
        return String(out)
    }

    /// Claude Code fills an empty input with dim hint text. read_text gives
    /// us no styling, so the hints have to be recognized by content.
    private static let placeholderPrefixes = [
        "try \"",
        "try '",
        "ask anything",
        "how can i help",
        "/ for commands",
        "@ for files",
        "# to memorize",
        "run /init",
        "esc to interrupt",
        "shift+tab to cycle",
        "press up to",
        "plan mode on",
        "accept edits on",
        "ask codex",      // Codex's composer placeholder (plain-read fallback)
    ]

    private static func isPlaceholder(_ text: String) -> Bool {
        guard !text.contains("\n") else { return false }
        let lower = text.lowercased()
        return placeholderPrefixes.contains { lower.hasPrefix($0) }
    }

    /// True when adopted prompt text contains an attachment placeholder
    /// that Claude Code (or Codex) backs with real content: "[Image #2]",
    /// "[Pasted text #1 +12 lines]". Copying one as text loses the content.
    static func holdsAttachmentToken(_ text: String) -> Bool {
        text.range(of: #"\[(Image|Pasted text) #\d+[^\]]*\]"#,
                   options: .regularExpression) != nil
    }

    // MARK: - Debug

    /// Debug logging is on when GHOSTTY_COMPOSE_ADOPT_DEBUG=1 is in the
    /// environment, or — since the app is normally launched from Finder,
    /// where setting an env var isn't practical — when the flag file
    /// /tmp/ghostty-compose-adopt.on exists. `touch` it to start logging
    /// without restarting Ghostty; `rm` it to stop.
    private static var debugEnabled: Bool {
        if ProcessInfo.processInfo.environment["GHOSTTY_COMPOSE_ADOPT_DEBUG"] == "1" {
            return true
        }
        return FileManager.default.fileExists(atPath: "/tmp/ghostty-compose-adopt.on")
    }

    /// One-line breadcrumb to the debug log, timestamped — incidents are
    /// reported after the fact, and an undated log can't be matched to them.
    static func note(_ message: String) {
        guard debugEnabled else { return }
        append("\(timestamp()) \(message)\n")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static func timestamp() -> String {
        timeFormatter.string(from: Date())
    }

    /// Renders the styled read of the input row with escapes made visible, so
    /// the log shows which SGR run each surviving character belongs to.
    private static func rawVTTail(_ vt: String) -> String {
        // The prompt row is near the end; take enough to include it plus the
        // SGR state that precedes it.
        let tail = String(vt.suffix(1200))
        var out = ""
        for c in tail {
            switch c {
            case "\u{1B}": out += "\\e"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default: out.append(c)
            }
        }
        return out
    }

    private static func debugLog(
        viewport: String,
        parsed: String?,
        rawVT: String? = nil,
        label: String = "compose adopt"
    ) {
        guard debugEnabled else { return }
        // Only the tail matters: the input box lives at the bottom. Rows are
        // bracketed so trailing spaces and empty rows are visible.
        let lines = viewport.components(separatedBy: "\n")
        let tail = lines
            .suffix(30)
            .map { "|\($0)|" }
            .joined(separator: "\n")
        append("""
            === \(label) === (\(lines.count) viewport lines)
            --- viewport tail ---
            \(tail)
            --- parsed ---
            \(parsed.map { "[\($0)]" } ?? "<nil>")
            --- raw vt tail ---
            \(rawVT.map { rawVTTail($0) } ?? "<plain read>")

            """)
    }

    private static func append(_ entry: String) {
        let url = URL(fileURLWithPath: "/tmp/ghostty-compose-adopt.log")
        guard let data = entry.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
