import json
import shutil
import subprocess
import tempfile
import unittest
from concurrent.futures import Future
from pathlib import Path
from unittest.mock import Mock, patch

import controller as ctl
from fixtures import example


class ControllerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name)
        self.enterContext(patch.object(ctl, "STATE", self.state))
        self.enterContext(patch.object(ctl, "load", example))

    @patch("controller.socket.getaddrinfo")
    def test_profile(self, lookup):
        path = self.state / "profile"
        path.write_text("[Interface]\nAddress = 172.16.0.2/32, fd00::2/128\n"
                        "PrivateKey = dummy=\n[Peer]\nPublicKey = dummy=\n"
                        "Endpoint = test.example:2408\n")
        path.chmod(0o644)
        with self.assertRaises(ValueError):
            ctl.read_profile(path)
        path.chmod(0o600)
        lookup.return_value = [(0, 0, 0, "", ("8.8.8.8", 2408))]
        result = ctl.read_profile(path)
        self.assertEqual(result["server_port"], 2408)
        self.assertEqual(len(result["address"]), 2)

    @patch("controller.subprocess.check_output")
    def test_usb_detection(self, output):
        output.return_value = "Hardware Port: Wi-Fi\nDevice: en0\n"
        with self.assertRaises(ValueError):
            ctl.iphone_device()
        output.return_value += "Hardware Port: iPhone USB\nDevice: en12\n"
        self.assertEqual(ctl.iphone_device(), "en12")
        output.return_value += "Hardware Port: iPhone USB\nDevice: en7\n"
        with self.assertRaises(ValueError):
            ctl.iphone_device()

    @patch("controller.trace_address")
    @patch("controller.resolve", return_value="1.1.1.1")
    @patch("controller.iphone_device", return_value="en7")
    @patch("controller.subprocess.Popen")
    def test_no_tun_diagnostic(self, popen, device, resolve, trace):
        self.enterContext(patch("builtins.print"))
        child = popen.return_value
        child.poll.return_value = None
        for values, expected in ((["a", "b", "a"], True), (["a"] * 3, False)):
            trace.side_effect = values
            with patch("controller.selector", side_effect=["direct", "direct", "direct",
                       "iphone", "iphone", "direct", "direct"]):
                self.assertEqual(ctl.test_links(), expected)
            data = json.loads(child.stdin.write.call_args.args[0])
            self.assertEqual([i["type"] for i in data["inbounds"]], ["http"])
            self.assertEqual(data["inbounds"][0]["listen"], "127.0.0.1")
            allow, deny = data["route"]["rules"]
            self.assertEqual((allow["ip_cidr"], allow["port"]), (["1.1.1.1/32"], 443))
            self.assertEqual(deny["action"], "reject")
            child.terminate.assert_called_once()
            child.reset_mock()
        trace.side_effect = TimeoutError
        with patch("controller.selector", return_value="direct"), self.assertRaises(TimeoutError):
            ctl.test_links()
        child.terminate.assert_called_once()

    @patch("controller.event")
    @patch("controller.selector")
    @patch("controller.resolve", return_value="1.1.1.1")
    @patch("controller.trace_address")
    def test_tun_verification(self, trace, resolve, select, event):
        self.enterContext(patch("controller.time.sleep"))
        trace.side_effect = ["office", "mobile", "office"]
        ctl.verify_tun(Mock(), "token")
        self.assertEqual([call.args[-1] for call in select.call_args_list],
                         ["direct", "iphone", "direct", "direct"])
        self.assertTrue(all(c.args == ("1.1.1.1",) for c in trace.call_args_list))
        for answers, error in ((["a"] * 3, RuntimeError), (["a", TimeoutError, TimeoutError], TimeoutError)):
            trace.side_effect = answers
            with self.assertRaises(error):
                ctl.verify_tun(Mock(), "token")
            self.assertEqual(select.call_args.args[-1], "direct")

    @patch("controller.time.sleep")
    @patch("controller.selector")
    @patch("controller.trace_address")
    def test_startup_retry(self, trace, select, sleep):
        trace.side_effect = [ctl.TraceTimeout("TLS handshake"), "office"]
        self.assertEqual(ctl.verified_exit("1.1.1.1", "direct", "token"), "office")
        self.assertEqual(select.call_count, 2)
        sleep.assert_called_once()
        log = (self.state / "switch.log").read_text()
        self.assertIn("TLS handshake", log)
        self.assertNotIn("token", log)
        self.assertNotIn("1.1.1.1", log)

    def test_review_gate(self):
        with self.assertRaises(ValueError):
            ctl.build()

    def test_stop(self):
        def release(_):
            self.assertTrue((self.state / "stop").exists())
            owner.__exit__(None, None, None)
        owner = ctl.locked("owner")
        owner.__enter__()
        with patch("controller.time.sleep", side_effect=release):
            ctl.off()
        self.assertFalse(ctl.running())
        (self.state / "unclean").touch()
        with self.assertRaises(RuntimeError):
            ctl.off()

    def test_pin(self):
        ctl.pin("github", "ap01")
        self.assertEqual(ctl.pins(), {"github": "ap01"})
        ctl.pin("github", None)
        self.assertEqual(ctl.pins(), {})
        with self.assertRaises(ValueError):
            ctl.pin("h100", "bad")

    def test_supervisor_eof(self):
        dummy = self.state / "dummy"
        dummy.write_text('#!/bin/sh\nexec /bin/sleep 60\n')
        dummy.chmod(0o700)
        with ctl.plane(["/bin/sh", "./tun.sh", str(dummy)], dummy) as proc:
            self.assertIsNone(proc.poll())
        self.assertEqual(proc.returncode, 0)

    @patch("controller.selector", side_effect=["direct", "warp", "direct"])
    @patch("controller.time.sleep")
    def test_switch_and_pin(self, sleep, selector):
        job = Future()
        job.set_result(["warp"])
        pool = Mock()
        pool.submit.return_value = job
        proc = Mock()
        proc.poll.return_value = None
        def tick(_):
            if sleep.call_count == 2:
                ctl.pin("github", "direct")
            if sleep.call_count == 3:
                (self.state / "stop").touch()
        sleep.side_effect = tick
        ctl.monitor({"github": example()[0]["github"]}, "", proc, None, pool, None)
        self.assertEqual(selector.call_count, 3)
        self.assertIn("warp -> direct (pinned)", (self.state / "switch.log").read_text())
        self.assertEqual(json.loads((self.state / "status.json").read_text())
                         ["github"]["outlet"], "direct")

    def test_dry_run(self):
        for name in ("netsw", "rules.yaml", "policy.py", "controller.py", "health.py", "dataplane.py"):
            shutil.copy(name, self.state)
        run = subprocess.run(["./netsw", "--dry-run", "--fail", "github:direct",
                              "--fail", "github:warp"], cwd=self.state,
                             capture_output=True, text=True, check=True)
        self.assertFalse((self.state / "generated").exists())
        self.assertIn("github: would switch direct -> ap01", run.stdout)
        self.assertEqual(run.stdout.count("switch"), 1)
