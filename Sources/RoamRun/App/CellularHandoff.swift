import AppKit
import Combine
import Foundation

struct HandoffEvent: Codable, Equatable, Sendable {
    enum Phase: String, Codable {
        case checking, authorizing, bridging, ready, restoring, holding, retrying
        case stopping, disconnected, finished, failed
    }

    var phase: Phase
    var deadline: Double?
    var checked: Double?
    var packets: Int?
    var links: Int?
    var message: String?

    static func parse(_ line: String) -> Self? {
        guard line.hasPrefix("@handoff ") else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(line.dropFirst(9).utf8))
    }

    var caption: String {
        switch phase {
        case .checking: "Checking phone"
        case .authorizing: "Waiting for approval"
        case .bridging: "Preparing tunnel"
        case .ready: "Ready to switch"
        case .restoring: "Removing filter"
        case .holding: "Cellular active"
        case .retrying: "Checking Xcode"
        case .stopping: "Stopping"
        case .disconnected: "Connection lost"
        case .finished: "Session ended"
        case .failed: "Couldn’t start"
        }
    }

    var instruction: String {
        switch phase {
        case .checking: "Keep the phone unlocked and on this Wi-Fi while its local address is verified."
        case .authorizing: "Approve the temporary network filter in the macOS dialog."
        case .bridging: "Stay on Wi-Fi. Waiting for Xcode to respond through Tailscale."
        case .ready: "Turn off Wi-Fi on the phone now. Keep Tailscale on and the phone awake."
        case .restoring: "Xcode reached the phone on cellular. Removing the temporary filter."
        case .holding: "Xcode is connected over cellular. Keepalive uses mobile data."
        case .retrying: "Xcode missed a check. Keep the phone unlocked while RoamRun tries again."
        case .stopping: "Stopping checks and releasing the temporary filter."
        case .disconnected: "The tunnel closed. Rejoin Wi-Fi on the phone to start a new session."
        case .finished: "The timer ended. Rejoin this Wi-Fi to resume direct access."
        case .failed: message ?? "Check that the phone is awake, on this Wi-Fi and connected to Tailscale."
        }
    }

    func display(at now: Date) -> Self {
        guard phase == .ready || phase == .holding else { return self }
        guard let checked, now.timeIntervalSince1970 - checked <= 16,
              (links ?? 0) > 0, (deadline ?? 0) > now.timeIntervalSince1970
        else {
            var copy = self
            copy.phase = phase == .ready ? .bridging : .retrying
            copy.links = 0
            return copy
        }
        return self
    }

    func remaining(at now: Date) -> String {
        guard let deadline else { return "—" }
        let seconds = Int(max(0, deadline - now.timeIntervalSince1970).rounded(.up))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

@MainActor
final class CellularHandoff: ObservableObject {
    @Published private(set) var device: UUID?
    @Published private(set) var event: HandoffEvent?
    private var running: Process?

    var busy: Bool {
        running != nil
    }

    func active(_ id: UUID) -> Bool {
        busy && device == id
    }

    static func available(_ profile: DeviceProfile) -> Bool {
        profile.providerID == MeshProvider.tailscale.rawValue && profile.symbol == "iphone"
    }

    static func reason(for status: BridgeStatus, known: Bool, enabled: Bool, inUse: Bool) -> String? {
        if inUse {
            return "Another phone is using cellular handoff. Turn it off there first."
        }
        if status == .off {
            return "Start the bridge on this Wi-Fi first."
        }
        if !known {
            return "Pair this phone with Xcode so RoamRun can identify it."
        }
        if !enabled {
            return "Turn on Keep debugging on cellular in Settings → Network first."
        }
        if status == .ready {
            return "Already bridged. A local filter is unnecessary on this connection."
        }
        if status != .local {
            return "Unlock the phone and join this Mac’s Wi-Fi to prepare the handoff."
        }
        return nil
    }

    func reason(_ profile: DeviceProfile, status: BridgeStatus) -> String? {
        if active(profile.id) {
            return nil
        }
        return Self.reason(for: status, known: profile.udid?.isEmpty == false,
                           enabled: DeviceNetwork.keepOnCellular, inUse: busy)
    }

    func start(_ p: DeviceProfile, status: BridgeStatus, recentRoute: Bool = false) {
        guard !busy, Snapshot.fakeProfiles == nil, Self.available(p),
              reason(p, status: status) == nil else { return }
        device = p.id
        guard let url = Bundle.main.url(forResource: "deploy-ios-bridge", withExtension: nil) else {
            event = HandoffEvent(phase: .failed, message: "The handoff helper is missing from this build.")
            return
        }
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-IB", url.path, "on", p.displayName, "--bonjour", "--keepalive", "--ui-events",
                          "--profile-id", p.id.uuidString] + (recentRoute ? ["--recent-route"] : [])
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            event = HandoffEvent(
                phase: .failed,
                message: "Unable to run the handoff helper. Check Xcode command line tools."
            )
            return
        }
        running = task
        event = HandoffEvent(phase: .checking)
        Task.detached { [weak self] in
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    if let update = HandoffEvent.parse(line) {
                        await self?.receive(update, from: task)
                    }
                }
            } catch {
                if task.isRunning {
                    task.terminate()
                }
            }
            task.waitUntilExit()
            await self?.ended(task)
        }
    }

    private func receive(_ update: HandoffEvent, from task: Process) {
        guard running === task, event?.phase != .stopping else { return }
        event = update
    }

    private func ended(_ task: Process) {
        guard task === running else { return }
        running = nil
        if event?.phase == .stopping {
            event = nil
            device = nil
        } else if event?.phase != .failed, event?.phase != .disconnected {
            event = HandoffEvent(phase: task.terminationStatus == 0 ? .finished : .failed)
        }
    }

    func stop(_ id: UUID? = nil) {
        guard id == nil || id == device, let running, event?.phase != .stopping else { return }
        event = HandoffEvent(phase: .stopping)
        if running.isRunning {
            running.terminate()
        }
    }

    func dismiss() {
        guard running == nil else { return }
        device = nil
        event = nil
    }

    #if SNAPSHOT
        func preview(_ id: UUID) {
            guard Snapshot.fakeProfiles != nil,
                  let name = ProcessInfo.processInfo.environment["MB_HANDOFF"],
                  let phase = HandoffEvent.Phase(rawValue: name) else { return }
            device = id
            let now = Date().timeIntervalSince1970
            event = HandoffEvent(phase: phase, deadline: now + (phase == .holding ? 3372 : 514),
                                 checked: phase == .bridging ? nil : now - 2, packets: 152,
                                 links: phase == .bridging ? 0 : 1)
        }
    #endif
}
