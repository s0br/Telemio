import Darwin
import Foundation

/// Only used with the direct child launched for one conversion. The decoder may
/// catch TERM during startup. Never let that keep a cancelled session alive.
enum ConversionProcess {
    enum Failure: Error { case stalled }

    static func stop(_ child: Process, graceMS: Int = 350) {
        guard child.isRunning else { return }
        let pid = child.processIdentifier
        guard pid > 1 else { return }
        child.terminate()
        let end = ContinuousClock.now.advanced(by: .milliseconds(graceMS))
        while child.isRunning, ContinuousClock.now < end { usleep(10_000) }
        if child.isRunning && child.processIdentifier == pid {
            _ = Darwin.kill(pid, SIGKILL)
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while child.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
        }
    }

    static func wait(_ child: Process, output: URL, stall: Duration = .seconds(300)) async throws {
        var lastSize = 0
        let hardLimit = ContinuousClock.now.advanced(by: .seconds(86400))
        var expires = ContinuousClock.now.advanced(by: stall)
        do {
            while child.isRunning {
                try Task.checkCancellation()
                if let attributes = try? FileManager.default.attributesOfItem(atPath: output.path), let size = attributes[.size] as? Int, size > lastSize {
                    lastSize = size
                    expires = ContinuousClock.now.advanced(by: stall)
                }
                guard ContinuousClock.now < expires && ContinuousClock.now < hardLimit else { throw Failure.stalled }
                try await Task.sleep(for: .milliseconds(65))
            }
            try Task.checkCancellation()
        } catch {
            stop(child)
            throw error
        }
    }

    static func finishPipe(_ child: Process, timeout: Duration = .seconds(10)) throws {
        let end = ContinuousClock.now.advanced(by: timeout)
        do {
            while child.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < end else { throw Failure.stalled }
                usleep(10_000)
            }
            try Task.checkCancellation()
        } catch {
            stop(child)
            throw error
        }
    }
}
