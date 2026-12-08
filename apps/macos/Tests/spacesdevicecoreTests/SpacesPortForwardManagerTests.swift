import Foundation
import Testing

@testable import spacesdevicecore

@MainActor @Suite struct SpacesPortForwardManagerTests {
    private final class FakeForwarder: SpacesPortForwarding, @unchecked Sendable {
        let localPort: Int
        let startError: SpacesLoopbackPortForwarderError?
        private let lock = NSLock()
        private var stopped = false
        init(localPort: Int, startError: SpacesLoopbackPortForwarderError?) {
            self.localPort = localPort
            self.startError = startError
        }
        var activeConnectionCount: Int { 0 }
        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }
        var startDelay: Duration = .zero
        func start() async throws {
            if startDelay > .zero { try? await Task.sleep(for: startDelay) }
            if let startError { throw startError }
        }
        func stop() {
            lock.lock()
            stopped = true
            lock.unlock()
        }
    }

    /// Records what the manager built and lets a test choose which local ports are taken by other processes.
    private final class Harness: @unchecked Sendable {
        let lock = NSLock()
        var built: [FakeForwarder] = []
        var busyLocalPorts: Set<Int> = []
        var listening: [String: [Int]] = ["devbox": [3000, 4321, 9000], "mini": [4321]]
        var listCalls = 0
        var holderDescription: String?
        var listingDelay: Duration = .zero
        var startDelay: Duration = .zero

        @MainActor func manager() -> SpacesPortForwardManager {
            SpacesPortForwardManager(
                listListeningPorts: { [self] deviceID in
                    let delay = lock.withLock { listingDelay }
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    return lock.withLock {
                        listCalls += 1
                        return (listening[deviceID] ?? []).map { SpacesDeviceListeningPort(port: $0, processID: 1, processName: "node") }
                    }
                },
                makeForwarder: { [self] _, localPort, _ in
                    lock.withLock {
                        let busy = busyLocalPorts.contains(localPort)
                        let forwarder = FakeForwarder(localPort: localPort, startError: busy ? .localPortInUse(localPort) : nil)
                        forwarder.startDelay = startDelay
                        built.append(forwarder)
                        return forwarder
                    }
                }, isLocalPortFree: { [self] port in lock.withLock { !busyLocalPorts.contains(port) } },
                describeLocalProcess: { [self] _ in lock.withLock { holderDescription } })
        }
    }

    private let devbox = SpacesPortForwardKey(deviceID: "devbox", remotePort: 4321)

    @Test func forwardsToTheSameLocalPort() async {
        let harness = Harness()
        let manager = harness.manager()
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        #expect(outcome == .forwarded(SpacesPortForward(key: devbox, deviceName: "devbox", localPort: 4321)))
        #expect(manager.forwards.map(\.localPort) == [4321])
    }

    @Test func aSecondRequestReusesTheForwardWithoutDialingOrListing() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        guard case .forwarded(let forward) = outcome else {
            Issue.record("expected a forward")
            return
        }
        #expect(forward.localPort == 4321)
        #expect(harness.built.count == 1)
        #expect(harness.listCalls == 1)
    }

    @Test func aPortNothingListensOnIsReportedAndNotForwarded() async {
        let harness = Harness()
        let manager = harness.manager()
        let outcome = await manager.forward(key: SpacesPortForwardKey(deviceID: "devbox", remotePort: 7777), deviceName: "devbox")
        #expect(outcome == .nothingListening(deviceName: "devbox", remotePort: 7777))
        #expect(
            SpacesPortForwardOutcome.nothingListeningMessage(deviceName: "devbox", remotePort: 7777) == "Nothing is listening on port 7777 on devbox."
        )
        #expect(manager.forwards.isEmpty)
        #expect(harness.built.isEmpty)
    }

    @Test func aProcessHoldingTheLocalPortIsNamedAndTheNextFreePortSuggested() async {
        let harness = Harness()
        harness.busyLocalPorts = [4321]
        harness.holderDescription = "node (spaces / main / web)"
        let manager = harness.manager()
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        guard case .localPortInUse(let clash) = outcome else {
            Issue.record("expected a clash")
            return
        }
        #expect(clash.holder == .process("node (spaces / main / web)"))
        #expect(clash.suggestedLocalPort == 4322)
        #expect(
            clash.message(thisDevice: "this Mac")
                == "Port 4321 is already in use on this Mac by node (spaces / main / web), so devbox's 4321 can't open here.")
        #expect(manager.forwards.isEmpty)
    }

    @Test func theSuggestedPortSkipsPortsOtherForwardsAndProcessesHold() async {
        let harness = Harness()
        harness.busyLocalPorts = [4321, 4322]
        let manager = harness.manager()
        _ = await manager.forward(key: SpacesPortForwardKey(deviceID: "devbox", remotePort: 3000), deviceName: "devbox", localPort: 4323)
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        guard case .localPortInUse(let clash) = outcome else {
            Issue.record("expected a clash")
            return
        }
        #expect(clash.suggestedLocalPort == 4324)
    }

    @Test func aPortHeldByAnotherForwardNamesThatForward() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: SpacesPortForwardKey(deviceID: "mini", remotePort: 4321), deviceName: "Mac mini")
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        guard case .localPortInUse(let clash) = outcome else {
            Issue.record("expected a clash")
            return
        }
        #expect(clash.holder == .forward(deviceName: "Mac mini", remotePort: 4321))
        #expect(
            clash.message(thisDevice: "this iPhone") == "Port 4321 on this iPhone already shows Mac mini's 4321, so devbox's 4321 can't open here.")
        #expect(clash.suggestedLocalPort == 4322)
    }

    @Test func choosingAnotherPortRewritesOpenedURLs() async {
        let harness = Harness()
        harness.busyLocalPorts = [4321]
        let manager = harness.manager()
        let outcome = await manager.forward(key: devbox, deviceName: "devbox", localPort: 4322)
        guard case .forwarded(let forward) = outcome else {
            Issue.record("expected a forward")
            return
        }
        #expect(forward.isMoved)
        #expect(forward.rewritten(URL(string: "http://localhost:4321/docs?a=1#top")!).absoluteString == "http://localhost:4322/docs?a=1#top")
    }

    @Test func aSamePortForwardLeavesURLsUnchanged() async {
        let forward = SpacesPortForward(key: devbox, deviceName: "devbox", localPort: 4321)
        let url = URL(string: "http://localhost:4321/docs")!
        #expect(forward.rewritten(url) == url)
    }

    @Test func movingAForwardKeepsTheOldOneUntilTheNewPortBinds() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        harness.busyLocalPorts = [5000]
        let blocked = await manager.forward(key: devbox, deviceName: "devbox", localPort: 5000)
        guard case .localPortInUse = blocked else {
            Issue.record("expected a clash")
            return
        }
        #expect(manager.forwards.map(\.localPort) == [4321])
        #expect(harness.built.first?.isStopped == false)

        harness.busyLocalPorts = []
        _ = await manager.forward(key: devbox, deviceName: "devbox", localPort: 5000)
        #expect(manager.forwards.map(\.localPort) == [5000])
        #expect(harness.built.first?.isStopped == true)
    }

    @Test func stopClosesTheForwardAndTheNextRequestCreatesAFreshOne() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        manager.stop(devbox)
        #expect(manager.forwards.isEmpty)
        #expect(harness.built[0].isStopped)
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        #expect(harness.built.count == 2)
    }

    @Test func stopAllClosesEveryForward() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        _ = await manager.forward(key: SpacesPortForwardKey(deviceID: "devbox", remotePort: 3000), deviceName: "devbox")
        manager.stopAll()
        #expect(manager.forwards.isEmpty)
        #expect(harness.built.allSatisfy { $0.isStopped })
    }

    @Test func aListenerWithoutAnInspectableProcessCountsAsListening() async {
        let built = LockedValue<[FakeForwarder]>([])
        let manager = SpacesPortForwardManager(
            listListeningPorts: { _ in [SpacesDeviceListeningPort(port: 4321, processID: nil, processName: nil)] },
            makeForwarder: { _, localPort, _ in
                let forwarder = FakeForwarder(localPort: localPort, startError: nil)
                built.mutate { $0.append(forwarder) }
                return forwarder
            })
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        if case .forwarded = outcome {} else { Issue.record("an unattributed listener must be forwarded, got \(outcome)") }
    }

    @Test func stopAllDuringACreationLeavesNoForwardAndNoBoundPort() async throws {
        let harness = Harness()
        harness.lock.withLock { harness.listingDelay = .milliseconds(150) }
        let manager = harness.manager()
        let outcome = Task { await manager.forward(key: devbox, deviceName: "devbox") }
        try await Task.sleep(for: .milliseconds(30))

        manager.stopAll()
        let result = await outcome.value

        if case .forwarded = result { Issue.record("a creation stopped mid-flight must not register") }
        #expect(manager.forwards.isEmpty)
        #expect(harness.built.allSatisfy { $0.isStopped })
    }

    @Test func twoDevicesCreatingOnTheSamePortAtOnceYieldOneForwardAndOneClash() async throws {
        let harness = Harness()
        harness.lock.withLock { harness.startDelay = .milliseconds(100) }
        let manager = harness.manager()
        let mini = SpacesPortForwardKey(deviceID: "mini", remotePort: 4321)
        let first = Task { await manager.forward(key: devbox, deviceName: "devbox") }
        let second = Task { await manager.forward(key: mini, deviceName: "mini") }
        let outcomes = [await first.value, await second.value]

        let forwarded = outcomes.filter { if case .forwarded = $0 { true } else { false } }
        let clashes = outcomes.compactMap { outcome -> SpacesPortForwardClash? in if case .localPortInUse(let clash) = outcome { clash } else { nil }
        }
        #expect(forwarded.count == 1)
        #expect(clashes.count == 1)
        #expect(manager.forwards.count == 1)
        #expect(harness.built.count == 1)
        if let clash = clashes.first, case .forward(let name, let port) = clash.holder {
            #expect(port == 4321)
            #expect(["devbox", "mini"].contains(name))
            #expect(clash.suggestedLocalPort == 4322)
        } else {
            Issue.record("the loser should be told the pending forward holds the port")
        }
    }

    @Test func aDeviceStopDuringACreationLeavesNoForwardAndOtherDevicesAreUnaffected() async throws {
        let harness = Harness()
        harness.lock.withLock { harness.listingDelay = .milliseconds(150) }
        let manager = harness.manager()
        let mini = SpacesPortForwardKey(deviceID: "mini", remotePort: 4321)
        let stopped = Task { await manager.forward(key: devbox, deviceName: "devbox") }
        let kept = Task { await manager.forward(key: mini, deviceName: "mini") }
        try await Task.sleep(for: .milliseconds(30))

        manager.stopForwards(ofDevice: "devbox")
        let stoppedResult = await stopped.value
        let keptResult = await kept.value

        if case .forwarded = stoppedResult { Issue.record("a creation on a stopped device must not register") }
        #expect(manager.forwards.map(\.key) == [mini])
        if case .forwarded = keptResult {} else { Issue.record("the other device's creation should complete") }
    }

    @Test func aDisconnectedDeviceLosesItsForwardsAndOthersKeepTheirs() async {
        let harness = Harness()
        let manager = harness.manager()
        _ = await manager.forward(key: devbox, deviceName: "devbox")
        _ = await manager.forward(key: SpacesPortForwardKey(deviceID: "mini", remotePort: 4321), deviceName: "Mac mini", localPort: 4400)
        manager.stopForwards(exceptDevices: ["mini"])
        #expect(manager.forwards.map(\.key.deviceID) == ["mini"])
    }

    @Test func aFailedListingIsReportedWithoutForwarding() async {
        struct Unreachable: LocalizedError { var errorDescription: String? { "devbox is unreachable." } }
        let manager = SpacesPortForwardManager(
            listListeningPorts: { _ in throw Unreachable() }, makeForwarder: { _, port, _ in FakeForwarder(localPort: port, startError: nil) })
        let outcome = await manager.forward(key: devbox, deviceName: "devbox")
        #expect(outcome == .failed("devbox is unreachable."))
        #expect(manager.forwards.isEmpty)
    }
}
