import CryptoKit
import DeviceControl
import Foundation
import AppKit
import ServiceManagement
import Combine

@MainActor
final class AppCoordinator: ObservableObject {
    @Published private(set) var profiles: [DeviceProfile] = []
    /// `profiles` as it was last read from or written to disk, so a save can tell
    /// which fields this process changed from ones `roamrun up` changed meanwhile.
    private var savedProfiles: [DeviceProfile] = []
    @Published private(set) var bridges: [UUID: ProxyBridge] = [:]
    @Published private(set) var tailscaleDevices: [MeshDevice] = []
    @Published private(set) var tailscaleError: String?
    /// Bridges another process (`roamrun up`) is running, by profile id.
    @Published private(set) var externalBridges: [UUID: StatusFile.Entry] = [:]
    /// Sidebar selection — shared so the menu bar can open a given device.
    @Published var selectedID: UUID?
    @Published var tailscaleCLIPath: String {
        didSet {
            UserDefaults.standard.set(tailscaleCLIPath, forKey: "tailscaleCLIPath")
            tailscaleClient.binaryPath = tailscaleCLIPath.isEmpty ? nil : tailscaleCLIPath
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            guard !syncingLoginItem else { return }
            UserDefaults.standard.set(launchAtLogin, forKey: Self.launchAtLoginKey) // outlives the registration
            applyLaunchAtLogin()
        }
    }

    static let launchAtLoginKey = "launchAtLogin"
    /// Why "Open at login" isn't in effect (an error, or approval needed), for Settings.
    @Published private(set) var loginItemProblem: String?
    private var syncingLoginItem = false
    /// Shown once at launch, e.g. the saved devices couldn't be read.
    @Published var launchWarning: String?
    /// macOS blocks this app's local network access (`LocalNetwork.denied`), for the status card.
    @Published private(set) var localNetworkDenied = false

    let capture = BonjourCapture()
    let logStore = LogStore()
    private(set) lazy var handoff = CellularHandoff(log: logStore)

    private let store = ProfileStore()
    private var tailscaleClient = TailscaleClient()
    private let interfaceMonitor = InterfaceMonitor()
    /// Retries, the away check, address changes and wake, shared with `roamrun up`.
    private lazy var supervisor = BridgeSupervisor(
        all: { [unowned self] in
            self.departing.removeAll {
                !$0.statusWritePending
            }
            return Array(self.bridges.values) + self.departing
        },
        wanted: { [unowned self] in
            self.wasActiveIDs.contains($0.profile.id) && self.profile($0.profile.id) != nil
        },
        start: { [unowned self] list, reason in
            let live = StatusFile.read()
            for b in list {
                self.autoStart(b.profile.id, live: live, reason)
            }
        }
    )
    private var bridgeObservers: [UUID: AnyCancellable] = [:]
    /// Per saved device, kept across its bridges: a rebuilt one (edited endpoint, port found
    /// again) remembers what the old one learned.
    private var memories: [UUID: DeviceMemory] = [:]
    /// Running bridges whose device was saved again elsewhere at the same address (another
    /// announcement, a UDID): rebuilt at their next start, not at the save.
    private var rebuildAtStart = Set<UUID>()
    /// Deleted devices' bridges whose status removal failed: kept until a retry lands it, or
    /// the entry (this app's own, so never stale) would make the iPhone a duplicate if added again.
    private var departing: [ProxyBridge] = []
    private var wasActiveIDs: Set<UUID> {
        get { Set((UserDefaults.standard.array(forKey: "wasActiveIDs") as? [String] ?? []).compactMap(UUID.init)) }
        set { UserDefaults.standard.set(newValue.map {
            $0.uuidString
        }, forKey: "wasActiveIDs") }
    }

    init() {
        let saved = UserDefaults.standard.object(forKey: Self.launchAtLoginKey) as? Bool
        let loginStatus = SMAppService.mainApp.status
        // Only the installed copy registers itself: a build run from a folder must not
        // become the login item in place of it.
        let installed = Bundle.main.bundlePath.hasPrefix("/Applications/")
        let login = Self.loginItem(saved: saved, status: loginStatus, canRegister: installed)
        launchAtLogin = login.on
        if saved == nil {
            UserDefaults.standard.set(login.on, forKey: Self.launchAtLoginKey)
        }
        if loginStatus ==
            .requiresApproval
        {
            loginItemProblem = "Allow RoamRun in System Settings › General › Login Items."
        }
        if saved == true && !login
            .on
        {
            loginItemProblem = Self.lostLoginItemAdvice(bundlePath: Bundle.main.bundlePath)
        }
        let savedCLIPath = UserDefaults.standard.string(forKey: "tailscaleCLIPath") ?? ""
        tailscaleClient.binaryPath = savedCLIPath.isEmpty ? nil : savedCLIPath
        tailscaleCLIPath = savedCLIPath

        profiles = Snapshot.fakeProfiles ?? store.load()
        savedProfiles = profiles
        if let copy = store.keptUnreadable {
            logStore.log("couldn't read saved devices; kept the file as \(copy.path)")
            launchWarning = profiles.isEmpty
                ? "RoamRun couldn't read its saved devices, so the list starts empty. The file was kept as \(copy.path)."
                : "RoamRun couldn't read some of its saved devices; the others are here. The file was kept as \(copy.path). (A device brought back from it has device control switched off.)"
        } else if store.unreadable {
            logStore.log("couldn't read \(ProfileStore.directory.path)/profiles.json; not writing over it")
            launchWarning = Self.unreadableListWarning
        }
        for p in profiles {
            install(newBridge(p))
        }
        deviceControl.onLog = { [weak self] message, id in
            Task { @MainActor in
                self?.logStore.log(message, device: id)
            }
        }
        deviceControl.onUnreached = { [weak self] id, why in
            Task { @MainActor in
                self?.controlUnreached(id, why)
            }
        }
        // Its port answers where it is saved: a port that moves later is searched for as the first time.
        deviceControl.onReached = { [weak self] id in
            Task { @MainActor in
                self?.controlScanMisses[id] = nil
            }
        }
        deviceControl.allowed = DeviceControlAllowed.shared.contains
        // Unreadable is off, as every request finds it; not read yet is not yet known.
        deviceControl.allowedKnown = {
            DeviceControlAllowed.shared.known($0) ?? (DeviceControlAllowed.shared.isUnreadable ? false : nil)
        }
        deviceControl.allowedUnreadable = {
            DeviceControlAllowed.shared.isUnreadable || DeviceControlAllowed.shared.isLocked
        }
        deviceControl.onReplaced = { [switching] mark in
            DeviceControlAllowed.shared.offNow(mark) // from this moment, whatever the queue is waiting on
            switching.async {
                DeviceControlAllowed.shared.set(mark, false)
            }
        }
        // What the switch may keep is what the sessions connect with — asked when the turn comes,
        // so that a pairing switched on just before is among them.
        // Not while the list of devices isn't whole (unread, read in part, or a screenshot run's
        // made-up one): the devices missing from it would lose their switches for that.
        pruning.isOn = Snapshot.fakeProfiles == nil && store.keptUnreadable == nil && !store.unreadable
        deviceControl.onHeldChanged = { [switching, deviceControl, pruning] in
            switching.async {
                guard pruning.isOn, let marks = deviceControl.heldMarks() else {
                    DeviceControlAllowed.shared.flush() // still the chance to write what a write failed to
                    return
                }
                DeviceControlAllowed.shared.prune(keeping: marks)
            }
        }
        deviceControl.onIntroduction = { [introductions] request in
            introductions.answer(request)
        }
        introductions.claim = { [deviceControl] in
            deviceControl.claimPairing($0)
        }
        introductions.release = { [deviceControl] in
            deviceControl.releasePairing($0)
        }
        introductions.ready = { [deviceControl] in
            try deviceControl.keyReady()
        }
        introductions.listen = { ip, interface, only in
            let socket = try PairLink.listening(ip: ip, port: 0, interface: interface)
            // As an offer may be named: a long or oddly spelled computer name would otherwise fail this Mac's own check of it.
            let pairing = try DevicePairing(
                name: Introduction.hostName(Self.controlHostName),
                host: DeviceControlHub.hostID(in: ProfileStore.directory),
                socket: socket.fd,
                only: only
            )
            return .init(listener: pairing, port: pairing.port, txt: pairing.txt)
        }
        introductions.held = { [weak self] device in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    self?.holdsPairing(like: device) ?? false
                }
            }
        }
        introductions.keep = { [weak self] device, paired, wanted in
            self?.keepIntroduced(device, paired, wanted: wanted) ?? .failure(.init(.failed, "stopping"))
        }
        deviceControl.onImport = { [weak self] path, name, wanted in
            self?.importPairing(path: path, as: name, wanted: wanted) ?? .failure("stopping")
        }
        syncDeviceControl()
        // A screenshot run stands beside the app that is running: it takes neither its socket nor
        // its devices (a connection is a screen-sharing session on the device).
        if Snapshot.path == nil {
            deviceControl.start()
            // Which pairings are switched on, read where the Keychain may take its time: a page
            // shown before that says it is looking it up.
            Task.detached {
                _ = DeviceControlAllowed.shared.contains("")
                await MainActor.run {
                    self.objectWillChange.send()
                }
            }
        }

        capture.onLog = { [weak self] m in
            self?.logStore.log(m)
        }
        capture.ownedHosts = Set(profiles.map {
            ProxyBridge(profile: $0).spoofHost
        })

        // Helpers orphaned by a previous launch. Off the main actor: `ps` can take a
        // while, and every bridge start sweeps them again before it publishes anything.
        Task.detached { [weak self] in
            let killed = DNSServiceProxy.killOrphanedHelpers()
            guard killed > 0 else { return }
            await MainActor.run {
                self?.logStore.log("killed \(killed) leftover helper process(es)")
            }
        }

        // After sleep, relayed connections can look open while dead: re-announce right away.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main)
        { [weak self] _ in
            MainActor.assumeIsolated {
                self?.supervisor.woke()
            }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main)
        { [weak self] _ in
            // Must run synchronously — the process exits before a queued
            // MainActor task would get a chance to run.
            MainActor.assumeIsolated {
                self?.shutdown()
            }
        }

        // `roamrun down <name>` asks the app to stop one of its bridges.
        DistributedNotificationCenter.default().addObserver(forName: CLI.stopNotification,
                                                            object: nil, queue: .main)
        { [weak self] note in
            let target = (note.object as? String).flatMap(UUID.init) // read before crossing into the main actor
            MainActor.assumeIsolated {
                guard let self, let id = target,
                      let p = self.profile(id) else { return }
                self.logStore.log("\"\(p.displayName)\": stopped from the command line", device: p.id)
                self.stopBridge(p)
            }
        }

        interfaceMonitor.onLost = { [weak self] in
            Task { @MainActor in
                self?.onInterfaceLost()
            }
        }
        interfaceMonitor.onChange = { [weak self] ip in
            Task { @MainActor in
                self?.onInterfaceChange(ip)
            }
        }
        interfaceMonitor.start()

        learnDeviceTypes()

        if login.register {
            applyLaunchAtLogin()
        }

        // A snapshot run is a throwaway copy; it must not touch the real app's bridges.
        let live = StatusFile.read()
        for id in wasActiveIDs where Snapshot.path == nil {
            if let p = profiles.first(where: {
                $0.id == id
            }) {
                logStore.log("restoring bridge for \"\(p.displayName)\"", device: p.id)
                autoStart(id, live: live, .restore)
            }
        }

        supervisor.run()
        // Pick up bridges started from the command line.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshExternalBridges()
            }
        }
        refreshExternalBridges()
        if Snapshot.path == nil {
            startOTAIfNeeded()
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            // The CLI may have added the first build.
            MainActor.assumeIsolated {
                if Snapshot.path == nil {
                    self?.startOTAIfNeeded()
                }
            }
        }
    }

    private func refreshExternalBridges() {
        let now = StatusFile.read().filter {
            $0.value.pid != getpid()
        }
        if now != externalBridges {
            externalBridges = now
        } // detail changes too (Probing…, errors)
        listSaved()
        // Nothing else tells the user: over the mesh VPN everything still works,
        // so a blocked local network only shows up as the device looking away.
        let denied = LocalNetwork.denied
        if denied != localNetworkDenied {
            localNetworkDenied = denied
            if denied {
                logStore.log(LocalNetwork.advice)
            }
        }
    }

    private var listWritten: Date?

    /// Takes in what the CLI saved while the app runs (`roamrun devices add`, `pair xcode --with`,
    /// `roamrun up`), as a save takes it, without writing: a device never seen here is listed, off;
    /// one saved anew has its bridge rebuilt now or at its next start (rebuild).
    private func listSaved() {
        guard Snapshot.fakeProfiles == nil else { return }
        let written = store.written
        guard written != listWritten else { return }
        let disk = store.load()
        // Read again next time: making it readable leaves its date. Read in part, it isn't what the next save
        // starts from: a device left out would be written back as this app last had it.
        guard !store.unreadable, store.keptUnreadable == nil else { return }
        listWritten = written
        let taken = Self.takenIn(disk: disk, saved: savedProfiles, mine: profiles)
        savedProfiles = taken.base
        guard !taken.new.isEmpty || !taken.changed.isEmpty else { return }
        profiles = taken.profiles
        for p in taken.new {
            capture.ownedHosts.insert(install(newBridge(p)).spoofHost)
            logStore.log("listed \"\(p.displayName)\", saved from the command line", device: p.id)
        }
        rebuild(taken.changed)
        syncDeviceControl()
        learnDeviceTypes()
    }

    /// What the CLI saved, merged as a save merges it: the list now, what the next save starts from
    /// (the file: what the CLI saves again is then taken, not written over), the devices never seen
    /// here, and those saved anew.
    nonisolated static func takenIn(disk: [DeviceProfile], saved: [DeviceProfile], mine: [DeviceProfile])
        -> (profiles: [DeviceProfile], base: [DeviceProfile], new: [DeviceProfile], changed: [DeviceProfile])
    {
        let merged = ProfileStore.merge(base: saved, wanted: mine, disk: disk)
        let had = Dictionary(mine.map {
            ($0.id, $0)
        }, uniquingKeysWith: { a, _ in
            a
        })
        return (merged, disk, merged.filter {
            had[$0.id] == nil
        }, merged.filter { p in
            had[p.id].map {
                $0 != p
            } ?? false
        })
    }

    /// Devices saved anew elsewhere: a running bridge (it holds its profile by value) is rebuilt now
    /// or at its next start (rebuilds).
    private func rebuild(_ changed: [DeviceProfile]) {
        let decided = Self.rebuilds(changed, running: bridges.filter {
            $0.value.state != .off
        }
        .mapValues(\.profile))
        rebuildAtStart.formUnion(decided.atStart)
        for p in decided.now {
            replaceBridge(with: p)
        }
    }

    // MARK: - Over the air (the rest is in AppCoordinator+OTA.swift)

    /// Serves the OTA page while the app runs. Started only when there is
    /// something to serve, so a user who never uses it never has a listener or a
    /// `tailscale serve` entry.
    var otaServer: OTAServer?
    /// The tailnet port and the exact target `tailscale serve` was given. Recorded
    /// because nothing else identifies the entry as ours, and `tailscale serve`
    /// has no undo: only an entry matching this exactly is replaced or released.
    var otaPublished: (port: Int, target: String)?
    /// Said once per reason: the retry runs every 30s and the log is a person's.
    var otaComplaint = ""
    var verifyingOTA = false
    /// Bumped by each start of the OTA server and by turning it off: a start that
    /// finishes under an older number is no longer wanted.
    var otaAttempt = 0
    var strays = StrayWork()
    var publishWork = PublishWork()

    /// Stops a bridge run by `roamrun up` (its SIGTERM handler cleans up).
    func stopExternalBridge(_ id: UUID) {
        handoff.stop(id)
        // An explicit stop: the app must not pick the device back up on its
        // next retry once the CLI lets go.
        wasActiveIDs.remove(id)
        bridges[id]?.stop()
        // The status file, not the 2s-polled copy: a bridge started a moment ago counts too.
        guard let e = StatusFile.read()[id] ?? externalBridges[id], e.pid != getpid() else { return }
        if e.cli == true {
            // The cached entry above was validated when it was polled, not now: a PID
            // that has been reused since would get the signal meant for the bridge.
            guard StatusFile.isRoamRun(e) else { externalBridges[id] = nil
                return
            }
            kill(e.pid, SIGTERM) // its handler cleans up
        } else {
            DistributedNotificationCenter.default().postNotificationName(
                CLI.stopNotification, object: id.uuidString, userInfo: nil, deliverImmediately: true
            )
        }
    }

    /// App bridge status, or the CLI's when the command line owns the device.
    func status(of id: UUID) -> BridgeStatus {
        if let e = externalBridges[id] {
            return e.kind
        }
        return bridges[id]?.status ?? .off
    }

    /// Where a ready device is, for the status line ("Ready for Xcode · Cellular") —
    /// or a paused one ("Waiting for device · Cellular").
    func network(of id: UUID) -> DeviceNetwork? {
        if let e = externalBridges[id] {
            return e.deviceNetwork
        }
        guard let b = bridges[id] else { return nil }
        return b.status == .ready ? b.network : b.pausedOnCellular ? .cellular : nil
    }

    /// The status as the device list shows it.
    func statusText(of id: UUID) -> String {
        let title = status(of: id).title
        return network(of: id).map {
            "\(title) · \($0.title)"
        } ?? title
    }

    /// Worst state across all bridges, for the menu bar icon.
    var overallStatus: BridgeStatus {
        let all = profiles.map {
            status(of: $0.id)
        } // CLI-owned devices report the CLI's state
        for s in [BridgeStatus.error, .ready, .waiting, .preparing, .starting, .local]
            where all.contains(s)
        {
            return s
        }
        return .off
    }

    // MARK: - Profiles

    enum AddResult: Equatable { case added(UUID), refused(String) }

    @discardableResult
    func addDevice(captured: CapturedService, provider: MeshProvider,
                   meshDevice: MeshDevice?, manualIP: String, name: String) -> AddResult
    {
        let ip = provider == .manual ? manualIP.trimmingCharacters(in: .whitespaces) : (meshDevice?.ipv4 ?? "")
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let displayName = trimmed.isEmpty ? captured.shortHost : trimmed
        let udid = advertUDIDs[captured.instanceName]
        guard !ip.isEmpty else { return .refused("Choose its VPN address.") }
        if let problem = Self.addRefusal(name: displayName, ip: ip, instanceName: captured.instanceName, udid: udid,
                                         mine: profiles, store: store)
        {
            return .refused(problem)
        }
        var profile = DeviceProfile(
            displayName: displayName,
            instanceName: captured.instanceName,
            serviceType: captured.serviceType,
            domain: captured.domain,
            remotePairingPort: captured.port,
            bonjourHost: captured.host,
            txt: captured.txt,
            providerID: provider.rawValue,
            providerHostName: provider == .manual ? ip : (meshDevice?.name ?? ""),
            providerIP: ip
        )
        // Known already if remotepairingd matched this advert; else learned on first connect.
        profile.udid = udid
        save(new: profile)
        return .added(profile.id)
    }

    /// Same checks as the sheet, here too: two profiles for one device, or one name, would collide.
    /// Against what the CLI saved since the list was last read too: the save would keep both.
    /// By UDID when remotepairingd knows the advert (instance names rotate), else the exact advert.
    nonisolated static func addRefusal(name: String, ip: String, instanceName: String, udid: String?,
                                       mine: [DeviceProfile], store: ProfileStore) -> String?
    {
        // Each device as this app has it and as the file has it now (`roamrun up` may have moved it since).
        let known = mine + store.load()
        if let problem = known.nameProblem(name) {
            return problem
        }
        guard let same = known.first(where: {
            $0.providerIP == ip || $0.instanceName == instanceName
                || (udid != nil && $0.udid?.caseInsensitiveCompare(udid!) == .orderedSame)
        }) else { return nil }
        return "This device is already saved as “\(same.displayName)”."
    }

    @discardableResult
    private func save(new profile: DeviceProfile) -> Bool {
        profiles.append(profile)
        let bridge = install(newBridge(profile))
        capture.ownedHosts.insert(bridge.spoofHost)
        let saved = persist()
        logStore.log("added \"\(profile.displayName)\" -> \(profile.providerIP)", device: profile.id)
        learnDeviceTypes()
        return saved
    }

    /// The device answered at its address and not on that port: it has another by now.
    nonisolated static func portMoved(_ why: String) -> Bool {
        why.contains("RemotePairing port: Connection refused")
    }

    /// The device's RemotePairing port now, searched for and waited on by the thread that asked.
    nonisolated private static func portNow(at host: String) -> UInt16? {
        final class Found: @unchecked Sendable { var port: UInt16? }
        let found = Found()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if case .found(let port) = await ReachabilityProbe.findRemotePairingPort(host: host) {
                found.port = port
            }
            done.signal()
        }
        done.wait()
        return found.port
    }

    nonisolated static func moved(_ saved: DeviceProfile?, to at: (ip: String, port: UInt16)) -> Bool {
        saved.map {
            $0.providerIP != at.ip || $0.remotePairingPort != at.port
        } ?? false
    }

    /// Devices saved again elsewhere, against the profiles their running bridges hold: a bridge is
    /// rebuilt now only when not running or when the device is somewhere else. Anything more waits
    /// for its next start, or it would drop what Xcode is doing for nothing (`roamrun devices add` says so).
    nonisolated static func rebuilds(_ changed: [DeviceProfile], running: [UUID: DeviceProfile])
        -> (now: [DeviceProfile], atStart: [UUID])
    {
        let waits = { (p: DeviceProfile) in
            running[p.id].map {
                !moved($0, to: (p.providerIP, p.remotePairingPort))
            } ?? false
        }
        return (changed.filter {
            !waits($0)
        }, changed.filter(waits).map(\.id))
    }

    /// At a start, what a bridge is rebuilt with: only one waiting in rebuildAtStart, for nothing more.
    nonisolated static func rebuiltAtStart(waiting: Bool, holding: DeviceProfile?,
                                           saved: DeviceProfile?) -> DeviceProfile?
    {
        guard waiting, let holding, let saved, holding != saved else { return nil }
        return saved
    }

    /// A saved device a pairing was brought for is kept — with the UDID, if it had none — only
    /// once the list is written, and that is asked whatever changed: a device can be here and
    /// not in the file (a save that failed when it was added, or when its UDID was learned).
    /// nil: not written, or no such device.
    /// `at`: where its pairing was just proved to connect, when that isn't where it was saved.
    nonisolated static func keepSaved(
        _ id: UUID,
        udid: String,
        at: (ip: String, port: UInt16)? = nil,
        in profiles: [DeviceProfile],
        save: ([DeviceProfile]) -> Bool
    ) -> DeviceProfile? {
        var changed = profiles
        guard let i = changed.firstIndex(where: {
            $0.id == id
        }) else { return nil }
        if changed[i].udid == nil {
            changed[i].udid = udid
        }
        if let at {
            changed[i].providerIP = at.ip
            changed[i].remotePairingPort = at.port
        }
        return save(changed) ? changed[i] : nil
    }

    /// One import at a time: two for one device would each find it not saved, and save it twice.
    nonisolated private let importing = NSLock()

    /// The device a pairing that connected is for is saved now — worked out again, the saved
    /// devices being what they are by now (one removed, or added, while the pairing was tried).
    /// A failure leaves them as they were; no pairing has been written yet.
    private func keep(_ device: DeviceProfile, udid: String, as name: String?,
                      at: (ip: String, port: UInt16)? = nil) -> Result<(
        saved: DeviceProfile,
        isNew: Bool
    ), DeviceControlWire.WireError> {
        let unsaved = DeviceControlWire.WireError
            .message(
                "the device couldn't be saved here (\(ProfileStore.directory.path)/profiles.json): nothing was kept"
            )
        switch profiles.placement(of: device, udid: udid, as: name) {
        case .failure(let why): return .failure(why)
        case .success(let place) where place.isNew:
            guard save(new: place.profile) else {
                deleteProfile(place.profile.id, justAdded: true)
                return .failure(unsaved)
            }
            return .success((place.profile, true))
        case .success(let place):
            let id = place.profile.id, before = profiles
            guard let kept = Self.keepSaved(id, udid: udid, at: at, in: profiles, save: { changed in
                profiles = changed
                return persist()
            }) else {
                profiles = before
                return .failure(unsaved)
            }
            // A bridge running for it goes where the device is now — only when that is somewhere
            // else: rebuilt for a UDID learned, it would drop what Xcode is doing for nothing.
            if let at, Self.moved(before.first {
                $0.id == id
            }, to: at) {
                replaceBridge(with: kept)
            }
            return .success((kept, false))
        }
    }

    /// A pairing taken in with its device.
    struct TakenIn {
        var saved: DeviceProfile
        /// Switched on, and known to be.
        var on: Bool
        /// A pairing made on this Mac meanwhile took its place.
        var replacedMeanwhile: Bool
    }

    struct NotTaken: Error {
        var why: String
        init(_ why: String) {
            self.why = why
        }
    }

    /// The device found or added, the pairing kept only if it connects, and switched on — in
    /// that order, each only after the one before. Under `importing`, off the main thread.
    /// Where a pairing is tried for a device: where it is saved to be — or, for one just
    /// introduced, where it was found a moment ago, which a device saved long since may have left.
    nonisolated static func tryAt(saved: DeviceProfile, given: DeviceProfile,
                                  fresh: Bool) -> (ip: String, port: UInt16)
    {
        fresh ? (given.providerIP, given.remotePairingPort) : (saved.providerIP, saved.remotePairingPort)
    }

    /// `fresh`: `given` says where the device is now (found on this Mac's tailnet a moment ago),
    /// not where it was when a file was made.
    nonisolated private func takeIn(
        _ given: DeviceProfile,
        udid: String,
        pairing: Data,
        as name: String?,
        fresh: Bool = false,
        wanted: @Sendable () -> Bool
    ) -> Result<TakenIn, NotTaken> {
        // Where it goes is worked out first and saved last: a pairing that doesn't connect leaves
        // the saved devices as they were.
        let placed = DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                profiles.placement(of: given, udid: udid, as: name)
            }
        }
        let place: DevicePlacement
        switch placed {
        case .success(let p): place = p
        case .failure(let why): return .failure(.init("\(why)"))
        }
        let p = place.profile
        let at = Self.tryAt(saved: p, given: given, fresh: fresh)
        var target = DeviceControlHub.Target(
            id: p.id,
            name: p.displayName,
            ip: at.ip,
            port: at.port,
            udid: p.udid ?? udid
        ) // as it is spelled here, when known
        var device = given
        // Tried, the device saved, the pairing sealed, the file removed — in that order, each only
        // after the one before: a step that fails leaves the file where it is and a pairing the
        // device had before as it was (a saved device may have learned its UDID by then).
        let sealing: SymmetricKey
        do { sealing = try deviceControl.tryPairing(pairing, for: target) } catch {
            // The file carries the port the device had when it was made, and that changes when the
            // device restarts. A device not saved here has no page to find it from: it is looked
            // for now, at the address the file names, and the pairing tried there.
            guard place.isNew || fresh, Self.portMoved("\(error)"), let port = Self.portNow(at: target.ip),
                  port != target.port else { return .failure(.init("\(error)")) }
            target.port = port
            device.remotePairingPort = port
            do { sealing = try deviceControl.tryPairing(pairing, for: target) } catch {
                return .failure(.init("\(error)"))
            }
        }
        guard wanted() else { return .failure(.init(DeviceControlHub.nobodyWaits)) }
        // The device saved and its pairing sealed in one turn of the main thread, where a device
        // is removed too: removed before, it is placed again here; removed after, its pairing is
        // there to go with it. Nothing gets in between.
        // The mark of what was sealed, as it was written: that is switched on, not whatever is
        // in the file once the connection has been tried.
        nonisolated(unsafe) var sealedMark: String?
        let kept = DispatchQueue.main.sync {
            MainActor.assumeIsolated { () -> Result<DeviceProfile, DeviceControlWire.WireError> in
                switch keep(device, udid: udid, as: name, at: fresh ? (target.ip, target.port) : nil) {
                case .failure(let why): return .failure(why)
                case .success(let (saved, isNew)):
                    do { sealedMark = try deviceControl.sealPairing(pairing, with: sealing, udid: saved.udid ?? udid)
                    } catch {
                        if isNew {
                            deleteProfile(saved.id, justAdded: true)
                        } // added for this alone: not left behind without it
                        return .failure(.message("\(error)"))
                    }
                    return .success(saved)
                }
            }
        }
        let saved: DeviceProfile
        switch kept {
        case .failure(let why): return .failure(.init("\(why)"))
        case .success(let s): saved = s
        }
        // The connection takes its time, and is made off that thread.
        deviceControl.hold(.init(
            id: saved.id,
            name: saved.displayName,
            ip: saved.providerIP,
            port: saved.remotePairingPort,
            udid: saved.udid ?? udid
        ))
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.syncDeviceControl()
            }
        }
        // Taken in either way; a file that stays is said to (in `error`, with `ok`).
        // Brought in to be used: switched on, as one set up here is — and said when it couldn't be.
        // In its turn among the switch's writes: after the one that drops the pairing it replaced.
        // …and only while it is still what this run last sealed for the device: a pairing made
        // here meanwhile (Set Up) took its place, and its own switch.
        let mark = sealedMark.flatMap {
            deviceControl.sealedMark(udid: saved.udid ?? udid) == $0 ? $0 : nil
        }
        let asked = DeviceControlAllowed.shared.now()
        // On is what it is known as afterwards: a switch-off that came meanwhile (Remove, the page) stands.
        let on = switching.sync {
            mark.map {
                DeviceControlAllowed.shared.set($0, true, asked: asked) && DeviceControlAllowed.shared.known($0) == true
            } ?? false
        }
        return .success(.init(saved: saved, on: on, replacedMeanwhile: mark == nil))
    }

    /// Pairings another Mac introduces (`roamrun pair control --with`): made here, kept as one brought in is.
    nonisolated let introductions = ControlIntroductions()

    /// Whether a saved device is the one a candidate is, as far as can be told before it pairs:
    /// by where it is, what it announces, or its Tailscale name. (Its UDID is told by the pairing.)
    private func like(_ p: DeviceProfile, _ device: DeviceProfile) -> Bool {
        p.providerIP == device.providerIP || p.instanceName == device.instanceName
            ||
            (!device.providerHostName.isEmpty && p.providerID == device.providerID && p.providerHostName == device
                .providerHostName)
    }

    /// Whether this Mac holds a pairing for the saved device a candidate is — one the device may
    /// still take. One it is known to refuse (removed there) is no reason not to pair again:
    /// nothing that works would be lost, and on a Mac nobody sits at there is no other way back.
    private func holdsPairing(like device: DeviceProfile) -> Bool {
        profiles.contains { p in
            like(p, device) && controlUDID(p).map { udid in
                let state = deviceControl.state(of: p.id, udid: udid)
                return state.paired && !state.refused
            } == true
        }
    }

    /// A pairing the app made for a device another Mac introduced: kept as one brought in is.
    /// Also in the place of a pairing this Mac held for it, when it turns out to be that device
    /// only now: having paired again it knows no earlier pairing of this Mac's, and refusing
    /// this one would leave it with none this Mac holds.
    nonisolated private func keepIntroduced(
        _ device: DeviceProfile,
        _ paired: DevicePairing.Paired,
        wanted: @Sendable () -> Bool
    ) -> Result<ControlIntroductions.Kept, ControlIntroductions.NotKept> {
        guard !paired.udid.isEmpty, DeviceControlWire.plausible(udid: paired.udid) else {
            return .failure(.init(
                .notKept,
                "\(paired.name) paired without saying which device it is. Nothing was kept; the pairing just made can be removed on it, in Settings."
            ))
        }
        importing.lock()
        defer { importing.unlock() }
        // A name of its own where the one it comes with is taken here: found out now, not after it paired.
        let name = DispatchQueue.main.sync { MainActor.assumeIsolated { () -> String? in
            let known = store.known(with: profiles)
            return known.nameProblem(device.displayName) == nil ? nil : known.uniqueName(device.displayName)
        } }
        switch takeIn(device, udid: paired.udid, pairing: paired.pairing, as: name, fresh: true, wanted: wanted) {
        case .success(let taken): return .success(.init(name: taken.saved.displayName, on: taken.on))
        case .failure(let why):
            let how: PairWire.Refusal = why.why == DeviceControlHub.nobodyWaits ? .cancelled : .notKept
            return .failure(.init(
                how,
                why
                    .why +
                    (how == .cancelled ? "" :
                        " The pairing just made can be removed on the device, in Settings › Privacy & Security › Developer Mode.")
            ))
        }
    }

    /// Asked for by `roamrun key import`, on the thread that answers it: the device is found
    /// or added, the pairing kept only if it connects, and then the file is removed.
    nonisolated private func importPairing(path: String, as name: String?,
                                           wanted: @Sendable () -> Bool) -> DeviceControlWire.Response
    {
        importing.lock()
        defer { importing.unlock() }
        // Whoever asked may have left while it waited its turn, or while the pairing was tried:
        // nothing is saved for them then, and their file stays. Once saving begins it is seen through.
        guard wanted() else { return .failure(DeviceControlHub.nobodyWaits) }
        let file = URL(fileURLWithPath: path)
        let fd: Int32, data: Data
        do { (fd, data) = try DeviceControlHub.readTaken(path) } catch { return .failure("\(error)") }
        defer { close(fd) }
        guard let shared = SharedPairing.read(data), let udid = shared.device.udid else {
            return .failure("\(path) isn't a pairing made by `roamrun key create`")
        }
        let taken: TakenIn
        switch takeIn(shared.device, udid: udid, pairing: Data(shared.pairing.utf8), as: name, wanted: wanted) {
        case .failure(let why): return .failure(why.why)
        case .success(let t): taken = t
        }
        let saved = taken.saved, on = taken.on
        let left = DeviceControlHub.removeTaken(file, readThrough: fd)
        let off = on ? nil : taken.replacedMeanwhile
            ? "a pairing made on this Mac meanwhile took this one's place: the device uses that one"
            : "device control is switched off for it (the Keychain didn't keep it switched on): the user switches it on in the RoamRun app, on the device's page"
        let said = [left, off].compactMap {
            $0
        }
        return .init(
            ok: true,
            error: said.isEmpty ? nil : said.joined(separator: "; "),
            name: saved.displayName,
            removed: left == nil
        )
    }

    /// `justAdded`: one added a moment ago and taken back (its save or its pairing failed); it goes whatever the file is.
    func deleteProfile(_ id: UUID, justAdded: Bool = false) {
        // Not while the list can't be written: it would be back at the next start, its bridge and pairing gone.
        if !justAdded {
            _ = store.load()
            if store.unreadable {
                launchWarning = Self.unreadableListWarning
                return
            }
        }
        if controlPairing?
            .device == id
        {
            endControlPairing()
        } // a pairing being made for it isn't finished for nothing
        stopExternalBridge(id) // a `roamrun up` for it would otherwise live on, unstoppable by name
        if let spoof = bridges[id]?.spoofHost {
            capture.ownedHosts.remove(spoof)
        }
        if selectedID == id {
            selectedID = nil
        }
        if let b = bridges[id] {
            b.stop() // its status entry would stay, and the same iPhone added again read as a duplicate
            if b.statusWritePending {
                departing.append(b)
            }
        }
        bridges[id] = nil
        bridgeObservers[id] = nil
        memories[id] = nil
        controlScans[id] = nil
        controlScanMisses[id] = nil
        let removed = profiles.first {
            $0.id == id
        }
        profiles.removeAll {
            $0.id == id
        }
        wasActiveIDs.remove(id)
        // Its pairing for device control goes with it, as the dialog says: added again, it is set up again.
        // Only once the list without it is saved: refused, it is back at the next start, and needs its pairing.
        if persist(), let removed {
            forgetControlPairing(removed)
        }
    }

    // MARK: - Bridging

    func startBridge(_ profile: DeviceProfile) {
        // Screenshot mode's fake devices are for looking at: no real bridge, no saved state.
        guard Snapshot.fakeProfiles == nil, let bridge = bridgeToStart(profile.id) else { return }

        var ids = wasActiveIDs
        ids.insert(profile.id)
        wasActiveIDs = ids

        // Same-LAN detection lives in ProxyBridge.start (by Tailscale endpoint,
        // which survives the iPhone rotating its Bonjour instance name).
        bridge.requestStart(.manual)
    }

    func stopBridge(_ profile: DeviceProfile) {
        handoff.stop(profile.id)
        bridges[profile.id]?.stop()
        var ids = wasActiveIDs
        ids.remove(profile.id)
        wasActiveIDs = ids
    }

    /// App bridges that are on (any state but Off); Terminal ones are the CLI's.
    var runningProfiles: [DeviceProfile] {
        profiles.filter {
            externalBridges[$0.id] == nil && bridges[$0.id].map {
                $0.state != .off
            } == true
        }
    }

    /// Tear down and start again — the manual "unstick" after sleep or a network change.
    func reconnectActiveBridges() {
        runningProfiles.forEach(startBridge)
    }

    /// Settings › Network changed: rebind once on the new interface.
    func lanInterfaceChanged() {
        interfaceMonitor.resync()
        reconnectActiveBridges()
    }

    func stopAllBridges() {
        runningProfiles.forEach(stopBridge)
        externalBridges.keys.forEach(stopExternalBridge)
    }

    /// iPhone, iPad, Vision Pro or Apple TV — for the icons. devicectl knows every paired
    /// device's kind by UDID, even while it's away; asked once per profile.
    func learnDeviceTypes() {
        guard profiles.contains(where: {
            $0.udid != nil && $0.deviceType == nil
        }) else { return }
        Task {
            let types = await Task.detached {
                Self.deviceTypes()
            }
            .value
            var changed = false
            for i in profiles.indices where profiles[i].deviceType == nil {
                if let u = profiles[i].udid, let t = types[u.uppercased()] {
                    profiles[i].deviceType = t
                    changed = true
                }
            }
            if changed {
                persist()
            }
        }
    }

    /// Bonjour instance → device kind, for the Add sheet's icons: remotepairingd
    /// matches every advert it sees to a UDID, devicectl knows each UDID's kind.
    @Published private(set) var advertTypes: [String: String] = [:]
    /// Bonjour instance → UDID, for telling devices apart in the Add sheet.
    @Published private(set) var advertUDIDs: [String: String] = [:]
    /// UDID → kind; a device's kind never changes, so devicectl is asked only about new UDIDs.
    private var knownTypes: [String: String] = [:]

    func learnAdvertTypes() async {
        let udids = await Task.detached {
            var byInstance: [String: String] = [:]
            for (instance, udid) in TunnelPortWatcher
                .recentAdverts(last: "15m")
            {
                if let udid {
                    byInstance[instance] = udid.uppercased()
                }
            }
            return byInstance
        }
        .value
        if udids.values.contains(where: {
            knownTypes[$0] == nil
        }) {
            knownTypes.merge(await Task.detached {
                Self.deviceTypes()
            }
            .value) { _, new in
                new
            }
            for u in udids.values where knownTypes[u] == nil {
                knownTypes[u] = ""
            } // unknown: don't ask again
        }
        advertUDIDs = udids
        // Profiles saved before their UDID was known: the advert they were added from names it.
        var filled = false
        for i in profiles.indices where profiles[i].udid == nil {
            if let u = udids[profiles[i].instanceName] {
                profiles[i].udid = u
                filled = true
            }
        }
        if filled {
            persist()
            learnDeviceTypes()
        }
        advertTypes = udids.compactMapValues {
            knownTypes[$0].flatMap {
                $0.isEmpty ? nil : $0
            }
        }
    }

    nonisolated private static func deviceTypes() -> [String: String] {
        deviceTypes(in: Proc.devicectl(["list", "devices"], timeout: 30))
    }

    /// Real devices' types (iPhone, iPad…) by UDID, from `devicectl list devices`' result.
    nonisolated static func deviceTypes(in result: [String: Any]?) -> [String: String] {
        var types: [String: String] = [:]
        for d in result?["devices"] as? [[String: Any]] ?? [] {
            guard Proc.deviceField(d, "hardware", "fidelity", before: ("hardwareProperties", "reality")) == "physical",
                  let u = Proc.deviceField(d, "hardware", "udid", before: ("hardwareProperties", "udid")),
                  let t = Proc.deviceField(d, "hardware", "productFamily", before: ("hardwareProperties", "deviceType"))
            else { continue }
            types[u.uppercased()] = t
        }
        return types
    }

    // MARK: - Tailscale

    /// Off the main actor: a hung `tailscale status` must not freeze the UI.
    /// Only the latest refresh's answer counts: an earlier, slower one must not overwrite it.
    private var tailscaleRefresh = 0

    func refreshTailscale() {
        let client = tailscaleClient
        tailscaleRefresh += 1
        let mine = tailscaleRefresh
        Task {
            let result = await Task.detached {
                Result {
                    try client.listDevices()
                }
            }
            .value
            guard mine == tailscaleRefresh else { return }
            switch result {
            case .success(let devices):
                tailscaleDevices = devices
                tailscaleError = nil
                logStore.log("tailscale: \(devices.count) peer(s)")
            case .failure(let error):
                tailscaleError = error.localizedDescription
                logStore.log("tailscale: \(error.localizedDescription)")
            }
        }
    }

    /// A bridge for `profile` that carries its device's memory.
    private func newBridge(_ profile: DeviceProfile) -> ProxyBridge {
        let memory = memories[profile.id] ?? DeviceMemory()
        memories[profile.id] = memory
        return ProxyBridge(profile: profile, memory: memory)
    }

    /// Registers a bridge and re-publishes its changes so views that only
    /// observe the coordinator (menu bar icon, sidebar) stay current.
    @discardableResult
    private func install(_ bridge: ProxyBridge) -> ProxyBridge {
        let id = bridge.profile.id
        bridge.onLog = { [weak self] m in
            self?.logStore.log(m, device: id)
        }
        bridge.onUDID = { [weak self] udid in
            guard let self, let i = self.profiles.firstIndex(where: {
                $0.id == id
            }) else { return }
            // The same one spelled another way stays as it is saved: its pairing's file is named by it.
            if self.profiles[i].udid?.caseInsensitiveCompare(udid) == .orderedSame {
                return
            }
            self.profiles[i].udid = udid
            self.persist()
            self.learnDeviceTypes()
        }
        // Stepped back for a `roamrun up` watching the same device: take over again once it's gone.
        bridge.onYield = { [weak self] other in
            self?.startWhenFree(id, after: other, .resume)
        }
        // Through autoStart: one saved anew meanwhile is rebuilt first (rebuildAtStart).
        bridge.onResume = { [weak self] in
            self?.autoStart(id, live: StatusFile.read(), .resume)
        }
        bridge.onProfileChange = { [weak self] moved in
            guard let self, let i = self.profiles.firstIndex(where: {
                $0.id == id
            }) else { return }
            self.profiles[i].providerIP = moved.providerIP
            self.profiles[i].remotePairingPort = moved.remotePairingPort
            self.profiles[i].providerHostName = moved.providerHostName
            self.persist()
        }
        bridges[bridge.profile.id] = bridge
        bridgeObservers[bridge.profile.id] = bridge.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        return bridge
    }

    func profile(_ id: UUID) -> DeviceProfile? {
        profiles.first {
            $0.id == id
        }
    }

    func uniqueName(_ base: String) -> String {
        profiles.uniqueName(base)
    }

    @discardableResult
    func rename(_ id: UUID, to newName: String) -> Bool {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard store.known(with: profiles).nameProblem(n, except: id) == nil,
              let i = profiles.firstIndex(where: {
                  $0.id == id
              }) else { return false }
        profiles[i].displayName = n
        persist()
        bridges[id]?.rename(n)
        return true
    }

    // MARK: - Port scan

    /// Probe a bounded range for the RemotePairing control channel when the
    /// captured port doesn't answer. Updates the profile on success.
    /// What the scan found, also said next to its button (nil while one runs).
    @discardableResult
    func scanRemotePairingPort(_ profile: DeviceProfile) async -> String {
        let host = profile.providerIP
        logStore.log("\"\(profile.displayName)\": scanning \(host) for its RemotePairing port", device: profile.id)
        let found: UInt16
        // Asked for and watched: time enough for every port even on a host that drops probes.
        switch await ReachabilityProbe.findRemotePairingPort(host: host, limit: .seconds(120)) {
        case .found(let port):
            found = port
            controlScanMisses[profile.id] = nil
        case .notFound:
            controlScanMisses[profile.id, default: 0] += 1
            logStore.log(
                "\"\(profile.displayName)\": no RemotePairing port responded — is the device on Wi-Fi?",
                device: profile.id
            )
            return "No port answered. Is the device on Wi‑Fi and unlocked?"
        case .timedOut:
            logStore.log(
                "\"\(profile.displayName)\": the scan timed out before every port was checked",
                device: profile.id
            )
            return "The scan timed out before every port was checked."
        }
        // Against the port saved now, not at the click: a retry may have found and saved it
        // meanwhile, and "moving" to it would tear down the session it just brought up.
        let saved = profiles.first {
            $0.id == profile.id
        }
        // The device moved to another address meanwhile: a port found at the old one isn't its.
        if let saved,
           saved
               .providerIP != host
        {
            return "The device moved to \(saved.providerIP) during the scan; nothing changed."
        }
        if found == (saved?.remotePairingPort ?? profile.remotePairingPort) {
            logStore.log("\"\(profile.displayName)\": RemotePairing port is still \(found)", device: profile.id)
            return "Still on port \(found)."
        } else {
            // Before persist(): it may rebuild the bridge, and a new one reads as off.
            let wasOn = bridges[profile.id].map {
                $0.state != .off
            } == true
            guard let updated = Self.saveScannedPort(found, for: profile.id, in: profiles, save: { changed in
                profiles = changed
                persist()
                return profiles
            }) else { return "Found port \(found), but the device is no longer saved." }
            logStore.log("\"\(profile.displayName)\": RemotePairing port updated to \(found)", device: profile.id)
            // ProxyBridge holds its profile by value — swap it in or the
            // new port only takes effect after a relaunch.
            // Also errored / standing aside: the scan is how you fix a bridge that can't reach the device.
            bridges[profile.id]?.stop()
            install(newBridge(updated))
            // Through autoStart: a live `roamrun up` holding the device keeps it (F16).
            if wasOn {
                autoStart(profile.id, live: StatusFile.read(), .rescan)
            }
            return "Moved to port \(found)\(wasOn ? "; the bridge restarts on it" : "")."
        }
    }

    /// Who runs a device's bridge in another process, for a label: `roamrun up` in a terminal,
    /// or another copy of the app. Nil when this app does (or nobody).
    func runElsewhere(_ id: UUID) -> String? {
        guard let e = externalBridges[id] else { return nil }
        return e.cli == true ? "Terminal" : "another RoamRun"
    }

    /// Saving can restore devices ahead of this one; select the saved profile by ID.
    nonisolated static func saveScannedPort(_ port: UInt16, for id: UUID, in profiles: [DeviceProfile],
                                            save: ([DeviceProfile]) -> [DeviceProfile]) -> DeviceProfile?
    {
        var changed = profiles
        guard let index = changed.firstIndex(where: {
            $0.id == id
        }) else { return nil }
        changed[index].remotePairingPort = port
        return save(changed).first {
            $0.id == id
        }
    }

    /// Swaps a running bridge's profile by rebuilding it: `ProxyBridge` holds the
    /// profile by value, so otherwise the new endpoint only takes effect at the
    /// next launch — and the bridge spends a retry finding it out for itself.
    private func replaceBridge(with profile: DeviceProfile) {
        rebuildAtStart.remove(profile.id)
        guard let old = bridges[profile.id], old.profile != profile else { return }
        let wasOn = old.state != .off
        old.stop()
        install(newBridge(profile))
        if wasOn {
            autoStart(profile.id, live: StatusFile.read(), .edit)
        }
    }

    /// The one way the app starts a bridge by itself (restore at launch, the 30 s
    /// retry, an IP change, a rebuilt bridge): never over a running `roamrun up`,
    /// which retries on its own and gives up (exit 1) if taken over — then once it
    /// has ended. Starts a person asks for (Start, Try Again) use startBridge.
    private func autoStart(_ id: UUID, live: [UUID: StatusFile.Entry], _ reason: StartReason) {
        guard Snapshot.fakeProfiles == nil else { return } // screenshot mode's devices never bridge
        if let other = HomeRule
            .cliHolding(id, udid: bridges[id]?.udid ?? profile(id)?.udid, in: live, myPID: getpid())
        {
            startWhenFree(id, after: other, reason)
            return
        }
        let bridge = bridgeToStart(id)
        if StartPolicy.of(reason).restarts {
            bridge?.stop()
        }
        bridge?.requestStart(reason) // the claim itself defers to a CLI that got there first
    }

    /// A start sets a bridge up anew (rebuiltAtStart).
    private func bridgeToStart(_ id: UUID) -> ProxyBridge? {
        if let p = Self.rebuiltAtStart(
            waiting: rebuildAtStart.remove(id) != nil,
            holding: bridges[id]?.profile,
            saved: profile(id)
        ) {
            bridges[id]?.stop()
            install(newBridge(p))
        }
        return bridges[id]
    }

    /// Devices waiting in startWhenFree: the 30 s retry must not stack a waiter per tick.
    /// For each, the start it will make once free: what a rescan or an edit meant still holds then.
    private var waitingForCLI: [UUID: StartReason] = [:]

    /// Once `other` — that process, not just its PID — has ended, starts `id` again
    /// if it is still wanted and nothing else started it meanwhile.
    private func startWhenFree(_ id: UUID, after other: StatusFile.Entry, _ reason: StartReason) {
        if let pending = waitingForCLI[id] {
            waitingForCLI[id] = StartReason.stronger(pending, reason)
            return
        }
        waitingForCLI[id] = reason
        Task { @MainActor [weak self] in
            while StatusFile.isRoamRun(other) {
                try? await Task.sleep(for: .seconds(5))
            }
            guard let self else { return }
            let reason = self.waitingForCLI.removeValue(forKey: id) ?? .retry
            guard self.wasActiveIDs.contains(id), self.profile(id) != nil,
                  let b = self.bridges[id], b.state == .off || b.status == .error else { return }
            // Through autoStart again: another `roamrun up` may have taken the device meanwhile.
            self.autoStart(id, live: StatusFile.read(), reason)
        }
    }

    // MARK: - Internals

    /// Terminate all helper children (zone dump, proxy registrations, log
    /// watchers, relays) so nothing is orphaned when the app quits.
    private let deviceControl = DeviceControlHub(directory: ProfileStore.directory, key: DeviceControlKey.shared.key)

    /// The devices as saved now, to the hub that keeps their control connections: at launch, and
    /// whenever the list is saved. (A pairing file that appears in between is seen by the hub within half a minute.)
    private func syncDeviceControl() {
        guard Snapshot.path == nil else { return }
        deviceControl.update(profiles.compactMap(controlTarget))
    }

    private func controlTarget(_ p: DeviceProfile) -> DeviceControlHub.Target? {
        controlUDID(p).map {
            .init(id: p.id, name: p.displayName, ip: p.providerIP, port: p.remotePairingPort, udid: $0)
        }
    }

    /// The device's UDID, which names its pairing: saved with it, or as whoever bridges it now has learned it
    /// (a `roamrun up` saves it to the file only).
    private func controlUDID(_ p: DeviceProfile) -> String? {
        p.udid ?? bridges[p.id]?.udid ?? externalBridges[p.id]?.udid
    }

    /// What the device's Settings list this Mac as, for device control.
    nonisolated static var controlHostName: String {
        "RoamRun (\(Host.current().localizedName ?? "Mac"))"
    }

    /// When each device's port was last looked for on device control's behalf.
    private var controlScans: [UUID: Date] = [:]
    /// Searches in a row that found no port, by device: each doubles the wait for the next.
    private var controlScanMisses: [UUID: Int] = [:]

    /// Whether a failed attempt to open device control's connection is a reason to look for the
    /// device's RemotePairing port (it can move when the device restarts): the device answered
    /// and refused the port — a device away or asleep, which doesn't answer, isn't searched —,
    /// no bridge is at work on it (one that is finds the port itself), and it wasn't looked for
    /// in the last ten minutes: four times as long after each search that found nothing, up to
    /// a day (on cellular the device refuses every port, and each search spends its data).
    nonisolated static func controlWantsPortScan(
        why: String,
        bridgeAtWork: Bool,
        lastScan: Date?,
        misses: Int = 0,
        now: Date = Date()
    ) -> Bool {
        let wait = min(600 * pow(4, Double(min(max(misses, 0), 4))), 86400)
        return !bridgeAtWork && why.hasPrefix("RemotePairing port: Connection refused")
            && (lastScan.map {
                now.timeIntervalSince($0) >= wait
            } ?? true)
    }

    private func controlUnreached(_ id: UUID, _ why: String) {
        guard let profile = profiles.first(where: {
            $0.id == id
        }) else { return }
        // A `roamrun up` that holds the device saves what it finds to the file only: read here.
        if externalBridges[id] != nil {
            persist()
        }
        var bridgeAtWork = externalBridges[id] != nil
        switch bridges[id]?.state {
        case .off, .local, nil: break
        default: bridgeAtWork = true
        }
        guard Self.controlWantsPortScan(why: why, bridgeAtWork: bridgeAtWork, lastScan: controlScans[id],
                                        misses: controlScanMisses[id] ?? 0) else { return }
        controlScans[id] = Date()
        Task {
            _ = await scanRemotePairingPort(profile)
        } // logs what it finds; a port that moved is saved, and the hub told
    }

    struct ControlPairing: Equatable {
        var device: UUID
        var step: DeviceControlHub.PairingStep
        /// Which attempt: one cancelled and begun again mustn't show the first one's end.
        var attempt = UUID()
    }

    /// The pairing for device control being made now, if any.
    @Published private(set) var controlPairing: ControlPairing?

    /// Whether commands and agents may operate the device.
    /// nil: not known yet (the Keychain's list isn't read, or the device has no session: `controlSwitchPending`).
    /// About the pairing its session connects with — not about whatever file is under its name.
    func controlAllowed(_ profile: DeviceProfile) -> Bool? {
        deviceControl.mark(of: profile.id).flatMap(DeviceControlAllowed.shared.known)
    }

    /// The list is being read: the page says so, and its switch waits. Not for a device without a
    /// session (there is nothing to switch), nor for a list that couldn't be read (said as that).
    func controlSwitchPending(_ profile: DeviceProfile) -> Bool {
        guard let mark = deviceControl.mark(of: profile.id) else { return false }
        return DeviceControlAllowed.shared.known(mark) == nil && !DeviceControlAllowed.shared.isUnreadable
    }

    /// The Keychain didn't give its list of what is switched on: nothing is, until it does.
    var controlListUnreadable: Bool {
        DeviceControlAllowed.shared.isUnreadable
    }

    /// The switch on the page: of the pairing the device's session connects with. Off, also of
    /// whatever else goes by the device's name here.
    func switchControl(_ profile: DeviceProfile, _ allowed: Bool) {
        setControlAllowed(profile.id, marks: allowed ? [deviceControl.mark(of: profile.id)].compactMap {
            $0
        } : controlMarks(profile), allowed)
    }

    /// Every mark that could be this device's pairing: its session's, what this run sealed for it, what is saved now.
    private func controlMarks(_ profile: DeviceProfile) -> [String] {
        let udid = controlUDID(profile)
        return Array(Set([deviceControl.mark(of: profile.id),
                          udid.flatMap(deviceControl.sealedMark(udid:)),
                          udid.flatMap {
                              DeviceControlHub.pairingMark(udid: $0, in: ProfileStore.directory)
                          }].compactMap {
                $0
            }))
    }

    /// Whether the switch's list may be cut down to what the sessions hold: only while the list
    /// of devices those sessions come from is whole.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool {
            get { lock.withLock {
                on
            } }
            set { lock.withLock {
                on = newValue
            } }
        }
    }

    private nonisolated let pruning = Flag()

    /// One at a time, in the order asked: a device set up and removed right after ends removed.
    private nonisolated let switching = DispatchQueue(label: "roamrun.device-control.switch")

    /// Kept in the Keychain, which may ask and waits: off the main thread. The pairings are named
    /// by the caller, by marks it knows — not read from the file now.
    func setControlAllowed(_ id: UUID, marks: [String], _ allowed: Bool) {
        guard !marks.isEmpty else { return }
        let hub = deviceControl
        // Off: from this moment, whatever the Keychain is busy with (it may be asking about
        // another device's switch): nothing more begins, and what runs stops where it can.
        if !allowed {
            marks.forEach(DeviceControlAllowed.shared.offNow)
            hub.interrupt(id)
        }
        let asked = DeviceControlAllowed.shared.now() // on: not to undo an off asked while this waits
        switching.async {
            let kept = marks.map {
                DeviceControlAllowed.shared.set($0, allowed, asked: asked)
            }
            .allSatisfy {
                $0
            }
            if !allowed {
                hub.interrupt(id)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !kept {
                        let unreadable = DeviceControlAllowed.shared.isUnreadable
                        self.launchWarning = allowed
                            ?
                            (unreadable ?
                                "Device control couldn't be switched on: the Keychain didn't give RoamRun its list of what is on." :
                                "Device control couldn't be switched on: the Keychain didn't keep it.")
                            : (unreadable ? "Device control is off for as long as RoamRun runs, but the Keychain's list of what is on couldn't be read to take it out: it may be on again when RoamRun is opened anew."
                                :
                                "Device control is switched off, but the Keychain hasn't kept that yet: RoamRun writes it again by itself (within half a minute, and when it quits); should that fail too, the device is on again when RoamRun is next opened.")
                    }
                    self.objectWillChange.send()
                }
            }
        }
    }

    /// What answers at the device's address isn't the device its pairing was made with.
    func controlAnother(_ profile: DeviceProfile) -> Bool {
        deviceControl.isAnother(profile.id)
    }

    /// A device whose UDID isn't known yet (it names the pairing) has none: it can be set up,
    /// and the pairing tells the UDID.
    func controlState(_ profile: DeviceProfile) -> (paired: Bool, open: Bool, refused: Bool) {
        controlUDID(profile).map {
            deviceControl.state(of: profile.id, udid: $0)
        } ?? (false, false, false)
    }

    func startControlPairing(_ profile: DeviceProfile) {
        let pairing = ControlPairing(device: profile.id, step: .waiting(""))
        controlPairing = pairing
        let id = profile.id
        let request = DeviceControlHub.PairingRequest(
            id: id, name: profile.displayName, ip: profile.providerIP, port: profile.remotePairingPort,
            udid: controlUDID(profile),
            others: profiles.filter {
                $0.id != id
            }
            .compactMap { p in
                controlUDID(p).map {
                    ($0, p.displayName)
                }
            }
        )
        Task {
            // Without a UDID the pairing has to open a connection at the device's address to be
            // kept: found out before the user is asked to enter a code, not after.
            if request.udid == nil, !(await ReachabilityProbe.checkTCP(
                host: request.ip,
                port: request.port,
                timeout: 4
            )) {
                guard controlPairing?.attempt == pairing.attempt else { return }
                controlPairing?
                    .step =
                    .failed(
                        "“\(request.name)” doesn't answer at \(request.ip):\(request.port), where the pairing would be checked. Is its VPN on and its screen unlocked? If it restarted, Technical details › Find RemotePairing Port."
                    )
                return
            }
            guard controlPairing?.attempt == pairing.attempt else { return } // dismissed meanwhile
            deviceControl.pair(request, as: Self.controlHostName, attempt: pairing.attempt) { step in
                Task { @MainActor in
                    self.controlPairingStep(step, of: id, attempt: pairing.attempt)
                }
            }
        }
    }

    /// What to do with the UDID a pairing was saved under.
    enum PairedUDID: Equatable { case save, known, conflicts }

    nonisolated static func pairedUDID(saved: String?, paired: String) -> PairedUDID {
        guard let saved else { return .save }
        return saved.caseInsensitiveCompare(paired) == .orderedSame ? .known : .conflicts
    }

    /// Whether a pairing just made is kept: the list was saved with its UDID now, or the file
    /// named it already (paired again: the pairing before it is gone, and this is the only one).
    nonisolated static func keepsPairing(savedNow: Bool, onDisk: String?, paired: String) -> Bool {
        savedNow || onDisk?.caseInsensitiveCompare(paired) == .orderedSame
    }

    private func controlPairingStep(_ step: DeviceControlHub.PairingStep, of id: UUID, attempt: UUID) {
        var shown = step
        // A pairing that got as far as being saved is dealt with whether or not its sheet is
        // still up: its UDID goes to the device it was made for, or its file goes.
        if case .done(let udid, _) = step {
            let i = profiles.firstIndex {
                $0.id == id
            }
            switch Self.pairedUDID(saved: i.flatMap {
                controlUDID(profiles[$0])
            }, paired: udid) {
            // Known here is not yet written: the list is saved (again, when a save failed before)
            // before the pairing is said to be done.
            case .save where i != nil, .known:
                let had = profiles[i!].udid
                profiles[i!].udid = had ?? udid
                if Self.keepsPairing(savedNow: persist(), onDisk: savedProfiles.first {
                    $0.id == id
                }?.udid, paired: udid) {
                    // Set up to be used: on until the user switches it off. The pairing this run sealed, as it wrote it.
                    setControlAllowed(id, marks: [deviceControl.sealedMark(udid: udid)].compactMap {
                        $0
                    }, true)
                    memories[id]?.adopt(udid) // the running bridge's, so that what it reports later is compared with it
                    learnDeviceTypes()
                } else {
                    // Not written: after a restart the device would have no UDID again, and a
                    // pairing nothing names. Neither is kept, and it isn't shown as done.
                    if let j = profiles.firstIndex(where: {
                        $0.id == id
                    }) {
                        profiles[j].udid = had
                    }
                    deviceControl.forgetPairing(udid: udid, of: id)
                    shown =
                        .failed(
                            "The pairing was made, but the device list couldn't be saved (\(ProfileStore.directory.path)), so it wasn't kept. Set it up again once that is mended; the pairing just made can be removed on the device, in Settings."
                        )
                }
            default:
                deviceControl.forgetPairing(udid: udid, of: id)
                shown = .failed(i == nil ? "The device is no longer saved; its pairing wasn't kept."
                    :
                    "“\(profiles[i!].displayName)” was found to be another device meanwhile; the pairing wasn't kept. Set it up again.")
            }
        }
        guard controlPairing?.attempt == attempt else { return } // dismissed, or begun again, meanwhile
        controlPairing?.step = shown
    }

    /// Stops a pairing under way and puts its sheet away.
    func endControlPairing() {
        if let attempt = controlPairing?.attempt {
            deviceControl.cancelPairing(attempt)
        }
        controlPairing = nil
    }

    /// A pairing that stays on this Mac (its file can be neither removed nor emptied) is said to:
    /// it would be found again by the device added anew, after a restart.
    private func forgetControlPairing(_ profile: DeviceProfile) {
        setControlAllowed(profile.id, marks: controlMarks(profile), false) // named before its file goes
        guard let target = controlTarget(profile), deviceControl.unpair(target) == .left else { return }
        launchWarning = "The pairing for “\(profile.displayName)” couldn't be removed from this Mac: \(DeviceControlWire.pairingFile(udid: target.udid, in: ProfileStore.directory).path) still holds it, and RoamRun would use it again after it is opened anew. Delete that file, or unpair on the device (Settings › Privacy & Security › Developer Mode)."
    }

    func removeControlPairing(_ profile: DeviceProfile) {
        forgetControlPairing(profile)
        objectWillChange.send()
    }

    func shutdown() {
        handoff.stop()
        capture.stop()
        stopOTA() // the serve entry would otherwise point at a dead port
        for bridge in bridges.values {
            bridge.stop()
        }
        // A switch turned off a moment ago is in the Keychain before this ends (as far as a
        // moment allows: it may be asking the user), or it would be on again at the next start.
        let written = DispatchSemaphore(value: 0)
        switching.async {
            DeviceControlAllowed.shared.flush()
            written.signal()
        }
        _ = written.wait(timeout: .now() + 2)
        deviceControl
            .stop() // last: it may wait a moment for a device, and the bridges' helpers mustn't be left meanwhile
    }

    private func onInterfaceLost() {
        logStore.log("local IP lost; bridges paused until Wi-Fi returns")
        supervisor.lanAddressLost()
    }

    private func onInterfaceChange(_ ip: String) {
        logStore.log("local IP changed -> \(ip); restarting active bridges")
        supervisor.lanAddressChanged()
    }

    /// What the toggle shows, and whether to register again. A registration belongs to the
    /// bundle id, so changing it (0.1.12) or replacing the app drops it while the user's choice
    /// stands. `.requiresApproval` still counts as on: that's them switching it off in System
    /// Settings, which we leave alone.
    /// Why "Open at login" shows off although it was on. Registering belongs to one
    /// bundle id, so switching it on from a build run out of a folder would take the
    /// login item from the installed copy (edfe07e): only an installed copy is invited.
    nonisolated static func lostLoginItemAdvice(bundlePath: String) -> String {
        bundlePath.contains("/Applications/")
            ? "Open at login was lost when RoamRun was replaced or moved, and only the copy in /Applications turns it back on by itself. Switch it on to register this copy."
            : "Open at login is off for this copy. The copy in /Applications turns it back on when it next opens."
    }

    /// `canRegister`: this copy may register itself again (only one in /Applications).
    /// When it can't, a lost registration shows as off — showing it on would say
    /// the app opens at login while nothing is registered.
    nonisolated static func loginItem(saved: Bool?, status: SMAppService.Status,
                                      canRegister: Bool = true) -> (on: Bool, register: Bool)
    {
        let live = status == .enabled || status == .requiresApproval
        let lost = saved == true && !live
        return (live || (lost && canRegister), lost && canRegister)
    }

    private func applyLaunchAtLogin() {
        loginItemProblem = nil
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginItemProblem = error.localizedDescription
            logStore.log("launch at login: \(error.localizedDescription)")
        }
        // Show what's actually in effect, not what was asked for.
        let status = SMAppService.mainApp.status
        if status ==
            .requiresApproval
        {
            loginItemProblem = "Allow RoamRun in System Settings › General › Login Items."
        }
        let on = status == .enabled || status == .requiresApproval
        if on != launchAtLogin {
            syncingLoginItem = true
            launchAtLogin = on
            syncingLoginItem = false
        }
    }

    nonisolated static var unreadableListWarning: String {
        "RoamRun couldn't read its saved devices (profiles.json in \(ProfileStore.directory.path)), or keep a copy of the damaged file, so nothing is saved over it. Check its permissions, then reopen RoamRun."
    }

    nonisolated static var saveFailedWarning: String {
        "RoamRun couldn't save your devices (\(ProfileStore.directory.path)). Changes will be lost when it quits — check the disk and folder permissions."
    }

    /// Saves the device list; a failed write would lose changes at the next launch, so say so.
    /// false: the list couldn't be saved (it is said in the window too).
    @discardableResult
    private func persist() -> Bool {
        guard Snapshot.fakeProfiles == nil else { return true } // screenshot mode's fake devices never reach disk
        defer { syncDeviceControl() }
        if let saved = store.save(base: savedProfiles, wanted: profiles) {
            savedProfiles = saved
            pruning.isOn = true // written and read back: the list is whole
            if saved != profiles { // `roamrun up` had saved a newer endpoint, or devices we never read came back
                let mine = Dictionary(profiles.map {
                    ($0.id, $0)
                }, uniquingKeysWith: { a, _ in
                    a
                })
                let wanted = wasActiveIDs
                let stale = saved.filter { p in
                    mine[p.id].map {
                        $0 != p
                    } ?? false
                }
                profiles = saved
                rebuild(stale)
                // Kept from disk rather than dropped (the list we started from was unreadable): they need bridges.
                for p in saved where bridges[p.id] == nil {
                    capture.ownedHosts.insert(install(newBridge(p)).spoofHost)
                    if wanted.contains(p.id) {
                        autoStart(
                            p.id,
                            live: StatusFile.read(),
                            .restore
                        )
                    } // left on before it went unread
                }
            }
            // Saved, so the file is readable and written again: those two warnings no longer hold.
            if launchWarning == Self.unreadableListWarning || launchWarning == Self
                .saveFailedWarning
            {
                launchWarning = nil
            }
            return true
        }
        logStore.log("couldn't save the device list to \(ProfileStore.directory.path)")
        launchWarning = store.unreadable ? Self.unreadableListWarning : Self.saveFailedWarning
        return false
    }

    /// Stops helpers a crashed run left behind, off the main thread; says what it did.
    func cleanUpLeftoverHelpers() {
        Task {
            let killed = await Task.detached {
                DNSServiceProxy.killOrphanedHelpers()
            }
            .value
            logStore.log(killed == 0 ? "no leftover helpers found" : "stopped \(killed) leftover helper process(es)")
        }
    }
}
