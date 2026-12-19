import importlib.util
import plistlib
import unittest
from pathlib import Path

# -I omits the working directory from sys.path. Load only this repository's checker.
spec = importlib.util.spec_from_file_location("anishelf_check", Path(__file__).resolve().parents[1] / "check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PlistTests(unittest.TestCase):
    def setUp(self):
        self.info = plistlib.loads((check.ROOT / "Config/Info.plist").read_bytes())

    def test_fullscreen_even_if_false(self):
        for key in ("UIRequiresFullScreen", "UIRequiresFullScreen~ipad"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "UIRequiresFullScreen"):
                check.check_plist(plistlib.dumps({**self.info, key: False}))

    def test_arbitrary_loads(self):
        self.info["NSAppTransportSecurity"] = {"NSAllowsArbitraryLoads": True}
        with self.assertRaisesRegex(ValueError, "NSAllowsArbitraryLoads"):
            check.check_plist(plistlib.dumps(self.info))

    def test_missing_required_keys(self):
        for key in ("UILaunchScreen", "UIApplicationSceneManifest", "UISupportedInterfaceOrientations",
                    "UISupportedInterfaceOrientations~ipad"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                check.check_plist(plistlib.dumps({k: v for k, v in self.info.items() if k != key}))

    def test_duo_device_sdk(self):
        check.check_plist(plistlib.dumps(self.info), "Duo")
        for sdk in ("", "iphoneos27.0", "iphoneos26.9", "iphonesimulator27.1", "iphoneos27.1bad"):
            with self.subTest(sdk=sdk), self.assertRaisesRegex(ValueError, "DTSDKName"):
                check.check_plist(plistlib.dumps({**self.info, "DTSDKName": sdk}), "Duo", built=True)
        for sdk in ("iphoneos27.1", "iphoneos27.10", "iphoneos28.0"):
            data = plistlib.dumps({**self.info, "DTSDKName": sdk}, fmt=plistlib.FMT_BINARY)
            check.check_plist(data, "Duo", built=True)
        check.check_plist(plistlib.dumps({**self.info, "DTSDKName": "iphoneos26.0"}), "Compat", built=True)

    def test_invalid_plist(self):
        with self.assertRaises(plistlib.InvalidFileException):
            check.check_plist(b"not a plist")


class RuleTests(unittest.TestCase):
    def setUp(self):
        self.rule = check.load_json(check.ROOT / "Resources/BuiltInRules/lzizy.json")

    def test_packaged_baseline(self):
        enabled = set()
        seen = set()
        for name in check.REQUIRED_RULES:
            rule = check.load_json(check.ROOT / "Resources/BuiltInRules" / (name + ".json"))
            self.assertEqual(rule["sourceID"], name)
            check.check_rule(rule, seen)
            if rule["enabled"]:
                enabled.add(name)
        self.assertEqual(enabled, {"girigirilove", "lzizy"})

    def test_runtime_rule_contract(self):
        for update in ({"method": "POST"}, {"listPath": None}, {"pathOrURL": "/api?q=1"},
                       {"pathOrURL": "https://lzizy.net:8443/api"}):
            endpoint = {**self.rule["searchEndpoint"], **update}
            with self.subTest(update=update), self.assertRaises(ValueError):
                check.check_rule({**self.rule, "searchEndpoint": endpoint}, set())
        for update in ({"capabilities": ["search"]}, {"revision": -1}, {"schemaVersion": True},
                       {"allowedHosts": self.rule["allowedHosts"] + ["extra.example.org"]}):
            with self.subTest(update=update), self.assertRaises(ValueError):
                check.check_rule({**self.rule, **update}, set())

    def test_duplicate_source(self):
        seen = set()
        check.check_rule(self.rule, seen)
        with self.assertRaisesRegex(ValueError, "duplicate sourceID"):
            check.check_rule(self.rule, seen)

    def test_insecure_or_ambiguous_urls(self):
        for value in ("http://example.org/", "//example.org", "https://user:pass@example.org",
                      "https://example.org:99999/", "file:///tmp/foo", "https://unlisted.org"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                check.check_rule({**self.rule, "baseURL": value, "allowedHosts": ["example.org", "cj.lziapi.com"]}, set())

    def test_non_public_hosts(self):
        for host in ("127.0.0.1", "192.168.0.1", "10.0.0.1", "172.16.4.5", "169.254.169.254",
                     "localhost.", "host.local", "127.1", "2130706433", "0x7f000001", "::1", "fc00::42",
                     "::ffff:127.0.0.1", "100.64.1.1", "intranet"):
            with self.subTest(host=host), self.assertRaises(ValueError):
                check.check_rule({**self.rule, "allowedHosts": self.rule["allowedHosts"] + [host]}, set())

    def test_nested_endpoints(self):
        for path in ("//localhost/path", "https://127.0.0.1/path", "http://cj.lziapi.com/", "/api?token=abc"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                self.rule["searchEndpoint"]["pathOrURL"] = path
                check.check_rule(self.rule, set())

    def test_credentials_and_aliases(self):
        for key in ("password", "accessToken", "api_key", "Authorization"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "sensitive"):
                check.check_rule({**self.rule, "extra": {key: "sample"}}, set())
        with self.assertRaises(ValueError):
            check.check_aliases({"work": ["https://localhost/path"]})
        with self.assertRaises(ValueError):
            check.check_aliases({"work": ["https://example.org/?access_token%3Dtest"]})


class CodeTests(unittest.TestCase):
    def test_unchecked_sendable(self):
        with self.assertRaisesRegex(ValueError, "unchecked Sendable"):
            check.check_swift("final class Box: @unchecked Sendable {}")

    def test_screen_bounds(self):
        with self.assertRaisesRegex(ValueError, "UIScreen"):
            check.check_swift("let rect = UIScreen . main\n .bounds")

    def test_private_header_key(self):
        with self.assertRaisesRegex(ValueError, "AVURLAsset"):
            check.check_swift('let key = "AVURLAssetHTTPHeaderFieldsKey"')

    def test_embedded_credentials(self):
        for line in ('let password: String = "sample"', 'let apiKey = "sample"',
                     'let accessToken = "sample"', 'headers["Authorization"] = "Bearer abc123"',
                     'let headers = ["X-API-Key": "sample"]', 'let url = "https://example.org/?token=test"'):
            with self.subTest(line=line), self.assertRaisesRegex(ValueError, "credential"):
                check.check_swift(line)
        check.check_swift('let token: String?\nlet password = vault.read()\nlet label = "password"')

    def test_project_requires_strict_concurrency(self):
        project = (check.ROOT / "project.yml").read_text(encoding="utf-8")
        check.check_project(project)
        with self.assertRaisesRegex(ValueError, "SWIFT_STRICT_CONCURRENCY"):
            check.check_project(project.replace("SWIFT_STRICT_CONCURRENCY: complete", "SWIFT_STRICT_CONCURRENCY: minimal"))

    def test_project_comments_do_not_count(self):
        with self.assertRaisesRegex(ValueError, "SWIFT_VERSION"):
            check.check_project("# SWIFT_VERSION: 6.0")


if __name__ == "__main__":
    unittest.main()
