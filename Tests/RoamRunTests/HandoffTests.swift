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
