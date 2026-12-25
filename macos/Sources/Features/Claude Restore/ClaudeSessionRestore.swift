#if os(macOS)
import Foundation

/// Fork: bring Claude Code sessions back after Ghostty quits or crashes.
///
/// A Claude Code hook (session-hook, not included in this repo)
/// writes one record per terminal while a session runs there, named by the
/// terminal's GHOSTTY_SURFACE_ID, and deletes it when the session is exited
/// on purpose. macOS window restoration recreates each terminal with the
/// same UUID, so a restored terminal that still has a record had its session
/// killed: SurfaceView's init(from:) types `claudel --resume <id>` at the new
/// shell prompt (no Enter), and resume_claude_sessions presses Enter in all
/// of them at once.
enum ClaudeSessionRestore {
    private struct Record: Decodable {
        let session_id: String
        let cwd: String?
    }

    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/ghostty/claude-sessions", isDirectory: true)

    /// The resume command for the session last killed in this terminal, or
    /// nil if there isn't one. Adds a `cd` when the terminal is restored
    /// somewhere other than where the session ran, since Claude Code looks
    /// sessions up by project directory.
    static func command(for surface: UUID, restoredPwd: String?) -> String? {
        let url = directory.appendingPathComponent("\(surface.uuidString).json")
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              // Typed into a shell, so only accept what a session ID looks like.
              record.session_id.wholeMatch(of: /[0-9A-Za-z-]{1,64}/) != nil
        else { return nil }

        let resume = "claudel --resume \(record.session_id)"
        guard let cwd = record.cwd, !cwd.isEmpty,
              normalized(cwd) != restoredPwd.map(normalized) else { return resume }
        return "cd \(Ghostty.Shell.quote(cwd)) && \(resume)"
    }

    /// resume_claude_sessions: press Enter in every terminal still showing
    /// its restored resume command. False when there were none, so a
    /// performable binding passes the key through.
    @MainActor
    static func resumeAll() -> Bool {
        var resumed = false
        for controller in TerminalController.all {
            for view in controller.surfaceTree where view.pendingClaudeResume {
                guard let surface = view.surfaceModel else { continue }
                view.pendingClaudeResume = false
                surface.sendKeyEvent(.init(key: .enter, action: .press))
                surface.sendKeyEvent(.init(key: .enter, action: .release))
                resumed = true
            }
        }
        return resumed
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
#endif
