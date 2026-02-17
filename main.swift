#!/usr/bin/env swift

import Foundation
import Glibc

// ======================================================
// MARK: - Args
// ======================================================

struct Args {
    var macIP: String = "192.168.0.93"
    var videoPort: Int = 55100
    var statusPort: Int = 55101
    var device: String = "/dev/video0"
    var fps: Int = 30
    var size: String = "320x240"
    var inputFormat: String = "yuyv422"
}

func parseArgs() -> Args {
    var a = Args()
    var i = 1

    while i < CommandLine.arguments.count {
        let key = CommandLine.arguments[i]
        let next = (i + 1 < CommandLine.arguments.count) ? CommandLine.arguments[i + 1] : nil

        switch key {
        case "--mac-ip":
            if let v = next { a.macIP = v; i += 1 }

        case "--video-port":
            if let v = next, let p = Int(v) { a.videoPort = p; i += 1 }

        case "--status-port":
            if let v = next, let p = Int(v) { a.statusPort = p; i += 1 }

        case "--device":
            if let v = next { a.device = v; i += 1 }

        case "--fps":
            if let v = next, let n = Int(v) { a.fps = n; i += 1 }

        case "--size":
            if let v = next { a.size = v; i += 1 }

        case "--input-format":
            if let v = next { a.inputFormat = v; i += 1 }

        default:
            break
        }

        i += 1
    }

    return a
}

// ======================================================
// MARK: - Helpers
// ======================================================

@discardableResult
func shell(_ cmd: String) -> (Int32, String, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["bash", "-lc", cmd]

    let out = Pipe()
    let err = Pipe()
    p.standardOutput = out
    p.standardError = err

    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        return (127, "", "failed to execute: \(error)")
    }

    let so = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let se = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (p.terminationStatus, so, se)
}

func now() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date())
}

func log(_ s: String) {
    print("### [\(now())] \(s)")
    fflush(stdout)
}

func esc(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "")
}

// ======================================================
// MARK: - UDP sender (native socket)
// ======================================================

func sendStatus(macIP: String, port: Int, state: String, detail: String, frames: Int) {
    let json = """
    {"type":"status","state":"\(esc(state))","detail":"\(esc(detail))","frames":\(frames),"ts":\(Int(Date().timeIntervalSince1970))}
    """
    let data = Array(json.utf8)

    let sock = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
    if sock < 0 { return }
    defer { _ = close(sock) }

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)

    let ipResult = macIP.withCString { cs in
        inet_pton(AF_INET, cs, &addr.sin_addr)
    }
    if ipResult != 1 { return }

    data.withUnsafeBytes { ptr in
        guard let base = ptr.baseAddress else { return }
        withUnsafePointer(to: &addr) { ap in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                _ = sendto(sock, base, data.count, 0, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

// ======================================================
// MARK: - Stop flag
// ======================================================

final class StopFlag {
    static let shared = StopFlag()
    private let q = DispatchQueue(label: "stop-flag")
    private var _stop = false

    var stop: Bool { q.sync { _stop } }
    func setStop() { q.sync { _stop = true } }
}

// ======================================================
// MARK: - Agent
// ======================================================

final class StreamAgent {
    private let args: Args
    private let ffmpeg = Process()
    private let errPipe = Pipe()
    private let outPipe = Pipe()

    private var hbTimer: DispatchSourceTimer?
    private var running = false
    private var frames = 0
    private var lastFrameAt: Date?
    private var lastLogAt: Date = .distantPast

    init(args: Args) {
        self.args = args
    }

    func start() {
        log("stream_agent started")
        log("status target -> \(args.macIP):\(args.statusPort)")

        // sanity checks
        if shell("command -v ffmpeg >/dev/null 2>&1").0 != 0 {
            let msg = "ffmpeg not found in PATH"
            log(msg)
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "failed", detail: msg, frames: frames)
            return
        }

        // quick busy check before opening ffmpeg
        let busy = shell("fuser \(args.device) 2>/dev/null || true")
        if !busy.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pids = busy.1.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = "device busy: \(args.device) is being used by PID(s): \(pids)"
            log(msg)
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "failed", detail: msg, frames: frames)
            return
        }

        let cmd = """
        ffmpeg -hide_banner -loglevel warning \
          -fflags nobuffer -flags low_delay \
          -f v4l2 -thread_queue_size 256 \
          -input_format \(args.inputFormat) -framerate \(args.fps) -video_size \(args.size) -i \(args.device) \
          -an -c:v mjpeg -q:v 7 -pix_fmt yuvj422p \
          -flush_packets 1 -f mjpeg \
          "tcp://\(args.macIP):\(args.videoPort)?tcp_nodelay=1"
        """

        log("ffmpeg cmd: \(cmd)")
        sendStatus(macIP: args.macIP, port: args.statusPort, state: "starting", detail: "starting ffmpeg", frames: frames)

        ffmpeg.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        ffmpeg.arguments = ["bash", "-lc", cmd]
        ffmpeg.standardError = errPipe
        ffmpeg.standardOutput = outPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            guard let self else { return }
            let data = fh.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            self.consumeFFmpegLog(s)
        }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            guard let self else { return }
            let data = fh.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            self.consumeFFmpegLog(s)
        }

        ffmpeg.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.running = false
            self.stopHeartbeat()

            let code = p.terminationStatus
            let detail = "ffmpeg exited code=\(code)"
            sendStatus(macIP: self.args.macIP, port: self.args.statusPort, state: "failed", detail: detail, frames: self.frames)
            log(detail)

            StopFlag.shared.setStop()
        }

        do {
            try ffmpeg.run()
            running = true
            startHeartbeat()
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "loading", detail: "process started, waiting for frames", frames: frames)
        } catch {
            let detail = "failed to start ffmpeg: \(error.localizedDescription)"
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "failed", detail: detail, frames: frames)
            log(detail)
            return
        }

        signal(SIGINT) { _ in
            log("SIGINT received, shutting down...")
            StopFlag.shared.setStop()
        }

        signal(SIGTERM) { _ in
            log("SIGTERM received, shutting down...")
            StopFlag.shared.setStop()
        }

        while !StopFlag.shared.stop {
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.2))
        }

        cleanup()
    }

    private func consumeFFmpegLog(_ text: String) {
        let lc = text.lowercased()

        // frame/progress detection (warning loglevel may not print frame= continuously)
        if lc.contains("frame=") || lc.contains("video:") || lc.contains("stream #0:0") {
            let count = max(1, lc.components(separatedBy: "frame=").count - 1)
            frames += count
            lastFrameAt = Date()
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "streaming", detail: "receiving frames", frames: frames)
        }

        // relevant errors
        if lc.contains("device or resource busy") {
            sendStatus(macIP: args.macIP, port: args.statusPort, state: "failed", detail: "camera busy", frames: frames)
        } else if lc.contains("connection refused") || lc.contains("broken pipe") {
            sendStatus(
                macIP: args.macIP,
                port: args.statusPort,
                state: "failed",
                detail: text.trimmingCharacters(in: .whitespacesAndNewlines),
                frames: frames
            )
        } else if lc.contains("error") && !lc.contains("non monotonically increasing dts") {
            sendStatus(
                macIP: args.macIP,
                port: args.statusPort,
                state: "failed",
                detail: text.trimmingCharacters(in: .whitespacesAndNewlines),
                frames: frames
            )
        }

        // throttled logging
        if Date().timeIntervalSince(lastLogAt) > 1.0 {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { log(t) }
            lastLogAt = Date()
        }
    }

    private func startHeartbeat() {
        stopHeartbeat()

        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .background))
        t.schedule(deadline: .now() + 1, repeating: 1)

        t.setEventHandler { [weak self] in
            guard let self else { return }

            // if a recent frame exists, consider streaming
            let isStreamingRecent = self.lastFrameAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
            let state = isStreamingRecent ? "streaming" : "loading"
            let detail = isStreamingRecent ? "ok" : "waiting for frames"

            sendStatus(
                macIP: self.args.macIP,
                port: self.args.statusPort,
                state: state,
                detail: detail,
                frames: self.frames
            )
        }

        hbTimer = t
        t.resume()
    }

    private func stopHeartbeat() {
        hbTimer?.cancel()
        hbTimer = nil
    }

    private func cleanup() {
        errPipe.fileHandleForReading.readabilityHandler = nil
        outPipe.fileHandleForReading.readabilityHandler = nil

        if ffmpeg.isRunning {
            ffmpeg.terminate()
            usleep(250_000)

            if ffmpeg.isRunning {
                ffmpeg.interrupt()
                usleep(150_000)
            }

            if ffmpeg.isRunning {
                // Linux/Foundation: Process has no kill() API
                kill(pid_t(ffmpeg.processIdentifier), SIGKILL)
                usleep(100_000)
            }
        }

        stopHeartbeat()
        sendStatus(macIP: args.macIP, port: args.statusPort, state: "stopped", detail: "agent stopped", frames: frames)
        log("agent stopped")
    }
}

// ======================================================
// MARK: - Entry
// ======================================================

let args = parseArgs()
let agent = StreamAgent(args: args)
agent.start()