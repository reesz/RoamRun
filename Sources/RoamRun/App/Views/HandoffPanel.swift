import SwiftUI

struct HandoffPanel: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var handoff: CellularHandoff
    let profile: DeviceProfile
    let status: BridgeStatus

    private var current: HandoffEvent? {
        handoff.device == profile.id ? handoff.event : nil
    }

    private var active: Bool {
        handoff.active(profile.id) || (Snapshot.fakeProfiles != nil && current != nil)
    }

    private var reason: String? {
        handoff.reason(profile, status: status)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            let event = current?.display(at: now)
            let accent = color(event)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 32, height: 32)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Cellular handoff").font(.headline)
                        Text(event?.caption ?? "Prepare on this Wi-Fi")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(event == nil ? Color.secondary : accent)
                    }
                    Spacer(minLength: 4)
                    if !active, event != nil {
                        Button("Dismiss") {
                            handoff.dismiss()
                        }.buttonStyle(.borderless)
                    }
                    if active, handoff.checkingOnly {
                        Button("Cancel check") {
                            handoff.stop(profile.id)
                        }
                    } else {
                        Toggle("Cellular handoff", isOn: Binding(get: {
                            active
                        }, set: { on in
                            if on {
                                handoff.start(profile, status: status)
                            } else {
                                handoff.stop(profile.id)
                            }
                        }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled((!active && reason != nil) || event?.phase == .stopping)
                        .help(active ? "Stop keepalive and release this phone’s filter" : reason ??
                            "Prepare a Tailscale tunnel before leaving Wi-Fi")
                    }
                }
                if let event {
                    if [.checking, .authorizing, .stopping, .restoring].contains(event.phase) {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                    Text(event.instruction)
                        .font(.callout.weight(event.phase == .ready ? .semibold : .regular))
                        .foregroundStyle(event.phase == .ready ? accent : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if event.phase == .failed, event.message?.hasPrefix("No direct Tailscale endpoint") == true,
                       reason == nil
                    {
                        Text("Only on the same trusted Wi-Fi, match a recent route against a live pairing socket.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Check recent route and retry") {
                            handoff.start(profile, status: status, recentRoute: true)
                        }
                    }
                    if [.bridging, .ready, .restoring, .holding, .retrying].contains(event.phase) {
                        metrics(event, at: now)
                    }
                } else {
                    Text(reason ??
                        "Temporarily filters local pairing and Bonjour for this phone. The filter expires in 10 minutes. On cellular, keepalive uses data for up to an hour.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !active, reason == nil {
                    Button("Check connection") {
                        handoff.start(profile, status: status, checkOnly: true)
                    }
                    .help("Run the app’s preflight without applying a filter. See Activity log for details.")
                }
            }
            .padding(14)
            .background(accent.opacity(active ? 0.065 : 0.025), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(accent.opacity(active ? 0.36 : 0.18)))
        }
    }

    private func color(_ event: HandoffEvent?) -> Color {
        switch event?.phase {
        case .ready, .holding: scheme == .light ? Color(red: 0.02, green: 0.43, blue: 0.25) : .mint
        case .retrying, .disconnected, .failed: scheme == .light ? Color(red: 0.67, green: 0.30, blue: 0.03) : .orange
        case .finished: .secondary
        default: scheme == .light ? Color(red: 0.04, green: 0.34, blue: 0.71) : .cyan
        }
    }

    private func metrics(_ event: HandoffEvent, at now: Date) -> some View {
        let cellular = event.phase == .holding || event.phase == .retrying
        let live = (event.links ?? 0) > 0
        let checked = event.checked.map {
            max(0, Int(now.timeIntervalSince1970 - $0))
        }
        return VStack(spacing: 9) {
            Divider()
            HStack(spacing: 8) {
                metric("Local filter", symbol: "line.3.horizontal.decrease.circle",
                       value: cellular ? "Released" : "\(event.packets ?? 0) blocked", lit: !cellular)
                metric("Tunnel", symbol: "point.3.connected.trianglepath.dotted",
                       value: live ? "Live" : "Waiting", lit: live)
                metric("Xcode", symbol: "hammer",
                       value: checked.map {
                           "\($0)s ago"
                       } ?? "Waiting", lit: (checked ?? 99) <= 16)
                metric(cellular ? "Keepalive" : "Rollback", symbol: "timer",
                       value: event.remaining(at: now), lit: true)
            }
        }
    }

    private func metric(_ title: String, symbol: String, value: String, lit: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .foregroundStyle(lit ? color(current) : .secondary)
                    .accessibilityHidden(true)
                Text(title).foregroundStyle(.secondary)
            }
            .font(.caption)
            Text(value)
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(lit ? Color.primary : .secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct HandoffMenuItem: View {
    @ObservedObject var handoff: CellularHandoff
    let profile: DeviceProfile
    let show: () -> Void

    var body: some View {
        let active = handoff.active(profile.id)
        let event = handoff.device == profile.id ? handoff.event?.display(at: .now) : nil
        Button {
            if active {
                handoff.stop(profile.id)
            } else {
                show()
            }
        } label: {
            if active {
                Label(
                    handoff.checkingOnly ? "Cancel connection check" : "Stop Handoff · \(event?.caption ?? "Starting")",
                    systemImage: "stop.circle"
                )
            } else {
                Label(event?.caption ?? "Cellular Handoff…", systemImage: "antenna.radiowaves.left.and.right")
            }
        }
    }
}
