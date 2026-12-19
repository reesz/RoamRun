import Foundation
import Testing
@testable import RoamRun

@Test func handoffParsesOnlyItsOwnEvents() throws {
    let line = #"@handoff {"phase":"ready","checked":120,"links":1,"deadline":410,"packets":22}"#
    let event = try #require(HandoffEvent.parse(line))
    #expect(event.phase == .ready)
    #expect(event.packets == 22)
    #expect(event.remaining(at: Date(timeIntervalSince1970: 123)) == "4:47")
    #expect(event.remaining(at: Date(timeIntervalSince1970: 411)) == "0:00")
    #expect(HandoffEvent.parse("RoamRun: Ready for Xcode") == nil)
    #expect(HandoffEvent.parse("@handoff {bad}") == nil)
}

@Test func handoffWaitsForLiveTrafficAndRecentDeviceCheck() {
    let now = Date(timeIntervalSince1970: 150)
    var event = HandoffEvent(phase: .ready, deadline: 180, checked: 145, links: 0)
    #expect(event.display(at: now).phase == .bridging)
    event.links = 1
    #expect(event.display(at: now).phase == .ready)
    event.checked = 125
    #expect(event.display(at: now).phase == .bridging)
    event.phase = .holding
    #expect(event.display(at: now).phase == .retrying)
    event.checked = 148
    #expect(event.display(at: now).phase == .holding)
    event.deadline = 148
    #expect(event.display(at: now).phase == .retrying)
}

@Test func handoffShowsPathProgressWithoutGivingTheSwitchSignal() throws {
    let update = try #require(HandoffEvent
        .parse(#"@handoff {"phase":"checking","message":"Waiting for the local path"}"#))
    #expect(update.instruction == "Waiting for the local path")
    #expect(update.display(at: .now).phase == .checking)
}

@Test func preflightSuccessIsDistinctFromALiveHandoff() throws {
    let update = try #require(HandoffEvent.parse(#"@handoff {"phase":"checked"}"#))
    #expect(update.display(at: .now).phase != .ready)
    #expect(update.checked == nil)
    #expect(update.links == nil)
}

@MainActor
@Test func handoffDrainsOnlySafeDiagnosticsIntoTheSelectedDeviceLog() async throws {
    let pipe = Pipe(), store = LogStore(), device = UUID()
    let output = """
    /private/path: a traceback that must not appear
    @handoff-log Path sample 1: endpoint missing, neighbors 3 IPv4 / 4 IPv6, no match
    @handoff-log Path sample 2: endpoint private IPv4, neighbors 4 IPv4 / 4 IPv6, matched
    @handoff-log Verified the selected phone through Bonjour and Xcode
    @handoff-log Verified the selected phone through Bonjour and Xcode 192.0.2.1
    @handoff-log Path sample 3: endpoint 192.0.2.1, neighbors 4 IPv4 / 4 IPv6, matched
    @handoff-log Tailscale failed (TimeoutExpired)
    @handoff {"phase":"ready"}
    """
    try pipe.fileHandleForWriting.write(contentsOf: Data(output.utf8))
    try pipe.fileHandleForWriting.close()
    await CellularHandoff.readDiagnostics(pipe.fileHandleForReading, log: store, device: device)
    #expect(store.lines.count == 4)
    #expect(store.appended[device] == 4)
    #expect(store.lines.allSatisfy {
        $0.device == device && !$0.text.contains("192.0.2.1") && !$0.text.contains("private/path")
    })
    #expect(store.lines.last?.text.contains("TimeoutExpired") == true)
}

@MainActor
@Test func handoffRequiresAnIdentifiedLocalDeviceAndOneSession() {
    #expect(CellularHandoff.reason(for: .local, known: true, enabled: true, inUse: false) == nil)
    #expect(CellularHandoff.reason(for: .local, known: false, enabled: true, inUse: false) != nil)
    #expect(CellularHandoff.reason(for: .local, known: true, enabled: false, inUse: false) != nil)
    #expect(CellularHandoff.reason(for: .local, known: true, enabled: true, inUse: true) != nil)
    for status in BridgeStatus.allCases where status != .local {
        #expect(CellularHandoff.reason(for: status, known: true, enabled: true, inUse: false) != nil)
    }
}
