import unittest

from policy import parse
from fixtures import SOURCE, example



class PolicyTests(unittest.TestCase):
    def test_reject(self):
        for host in ("10.1.2.3", "172.31.1.2", "192.168.1.1", "100.80.0.1",
                     "fd00::1", "foo.local", "x.LAN.", "a.internal", "mini",
                     "nas1.example.com", "nas2", "gpu-box", "127.1"):
            with self.subTest(host=host), self.assertRaises(ValueError):
                parse(SOURCE.replace("github.com", host))
        for bad in (SOURCE.replace("[]", "[github.com]"),
                    SOURCE.replace("warp", "fake"), SOURCE.replace("warp", "direct"),
                    SOURCE + "intranet: []\n", SOURCE.replace("443", "65536")):
            with self.assertRaises(ValueError):
                parse(bad)

    def test_wildcard(self):
        valid = SOURCE.replace("probe: null", "probe: www.demo.example.com")
        self.assertEqual(parse(valid)[0]["example"].host, "www.demo.example.com")
        for bad in (valid.replace("[]", "[demo.example.com]"),
                    valid.replace("www.demo.", "www.a.b."),
                    valid.replace("github.com", "www.other.example.com"),
                    valid.replace("www.*.", "www.*.*."),
                    valid.replace("example.com", "corp.internal")):
            with self.assertRaises(ValueError):
                parse(bad)

    def test_cidr(self):
        source = SOURCE.replace("port: 30022", "cidr: 93.184.215.0/24, port: 30022")
        self.assertEqual(parse(source)[0]["h100"].network.prefixlen, 24)
        with self.assertRaises(ValueError):
            parse(source.replace("93.184.215.0/24", "0.0.0.0/0"))

    def test_decisions(self):
        t = example()[0]["github"]
        self.assertEqual(t.choose(["ap01", "warp"]), "warp")
        self.assertEqual(t.choose(["ap01"]), "ap01")
        self.assertEqual(t.choose([]), "direct")
        self.assertEqual(t.choose(["warp", "direct"]), "direct")
        self.assertEqual(t.choose(["direct"], "warp"), "warp")
        with self.assertRaises(ValueError):
            t.choose([], "unknown")
