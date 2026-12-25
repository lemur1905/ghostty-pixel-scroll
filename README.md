# Ghostty fork: smooth scrolling and a compose box for Claude Code

A personal fork of the [Ghostty](https://ghostty.org) terminal for macOS, built
for long [Claude Code](https://claude.com/claude-code) sessions. It adds:

- **Smooth pixel scrolling.** The scrollback glides between lines the way
  native macOS apps do, instead of jumping a whole row at a time.
- **Mouse cursor control.** Option-click moves the cursor in the prompt, with no
  shell integration required.
- **Better file and URL links.** Links that wrap across lines still open, and
  file paths can be dragged out of the terminal, copied, or revealed in Finder.
- **A compose box.** A native text panel for writing Claude Code prompts, with
  real text editing, attachments, and voice dictation.

Built on Ghostty **v1.3.1**. This is an unofficial personal fork and is not
affiliated with the Ghostty project. There are no prebuilt downloads; see
[Building](#building-macos-apple-silicon).

> **The fork lives on the [`pixel-scroll`](../../tree/pixel-scroll) branch.**
> The [**full diff against v1.3.1**](../../compare/v1.3.1...pixel-scroll) shows
> everything it changes, about 7,700 lines across 49 files.

## Scrolling and cursor

- Trackpad scrolling moves the viewport by sub-cell amounts and rests wherever
  you stop, with no snap back to a row boundary.
- Partial rows render at the top and bottom of the viewport while the view is
  parked between lines, so there is no blank sliver at the window edge.
- Clicks and text selections account for the offset and land on the row you
  actually see.
- Pixel scrolling turns itself off where line-stepping is correct: in
  mouse-reporting and alternate-screen apps (vim, less, htop), and at the top
  and bottom of the scrollback.
- You can type at a shell prompt while scrolled up and jump down only on Enter
  (`scroll-to-bottom = no-keystroke,enter`). A pair of bindable actions jumps to
  the bottom and back to where you were reading.
- Option-click works by sending arrow keys, so it works in most line editors,
  including Claude Code's prompt.
- The mouse pointer over text is an orange I-beam that is easier to find, and it
  hides after three idle seconds.

## Links

Hold ⌘ over a URL or a local file path:

| Action | Result |
|---|---|
| ⌘-click | Open it |
| ⌘-drag a path | Drag the file itself into Finder, Mail, or an upload field |
| ⌘-right-click a path | Reveal it in Finder |
| Right-click a path, then **Copy File** | Copy the file itself to the clipboard |

Programs that wrap their own output, such as tmux and Claude Code, emit a real
newline in the middle of a long URL or path, which stock Ghostty treats as the
end of the link. This fork joins those rows, so the whole link highlights and
opens. Relative directory paths such as `notes/drafts/` are also clickable.

## Compose box

A prompt panel docked to the bottom of the terminal, styled after claude.ai.
Enter sends; ⌘, ⇧, or ⌃ with Enter inserts a newline. Closing the panel keeps the
draft, and each terminal has its own.

- **Opens when you type.** Typing or pasting in a Claude Code tab opens the box
  with that text in it. Anything already typed at Claude Code's prompt moves into
  the draft.
- **Attachments.** Paste or drop images to attach them as thumbnails, with a
  full-size preview on click. Any other file or folder becomes a card and is sent
  as a path.
- **Voice dictation.** ⌥Space starts Claude Code's voice mode in the box and Space
  stops it. The transcript stays in the draft for editing instead of being
  submitted. This needs Claude Code's hold mode (`/voice hold`).
- **Slash commands stay native.** Typing `/` first hands off to Claude Code's own
  menu in the terminal.
- **Dialog guard.** The box refuses to send while it detects a Claude Code
  permission prompt or other dialog, so a message can't accidentally answer it.
- **Large pastes collapse** to a `[Pasted text #N +K lines]` placeholder and
  expand again on send.

OpenAI's Codex CLI is also supported, except for voice.

The box finds Claude Code by its tab title and reads its prompt from the screen,
so a Claude Code update that changes its interface can break parts of this until
the fork catches up.

### Setup

The compose box is in the **View** menu. Its shortcuts are not bound by default;
add them to `~/.config/ghostty/config`:

```
keybind = cmd+;=toggle_compose
keybind = cmd+shift+;=toggle_compose_auto_popup
keybind = cmd+shift+i=compose_bypass_once

# Optional: jump to the bottom and back
keybind = cmd+down=scroll_to_bottom_remember
keybind = cmd+up=scroll_to_remembered
```

`toggle_compose_auto_popup` turns opening-on-type on or off for the current
terminal, and `compose_bypass_once` lets one command go straight to the terminal.
Set `compose-enabled = false` to turn the whole feature off. The other `compose-*`
options (keys, font, size, paste handling) are documented in
[`src/config/Config.zig`](src/config/Config.zig).

## How the scrolling works

macOS trackpad events already carry precise pixel deltas. Stock Ghostty
accumulates them into whole-cell steps and discards the remainder. The patch
keeps that remainder as a viewport offset and threads it through the renderer:

- `scrollCallback` (`src/Surface.zig`) preserves the sub-cell remainder and
  mirrors it into renderer state under the mutex.
- Every frame, the renderer **gates** the offset (`State.scrollOffset`), forcing
  it to zero in mouse-reporting apps, on the alternate screen, and at the
  scrollback edges. The gated value drives a new `grid_offset_y` uniform.
- The **Metal and OpenGL shaders** translate cell text, cell backgrounds, and
  images vertically by that offset.
- To avoid a gap at the window edges, the renderer builds a few extra rows
  beyond the viewport (`src/terminal/render.zig`, `src/renderer/cell.zig`) and
  the shaders admit them via a `grid_extra_rows` bitmask. The bottom needs two
  extra rows, since it has to cover the window's slack band as well as the
  scroll gap. The top needs one.
- `posToViewport` subtracts the applied offset so selection math matches what's
  on screen.

The per-file map lives in [`REBASING.md`](REBASING.md).

## Building (macOS, Apple Silicon)

This fork builds with Ghostty's normal toolchain, plus two workarounds for
recent Xcode SDK breakage discovered on Xcode 26.5 and macOS 26.

**Requirements**

- Full **Xcode 26+** selected (`xcode-select -p` should point into Xcode, not
  just the Command Line Tools).
- **Homebrew `zig@0.15`**, not the ziglang.org tarball. Xcode 26.4+ SDKs drop
  `arm64-macos` from the `libSystem.tbd` umbrella, which makes the stock Zig
  0.15 linker resolve zero libc symbols
  ([ghostty#11991](https://github.com/ghostty-org/ghostty/issues/11991),
  [ziglang#31658](https://codeberg.org/ziglang/zig/issues/31658)). Homebrew
  backported the Zig 0.16 fix into its 0.15 bottle.
- **Homebrew `llvm@20`**, which provides `llvm-libtool-darwin`. Xcode 26.5's
  `libtool` drops Zig-built archive members that aren't 8-byte aligned, causing
  spurious "undefined symbol" link failures.
  [`tools/bin/libtool`](tools/bin/libtool) shims around it. Keep `tools/bin`
  first in `PATH`.
- The **Metal Toolchain**, installed once with
  `xcodebuild -downloadComponent MetalToolchain`.

```sh
brew install zig@0.15 llvm@20

PATH="$PWD/tools/bin:/opt/homebrew/opt/zig@0.15/bin:$PATH" \
  zig build -Doptimize=ReleaseFast -Dsentry=false -Dxcframework-target=native

open macos/build/ReleaseLocal/Ghostty.app
```

- `-Dsentry=false`: no crash reporting in a personal build (and Sentry was one of
  the libtool-mangled archives).
- `-Dxcframework-target=native`: arm64-only. The x86_64 half hits the same
  libtool issue and isn't needed locally.

If a build fails with a wall of "undefined symbol" errors after a toolchain
change, clear the caches first: `rm -rf .zig-cache ~/.cache/zig macos/build`.

## Rebasing onto a newer Ghostty release

The fork is kept as a series of commits on top of a release tag. To carry it onto
a new release:

```sh
git fetch origin --tags
git rebase vX.Y.Z pixel-scroll
```

[`REBASING.md`](REBASING.md) maps the scrolling and link changes file by file, so
conflicts can be re-applied by intent. If upstream lands native smooth scrolling
([discussion #3206](https://github.com/ghostty-org/ghostty/discussions/3206)), that
part of the fork can be dropped.

## Credits

- [**Ghostty**](https://github.com/ghostty-org/ghostty) by Mitchell Hashimoto and
  contributors, the terminal this builds on. Its original README is preserved as
  [`README-upstream.md`](README-upstream.md).
- The scrolling approach adapts a proof-of-concept by
  [**@pfgithub**](https://github.com/pfgithub) in
  [discussion #3206](https://github.com/ghostty-org/ghostty/discussions/3206),
  reworked to integrate with the renderer directly.
- Developed by Ian Kahn, with [Claude Code](https://claude.com/claude-code).

## License

MIT, inherited from upstream Ghostty. See [`LICENSE`](LICENSE).
