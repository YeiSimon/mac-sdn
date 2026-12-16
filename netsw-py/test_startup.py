import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import startup
from policy import parse


class StartupTests(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(tmp)
        self.local = self.root / "rules.local.yaml"
        source = Path(__file__).with_name("rules.dual.yaml").read_text()
        (self.root / "rules.dual.yaml").write_text(source)
        self.enterContext(patch.object(startup.ctl, "ROOT", self.root))
        self.enterContext(patch.object(startup.ctl, "STATE", self.root))
        self.enterContext(patch.object(startup.ctl, "iphone_device", return_value="en7"))
        self.enterContext(patch("startup.shutil.which", return_value="/mock/bin/sing-box"))
        self.enterContext(patch("startup.os.geteuid", return_value=501))
        self.enterContext(patch("startup.sys.stdin.isatty", return_value=True))
        self.enterContext(patch("builtins.print"))
        self.enterContext(patch("startup.subprocess.check_output", side_effect=[
            "Hardware Port: Wi-Fi\nDevice: en0\n", "interface: en0\n"]))
        self.launch = self.enterContext(patch("startup.ctl.run"))
        self.commands = self.enterContext(patch("startup.subprocess.run"))
        self.commands.return_value.returncode = 0
        self.commands.return_value.stdout = "interface: en0\ninterface: en7\n"

    @patch("startup.ctl.mode", return_value="local")
    @patch("startup.ctl.off")
    def test_local_handoff(self, off, mode):
        targets, suffixes = startup.dual_policy()
        self.local.touch()
        with patch("startup.load", return_value=(targets, suffixes, True)):
            startup.up()
        off.assert_called_once_with()
        self.assertEqual(self.launch.call_args.kwargs["prepared"][1]["inbounds"][0]["type"], "tun")

    @patch("startup.ctl.mode", return_value="local")
    @patch("startup.ctl.off")
    def test_preflight_preserves_local(self, off, mode):
        startup.up(True)
        off.assert_not_called()

    @patch("startup.ctl.mode", return_value="local")
    @patch("startup.ctl.off")
    def test_failed_tun_restores_local(self, off, mode):
        targets, suffixes = startup.dual_policy()
        self.local.touch()
        self.launch.side_effect = [startup.ctl.TunCheckFailed, None]
        with patch("startup.load", return_value=(targets, suffixes, True)):
            startup.up()
        off.assert_called_once()
        first, second = self.launch.call_args_list
        self.assertEqual(first.args[0][0], "/usr/bin/sudo")
        self.assertEqual(second.args[0][0], "/bin/sh")
        self.assertTrue(all(i["type"] == "http" for i in second.kwargs["prepared"][1]["inbounds"]))

    def test_local_without_elevation(self):
        targets, suffixes = startup.dual_policy()
        self.local.touch()
        with patch("startup.load", return_value=(targets, suffixes, True)):
            startup.local()
        self.assertEqual(self.launch.call_args.args[0][0], "/bin/sh")
        data = self.launch.call_args.kwargs["prepared"][1]
        self.assertTrue(all(i["type"] == "http" and i["listen"] == "127.0.0.1"
                            and i["users"] for i in data["inbounds"]))
        self.assertEqual(data["route"]["rules"][-1], {"action": "reject", "inbound": "apps"})
        self.assertEqual([os.path.basename(c.args[0][0]) for c in self.commands.call_args_list],
                         ["route", "route", "sing-box"])

    def test_preflight_only(self):
        startup.up(True)
        self.assertFalse(self.local.exists())
        self.launch.assert_not_called()
        self.assertEqual([os.path.basename(c.args[0][0]) for c in self.commands.call_args_list],
                         ["route", "route", "sing-box"])

    @patch("builtins.input", return_value="corp.example，office.example")
    def test_operator_launch(self, prompt):
        startup.up()
        targets, data = self.launch.call_args.kwargs["prepared"]
        self.assertEqual(set(targets), {"github", "games", "tokens", "trace"})
        self.assertTrue(parse(self.local.read_text())[2])
        self.assertIn("corp.example", data["route"]["rules"][3]["domain_suffix"])
        self.assertEqual(data["inbounds"][0]["type"], "tun")
        self.assertEqual(data["inbounds"][0]["stack"], "gvisor")
        self.assertEqual(self.launch.call_args.args[0][:2], ["/usr/bin/sudo", "-n"])

    @patch("builtins.input", return_value="github.com")
    def test_intranet_conflict(self, prompt):
        with self.assertRaises(ValueError):
            startup.up()
        self.assertFalse(self.local.exists())
        self.launch.assert_not_called()

    def test_offline_phone(self):
        self.commands.return_value.stdout = "interface: en0\n"
        with self.assertRaisesRegex(SystemExit, "en7"):
            startup.up()
        self.launch.assert_not_called()
