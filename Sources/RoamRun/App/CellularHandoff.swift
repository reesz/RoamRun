import AppKit
import Combine
import Foundation

struct HandoffEvent: Codable, Equatable, Sendable {
    enum Phase: String, Codable {
        case checking, checked, authorizing, bridging, ready, restoring, holding, retrying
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
        case .checked: "Connection check passed"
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
        case .checking: message ?? "Keep the phone unlocked and on this Wi-Fi while its local address is verified."
        case .checked: "No filter was applied. Keep Wi-Fi on, turn on Cellular handoff and wait for Ready to switch."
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
    @Published private(set) var checkingOnly = false
    private var running: Process?
    private let log: LogStore

    init(log: LogStore) {
        self.log = log
    }

    // Drain stderr separately. Only the helper's diagnostic records belong in the device log.
    nonisolated static func readDiagnostics(_ pipe: Pipe, log: LogStore, device: UUID) async {
        let prefix = "@handoff-log "
        for await line in LineReader.lines(pipe) where line.hasPrefix(prefix) {
            let message = line.dropFirst(prefix.count)
            guard message.utf8.count <= 200 else { continue }
            let path = #/Path sample \d+: endpoint (?:missing|unrecognized|(?:private|public) IPv[46]), neighbors \d+ IPv4 \/ \d+ IPv6, (?:no match|matched)/#
            let error = #/(?:Tailscale|arp|ndp|route|netstat|log|xcrun|Helper) failed \([A-Za-z]+\)/#
            guard message.wholeMatch(of: path) != nil || message.wholeMatch(of: error) != nil ||
                message == "IPv4 neighbor table empty. Checking the selected phone through Bonjour" ||
                message == "Verified the selected phone through Bonjour and Xcode" ||
                message == "Checking recent Tailscale routes after direct path timeout" else { continue }
            await log.log("Cellular handoff · \(message)", device: device)
        }
    }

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

    func start(_ p: DeviceProfile, status: BridgeStatus, recentRoute: Bool = false, checkOnly: Bool = false) {
        guard !busy, Snapshot.fakeProfiles == nil, Self.available(p),
              reason(p, status: status) == nil else { return }
        device = p.id
        guard let url = Bundle.main.url(forResource: "deploy-ios-bridge", withExtension: nil) else {
            event = HandoffEvent(phase: .failed, message: "The handoff helper is missing from this build.")
            return
        }
        let task = Process(), pipe = Pipe(), errors = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-IB", url.path, checkOnly ? "check" : "on", p.displayName, "--bonjour", "--ui-events",
                          "--profile-id", p.id.uuidString] + (checkOnly ? [] : ["--keepalive"]) +
            (recentRoute ? ["--recent-route"] : [])
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = errors
        do {
            try task.run()
        } catch {
            event = HandoffEvent(
                phase: .failed,
                message: "Unable to run the handoff helper. Check Xcode command line tools."
            )
            return
        }
        monitor(task, output: pipe, errors: errors, device: p.id, checkOnly: checkOnly)
    }

    func monitor(_ task: Process, output pipe: Pipe, errors: Pipe, device id: UUID, checkOnly: Bool) {
        device = id
        running = task
        checkingOnly = checkOnly
        log.log(checkOnly ? "Cellular handoff · Checking connection only" : "Cellular handoff · Starting preflight",
                device: id)
        event = HandoffEvent(phase: .checking)
        // FileHandle.bytes on two long-lived pipes can leave stdout waiting
        // for the next stderr byte. Keep events ordered and diagnostics separate.
        let diagnostics = Task.detached { [log] in
            await CellularHandoff.readDiagnostics(errors, log: log, device: id)
        }
        Task { [weak self] in
            for await line in LineReader.lines(pipe) {
                if let update = HandoffEvent.parse(line) {
                    self?.receive(update, from: task)
                }
            }
            await Blocking.run {
                task.waitUntilExit()
            }
            await diagnostics.value
            self?.ended(task)
        }
    }

    private func receive(_ update: HandoffEvent, from task: Process) {
        guard running === task, event?.phase != .stopping else { return }
        if update.phase == .failed {
            log.log("Cellular handoff · \(update.instruction)", device: device)
        } else if update.phase == .checked {
            log.log("Cellular handoff · Connection check passed without applying a filter", device: device)
        } else if event?.phase != update.phase {
            log.log("Cellular handoff · \(update.display(at: .now).caption)", device: device)
        }
        event = update
    }

    private func ended(_ task: Process) {
        guard task === running else { return }
        running = nil
        checkingOnly = false
        if event?.phase == .stopping {
            event = nil
            device = nil
        } else if event?.phase == .checked, task.terminationStatus == 0 {
            return
        } else if event?.phase != .failed, event?.phase != .disconnected {
            event = HandoffEvent(phase: task.terminationStatus == 0 ? .finished : .failed)
            if task.terminationStatus != 0 {
                log.log("Cellular handoff · Helper exited with status \(task.terminationStatus)", device: device)
            }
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
