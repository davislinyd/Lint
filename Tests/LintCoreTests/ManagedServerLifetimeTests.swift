import XCTest
@testable import LintCore

@MainActor
final class ManagedServerLifetimeTests: XCTestCase {
    func testStopWithoutAPIDStillInvalidatesASuspendedStart() throws {
        let lifetime = ManagedServerLifetime()
        let token = lifetime.generation
        lifetime.requestStop()
        XCTAssertThrowsError(try lifetime.check(token)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertNil(lifetime.process)
        XCTAssertFalse(lifetime.isStopping)
    }

    func testAnOwnedProcessReceivesNormalTermination() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let lifetime = ManagedServerLifetime()
        lifetime.adopt(process)
        lifetime.requestStop()
        let stopped = try await lifetime.waitForStop()
        XCTAssertTrue(stopped)
        XCTAssertNil(lifetime.process)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM)
    }

    private func processIgnoringTerm() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; printf r; sleep 1"]
        let ready = Pipe()
        process.standardOutput = ready
        try process.run()
        _ = try ready.fileHandleForReading.read(upToCount: 1)
        return process
    }

    func testTimeoutKeepsOwnershipAndNeverForceKills() async throws {
        let process = try processIgnoringTerm()
        let lifetime = ManagedServerLifetime()
        lifetime.adopt(process)
        lifetime.requestStop()
        let stopped = try await lifetime.waitForStop(timeout: .milliseconds(20))
        XCTAssertFalse(stopped)
        XCTAssertTrue(lifetime.process === process)
        XCTAssertTrue(lifetime.isStopping)
        let eventuallyStopped = try await lifetime.waitForStop(timeout: .seconds(3))
        XCTAssertTrue(eventuallyStopped)
        XCTAssertNil(lifetime.process)
        XCTAssertEqual(process.terminationStatus, 0, "the TERM-ignoring fixture exited naturally, never by SIGKILL")
    }

    func testCancellingAWaitDoesNotLoseTheStoppingProcess() async throws {
        let process = try processIgnoringTerm()
        let lifetime = ManagedServerLifetime()
        lifetime.adopt(process)
        lifetime.requestStop()
        let wait = Task { try await lifetime.waitForStop() }
        wait.cancel()
        do { _ = try await wait.value; XCTFail("expected cancellation") } catch is CancellationError {} catch { throw error }
        XCTAssertTrue(lifetime.process === process)
        let stopped = try await lifetime.waitForStop(timeout: .seconds(3))
        XCTAssertTrue(stopped)
    }

    func testStoppingStatusDoesNotBecomeRunningDuringTeardown() {
        XCTAssertEqual(LocalServerStatus.stopping.refreshed(healthy: true, managedProcessRunning: true, pid: 123, managedByLint: true), .stopping)
        XCTAssertEqual(LocalServerStatus.stopping.refreshed(healthy: true, managedProcessRunning: false, pid: 123, managedByLint: true), .stopped)
        XCTAssertEqual(LocalModelActivity.resolve(serverStatus: .stopping, sleep: .awake, isRestarting: false), .stopping)
    }

    func testOnlyLocalAndAutomaticSourcesMayStartTheManagedServer() {
        XCTAssertEqual(Set(ProviderKind.allCases.filter(\.mayUseManagedLocalServer)), [.localLlama, .automatic])
    }
}
