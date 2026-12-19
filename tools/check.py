"""Offline AniShelf repository and device Info.plist checks (Python 3.9+)."""
import argparse
import ipaddress
import json
import plistlib
import re
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit
from xml.parsers.expat import ExpatError

ROOT = Path(__file__).resolve().parents[1]
ORIENTATIONS = {"UIInterfaceOrientation" + suffix for suffix in (
    "Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")}
REQUIRED_RULES = {"girigirilove", "lzizy", "cyfz", "age", "yinghua_template"}
SENSITIVE = r"(?:pass(?:word|wd|phrase)|pwd|token|secret|api[_-]?key|authorization|cookie|private[_-]?key)"
SECRET_KEY = re.compile(r"[\w-]*" + SENSITIVE + r"$", re.I)
INLINE_SECRET = re.compile(
    r"(?:\b(?:Bearer|Basic)\s+[\w+./=-]+|\b[\w-]*" + SENSITIVE +
    r"\s*[:=]\s*[^\s&]+|-----BEGIN (?:RSA |EC )?PRIVATE KEY-----)", re.I)
SWIFT_PATTERNS = {
    "unchecked Sendable": re.compile(r"@unchecked\s+Sendable\b"),
    "UIScreen.main.bounds": re.compile(r"\bUIScreen\s*\.\s*main\s*\.\s*bounds\b"),
    "AVURLAssetHTTPHeaderFieldsKey": re.compile(r"AVURLAssetHTTPHeaderFieldsKey"),
    "hard-coded credential": re.compile(
        r'(?:\b[\w-]*' + SENSITIVE + r'"?\s*(?::\s*String\??\s*)?(?:=|:)\s*#*"{1,3}(?!["\\])[^"\n]+'
        r'|\b(?:setValue|addValue)\(\s*"[^"\n]+"\s*,\s*forHTTPHeaderField:\s*"(?:Authorization|Cookie|X-API-Key)"'
        r'|\b(?:Bearer|Basic)\s+[\w+./=-]+|[?&][\w-]*' + SENSITIVE + r'=[^&"\s\\]+'
        r'|-----BEGIN (?:RSA |EC )?PRIVATE KEY-----|\b(?:ghp_|github_pat_|sk-)[a-zA-Z0-9_-]{16,})', re.I),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_project(text):
    text = "\n".join(line.split("#", 1)[0] for line in text.splitlines())
    for key in ("SWIFT_VERSION", "SwiftSoup", "AniShelf-Duo", "AniShelf-Compat"):
        require(re.search(r"^\s*" + key + r"\s*:", text, re.M), "missing " + key)
    for key, value in (("SWIFT_VERSION", r"6(?:\.0)?"), ("SWIFT_STRICT_CONCURRENCY", "complete")):
        require(re.search(r"^\s*" + key + r'''\s*:\s*["']?''' + value + r'''["']?\s*$''', text, re.M),
                "invalid " + key)


def check_plist(data, channel="Compat", built=False):
    if not built:
        require(not data.startswith(b"bplist"), "source plist must be XML")
    info = plistlib.loads(data)
    require(isinstance(info, dict), "expected plist dictionary")
    for key in info:
        require(not re.match(r"UIRequiresFullScreen(?:$|[-~])", key), "forbidden UIRequiresFullScreen")
        if key.startswith("NSAppTransportSecurity"):
            ats = info[key]
            require(isinstance(ats, dict) and ats.get("NSAllowsArbitraryLoads", False) is False,
                    "forbidden NSAllowsArbitraryLoads")
    launch = info.get("UILaunchScreen")
    require(isinstance(launch, dict) and launch.get("UIColorName") == "LaunchBackground",
            "invalid UILaunchScreen")
    manifest = info.get("UIApplicationSceneManifest")
    require(isinstance(manifest, dict) and manifest.get("UIApplicationSupportsMultipleScenes") is True,
            "invalid UIApplicationSceneManifest")
    for key in ("UISupportedInterfaceOrientations", "UISupportedInterfaceOrientations~ipad"):
        values = info.get(key)
        require(isinstance(values, list) and len(values) == 4 and all(v in values for v in ORIENTATIONS),
                "expected four orientations in " + key)
    if channel == "Duo" and (built or "DTSDKName" in info):
        sdk = re.fullmatch(r"iphoneos(\d+)\.(\d+)(?:\.\d+)?", str(info.get("DTSDKName", "")))
        require(sdk and tuple(map(int, sdk.groups())) >= (27, 1), "DTSDKName must be iphoneos27.1 or newer")


def check_host(host):
    require(isinstance(host, str) and host, "missing host")
    host = host.lower().rstrip(".")
    require(not any(host == suffix or host.endswith("." + suffix) for suffix in (
        "localhost", "local", "lan", "internal", "home.arpa", "localdomain")), "local host")
    require("%" not in host, "encoded or scoped host")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        labels = host.split(".")
        require(len(labels) >= 2 and len(host) <= 253 and all(
            re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels
        ) and not re.fullmatch(r"(?:0x[0-9a-f]+|[0-9]+)", labels[-1]), "invalid or numeric host")
    else:
        if address.version == 6 and address.ipv4_mapped:
            address = address.ipv4_mapped
        require(address.is_global and not address.is_multicast and not address.is_reserved,
                "non-public IP address")
    return host


def check_url(value, allowed=None):
    require(isinstance(value, str) and not re.search(r"[\s\\\x00-\x1f]", value), "invalid URL")
    url = urlsplit(value)
    require(url.scheme == "https" and url.hostname and url.username is None, "expected HTTPS without credentials")
    require(url.port != 0, "invalid port")
    host = check_host(url.hostname)
    require(allowed is None or host in allowed, "URL outside allowedHosts")


def scan_json(value, allowed=None):
    if isinstance(value, dict):
        for key, item in value.items():
            require(not SECRET_KEY.fullmatch(key), "sensitive JSON field")
            scan_json(key, allowed)
            scan_json(item, allowed)
    elif isinstance(value, list):
        for item in value:
            scan_json(item, allowed)
    elif isinstance(value, str):
        decoded = unquote(value).strip()
        require(not INLINE_SECRET.search(decoded), "embedded credential")
        require(not decoded.startswith(("//", "\\")), "ambiguous URL")
        if re.match(r"(?i)^(?:https?|ftp|file|data|javascript):", decoded):
            check_url(decoded, allowed)
            return
        for url in re.findall(r"[a-zA-Z][\w+.-]*://[^\s\"'<>]*", decoded):
            check_url(url, allowed)


def check_rule(rule, seen):
    require(isinstance(rule, dict), "rule must be an object")
    source_id = rule.get("sourceID")
    require(isinstance(source_id, str) and re.fullmatch(r"[A-Za-z0-9_.-]+", source_id), "invalid sourceID")
    require(source_id.casefold() not in seen, "duplicate sourceID")
    seen.add(source_id.casefold())
    require(type(rule.get("schemaVersion")) is int and rule["schemaVersion"] == 1
            and type(rule.get("revision")) is int and rule["revision"] >= 0
            and type(rule.get("priority")) is int and isinstance(rule.get("displayName"), str)
            and rule["displayName"].strip() and len(rule["displayName"].encode()) <= 256
            and rule.get("adapterType") in ("macCMSJSON", "ajaxSuggest", "staticHTML", "kazumiAPISubset", "customTemplate")
            and isinstance(rule.get("capabilities"), list) and all(isinstance(c, str) for c in rule["capabilities"])
            and isinstance(rule.get("enabled"), bool), "invalid rule schema")
    if source_id == "yinghua_template":
        require(not rule["enabled"], "template must be disabled")
    hosts = rule.get("allowedHosts")
    require(isinstance(hosts, list) and hosts, "missing allowedHosts")
    allowed = {check_host(h) for h in hosts}
    origins = set()
    for key in ("baseURL", "apiBaseURL", "imageBaseURL"):
        value = rule.get(key)
        if key != "baseURL" and value is None:
            continue
        check_url(value, allowed)
        parts = urlsplit(value)
        require(not parts.query and not parts.fragment, "invalid base URL")
        origins.add(parts.hostname)
    require(len(hosts) == len(allowed) and allowed == origins, "allowedHosts must match configured origins")
    api = urlsplit(rule.get("apiBaseURL") or rule["baseURL"])
    expected = []
    for capability in ("search", "detail"):
        key = capability + "Endpoint"
        endpoint = rule.get(key)
        if endpoint is None:
            continue
        expected.append(capability)
        require(isinstance(endpoint, dict) and endpoint.get("method") == "GET"
                and isinstance(endpoint.get("queryTemplate"), dict) and len(endpoint["queryTemplate"]) <= 32
                and all(isinstance(v, str) for v in endpoint["queryTemplate"].values())
                and all(isinstance(endpoint.get(field), str) and endpoint[field]
                        for field in ("listPath", "namePath", "sourcePath")), "invalid " + key)
        path = endpoint.get("pathOrURL")
        require(isinstance(path, str) and path and "\\" not in path and not path.startswith("//")
                and "?" not in path and "#" not in path, "invalid endpoint path")
        if not path.startswith("/"):
            check_url(path, allowed)
            target = urlsplit(path)
            require((target.hostname, target.port or 443) == (api.hostname, api.port or 443), "cross-origin endpoint")
    require(sorted(rule["capabilities"]) == sorted(expected) and
            ("search" in expected or (not expected and not rule["enabled"] and rule["adapterType"] == "customTemplate"))
            and (rule["adapterType"] != "kazumiAPISubset" or "detail" not in expected), "invalid capabilities")
    scan_json(rule, allowed)


def check_aliases(aliases):
    require(isinstance(aliases, dict) and aliases and all(
        title and isinstance(items, list) and all(isinstance(item, str) and item for item in items)
        for title, items in aliases.items()), "invalid aliases")
    scan_json(aliases)


def check_swift(text):
    for label, pattern in SWIFT_PATTERNS.items():
        match = pattern.search(text)
        if match:
            raise ValueError("line {}: {}".format(1 + text.count("\n", 0, match.start()), label))


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def load_json(path):
    def invalid_number(_):
        raise ValueError("non-finite JSON number")
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object,
                      parse_constant=invalid_number)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-plist", type=Path, help="device .app/Info.plist (binary or XML)")
    parser.add_argument("--channel", choices=("Duo", "Compat"), default="Compat")
    args = parser.parse_args()
    errors = []

    def run(path, validate):
        try:
            validate(path)
        except (OSError, ValueError, TypeError, OverflowError, plistlib.InvalidFileException, ExpatError) as exc:
            errors.append(f"{path}: {exc}")

    run(ROOT / "project.yml", lambda p: check_project(p.read_text(encoding="utf-8")))
    run(ROOT / "Config/Info.plist", lambda p: check_plist(p.read_bytes(), args.channel))
    if args.built_plist:
        run(args.built_plist, lambda p: check_plist(p.read_bytes(), args.channel, built=True))
    resources = ROOT / "Resources"
    run(resources / "AnimeAliases.json", lambda p: check_aliases(load_json(p)))
    seen = set()
    rules = sorted((resources / "BuiltInRules").glob("*.json"))
    for path in rules:
        run(path, lambda p: check_rule(load_json(p), seen))
    for missing in sorted(REQUIRED_RULES - seen):
        errors.append("missing built-in sourceID: " + missing)
    for path in (resources / "Assets.xcassets").rglob("Contents.json"):
        run(path, load_json)
    ignored = {".git", ".build", ".swiftpm", "build", "DerivedData", "SourcePackages"}
    for path in ROOT.rglob("*.swift"):
        if not ignored.intersection(path.relative_to(ROOT).parts):
            run(path, lambda p: check_swift(p.read_text(encoding="utf-8")))
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"AniShelf checks passed ({args.channel}, {len(rules)} rules).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
