"""Host-only relay tests, plus an opt-in real Docker smoke test."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import uuid

SCRIPT = Path(__file__).resolve().parents[1] / "port_relay.sh"
IMAGE_ID = "sha256:" + "a" * 64

# A stateful fake Docker CLI: calls are recorded, and dangerous actions are
# inspected without ever contacting a real daemon.
FAKE_DOCKER = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
a = sys.argv[1:]
p = Path(os.environ["FAKE_STATE"])
s = json.loads(p.read_text())
with open(os.environ["FAKE_CALLS"], "a") as out:
    out.write(json.dumps(a) + "\n")
def emit(v):
    print(v)
def die():
    print("fake Docker error", file=sys.stderr)
    sys.exit(1)
if a[0] == "info":
    if s.get("daemon_error"): die()
    emit("28.0.0")
elif a[:2] == ["container", "ls"]:
    if s.get("list_error"): die()
    if "--filter" in a:
        emit("NAMES TARGET BIND PORTS STATUS")
    else:
        emit("\n".join(s["containers"]))
elif a[:2] == ["container", "inspect"]:
    fmt, name = a[a.index("--format")+1], a[-1]
    if name in ("agentsandbox", "target-id", "other"):
        if s.get("missing_target"): die()
        if ".State.Paused" in fmt:
            emit("target-id|/agentsandbox|" + s.get("running", "true") + "|" + s.get("paused", "false"))
        elif ".NetworkSettings.Networks" in fmt:
            emit(s.get("networks", "agentsandbox_default|172.20.0.2"))
        else: die()
    elif "new-id" == name:
        emit(s.get("new_state", "true|healthy"))
    else:
        c = next((v for k,v in s["containers"].items() if name in (k,v["id"])), None)
        if c is None: die()
        if ".Config.Labels" in fmt and ".Id" in fmt:
            emit(c["id"] + "|/" + name + "|" + c.get("managed", "") + "|" + c.get("role", ""))
        elif ".State.Running" in fmt:
            emit(c.get("state", "true|healthy"))
        else:
            emit("Relay status")
elif a[:2] == ["network", "inspect"]:
    emit(s.get("network_info", "bridge|false"))
elif a[:2] == ["image", "inspect"]:
    if s.get("image_missing"): die()
    emit("sha256:" + "a"*64)
elif a[:2] == ["image", "pull"]:
    if s.get("pull_error"): die()
    s["image_missing"] = False
    p.write_text(json.dumps(s))
elif a[0] == "run":
    if s.get("run_error"): die()
    emit("new-id")
elif a[:2] == ["container", "rm"]:
    if s.get("replace_error"): die()
    target = a[-1]
    s["containers"] = {k:v for k,v in s["containers"].items() if v["id"] != target}
    p.write_text(json.dumps(s))
elif a[:2] in (["container", "stop"], ["container", "logs"]):
    emit("diagnostics")
else:
    die()
'''


class RelayCLI(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state = self.root / "state.json"
        self.calls = self.root / "calls.jsonl"
        docker = self.root / "docker"
        docker.write_text(FAKE_DOCKER)
        docker.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        FAKE_STATE=str(self.state), FAKE_CALLS=str(self.calls),
                        PORT_RELAY_IMAGE="alpine/socat")
        self.managed = {"id": "old-id", "managed": "true", "role": "port-relay"}
        self.config(containers={})

    def config(self, **kw):
        self.state.write_text(json.dumps({"containers": {}, **kw}))
        self.calls.write_text("")

    def invoke(self, *args, ok=True):
        result = subprocess.run([str(SCRIPT), *args], env=self.env,
                                text=True, capture_output=True, timeout=25)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result

    def history(self):
        return [json.loads(line) for line in self.calls.read_text().splitlines()]

    def run_args(self):
        return next(a for a in self.history() if a[0] == "run")

    def assert_no_mutations(self):
        self.assertFalse(any(a[0] == "run" or a[:2] in
                             (["container", "rm"], ["container", "stop"])
                             for a in self.history()), self.history())

    def test_help_without_docker(self):
        self.invoke("--help")
        self.assertEqual(self.history(), [])

    def test_default_localhost(self):
        self.invoke()
        a = self.run_args()
        self.assertEqual(a[a.index("--name")+1], "port-relay")
        self.assertIn("127.0.0.1:13000:13000/tcp", a)
        self.assertIn("agent-wrangler.ports=13000:13000", a)
        self.assertIn("agentsandbox", a)
        self.assertIn("--read-only", a)
        self.assertIn("--init", a)
        self.assertIn(IMAGE_ID, a)

    def test_named_group_and_distinct_destination(self):
        self.invoke("start", "-r", "rtk", "-p", "01234,8910", "-p", "8080:80")
        a = self.run_args()
        self.assertEqual(a[a.index("--name")+1], "rtk")
        self.assertIn("agent-wrangler.relay-group=rtk", a)
        self.assertIn("agent-wrangler.ports=1234:1234,8910:8910,8080:80", a)
        self.assertEqual(a[-4:], ["agentsandbox", "1234:1234", "8910:8910", "8080:80"])
        self.assertEqual(a.count("-p"), 3)

    def test_inclusive_and_mapped_ranges(self):
        self.invoke("start", "-r", "rtk", "-b", "0.0.0.0",
                    "-p", "13000,14000-14002", "-p", "15000-15002:8000-8002,14007")
        a = self.run_args()
        expected = [(13000, 13000), (14000, 14000), (14001, 14001),
                    (14002, 14002), (15000, 8000), (15001, 8001),
                    (15002, 8002), (14007, 14007)]
        mappings = [f"{host}:{target}" for host, target in expected]
        self.assertEqual(a[-len(mappings):], mappings)
        self.assertEqual(a.count("-p"), len(expected))
        self.assertEqual([a[i+1] for i, arg in enumerate(a) if arg == "-p"],
                         [f"0.0.0.0:{host}:{host}/tcp" for host, _ in expected])
        self.assertIn("agent-wrangler.ports=" + ",".join(mappings), a)
        self.assertIn("ports='" + " ".join(f"{host:04X}" for host, _ in expected) + "'",
                      a[a.index("--health-cmd")+1])

    def test_range_boundaries_and_leading_zeros(self):
        self.invoke("-p", "00001-00002:00500-00501,65534-65535,9000-9000:500")
        a = self.run_args()
        self.assertEqual(a[-5:], ["1:500", "2:501", "65534:65534", "65535:65535",
                                  "9000:500"])
        self.assertIn("NET_BIND_SERVICE", a)

    def test_invalid_ranges_preserve_existing(self):
        invalid = [
            "0-3", "65534-65536", "10000-9999", "10000-10001:9-8",
            "10000-10002:80-81", "10000-10002:80", "10000:80-81",
            "10000-", "-10000", "10000--10002", "10000-10002-10003",
            "10000-10002:", "10000-10002:0-2", "10000-10002:65534-65536",
            "10000-10002,10002", "10000-10002,10001-10003",
            "10001:80,10000-10002:90-92", "00001-00003,3",
            "1-1025", "2000-2999,4000-4024",
        ]
        for spec in invalid:
            with self.subTest(spec=spec):
                self.config(containers={"port-relay": self.managed})
                self.invoke("-p", spec, ok=False)
                self.assert_no_mutations()

    def test_overlap_between_repeated_range_options(self):
        self.config(containers={"port-relay": self.managed})
        result = self.invoke("-p", "15000-15002:8000-8002", "-p", "15002", ok=False)
        self.assertIn("Duplicate host port 15002", result.stderr)
        self.assert_no_mutations()

    def test_maximum_expanded_ports(self):
        self.invoke("-p", "2000-3023")
        a = self.run_args()
        self.assertEqual(a.count("-p"), 1024)
        self.assertEqual(a[-1024], "2000:2000")
        self.assertEqual(a[-1], "3023:3023")

    def test_bind_and_low_ports(self):
        r = self.invoke("-p", "80:8000", "-b", "0.0.0.0")
        a = self.run_args()
        self.assertIn("0.0.0.0:80:80/tcp", a)
        self.assertIn("NET_BIND_SERVICE", a)
        self.assertIn("Warning", r.stderr)

    def test_invalid_inputs_preserve_existing(self):
        for args in [
            ("-p", "0"), ("-p", "65536"), ("-p", "123:456:789"),
            ("-p", "1,1"), ("-p", "01,1"), ("-p", "1,"),
            ("-p", ",1"), ("-p", "1,,2"), ("-p", "1\n2"),
            ("-p", "abc"), ("-p",), ("-p", "--help"), ("-r",),
            ("-b", "127.0.0.999"), ("-b", "localhost"),
            ("-b", "127.00.0.1"), ("-r", "bad/name"),
            ("-c", "bad;name"), ("status", "-p", "1"),
        ]:
            with self.subTest(args=args):
                self.config(containers={"port-relay": self.managed})
                self.invoke(*args, ok=False)
                self.assert_no_mutations()

    def test_network_ambiguity_and_explicit_selection(self):
        networks = "one|172.20.0.2\ntwo|172.21.0.2"
        self.config(networks=networks, containers={"port-relay": self.managed})
        self.invoke(ok=False)
        self.assert_no_mutations()
        self.invoke("-n", "two")
        a = self.run_args()
        self.assertEqual(a[a.index("--network")+1], "two")
        self.assertIn("agentsandbox", a)

    def test_builtin_bridge_ip_fallback(self):
        self.config(networks="bridge|172.17.0.2")
        self.invoke()
        self.assertEqual(self.run_args()[-2], "172.17.0.2")

    def test_target_and_network_failures_preserve_existing(self):
        for kw in [
            {"missing_target": True}, {"running": "false"}, {"paused": "true"},
            {"networks": ""}, {"networks": "host|"},
            {"networks": "other|172.20.0.2", "network_info": "macvlan|false"},
            {"network_info": "bridge|true"},
            {"image_missing": True, "pull_error": True}, {"daemon_error": True},
            {"list_error": True},
        ]:
            with self.subTest(kw=kw):
                self.config(containers={"port-relay": self.managed}, **kw)
                self.invoke(ok=False)
                self.assert_no_mutations()

    def test_wrong_network_and_same_target_name(self):
        self.invoke("-n", "nonmember", ok=False)
        self.invoke("-r", "agentsandbox", ok=False)
        self.assert_no_mutations()

    def test_refuse_unlabeled_container(self):
        for command in ("start", "restart", "stop", "status", "logs"):
            with self.subTest(command=command):
                self.config(containers={"port-relay": {"id": "unrelated"}})
                self.invoke(command, ok=False)
                self.assert_no_mutations()

    def test_replacement_only_removes_selected_id(self):
        self.config(containers={"rtk": self.managed, "notebook": {
            **self.managed, "id": "other-id"}})
        self.invoke("restart", "-r", "rtk", "-p", "1234,8910")
        h = self.history()
        removals = [a for a in h if a[:2] == ["container", "rm"]]
        self.assertEqual(removals, [["container", "rm", "-f", "--", "old-id"]])
        self.assertLess(next(i for i,a in enumerate(h) if a[:2] == ["image", "inspect"]),
                        h.index(removals[0]))
        self.assertEqual(list(json.loads(self.state.read_text())["containers"]), ["notebook"])

    def test_stop_status_logs_and_list(self):
        self.config(containers={"rtk": self.managed})
        self.invoke("status", "-r", "rtk")
        self.invoke("logs", "-r", "rtk")
        self.invoke("list")
        self.assertTrue(any("label=agent-wrangler.role=port-relay" in a for a in self.history()))
        self.invoke("stop", "-r", "rtk")
        self.assertIn(["container", "rm", "-f", "--", "old-id"], self.history())
        self.invoke("stop", "-r", "rtk")
        self.invoke("status", "-r", "rtk", ok=False)

    def test_unhealthy_start_reports_failure(self):
        self.config(new_state="true|unhealthy")
        r = self.invoke(ok=False)
        self.assertIn("failed to become healthy", r.stderr)
        self.assertIn(["container", "stop", "--time", "3", "--", "new-id"], self.history())

    def test_status_unhealthy(self):
        self.config(containers={"port-relay": {**self.managed, "state": "true|unhealthy"}})
        self.invoke("status", ok=False)

    def test_health_command_checks_listening_socket(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
            self.invoke("-p", str(port))
            a = self.run_args()
            check = a[a.index("--health-cmd")+1]
            self.assertNotEqual(subprocess.run(["sh", "-c", check]).returncode, 0)
            sock.listen()
            self.assertEqual(subprocess.run(["sh", "-c", check]).returncode, 0)
        self.assertNotEqual(subprocess.run(["sh", "-c", check]).returncode, 0)

    def test_supervisor_exits_if_a_listener_dies(self):
        self.invoke("-p", "1234,8910")
        a = self.run_args()
        supervisor = a[a.index("-c")+1]
        fake_socat = self.root / "socat"
        fake_socat.write_text("#!/bin/sh\ncase \"$1\" in *1234*) exit 42;; esac\nexec sleep 60\n")
        fake_socat.chmod(0o755)
        result = subprocess.run(["sh", "-c", supervisor, "relay",
                                 "agentsandbox", "1234:1234", "8910:8910"],
                                env=self.env, text=True, capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("listener", result.stderr)


@unittest.skipUnless(os.environ.get("AW_TEST_DOCKER") == "1" and shutil.which("docker"),
                     "set AW_TEST_DOCKER=1 on a development Docker host")
class DockerSmoke(unittest.TestCase):
    def test_live_relay_groups(self):
        suffix = uuid.uuid4().hex[:10]
        network = f"aw-test-{suffix}"
        target = f"{network}-target"
        rtk = f"{network}-rtk"
        notebook = f"{network}-notebook"
        image = os.environ.get("PORT_RELAY_IMAGE", "alpine/socat")

        def docker(*args, check=True):
            return subprocess.run(["docker", *args], text=True, capture_output=True,
                                  check=check, timeout=120).stdout.strip()

        def relay(*args):
            return subprocess.run([str(SCRIPT), *args], text=True, capture_output=True,
                                  check=True, timeout=120).stdout

        def free_ports():
            # Reserve an adjacent pair plus one independent port while choosing.
            # As with any dynamic host-port selection, a race remains after release.
            for _ in range(100):
                with socket.socket() as first, socket.socket() as second, socket.socket() as third:
                    first.bind(("127.0.0.1", 0))
                    port = first.getsockname()[1]
                    if port == 65535:
                        continue
                    try:
                        second.bind(("127.0.0.1", port + 1))
                        third.bind(("127.0.0.1", 0))
                    except OSError:
                        continue
                    return port, port + 1, third.getsockname()[1]
            self.fail("Could not find two adjacent free host ports.")

        def echo(port):
            with socket.create_connection(("127.0.0.1", port), timeout=3) as s:
                s.sendall(b"relay-smoke-test")
                s.shutdown(socket.SHUT_WR)
                data = b""
                while True:
                    chunk = s.recv(1024)
                    if not chunk:
                        break
                    data += chunk
                self.assertEqual(data, b"relay-smoke-test")

        def cleanup():
            for name in (rtk, notebook, target):
                docker("rm", "-f", name, check=False)
            docker("network", "rm", network, check=False)

        self.addCleanup(cleanup)
        docker("network", "create", network)
        target_id = docker("run", "-d", "--name", target, "--network", network,
                           "--entrypoint", "/bin/sh", image, "-c",
                           "socat TCP4-LISTEN:1234,fork,reuseaddr EXEC:/bin/cat & "
                           "socat TCP4-LISTEN:1235,fork,reuseaddr EXEC:/bin/cat & wait")
        p1, p2, p3 = free_ports()
        relay("start", "-c", target, "-r", rtk, "-p", f"{p1}-{p2}:1234-1235")
        relay("start", "-c", target, "-r", notebook, "-p", f"{p3}:1234")
        for port in (p1, p2, p3):
            echo(port)
        self.assertIn(rtk, relay("list"))
        self.assertIn(notebook, relay("list"))
        relay("stop", "-r", rtk)
        echo(p3)
        self.assertEqual(docker("inspect", "-f", "{{.Id}}|{{.State.Running}}", target),
                         f"{target_id}|true")
        relay("stop", "-r", notebook)


if __name__ == "__main__":
    unittest.main()
