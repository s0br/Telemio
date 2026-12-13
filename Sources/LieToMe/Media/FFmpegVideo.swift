import CoreVideo
import Darwin
import Foundation
import ImageIO

/// Software fallback for local movie files. Tee produces a framecrc packet line
/// immediately before its BGRA frame. Both outputs come from the same encoded
/// packet, preserving presentation timestamps through B frames, edits and VFR.
/// Never reconstruct time from a frame index. Neither pipe writes media to disk.
enum FFmpegVideo {
    enum Failure: String, LocalizedError {
        case unavailable = "This video needs a local decoder. Install FFmpeg or convert the movie to a supported format."
        case decode = "The local decoder could not read the video."
        case timestamp = "The local decoder returned invalid frame timing or dimensions."
        case stalled = "The local video decoder stopped responding."
        var errorDescription: String? { rawValue }
    }

    struct Header {
        private(set) var width = 0
        private(set) var height = 0
        private var tick = 0.0

        mutating func parse(_ line: String) throws -> Double? {
            if line.hasPrefix("#tb 0: ") {
                let parts = line.dropFirst(7).split(separator: "/")
                guard parts.count == 2, let n = Int32(parts[0]), let d = Int32(parts[1]),
                      n > 0, d > 0 else { throw Failure.timestamp }
                tick = Double(n) / Double(d)
            } else if line.hasPrefix("#dimensions 0: ") {
                let parts = line.dropFirst(15).split(separator: "x")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
                      (1...8192).contains(w), (1...8192).contains(h), w * h <= 36_000_000
                else { throw Failure.timestamp }
                width = w
                height = h
            } else if !line.hasPrefix("#") {
                let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count >= 6, fields[0] == "0", width > 0, height > 0, tick > 0,
                      let pts = Int64(fields[2]), Int(fields[4]) == width * height * 4
                else { throw Failure.timestamp }
                return Double(pts) * tick
            }
            return nil
        }
    }

    static func decode(_ url: URL, executable: URL? = FFmpegAudio.installed,
                       consume: (CVPixelBuffer, Double) throws -> Void) throws {
        try Task.checkCancellation()
        guard url.isFileURL, ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let executable, executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path)
        else { throw Failure.unavailable }

        let pixels = Pipe(), metadata = Pipe()
        let process = Process()
        process.executableURL = executable
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pixels
        process.standardError = metadata
        process.arguments = [
            "-nostdin", "-v", "quiet", "-xerror", "-protocol_whitelist", "file", "-f", "mov",
            "-copyts", "-noautorotate", "-i", url.path, "-map", "0:v:0", "-an", "-sn", "-dn",
            "-map_metadata", "-1", "-map_chapters", "-1", "-c:v", "rawvideo", "-pix_fmt", "bgra",
            "-fps_mode", "passthrough", "-threads:v", "1", "-enc_time_base", "demux", "-f", "tee",
            "[f=framecrc:flush_packets=1]pipe:2|[f=rawvideo:flush_packets=1]pipe:1"
        ]
        try process.run()
        defer {
            try? pixels.fileHandleForReading.close()
            try? metadata.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let videoFD = pixels.fileHandleForReading.fileDescriptor
        let timingFD = metadata.fileHandleForReading.fileDescriptor
        var header = Header()
        var line = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var delivered = false
        while true {
            let count = try chunk.withUnsafeMutableBytes { try readSome(timingFD, into: $0) }
            if count == 0 { break }
            for byte in chunk.prefix(count) {
                if byte != 10 {
                    guard line.count < 4096 else { throw Failure.timestamp }
                    line.append(byte)
                    continue
                }
                let instant = try header.parse(String(decoding: line, as: UTF8.self))
                line.removeAll(keepingCapacity: true)
                guard let instant else { continue }
                try autoreleasepool {
                    let frame = try readFrame(videoFD, width: header.width, height: header.height)
                    try Task.checkCancellation()
                    try consume(frame, instant)
                    delivered = true
                }
            }
        }
        try Task.checkCancellation()
        process.waitUntilExit()
        guard process.terminationStatus == 0, line.isEmpty, delivered else { throw Failure.decode }
    }

    private static func readFrame(_ fd: Int32, width: Int, height: Int) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess,
              let image, CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw Failure.decode }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { throw Failure.decode }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let rows = stride == width * 4 ? 1 : height
        for row in 0..<rows {
            var start = base.advanced(by: row * stride)
            var left = width * 4 * height / rows
            while left > 0 {
                let count = try readSome(fd, into: UnsafeMutableRawBufferPointer(start: start, count: left))
                guard count > 0 else { throw Failure.decode }
                start = start.advanced(by: count)
                left -= count
            }
        }
        return image
    }

    private static func readSome(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let result = poll(&event, 1, 150)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0 else { throw Failure.decode }
            let count = Darwin.read(fd, buffer.baseAddress, buffer.count)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw Failure.decode }
            return count
        }
        throw Failure.stalled
    }
}
