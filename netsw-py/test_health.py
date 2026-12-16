import unittest
from unittest.mock import patch

from health import check, decision, resolve
from fixtures import example


class HealthTests(unittest.TestCase):
    target = example()[0]["tokens"]

    def test_usb_loss_and_recovery(self):
        target = example()[0]["github"]
        self.assertEqual(decision(target, ["iphone"], None)[0], "iphone")
        self.assertEqual(decision(target, ["direct", "iphone"], None)[0], "direct")
        self.assertEqual(decision(target, ["direct", "iphone"], "iphone")[0], "iphone")
        self.assertEqual(decision(target, ["direct"], "iphone")[0], "direct")
        self.assertEqual(decision(target, None, "iphone")[0], "direct")

    @patch("health.socket.getaddrinfo")
    @patch("health.probe")
    def test_mixed_dns(self, probe, lookup):
        lookup.return_value = [(0, 0, 0, "", (a, 443)) for a in ("8.8.8.8", "100.64.1.1")]
        self.assertIsNone(resolve(self.target))
        result = check(self.target, "", lambda: True)
        probe.assert_not_called()
        self.assertEqual(decision(self.target, result, "warp")[0], "direct")

    @patch("health.resolve", return_value="8.8.8.8")
    @patch("health.probe", side_effect=[False, True, True, False])
    def test_cycle(self, probe, lookup):
        for expected in ("warp", "direct"):
            result = check(self.target, "", lambda: False)
            self.assertEqual(decision(self.target, result, None)[0], expected)
        self.assertEqual([call.args[2] for call in probe.call_args_list],
                         ["direct", "warp"] * 2)
