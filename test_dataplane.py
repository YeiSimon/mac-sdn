import base64
import json
import os
import subprocess
import unittest
from pathlib import Path

from dataplane import config
from policy import BYPASS, parse
from fixtures import SOURCE, example


def fixture(port=None):
    targets, suffixes, _ = parse(SOURCE.replace("probe: null", "probe: www.demo.example.com"))
    if port is not None:
        return config(targets, suffixes, None, port, iphone="en7")
    dummy = base64.b64encode(os.urandom(32)).decode()
    return config(targets, suffixes + ("corp.example",),
                  dict(address=["172.16.0.2/32"], private_key=dummy, public_key=dummy,
                       server="162.159.192.1", server_port=2408), iphone="en7")


class ConfigTests(unittest.TestCase):
    def test_precedence(self):
        data = fixture()
        rules = data["route"]["rules"]
        self.assertEqual(data["route"]["final"], "direct")
        self.assertEqual(rules[0]["ip_cidr"], list(BYPASS))
        self.assertEqual(rules[0]["outbound"], "direct")
        self.assertIn("corp.example", rules[3]["domain_suffix"])
        self.assertEqual(rules[-1]["port"], 30022)
        self.assertEqual(rules[-1]["ip_cidr"], ["93.184.215.14/32"])
        self.assertTrue(all(r["network"] == "tcp" for r in rules[-6:]))

    def test_example_root_direct_only(self):
        data = fixture()
        tag = "dest-example-root"
        rule = next(r for r in data["route"]["rules"] if r.get("outbound") == tag)
        self.assertEqual(rule["domain"], ["example.com"])
        self.assertEqual(rule["port"], 443)
        selector = next(o for o in data["outbounds"] if o["tag"] == tag)
        self.assertEqual(selector["outbounds"], ["direct"])

    def test_example(self):
        rules = fixture()["route"]["rules"]
        entry = next(r for r in rules if r.get("outbound") == "dest-example")
        self.assertEqual(entry["port"], 443)
        regex, = entry["domain_regex"]
        self.assertRegex("www.site-2.example.com", regex)
        for host in ("www.example.com", "www.a.b.example.com", "api.a.example.com",
                     "www.a.example.com.example", "www..example.com", "www.-a.example.com"):
            self.assertNotRegex(host, regex)
        targets, suffixes, _ = example()
        with self.assertRaisesRegex(ValueError, "probe"):
            config(targets, suffixes, None)

    def test_iphone(self):
        data = fixture()
        by_tag = {o["tag"]: o for o in data["outbounds"]}
        self.assertEqual(by_tag["iphone"]["bind_interface"], "en7")
        self.assertNotIn("bind_interface", by_tag["direct"])
        self.assertIn("iphone", by_tag["dest-github"]["outbounds"])
        self.assertNotIn("iphone", by_tag["dest-h100"]["outbounds"])
        probe = next(i for i in data["inbounds"] if i["tag"] == "probe-iphone")
        self.assertEqual((probe["listen"], probe["listen_port"]), ("127.0.0.1", 19084))
        self.assertTrue(probe["users"])
        github = {"github": example()[0]["github"]}
        for bad in (None, "", "utun1", "en7;"):
            with self.assertRaisesRegex(ValueError, "USB"):
                config(github, (), None, 40000, iphone=bad)

    def test_local_warp(self):
        data = fixture(40000)
        self.assertEqual(data["endpoints"], [])
        warp = next(o for o in data["outbounds"] if o["tag"] == "warp")
        self.assertEqual(warp, dict(tag="warp", type="socks", version="5",
                                    server="127.0.0.1", server_port=40000))
        for port in (0, 65536, 19080, 19081, 19084, 19090):
            with self.assertRaises(ValueError):
                fixture(port)

    @unittest.skipUnless(os.getenv("SING_BOX"), "optional sing-box schema check")
    def test_schema(self):
        targets, suffixes, _ = parse(Path(__file__).with_name("rules.dual.yaml").read_text())
        dual = config(targets, suffixes, None, iphone="en7")
        self.assertEqual({o["tag"] for o in dual["outbounds"]},
                         {"direct", "iphone", "dest-github", "dest-tokens",
                          "dest-games", "dest-trace"})
        for data in (fixture(), fixture(40000), dual):
            result = subprocess.run([os.environ["SING_BOX"], "check", "-c", "stdin"],
                                input=json.dumps(data).encode(), capture_output=True)
            self.assertEqual(result.returncode, 0)
