import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

tool = runpy.run_path(str(Path(__file__).resolve().parents[1] / "acleda-trial.py"))


class TrialTests(unittest.TestCase):
    def test_dns(self):
        with patch("subprocess.check_output", return_value="alias.\n8.8.8.8\n8.8.8.8\n"):
            self.assertEqual(tool["addresses"](), ["8.8.8.8"])
        for ip in ("127.0.0.1", "169.254.169.254", "10.0.0.1", "224.0.0.1", ""):
            with patch("subprocess.check_output", return_value=ip), self.assertRaises(RuntimeError):
                tool["addresses"]()

    def test_gates(self):
        ok, timeout = (0, 200, 0.5), (28, 0, 0.0)
        for apply, probes, expected in [
            (False, [ok, timeout], 0), (True, [timeout], 0), (True, [ok, ok], 0),
            (True, [ok, (28, 0, 1.0)], 0), (True, [ok, (60, 0, 0.1)], 0),
            (True, [ok, timeout], 1),
        ]:
            with patch("subprocess.check_output", return_value="8.8.8.8"), \
                    patch("subprocess.run") as command, patch("builtins.print"):
                with patch.dict(tool["run"].__globals__, {"probe": lambda *_: probes.pop(0)}):
                    tool["run"](apply)
                self.assertEqual(command.call_count, expected)

    def test_cleanup(self):
        # Stub commands to exercise the real POSIX shell and EXIT trap offline.
        setup = """
ip() {
  case "$*" in
    *'rule add'*) touch active ;;
    *'rule del'*) rm active ;;
    *'rule show'*) : ;;
    *'show table main'*) echo eth0 ;;
    *'get 8.8.8.8 ipproto tcp dport 443'*) if test -e active; then echo eth0; else echo wg0; fi ;;
    *) echo wg0 ;;
  esac
}
sleep() { test "$1" = 300; }
"""
        for response, success in (("echo 200", True), ("echo 403", False), ("return 28", False)):
            with tempfile.TemporaryDirectory() as tmp:
                cmd = setup + "curl() { " + response + "; }\n" + tool["TRIAL"]
                r = subprocess.run(["sh", "-c", cmd, "test", "8.8.8.8", "example.org"],
                                   cwd=tmp, capture_output=True, text=True)
                self.assertEqual(r.returncode == 0, success, r.stderr)
                self.assertIn("Trial rule removed", r.stdout)
                self.assertFalse(Path(tmp, "active").exists())
