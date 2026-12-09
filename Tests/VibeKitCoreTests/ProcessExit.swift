import Foundation
import Testing

extension Process {
    /// Returns once the process has exited, and fails the test if it has not after `seconds`.
    ///
    /// Async tests use this, not `waitUntilExit()`. That call has been seen never to return when the test suspended
    /// between `run()` and the wait: the process was gone and `isRunning` was false, but the wait stayed in its run
    /// loop. A time limit cannot stop a blocked thread, so the whole test run hangs.
    func exited(within seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<Int(seconds * 50) where isRunning { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!isRunning, "the process was still running after \(seconds) seconds", sourceLocation: sourceLocation)
    }
}
