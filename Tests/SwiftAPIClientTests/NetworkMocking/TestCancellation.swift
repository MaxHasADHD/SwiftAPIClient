//
//  TestCancellation.swift
//  SwiftAPIClient
//

extension Task where Failure == any Error {
    /// Runs `operation`, cancelling this task if the test is cancelled meanwhile, so a task
    /// that never ends is stopped by the test's time limit too.
    func cancellingWithTest<Result>(during operation: () async throws -> Result) async throws -> Result {
        try await withTaskCancellationHandler {
            try await operation()
        } onCancel: {
            cancel()
        }
    }

    /// Awaits the task's value, cancelling the task if the test is cancelled first.
    func valueCancellingWithTest() async throws -> Success {
        try await cancellingWithTest { try await value }
    }
}
