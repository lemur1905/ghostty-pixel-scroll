import AppKit
import Darwin

/// Direct line to a claude-focus session (a separate, unpublished Claude Code
/// front end) running in a terminal. claude-focus draws its own prompt, so rather
/// than reading the screen and typing synthetic keys at it the way the
/// compose box has to with Claude Code, the box asks it:
///
///   state  is a permission question up? (the dialog guard)
///   take   the half-typed draft, cleared there in the same step (adoption)
///   send   text + images, optionally submitted (the paste + Enter)
///
/// Each terminal's shell gets GHOSTTY_SURFACE_ID (SurfaceConfiguration);
/// claude-focus listens on /tmp/ghostty-focus-<uid>/<that id>.sock. No
/// socket, or no answer, means "not a claude-focus terminal" and every
/// caller falls back to the normal screen-reading path, so plain Claude
/// Code tabs behave exactly as before.
@MainActor
enum ComposeFocusLink {
    struct State {
        let dialog: Bool
        let busy: Bool
        let draft: String
    }

    enum SendResult {
        case sent
        case dialog
        case unavailable
    }

    static func socketPath(for surfaceView: Ghostty.SurfaceView) -> String {
        "/tmp/ghostty-focus-\(getuid())/\(surfaceView.id.uuidString).sock"
    }

    /// A socket that stopped answering (claude-focus hung or killed without
    /// cleanup) is skipped for a while, so a per-keystroke state check
    /// can't add a timeout's worth of lag to every key.
    private static var mutedUntil: [String: Date] = [:]

    static func state(for surfaceView: Ghostty.SurfaceView) -> State? {
        guard let reply = request(["op": "state"], surfaceView: surfaceView, timeout: 0.15),
              reply["ok"] as? Bool == true else { return nil }
        return State(
            dialog: reply["dialog"] as? Bool ?? false,
            busy: reply["busy"] as? Bool ?? false,
            draft: reply["draft"] as? String ?? "")
    }

    static func take(for surfaceView: Ghostty.SurfaceView) -> (text: String, images: [NSImage])? {
        guard let reply = request(["op": "take"], surfaceView: surfaceView, timeout: 1),
              reply["ok"] as? Bool == true else { return nil }
        let images = (reply["images"] as? [[String: Any]] ?? []).compactMap { img -> NSImage? in
            guard let b64 = img["data"] as? String,
                  let data = Data(base64Encoded: b64) else { return nil }
            return NSImage(data: data)
        }
        return (reply["text"] as? String ?? "", images)
    }

    static func send(
        text: String,
        images: [NSImage],
        submit: Bool,
        for surfaceView: Ghostty.SurfaceView
    ) -> SendResult {
        let encoded = images.compactMap(encodeForClaude)
        let body: [String: Any] = ["op": "send", "text": text, "images": encoded, "submit": submit]
        // Images can take a moment to transfer; text alone answers at once.
        guard let reply = request(body, surfaceView: surfaceView,
                                  timeout: encoded.isEmpty ? 2 : 10) else {
            return .unavailable
        }
        if reply["ok"] as? Bool == true { return .sent }
        return reply["reason"] as? String == "dialog" ? .dialog : .unavailable
    }

    /// Shrinks an image to what Claude uses (longest side 1568 px, as Claude
    /// Code does) and encodes it: PNG, or JPEG if the PNG is still large. A
    /// full-resolution Retina screenshot as PNG can be 20+ MB, which outran
    /// the socket timeout; the send then fell back to a synthetic Ctrl+V
    /// that never reaches claude-focus, and the image was lost.
    private static func encodeForClaude(_ image: NSImage) -> [String: String]? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let maxSide = 1568.0
        let w = Double(cg.width), h = Double(cg.height)
        let scale = min(1, maxSide / max(w, h))
        let tw = max(1, Int((w * scale).rounded())), th = max(1, Int((h * scale).rounded()))
        guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: tw, pixelsHigh: th,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        ctx.cgContext.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]), png.count <= 3_500_000 {
            return ["media_type": "image/png", "data": png.base64EncodedString()]
        }
        guard let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return nil }
        return ["media_type": "image/jpeg", "data": jpg.base64EncodedString()]
    }

    /// One request, one newline-terminated JSON reply, over a fresh
    /// connection. Blocking, but the peer answers from its main loop in
    /// well under a millisecond; `timeout` bounds each send/receive.
    private static func request(
        _ body: [String: Any],
        surfaceView: Ghostty.SurfaceView,
        timeout: TimeInterval
    ) -> [String: Any]? {
        let path = socketPath(for: surfaceView)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        if let until = mutedUntil[path], until > Date() { return nil }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // Refused: a socket file left behind by a claude-focus that's gone.
        guard connected == 0 else { return nil }

        guard var payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        payload.append(0x0A)
        var offset = 0
        while offset < payload.count {
            let n = payload.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress! + offset, payload.count - offset, 0)
            }
            guard n > 0 else {
                mute(path)
                return nil
            }
            offset += n
        }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while reply.last != 0x0A {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else {
                if n < 0 { mute(path) }  // timed out: listening but not answering
                return nil
            }
            reply.append(contentsOf: buffer[0..<n])
        }
        return (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
    }

    private static func mute(_ path: String) {
        mutedUntil[path] = Date().addingTimeInterval(3)
    }
}
