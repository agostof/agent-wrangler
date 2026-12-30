"""Host-only tests for optional Podman configuration and helper command safety."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
INIT = ROOT / "podman/init.sh"
CLI = ROOT / "podman/aw-podman"
GRAPH = "/var/lib/aw-podman/data/storage"
RUNROOT = "/run/aw-podman/containers"
PROC = "/proc:/proc:ro,rbind,rprivate,noexec,nosuid,nodev"

# No real Podman or Docker is invoked by these tests.
FAKE_PODMAN = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_CALLS"],"a") as f:
    f.write(json.dumps(sys.argv[1:])+"\n")
if sys.argv[2:] == ["info","--format","json"]:
    print(os.environ["FAKE_INFO"])
'''

class MappingTests(unittest.TestCase):
    def test_valid_disjoint_ranges(self):
        for uid, gid, start in [(1000,1000,100000),
                                (12345,54321,100000),
                                (100000,1000,200000),
                                (1000,165535,200000),
                                (100000,200000,300000),
                                (200000,165535,300000),
                                (165536,99999,100000),
                                (4294967294,400000,100000)]:
            with self.subTest(uid=uid, gid=gid):
                proc = subprocess.run(["bash", str(INIT), "map", str(uid), str(gid)],
                                      capture_output=True, text=True, check=True)
                self.assertEqual(int(proc.stdout), start)
                for value in uid, gid:
                    self.assertFalse(start <= value < start + 65536)

    def test_bad_ids_rejected(self):
        for bad in ["0", "-1", "", "001000", "a", "1+2", "4294967295", "999999999999999999999"]:
            for ids in [(bad, "1000"), ("1000", bad)]:
                with self.subTest(ids=ids):
                    proc = subprocess.run(["bash", str(INIT), "map", *ids],
                                          capture_output=True, text=True)
                    self.assertNotEqual(proc.returncode, 0)

    def test_shell_syntax(self):
        for path in [INIT, CLI, ROOT / "docker-entrypoint.sh", ROOT / "tests/podman-smoke.sh"]:
            subprocess.run(["bash", "-n", str(path)], check=True)

    def test_opt_in_files(self):
        base = (ROOT / "docker-compose.yml").read_text()
        override = (ROOT / "docker-compose.podman.yml").read_text()
        dockerfile = (ROOT / "Dockerfile").read_text()
        self.assertNotIn("AW_PODMAN_ENABLED", base)
        self.assertNotIn("/dev/fuse", base)
        self.assertNotIn("podman_storage", base)
        self.assertIn("ARG AW_INSTALL_PODMAN=false", dockerfile)
        self.assertIn("    jq ", dockerfile)
        self.assertIn('AW_INSTALL_PODMAN: "true"', override)
        self.assertIn("apparmor:unconfined", override)
        self.assertIn("nocopy: true", override)
        self.assertNotIn("privileged:", override)
        self.assertNotIn("cap_add:", override)
        self.assertNotIn("docker.sock", override)

    def test_config(self):
        try:
            import tomllib
        except ImportError:
            self.skipTest("tomllib requires Python 3.11 (configuration is checked by live test too)")
        store = tomllib.loads((ROOT / "podman/storage.conf").read_text())["storage"]
        self.assertEqual(store["graphroot"], GRAPH)
        self.assertEqual(store["rootless_storage_path"], GRAPH)
        self.assertEqual(store["runroot"], RUNROOT)
        self.assertEqual(store["driver"], "overlay")
        conf = tomllib.loads((ROOT / "podman/containers.conf").read_text())
        self.assertEqual(conf["containers"]["default_sysctls"], [])
        self.assertEqual(conf["containers"]["volumes"], [PROC])
        self.assertEqual(conf["network"]["default_rootless_network_cmd"], "pasta")
        self.assertEqual(conf["engine"]["volume_path"], GRAPH + "/volumes")


@unittest.skipIf(os.geteuid() == 0, "run helper tests as an ordinary user")
class HelperTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.calls = self.root / "calls"
        self.calls.touch()
        for name, content in [("podman", FAKE_PODMAN),
                              ("id", "#!/bin/sh\necho agent\n"),
                              ("mountpoint", "#!/bin/sh\nexit 0\n")]:
            path = self.root / name
            path.write_text(content)
            path.chmod(0o755)
        self.info = {
            "host": {"security": {"rootless": True}, "serviceIsRemote": False},
            "store": {"graphRoot": GRAPH, "runRoot": RUNROOT,
                      "volumePath": GRAPH + "/volumes", "graphDriverName": "overlay"}
        }
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        FAKE_CALLS=str(self.calls),
                        AW_PODMAN_ENABLED="1",
                        CONTAINERS_STORAGE_CONF="/opt/agent/podman/storage.conf",
                        CONTAINERS_CONF="/opt/agent/podman/containers.conf",
                        XDG_RUNTIME_DIR="/run/aw-podman")

    def run_cli(self, *args, ok=True, extras=None):
        env = dict(self.env, FAKE_INFO=json.dumps(self.info), **(extras or {}))
        result = subprocess.run([str(CLI), *args], env=env,
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result

    def history(self):
        return [json.loads(line) for line in self.calls.read_text().splitlines()]

    def test_help_and_confirmation_no_engine_calls(self):
        self.run_cli("--help")
        self.run_cli("prune", ok=False)
        self.run_cli("reset", ok=False)
        self.run_cli("reset", "--yes", "extra", ok=False)
        self.run_cli("unknown", ok=False)
        self.assertEqual(self.history(), [])

    def test_disabled_and_wrong_config(self):
        self.run_cli("run", "busybox", ok=False, extras={"AW_PODMAN_ENABLED":"0"})
        self.run_cli("run", "busybox", ok=False, extras={"CONTAINERS_STORAGE_CONF":"/other"})
        self.run_cli("run", "busybox", ok=False, extras={"CONTAINERS_CONF":"/other"})
        self.assertEqual(self.history(), [])

    def test_missing_mount(self):
        (self.root / "mountpoint").write_text("#!/bin/sh\nexit 1\n")
        self.run_cli("build", ".", ok=False)
        self.assertEqual(self.history(), [])

    def test_run_and_create_preserve_flags_and_args(self):
        self.run_cli("run", "--rm", "--network=host", "-v", "/work:/work:ro", "busybox", "echo", "a b")
        self.run_cli("create", "-p", "18080:8080", "busybox")
        self.assertEqual(self.history(), [
            ["--remote=false", "run", "--rm", "--network=host", "-v", "/work:/work:ro", "busybox", "echo", "a b"],
            ["--remote=false", "create", "-p", "18080:8080", "busybox"]])

    def test_build_forwards_without_extra_flags(self):
        self.run_cli("build", "-t", "localhost/test", ".")
        self.run_cli("build", "-v", "/work:/extra:ro", ".")
        self.assertEqual(self.history(), [
            ["--remote=false", "build", "-t", "localhost/test", "."],
            ["--remote=false", "build", "-v", "/work:/extra:ro", "."]])

    @unittest.skipUnless(shutil.which("jq"), "jq needed to test actual store guards")
    def test_status_usage_prune_reset(self):
        for args in [("status",), ("usage",), ("prune", "--yes"), ("reset", "--yes")]:
            self.run_cli(*args)
        calls = self.history()
        self.assertIn(["--remote=false", "system", "df"], calls)
        self.assertIn(["--remote=false", "system", "prune", "--force"], calls)
        self.assertIn(["--remote=false", "system", "reset", "--force"], calls)
        self.assertNotIn("--volumes", str(calls))
        self.assertEqual(sum(call[1:]==["info","--format","json"] for call in calls), 4)

    @unittest.skipUnless(shutil.which("jq"), "jq needed to test actual store guards")
    def test_reject_other_storage_or_nonlocal_engine(self):
        cases = [("store", "graphRoot", "/other"), ("store", "runRoot", "/other"),
                 ("store", "volumePath", "/other"), ("store", "graphDriverName", "vfs"),
                 ("host", "serviceIsRemote", True)]
        for section, key, value in cases:
            with self.subTest(section=section, key=key):
                old = self.info[section][key]
                self.info[section][key] = value
                self.run_cli("reset", "--yes", ok=False)
                self.info[section][key] = old
        self.info["host"]["security"]["rootless"] = False
        self.run_cli("prune", "--yes", ok=False)
        self.assertTrue(self.history())
        self.assertTrue(all(c[1:]==["info","--format","json"] for c in self.history()))

if __name__ == "__main__":
    unittest.main()
