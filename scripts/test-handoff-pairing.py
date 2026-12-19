"""Reproduce the two-phone preflight with synthetic OS output. Never contact a device."""
import base64
import contextlib
import io
import ipaddress
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


helper = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Resources/deploy-ios-bridge"))
g = helper["discover"].__globals__
LAN, OTHER = "10.23.0.7", "10.23.0.8"
V6 = "fe80::77"
TAIL = ipaddress.ip_network("100.64.0.0/10")
KEY = "11" * 32
TAG = base64.b64encode(bytes.fromhex(KEY)).decode()[:5]


def connection(host, port=49152, owner="remotepairingd", state="ESTABLISHED"):
    family = "tcp6" if ":" in host else "tcp4"
    return f"{family} 0 0 local.42319 {host}.{port} {state} 0 0 {owner}:345"


class LaunchTests(unittest.TestCase):
    def test_tailscale_gets_cli_environment_even_without_a_terminal(self):
        with tempfile.TemporaryDirectory() as directory:
            tool = Path(directory) / "Tailscale"
            tool.write_text('#!/usr/bin/python3 -IB\nimport os\nprint(os.environ.get("TERM") or "GUI", end="")\n')
            tool.chmod(0o700)
            for term, expected in [(None, "dumb"), ("", "dumb"), ("xterm", "xterm")]:
                env = {} if term is None else {"TERM": term}
                with self.subTest(term=term), patch.dict(os.environ, env, clear=True), patch.dict(g, TS=str(tool)):
                    self.assertEqual(helper["output"](str(tool), "status", "--json"), expected)
                    self.assertEqual(os.environ.get("TERM"), term)


class PairingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.profile = dict(id="one", udid="PHONE-1", displayName="Test Phone", providerIP=str(TAIL[7]),
                            providerHostName="phone", bonjourHost="phone.local.", remotePairingPort=49152)
        self.peer = dict(Online=True, OS="iOS", HostName="phone", DNSName="phone.test.",
                         TailscaleIPs=[str(TAIL[7])], CurAddr=LAN + ":44321", PublicKey="nodekey:" + KEY)
        self.other = dict(self.peer, HostName="other", DNSName="other.test.", TailscaleIPs=[str(TAIL[8])],
                          CurAddr=OTHER + ":44322", PublicKey="nodekey:" + "22" * 32)
        self.arp = [f"? ({LAN}) at 2:0:0:0:0:7 on en0 ifscope [ethernet]",
                    f"? ({OTHER}) at 2:0:0:0:0:8 on en0 ifscope [ethernet]"]
        self.ndp = [f"{V6}%en0 02:00:00:00:00:07 en0 10s", "fd00::7 02:00:00:00:00:07 en0 10s"]
        self.sockets = [connection(LAN), connection(OTHER)]
        self.bonjour = [LAN]
        self.route = "en0"
        self.logs = [f"[{TAG}] now using {LAN}:44321"] * 2
        self.xcode = True
        patches = [
            patch.dict(g, BASE=self.home / "RoamRun", output=self.output,
                       read_bridge=lambda p: {"state": "local"}, check_device=lambda p: self.xcode),
            patch.object(socket, "create_connection"),
            patch.object(socket, "getaddrinfo", side_effect=self.resolve),
            patch.object(g["time"], "sleep"),
            patch.object(subprocess, "Popen", side_effect=AssertionError("unexpected process")),
        ]
        for item in patches:
            item.start()
            self.addCleanup(item.stop)

    def output(self, command, *args, deadline=None):
        return {
            g["TS"]: json.dumps({"Peer": {"a": self.peer, "b": self.other}}),
            "/usr/sbin/arp": "\n".join(self.arp),
            "/usr/sbin/ndp": "\n".join(self.ndp),
            "/usr/sbin/netstat": "\n".join(self.sockets),
            "/usr/bin/log": "\n".join(json.dumps({"eventMessage": msg}) for msg in self.logs),
            "/sbin/route": "  interface: " + self.route,
        }[command]

    def resolve(self, host, port, *args, **kwargs):
        self.assertEqual(host, "phone.local.")
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip, port)) for ip in self.bonjour]

    def preflight(self, recent=False):
        return helper["discover"](self.profile, recent)

    def test_ui_check_finishes_without_applying_rules_or_requesting_admin(self):
        argv = ["helper", "check", self.profile["displayName"], "--bonjour", "--ui-events", "--profile-id", "one"]
        def syntax_only(args, **kwargs):
            self.assertEqual(args[:2], ["/sbin/pfctl", "-n"])
            return subprocess.CompletedProcess(args, 0)
        buf = io.StringIO()
        with patch.object(sys, "argv", argv), patch.dict(g, load_profile=lambda name: self.profile), \
                patch.object(subprocess, "run", syntax_only), contextlib.redirect_stdout(buf), \
                contextlib.redirect_stderr(io.StringIO()), patch.object(g["signal"], "signal"):
            helper["main"]()
        phases = [json.loads(line.split(" ", 1)[1])["phase"] for line in buf.getvalue().splitlines()
                  if line.startswith("@handoff ")]
        self.assertEqual(phases, ["checking", "checked"])

    def test_idle_peer_becomes_direct_after_ten_seconds(self):
        self.peer["CurAddr"] = ""
        clock = [0]
        def wait(seconds):
            clock[0] += seconds
            if clock[0] >= 10:
                self.peer["CurAddr"] = LAN + ":44321"
        with patch.object(g["time"], "monotonic", lambda: clock[0]), patch.object(g["time"], "sleep", wait):
            self.assertIn(LAN, self.preflight()[1])
        self.assertGreaterEqual(clock[0], 10)
        self.assertLessEqual(clock[0], 15)

    def test_waits_for_neighbor_even_with_a_direct_endpoint(self):
        rows, self.arp = self.arp, []
        def wait(seconds):
            if wait_mock.call_count >= 3:
                self.arp = rows
        with patch.object(g["time"], "sleep", side_effect=wait) as wait_mock:
            self.assertIn(LAN, self.preflight()[1])

    def test_route_wait_is_bounded_and_reports_only_categories(self):
        for endpoint, kind in [("", "missing"), (LAN + ":44321", "private IPv4")]:
            self.peer["CurAddr"] = endpoint
            self.arp = []
            now = [0]
            def wait(seconds):
                now[0] += seconds
                self.assertLessEqual(now[0], 15)
            err = io.StringIO()
            with self.subTest(kind=kind), patch.dict(g, GUI=True), contextlib.redirect_stderr(err), \
                    contextlib.redirect_stdout(io.StringIO()), patch.object(g["time"], "monotonic", lambda: now[0]), \
                    patch.object(g["time"], "sleep", wait), self.assertRaisesRegex(SystemExit, "No direct") as caught:
                self.preflight()
            self.assertIn(kind, str(caught.exception))
            self.assertIn(kind, err.getvalue())
            self.assertNotIn(LAN, err.getvalue())
            self.assertNotIn(KEY, err.getvalue())
            self.assertNotIn(self.profile["displayName"], err.getvalue())

    def test_cli_gui_output_has_a_specific_safe_error(self):
        def wrong_mode(*args, **kwargs):
            return "The Tailscale GUI failed to start (sensitive details)"
        with patch.dict(g, output=wrong_mode), self.assertRaisesRegex(SystemExit, "Tailscale.*JSONDecodeError") as caught:
            self.preflight()
        self.assertNotIn("sensitive details", str(caught.exception))

    def test_cancellation_and_changed_bridge_stop_discovery(self):
        with patch.dict(g, cancelled=lambda: True), self.assertRaises(SystemExit):
            self.preflight()
        states = iter(["local", "off"])
        with patch.dict(g, read_bridge=lambda p: {"state": next(states, "off")}), self.assertRaises(SystemExit):
            self.preflight()

    def test_ipv4_pairing_limits_rules_to_the_selected_phone(self):
        iface, hosts, port = self.preflight()
        self.assertEqual((iface, set(hosts), port), ("en0", {LAN, V6, "fd00::7"}, 49152))
        rules = helper["rules_for"](iface, hosts, port, True)
        self.assertIn("to " + LAN + " port = 49152", rules)
        self.assertNotIn(OTHER, rules)
        self.assertNotIn(str(TAIL[7]), rules)

    def test_no_ipv6_neighbor_is_required_for_an_exact_ipv4_match(self):
        self.ndp = []
        self.assertEqual(self.preflight(), ("en0", [LAN], 49152))

    def test_link_local_socket_still_works(self):
        self.sockets = [connection(V6 + "%en0"), connection(OTHER)]
        self.bonjour = []
        self.assertIn(V6, self.preflight()[1])
        self.peer["CurAddr"] = ""
        self.assertIn(V6, self.preflight(recent=True)[1])

    def test_ipv4_link_local_cannot_skip_identity_checks(self):
        host = "169.254.12.3"
        self.peer["CurAddr"] = host + ":44321"
        self.arp = [self.arp[0].replace(LAN, host)]
        self.sockets = [connection(host)]
        with self.assertRaises(SystemExit):
            self.preflight()

    def test_ipv4_requires_stable_evidence_after_xcode_check(self):
        def drop_socket(_):
            self.sockets = [connection(OTHER)]
            return True

        def change_neighbor(_):
            self.arp[0] = self.arp[0].replace("0:7 on", "0:9 on")
            return True

        def change_route(_):
            self.peer["CurAddr"] = ""
            return True

        for action in (drop_socket, change_neighbor, change_route):
            with self.subTest(action=action.__name__), patch.dict(g, check_device=action), \
                    self.assertRaisesRegex(SystemExit, "changed"):
                self.preflight()
            self.sockets = [connection(LAN), connection(OTHER)]
            self.arp[0] = self.arp[0].replace("0:9 on", "0:7 on")
            self.peer["CurAddr"] = LAN + ":44321"

    def test_never_use_another_phone_or_a_non_pairing_connection(self):
        for row in [connection(OTHER), connection(LAN, port=49153), connection(LAN, owner="other"),
                    connection(LAN, owner="notremotepairingd"), connection(LAN, state="CLOSE_WAIT"),
                    connection("fd00::7")]:
            with self.subTest(row=row), self.assertRaises(SystemExit):
                self.sockets = [row]
                self.preflight()

    def test_ipv4_needs_one_matching_local_name(self):
        for self.bonjour in [[], [OTHER], [LAN, OTHER]]:
            with self.subTest(results=self.bonjour), self.assertRaises(SystemExit):
                self.preflight()
        self.profile["bonjourHost"] = "untrusted.invalid"
        with self.assertRaises(SystemExit):
            self.preflight()

    def test_ipv4_resolution_failure_cannot_authorize_filtering(self):
        with patch.object(socket, "getaddrinfo", side_effect=socket.gaierror()), \
                self.assertRaisesRegex(SystemExit, "Bonjour"):
            self.preflight()

    def test_ipv4_requires_an_unambiguous_interface_and_peer(self):
        for extra in [f"? ({LAN}) at 2:0:0:0:0:9 on en1", "? (10.23.0.9) at 2:0:0:0:0:7 on en0"]:
            with self.subTest(extra=extra), self.assertRaises(SystemExit):
                self.arp.append(extra)
                self.preflight()
            self.arp.pop()
        self.route = "en1"
        with self.assertRaises(SystemExit):
            self.preflight()
        self.route = "en0"
        self.other["CurAddr"] = LAN + ":44322"
        with self.assertRaises(SystemExit):
            self.preflight()

    def test_unreachable_selected_udid_and_pending_jobs_stop_ipv4(self):
        self.xcode = False
        with self.assertRaises(SystemExit):
            self.preflight()
        self.xcode = True
        job = self.home / "DeployIOS/queue/test/job.json"
        job.parent.mkdir(parents=True)
        job.touch()
        with self.assertRaisesRegex(SystemExit, "Pending"):
            self.preflight()

    def test_recent_route_is_opt_in_and_requires_independent_evidence(self):
        self.peer["CurAddr"] = ""
        with self.assertRaises(SystemExit):
            self.preflight()
        self.assertIn(LAN, self.preflight(recent=True)[1])
        self.bonjour = [OTHER]
        with self.assertRaises(SystemExit):
            self.preflight(recent=True)
        self.bonjour = [LAN]
        self.logs.append(f"[other] now using {LAN}:44321")
        with self.assertRaises(SystemExit):
            self.preflight(recent=True)


if __name__ == "__main__":
    unittest.main()
