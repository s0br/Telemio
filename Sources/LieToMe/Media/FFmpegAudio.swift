import Foundation

/// Some AVFoundation installations can read a movie but not decode its
/// compressed audio. Keep the container timestamps and use the PCM path.
enum FFmpegAudio {
    static var installed: URL? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    static func decode(_ input: URL, executable: URL? = installed,
                       consume: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard input.isFileURL, ["mp4", "mov", "m4v"].contains(input.pathExtension.lowercased()),
              let executable, executable.isFileURL, fm.isExecutableFile(atPath: executable.path),
              (try? input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw AudioReader.Failure.unsupported }

        let directory = fm.temporaryDirectory.appendingPathComponent("LieToMe-PCM-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let output = directory.appendingPathComponent("audio.mov")
        let decoder = Process()
        decoder.executableURL = executable
        decoder.environment = ["PATH": "/usr/bin:/bin"]
        decoder.currentDirectoryURL = directory
        decoder.standardInput = FileHandle.nullDevice
        decoder.standardOutput = FileHandle.nullDevice
        decoder.standardError = FileHandle.nullDevice
        decoder.arguments = [
            "-nostdin", "-n", "-loglevel", "error", "-protocol_whitelist", "file", "-f", "mov",
            "-copyts", "-i", input.path, "-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1",
            "-map_chapters", "-1", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "mov", output.path
        ]
        try decoder.run()
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(600))
            while decoder.isRunning {
                guard ContinuousClock.now < deadline else { throw AudioReader.Failure.unsupported }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if decoder.isRunning { decoder.terminate() }
            decoder.waitUntilExit()
            throw error
        }
        try Task.checkCancellation()
        guard decoder.terminationStatus == 0 else { throw AudioReader.Failure.unsupported }
        try await consume(output)
    }
}
