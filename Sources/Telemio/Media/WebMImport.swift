import Darwin
import Foundation

/// Explicit conversion into a new, user-selected local MP4. The original is
/// read-only. Staging beside the destination permits an atomic no-clobber move.
enum WebMImport {
    enum Failure: String, LocalizedError {
        case input = "Select a readable WebM recording on this Mac."
        case destination = "Choose a writable folder and a new MP4 filename."
        case exists = "A file already exists at that location. Choose a new MP4 filename."
        case unavailable = "WebM import requires local FFmpeg in /opt/homebrew/bin or /usr/local/bin."
        case conversion = "Could not convert this WebM. Check free space and FFmpeg support for the source, H.264 and AAC."

        var errorDescription: String? { rawValue }
    }

    static func convert(_ input: URL, to output: URL) async throws {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await transcode(input, output)
        }
        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func local(_ url: URL, type: String) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return url.isFileURL && (host.isEmpty || host == "localhost") &&
            url.pathExtension.lowercased() == type && url.path.hasPrefix("/") &&
            !url.path.utf8.contains(0) && !url.hasDirectoryPath
    }

    private static func transcode(_ input: URL, _ output: URL) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard local(input, type: "webm"),
              (try? input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              fm.isReadableFile(atPath: input.path) else { throw Failure.input }
        guard local(output, type: "mp4") else { throw Failure.destination }
        guard !fm.fileExists(atPath: output.path) else { throw Failure.exists }
        guard let ffmpeg = FFmpegAudio.installed else { throw Failure.unavailable }
        let parent = output.deletingLastPathComponent()
        let stamp = try SourceIdentity.Stamp(input)
        PrivateWorkspace.sweep(in: parent)
        let workspace: PrivateWorkspace
        do { workspace = try PrivateWorkspace(.conversion, in: parent) }
        catch { throw Failure.destination }
        defer { workspace.finish() }
        let partial = workspace.file
        let encoder = Process()
        encoder.executableURL = ffmpeg
        encoder.currentDirectoryURL = workspace.directory
        encoder.environment = ["PATH": "/usr/bin:/bin"]
        encoder.standardInput = FileHandle.nullDevice
        encoder.standardOutput = FileHandle.nullDevice
        encoder.standardError = FileHandle.nullDevice
        // The Matroska demuxer reads WebM. Do not autodetect playlists. Keep
        // native timestamps and avoid a shortened final sample on VFR input
        // from decoding-time reordering. Pad odd dimensions for 4:2:0 video.
        encoder.arguments = [
            "-nostdin", "-n", "-loglevel", "error", "-xerror", "-abort_on", "empty_output_stream",
            "-protocol_whitelist", "file", "-f", "matroska", "-copyts", "-i", input.path,
            "-map", "0:v:0", "-map", "0:a?", "-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1",
            "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2", "-pix_fmt", "yuv420p",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "19", "-bf", "0",
            "-enc_time_base:v", "demux", "-fps_mode:v", "passthrough",
            "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", "-f", "mp4", partial.path
        ]
        try Task.checkCancellation()
        do { try encoder.run() } catch { throw Failure.unavailable }
        do { try await ConversionProcess.wait(encoder, output: partial) }
        catch ConversionProcess.Failure.stalled { throw Failure.conversion }
        try Task.checkCancellation()
        guard encoder.terminationStatus == 0 else { throw Failure.conversion }
        try publish(partial, from: input, stamp: stamp, to: output)
    }

    /// Publish only a complete, durable, still-owned private output. A late
    /// cancellation or unwritable volume leaves the destination untouched.
    static func publish(_ partial: URL, from input: URL, stamp: SourceIdentity.Stamp, to output: URL) throws {
        try Task.checkCancellation()
        guard local(input, type: "webm"), local(output, type: "mp4"), local(partial, type: "mp4") else {
            throw Failure.destination
        }
        let fd = open(partial.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.conversion }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_uid == geteuid(), info.st_nlink == 1, fchmod(fd, 0o600) == 0,
              fsync(fd) == 0, try SourceIdentity.Stamp(descriptor: fd) == SourceIdentity.Stamp(partial)
        else { throw Failure.conversion }
        try Task.checkCancellation()
        guard (try? SourceIdentity.Stamp(input)) == stamp else { throw SourceIdentity.Failure.changed }
        // Also reject a path that appeared *during* conversion, including a
        // dangling symbolic link. Never delete or truncate the destination.
        guard renamex_np(partial.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Failure.exists : Failure.destination
        }
    }
}
