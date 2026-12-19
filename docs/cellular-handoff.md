# Cellular handoff on the same Wi-Fi

This fork adds **Cellular handoff** to an iPhone's detail page in RoamRun. Open the device from the menu bar. This experiment handles one phone at a time. It does not change the router, publish builds or install apps on the phone.

**You can start on the Mac’s Wi-Fi.** Keep Wi-Fi on when you unplug USB. The global cellular setting allows an existing bridge to continue over mobile data. The per-phone switch prepares that bridge before you leave.

## Install this fork

Use the `feature/cellular-handoff` branch on a local APFS volume. You need an Apple silicon Mac, full Xcode 26 or newer with device support, [rustup](https://rustup.rs/), and the [Tailscale app](https://tailscale.com/download) on both devices. The Makefile selects the pinned Rust toolchain. From the root of your checkout, run these steps for a fresh install.

```sh
(
  set -eu
  test "$(git branch --show-current)" = feature/cellular-handoff
  app="$HOME/Applications/RoamRun Handoff.app"
  test ! -e "$app" && test ! -L "$app" || exit 1
  make app SIGN_ID=-
  codesign --verify --deep --strict RoamRun.app
  cmp Resources/deploy-ios-bridge RoamRun.app/Contents/Resources/deploy-ios-bridge
  mkdir -p "$HOME/Applications" "$HOME/.local/bin"
  ditto RoamRun.app "$app"
  codesign --verify --deep --strict "$app"
  ln -s "$app/Contents/MacOS/RoamRun" "$HOME/.local/bin/roamrun"
  "$HOME/.local/bin/roamrun" version
)
```

Put `$HOME/.local/bin` first on your PATH. Preserve an existing CLI link if it belongs to another installation. Quit any other running copy, then run `open "$HOME/Applications/RoamRun Handoff.app"`. This build uses local ad hoc signing. After updates, macOS may ask for permissions again. Rebuild from this branch to update. The helper is included in the app.

## Before leaving Wi-Fi

1. Pair the phone with Xcode, connect both devices to Tailscale, disconnect USB and keep the phone unlocked. Allow local network access in macOS if requested.
2. In RoamRun, enable **Settings → Network → Keep debugging on cellular**. Start the bridge and wait for **On this Wi‑Fi**.
3. Use **Check connection** on the phone’s page to test from the running app without applying a filter. After **Connection check passed**, leave Wi-Fi on. For a live handoff, switch on **Cellular handoff** and approve the macOS administrator prompt. Local pairing and Bonjour announcements from this phone are temporarily filtered on this Mac. Other local discovery features for the phone may be affected.
4. Keep Wi-Fi on until the **Cellular handoff** panel says **Ready to switch**. That requires an established data connection and a successful Xcode device query. **On this Wi-Fi**, a green Tailscale indicator and `ready=true` alone cannot confirm handoff. Disable Wi-Fi on the phone only. Leave cellular data and Tailscale on. Detection may take a minute.
5. On **Cellular active**, the temporary filter has been removed. The helper checks Xcode about every seven seconds for up to an hour. This uses mobile data and battery. If the tunnel closes or the phone sleeps, rejoin Wi-Fi to establish a new session.

Turn the same switch off to stop early, or use **Stop Handoff** in the menu bar. Rejoin Wi-Fi to resume local discovery. Stopping checks may cause an idle cellular session to close.

The app checks the selected profile, the current Tailscale endpoint and local pairing. When Tailscale keeps a public route after a handoff, the app may offer **Check recent route and retry**. Use that option only on the same trusted Wi-Fi. It needs a visible LAN neighbor, repeated route records and a live pairing socket. It rejects ambiguous matches.

## Check an IPv4 or IPv6 pairing

macOS can choose either address family for RemotePairing. Keep the iPhone on the Mac’s Wi-Fi and unplug USB. At **On this Wi-Fi**, run this check with the saved phone name. It verifies connectivity and parses the proposed filter rules without loading them or requesting administrator privileges.

```sh
app="$HOME/Applications/RoamRun Handoff.app"
/usr/bin/python3 -IB "$app/Contents/Resources/deploy-ios-bridge" check "Test Phone" --bonjour
```

The helper matches an established `remotepairingd` connection on the saved port to the selected Tailscale peer’s LAN neighbor. A link-local IPv6 connection still works. If macOS chose IPv4, the helper also requires all of the following.

- A single private LAN IPv4 address for that neighbor and a matching result for the phone’s saved Bonjour hostname.
- A route through the same interface, a successful Xcode query for the saved UDID and no other Tailscale peer using that neighbor.
- The same peer key, route endpoint, neighbor addresses and live pairing connection when checked again.

A failed check leaves the filter off. If Bonjour disagrees, check the selected profile and its saved peer. If the route changes, keep the phone awake and retry once the LAN path is stable. A different phone passing the check cannot authorize this one.

These are preflight checks. Once the filter is active the direct socket can close. The handoff panel then checks the live Tailscale tunnel and Xcode. **A passing preflight alone does not mean you can switch off Wi-Fi.**

## macOS 27 and an empty IPv4 neighbor table

On macOS 27, a GUI app may see zero IPv4 neighbors even with Local Network access enabled. Terminal can still see them. Apple describes the separate [Network Topology Observation capability](https://developer.apple.com/forums/thread/822025?page=2). The local build can check one phone without that capability. Keep Local Network enabled.

When the IPv4 table is empty, the app checks the **current** private IPv4 address of the selected Tailscale peer. The phone’s saved Bonjour hostname must resolve to exactly that IPv4 address. The helper checks the routes for the private addresses, the interface scope of any link-local address and any visible neighbor evidence. It rejects a shared endpoint, a different interface and changing addresses. A relay or historical route cannot authorize this path.

The helper checks the live pairing socket. If macOS exposes none on the saved port, it matches a current Bonjour service and port to the system pairing daemon’s record for the saved device. The instance name can rotate, so it refreshes a missing match once. A conflicting identity stops the check immediately. In both cases Xcode must confirm a connected, paired local network session for the saved UDID. A visible socket for another phone alone fails the check.

After activation the app reports whether its own data relay received traffic from this phone. A listening port alone is insufficient. The helper requires a fresh status from the app and successful Xcode checks. Only the live switch can request administrator approval. **Check connection** never runs the administrator script.

## If the panel stays on Waiting for approval

The helper sends progress and diagnostics on separate pipes. Earlier builds could leave the panel waiting for a diagnostic after the user approved the filter. Install the updated **whole app** so the panel and helper both receive the fix. Comparing only the helper misses changes to the app.

After approval, **Preparing tunnel** should appear as soon as the helper sees the active filter. The **Activity log** records phase changes. Keep Wi-Fi on until the live panel shows **Ready to switch**. A past log entry, a packet count or a ready bridge alone cannot confirm that the phone is still ready.

If the panel still shows **Waiting for approval** after approval, keep Wi-Fi on and check the bundled helper’s `status` command. If the filter is active but the panel stays frozen, choose **Stop Handoff**, verify **Temporary filter off**, and report the last **Cellular handoff** phase. Do not start a second filter.

## If Terminal succeeds but the app fails

Open the selected phone’s **Activity log** and click **Check connection**. It starts the bundled helper in the same app environment as the switch. It does not request administrator privileges, start keepalive or load filter rules. Use **Cancel check** to stop. A live handoff always checks again.

The helper sets `TERM=dumb` for the Tailscale subprocess if the parent has no terminal setting. This selects CLI mode for the combined Mac app and CLI. After waking the peer, the helper polls for up to 15 seconds for the selected peer’s current endpoint to match a LAN neighbor. The latest status, pairing and identity checks must still pass.

| Cellular handoff log entry | What to check |
| --- | --- |
| `endpoint missing` | Tailscale did not report a current direct endpoint at that sample. Leave Wi-Fi on while it retries. |
| `endpoint private IPv4` and `no match` | Wait for the final result. With zero IPv4 neighbors the app can still verify the selected phone through Bonjour. If the check ends here, verify the installed bundle and Local Network access. |
| `Verified the selected phone through Bonjour and Xcode` | The targeted check succeeded. Wait for **Connection check passed** before starting the live handoff. |
| `No visible pairing socket or unique Apple pairing record` | Keep Wi-Fi on. Check Xcode’s wireless connection and the saved device mapping. Reopen the phone’s page and retry when macOS sees its Bonjour service. |
| `macOS filter request failed` | The live approval or filter step failed. Record the numeric code and verify rollback. An unrelated Apple Events log entry during preflight cannot establish this failure. |
| `matched` | The endpoint was found. Check the subsequent log entry for pairing, Xcode or rule validation errors. |
| `JSONDecodeError` | Check the reported component, app build and Tailscale CLI mode. |

The app drains stderr and keeps tagged summaries, exception types and stage information. It discards raw tracebacks and command output. Share only the **Cellular handoff** lines. Other Activity log entries may contain identifiers. A successful `--recent-route` check can still use the current route. Historical lookup only runs after the direct check times out and recent-route matching was explicitly requested.

## If the phone disappears

1. Rejoin the Mac’s Wi-Fi, keep the phone unlocked and check Tailscale on both devices. A lost session needs Wi-Fi again. A second network is unnecessary. Stop an interrupted handoff and allow the filter to clear.
2. Verify the running app is the Handoff build. Check the phone’s saved Tailscale mapping, Xcode pairing and macOS Local Network permission. Run `roamrun status iPhone --json` and `roamrun doctor iPhone` with the saved name. If the switch is missing, verify that the profile is an iPhone using the Tailscale provider. Follow any disabled-switch explanation.
3. Use **Start Bridge** and return to **On this Wi-Fi**. Retry the steps above. If handoff fails, keep Wi-Fi on and investigate the panel’s specific error.
4. For a live test, verify **Cellular active**, **Local filter → Released**, **Tunnel → Live** and repeated fresh **Xcode** checks for at least two minutes after release. Confirm `state=ready`, `network=cellular` and `ready=true` in the status output. End with **Stop Handoff**, rejoin Wi-Fi and verify local Xcode access.

## Refresh an existing agent skill

Rebuild and replace the fork app after updating the checkout. Check the bundled instructions with `roamrun init --print`. If an older RoamRun-managed skill is installed, review local changes, then refresh it with `roamrun init --client codex` or `roamrun init --client claude`. Update symlinked skills at their source. Start a fresh agent session. The separate `deploy-ios` skill links to its own checkout.

## Implementation and verification

The bundled helper uses macOS system Python 3, Xcode, the Tailscale app and a temporary Packet Filter anchor. Only the scoped filter needs administrator approval. The filter has a ten-minute limit and an independent cleanup check. The app does not load a script from the user's shell path. The standalone command, if installed, is separate.

Run `make test` and `/usr/bin/python3 -IB scripts/test-handoff.py`. The latter simulates filter operations in a temporary directory. Build from an APFS checkout with `make app`. If keeping the source on exFAT, copy it to a local build directory first. See [the build guide](install.md) for toolchain requirements.

The custom build and upstream app share the same bundle identifier and profiles. Run one copy at a time. Keep the official app available for reverting. A developer build may need fresh macOS permissions. Upstream updates do not automatically include this feature.
