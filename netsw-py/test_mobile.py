import subprocess
import unittest
from dataclasses import replace
from unittest.mock import patch

from controller import phone_lookup, phone_targets
from dataplane import config
from health import check, decision
from policy import Target


class MobileTests(unittest.TestCase):
    target = Target("customer.example", 443, ("iphone", "direct"))

    @patch("controller.subprocess.run")
    def test_scoped_resolver(self, run):
        line = b"10:30:00.000 Add 2 24 customer.example. 8.8.8.8 30\n"
        run.side_effect = subprocess.TimeoutExpired("dns-sd", 3, output=line)
        self.assertEqual(phone_lookup("en7", self.target.host), "8.8.8.8")
        self.assertEqual(run.call_args.args[0][1:3], ["-i", "en7"])
        run.side_effect = subprocess.TimeoutExpired("dns-sd", 3, output=(
            line + line.replace(b"8.8.8.8", b"100.64.1.1")))
        self.assertIsNone(phone_lookup("en7", self.target.host))

    @patch("controller.resolve", return_value=None)
    @patch("controller.phone_lookup")
    def test_private_default(self, lookup, resolve):
        t = phone_targets({"customer": self.target}, "en7")["customer"]
        lookup.assert_not_called()
        self.assertIsNone(t.phone_address)
        with self.assertRaises(ValueError):
            config({"customer": replace(t, phone_address="10.0.0.1")}, (), None, iphone="en7")

    @patch("health.resolve", return_value="1.1.1.1")
    @patch("health.probe", return_value=True)
    def test_probes_and_route_agree(self, probe, resolve):
        self.assertEqual(check(self.target, "", lambda: False), ["direct"])
        probe.reset_mock()
        t = replace(self.target, phone_address="8.8.8.8")
        healthy = check(t, "", lambda: False)
        self.assertEqual([c.args[1:3] for c in probe.call_args_list],
                         [("8.8.8.8", "iphone"), ("1.1.1.1", "direct")])
        self.assertEqual(decision(t, healthy, None)[0], "iphone")
        data = config({"customer": t}, (), None, iphone="en7")
        self.assertEqual(data["route"]["rules"][-1]["override_address"], t.host)
        self.assertEqual(data["dns"]["servers"][1]["predefined"], {t.host: ["8.8.8.8"]})
        self.assertEqual(data["outbounds"][0]["domain_resolver"], "system")
