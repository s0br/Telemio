import Foundation

/// Some AVFoundation installations can read a movie but not decode its
/// compressed audio. Keep the container timestamps and use the PCM path.
enum FFmpegAudio {
    static var installed: URL? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    static func decode(_ input: URL, trackID: Int32? = nil, executable: URL? = installed,
                       consume: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard input.isFileURL, ["mp4", "mov", "m4v"].contains(input.pathExtension.lowercased()),
              let executable, executable.isFileURL, fm.isExecutableFile(atPath: executable.path),
              (try? input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw AudioReader.Failure.unsupported }

        let workspace = try PrivateWorkspace(.pcm)
        defer { workspace.finish() }
        let directory = workspace.directory
        let output = workspace.file
        let decoder = Process()
        decoder.executableURL = executable
        decoder.environment = ["PATH": "/usr/bin:/bin"]
        decoder.currentDirectoryURL = directory
        decoder.standardInput = FileHandle.nullDevice
        decoder.standardOutput = FileHandle.nullDevice
        decoder.standardError = FileHandle.nullDevice
        // For MOV/MP4 the container track ID is shared by AVFoundation and
        // FFmpeg. Audio ordinals can differ when a stream was hidden or skipped.
        let mapping = trackID.map { "0:i:\($0)" } ?? "0:a:0"
        decoder.arguments = [
            "-nostdin", "-n", "-loglevel", "error", "-protocol_whitelist", "file", "-f", "mov",
            "-copyts", "-i", input.path, "-map", mapping, "-vn", "-sn", "-dn", "-map_metadata", "-1",
            "-map_chapters", "-1", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "mov", output.path
        ]
        try decoder.run()
        do { try await ConversionProcess.wait(decoder, output: output) }
        catch ConversionProcess.Failure.stalled { throw AudioReader.Failure.unsupported }
        try Task.checkCancellation()
        guard decoder.terminationStatus == 0 else { throw AudioReader.Failure.unsupported }
        try await consume(output)
    }
}
