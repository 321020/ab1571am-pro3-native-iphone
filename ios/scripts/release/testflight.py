#!/usr/bin/env python3
"""Build the iOS firmware assistant. Delivery requires an explicit, protected main-branch dispatch."""
import base64
import binascii
import contextlib
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
import zipfile

from asc import Client, ReleaseError, check_build, require

ROOT = Path(__file__).resolve().parents[2]
PROJECT = ROOT / "EarbudLab.xcodeproj"
SCHEME = "EarbudLab"
DEFAULT_ID = "xyz.helious.earbudlab"
RELEASE_SDK = "27.2"
ASC_KEYS = ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_P8_BASE64")
SIGN_KEYS = ("IOS_DISTRIBUTION_P12_BASE64", "IOS_DISTRIBUTION_P12_PASSWORD", "IOS_PROFILE_BASE64")


def note(line):
    print(line, flush=True)
    dest = os.getenv("GITHUB_STEP_SUMMARY")
    if dest:
        with open(dest, "a", encoding="utf-8") as summary:
            summary.write(line + "\n\n")


def run(*args, label=None, timeout=180, cwd=ROOT, public=False):
    # Never print commands, credentials, signing tool output or Apple API payloads.
    r = subprocess.run([str(x) for x in args], cwd=cwd, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE if "-showBuildSettings" in args else subprocess.STDOUT,
                       timeout=timeout)
    if r.returncode:
        if public:
            print((r.stdout + (r.stderr or b"")).decode(errors="replace")[-4500:])
        raise ReleaseError((label or str(args[0])) + " failed (exit " + str(r.returncode) + ").")
    return r.stdout


def identifiers(bundle, number):
    require(0 < len(bundle) <= 155 and
            re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9-]*(?:\.[a-zA-Z0-9][a-zA-Z0-9-]*)+", bundle)
            and not bundle.lower().startswith("com.example."), "Set IOS_BUNDLE_ID to an explicit app identifier.")
    require(re.fullmatch(r"[1-9][0-9]{0,3}(?:\.[0-9]{1,2}){0,2}", number),
            "Use a positive build number, e.g. 12 or 12.1.")
    settings = (PROJECT / "project.pbxproj").read_text(encoding="utf-8")
    versions = set(re.findall(r"\bMARKETING_VERSION = ([0-9]+(?:\.[0-9]+){1,2});", settings))
    require(len(versions) == 1, "Expected one app marketing version.")
    return bundle, versions.pop(), number


def read_profile(profile, bundle, now):
    teams = profile.get("TeamIdentifier", [])
    require(len(teams) == 1 and re.fullmatch(r"[A-Z0-9]{10}", teams[0]), "Invalid profile team.")
    team = teams[0]
    uid = profile.get("UUID", "")
    require(re.fullmatch(r"[\da-fA-F]{8}-(?:[\da-fA-F]{4}-){3}[\da-fA-F]{12}", uid),
            "Invalid profile UUID.")
    ent = profile.get("Entitlements", {})
    require(ent.get("com.apple.developer.team-identifier") == team, "Profile team mismatch.")
    require(ent.get("application-identifier") in
            {p + "." + bundle for p in profile.get("ApplicationIdentifierPrefix", [])},
            "The profile does not match IOS_BUNDLE_ID.")
    require("iOS" in profile.get("Platform", []) and "ProvisionedDevices" not in profile
            and not profile.get("ProvisionsAllDevices") and ent.get("get-task-allow") is False
            and ent.get("beta-reports-active") is True,
            "Use an iOS App Store Connect distribution profile, not development, enterprise or Ad Hoc.")
    require(profile.get("ExpirationDate", dt.datetime.min) > now, "Expired distribution profile.")
    certs = profile.get("DeveloperCertificates", [])
    require(len(certs) == 1 and isinstance(certs[0], bytes), "Expected a single distribution certificate.")
    # Apple's security tool identifies an installed identity by its SHA-1 fingerprint.
    return team, uid, hashlib.sha1(certs[0]).hexdigest().upper()


def export_options(bundle, team, profile, identity):
    return {
        "method": "app-store-connect",
        "destination": "export",
        "testFlightInternalTestingOnly": True,
        "manageAppVersionAndBuildNumber": False,
        "signingStyle": "manual",
        "teamID": team,
        "signingCertificate": identity,
        "provisioningProfiles": {bundle: profile},
        "uploadSymbols": False,
    }


def tools():
    xcode = run("xcodebuild", "-version").decode().splitlines()[0]
    sdk = run("xcrun", "--sdk", "iphoneos", "--show-sdk-version").decode().strip()
    require(xcode == "Xcode " + RELEASE_SDK and sdk == RELEASE_SDK,
            "Select Xcode " + RELEASE_SDK + " and its matching iPhoneOS SDK.")
    help_text = run("xcodebuild", "-help").decode(errors="replace")
    for option in ("app-store-connect", "testFlightInternalTestingOnly", "manageAppVersionAndBuildNumber"):
        require(option in help_text, "Cannot confirm Xcode export option: " + option)
    altool = subprocess.run(["xcrun", "altool", "--help"], stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=90)
    text = altool.stdout.decode(errors="replace")
    for flag in ("--validate-app", "--upload-app", "--apiKey", "--apiIssuer"):
        require(flag in text, "Cannot confirm altool option " + flag)
    note(f"Toolchain checked: {xcode}, iOS SDK {sdk}. Internal-only export and altool API-key options found.")


def build_arguments(ids, signing=None):
    bundle, _, number = ids
    args = ["xcodebuild", "-project", PROJECT, "-scheme", SCHEME, "-configuration", "Release",
            "-destination", "generic/platform=iOS", "-skipPackageUpdates",
            "EARBUD_BUNDLE_ID=" + bundle, "CURRENT_PROJECT_VERSION=" + number, "ONLY_ACTIVE_ARCH=NO"]
    if signing:
        team, profile, identity = signing
        args.extend(["EARBUD_TEAM=" + team, "EARBUD_PROFILE=" + profile, "EARBUD_IDENTITY=" + identity,
                     "EARBUD_SIGN_STYLE=Manual", "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO"])
    else:
        args.extend(["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO"])
    return args


def verify_signing_settings(tmp, ids):
    # Use fake identifiers only. -showBuildSettings never signs or contacts Apple.
    mock = ("Z123456789", "12345678-1234-1234-1234-123456789ABC", "B" * 40)
    raw = run(*build_arguments(ids, mock), "-derivedDataPath", tmp / "DerivedData",
              "-showBuildSettings", "-json", label="Resolve manual signing settings", public=True)
    rows = json.loads(raw)
    apps = [r["buildSettings"] for r in rows if r["target"] == SCHEME]
    require(len(apps) == 1, "Expected one iOS app in Xcode build settings.")
    expected = {"CODE_SIGN_STYLE": "Manual", "DEVELOPMENT_TEAM": mock[0],
                "PROVISIONING_PROFILE_SPECIFIER": mock[1], "CODE_SIGN_IDENTITY": mock[2],
                "PRODUCT_BUNDLE_IDENTIFIER": ids[0], "CURRENT_PROJECT_VERSION": ids[2]}
    for name, value in expected.items():
        require(apps[0].get(name) == value, "Release settings did not resolve " + name)
    note("Xcode resolved the Release signing settings with placeholders. No private key used.")


def verify_payload(info, ids):
    bundle, version, number = ids
    require(info.get("DTSDKName") == "iphoneos" + RELEASE_SDK,
            "Unexpected iPhoneOS SDK in the archive or exported IPA.")
    require(info.get("CFBundleIdentifier") == bundle and info.get("CFBundleVersion") == number
            and info.get("CFBundleShortVersionString") == version,
            "Unexpected bundle ID, marketing version or build number.")
    require(info.get("CFBundleExecutable") == SCHEME and info.get("CFBundlePackageType") == "APPL"
            and "确认" in info.get("NSBluetoothAlwaysUsageDescription", "")
            and "固件" in info.get("NSBluetoothAlwaysUsageDescription", "")
            and info.get("CFBundleDisplayName") == "Helious Studio"
            and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
            "The build must be a device app with a Bluetooth usage description.")
    require(info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconName") == "AppIcon",
            "App Store icon missing from the device archive.")
    require(info.get("UIDeviceFamily") == [1] and info.get("MinimumOSVersion") in ("16.0", "16.0.0"),
            "Expected iPhone, iOS 16 or newer.")
    require(not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"),
            "Do not disable transport security.")


def verify_privacy(data):
    manifest = plistlib.loads(data)
    # HTTPS downloads and tutorial access may create server access logs.
    types = manifest.get("NSPrivacyCollectedDataTypes", [])
    base = "NSPrivacyCollectedDataType"
    analytics = {"OtherDiagnosticData", "ProductInteraction", "DeviceID", "PerformanceData"}
    support = {"EmailAddress", "PhoneNumber", "OtherUserContactInfo", "CustomerSupport", "OtherDataTypes"}
    expected = {base + name: [base + "PurposeAppFunctionality"] +
                ([base + "PurposeAnalytics"] if name in analytics else []) for name in analytics | support}
    require(manifest.get("NSPrivacyTracking") is False and manifest.get("NSPrivacyTrackingDomains") == []
            and len(types) == len(expected) and {row.get(base) for row in types} == set(expected)
            and all(row.get("NSPrivacyCollectedDataTypeTracking") is False and
                    row.get("NSPrivacyCollectedDataTypeLinked") is True and
                    row.get(base + "Purposes") == expected[row[base]]
                    for row in types)
            and isinstance(manifest.get("NSPrivacyAccessedAPITypes"), list),
            "Review the app privacy manifest before release.")


def inspect_files(paths, verified=()):
    forbidden = (".bin", ".p8", ".p12", ".pem", ".keychain-db", ".storekit", ".zip", ".log",
                 ".pfx", ".key", ".csr", ".jsonl", ".apk", ".aar", ".jks", ".fota", ".mobileconfig")
    require(not any(p.lower().endswith(forbidden + (".up",)) and p not in verified for p in paths),
            "Unexpected firmware, device backup, private key, StoreKit configuration or log in application.")


def verify_site(files, read, prefix):
    """Accept only exact catalog members, including the bytes copied by Xcode."""
    expected = json.loads((ROOT.parent / "studio/mobile-assets.json").read_text(encoding="utf-8"))
    require(len(expected) == 166, "Unexpected Studio resource count.")
    # Build archive and exported IPA have different prefixes. Do not accept
    # names from a second bundle, traversal paths or duplicate ZIP entries.
    members = [s for s in files if s.startswith(prefix) and not s.endswith("/")]
    require(len(members) == len(expected) and set(members) == {prefix + s for s in expected},
            "Missing, unexpected or duplicate Studio resource.")
    for name, digest in expected.items():
        require(re.fullmatch(r"[A-Za-z0-9_./-]+", name) and ".." not in name and not name.startswith("/"),
                "Invalid asset name.")
        require(hashlib.sha256(read(prefix + name)).hexdigest() == digest, "Studio resource checksum mismatch.")
    allowed = {prefix + n for n in expected if n.endswith((".bin", ".up")) and
               n.startswith(("firmware/", "official/"))}
    require(len(allowed) == 87, "Unexpected firmware set.")
    inspect_files(files, allowed)


def archive(tmp, ids, signing=None):
    bundle, version, number = ids
    target = tmp / "EarbudLab.xcarchive"
    args = build_arguments(ids, signing)
    args.extend(["-archivePath", target, "-derivedDataPath", tmp / "DerivedData"])
    run(*args, "archive", timeout=780, label="Release archive", public=not signing)
    app = target / "Products" / "Applications" / "EarbudLab.app"
    require(app.is_dir() and (app / SCHEME).is_file(), "No installable app target in archive.")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    verify_payload(info, ids)
    verify_privacy((app / "PrivacyInfo.xcprivacy").read_bytes())
    contents = list(app.rglob("*"))
    require(not any(p.is_symlink() for p in contents), "Unexpected link in application.")
    verify_site([str(p) for p in contents if p.is_file()], lambda name: Path(name).read_bytes(), str(app / "Site") + "/")
    arch = run("xcrun", "lipo", "-archs", app / SCHEME).decode().strip()
    require("arm64" in arch.split(), "Device executable has no arm64 slice.")
    if signing:
        run("codesign", "--verify", "--deep", "--strict", app, label="Archive signature verification")
        require((app / "embedded.mobileprovision").is_file(), "No provisioning profile in archive.")
    else:
        require(not (app / "embedded.mobileprovision").exists(), "Unsigned check should not install a profile.")
        evidence = dict(commit=os.getenv("GITHUB_SHA", ""), bundle_id=bundle, version=version,
                        build=number, platform="iPhoneOS", architectures=arch,
                        sdk=info.get("DTSDKName"), xcode=info.get("DTXcodeBuild"),
                        signed=False, uploaded=False, privacy_manifest=True, display_name=info["CFBundleDisplayName"],
                        minimum_os=info["MinimumOSVersion"], sha256=hashlib.sha256((app / SCHEME).read_bytes()).hexdigest())
        path = ROOT / ".build" / "testflight-check.json"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    note(("Signed" if signing else "Unsigned") + f" archive verified: {bundle} · {version} ({number}), {arch}, "
         f"{info['DTSDKName']}, minimum iOS {info['MinimumOSVersion']}.")
    return target


def write_secret(path, value, name):
    try:
        decoded = base64.b64decode("".join(value.split()), validate=True)
    except (ValueError, binascii.Error):
        raise ReleaseError("Invalid Base64: " + name)
    require(decoded, "Empty credential: " + name)
    with path.open("xb") as f:
        f.write(decoded)
    return path


@contextlib.contextmanager
def installed(tmp, bundle, values):
    mobile = write_secret(tmp / "sign.mobileprovision", values["IOS_PROFILE_BASE64"], "IOS_PROFILE_BASE64")
    profile_info = tmp / "profile.plist"
    run("security", "cms", "-D", "-i", mobile, "-o", profile_info, label="Profile CMS verification")
    signing = read_profile(plistlib.loads(profile_info.read_bytes()), bundle,
                           dt.datetime.now(dt.timezone.utc).replace(tzinfo=None))
    team, uid, identity = signing
    p12 = write_secret(tmp / "distribution.p12", values["IOS_DISTRIBUTION_P12_BASE64"],
                       "IOS_DISTRIBUTION_P12_BASE64")
    keychain = tmp / "distribution.keychain-db"
    keypass = secrets.token_hex(24)
    previous = shlex.split(run("security", "list-keychains", "-d", "user").decode())
    directory = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
    directory.mkdir(parents=True, exist_ok=True)
    installed_profile = directory / (uid + ".mobileprovision")
    require(not installed_profile.exists(), "Profile already present. Use a fresh macOS runner.")
    run("security", "create-keychain", "-p", keypass, keychain, label="Create temporary keychain")
    try:
        run("security", "set-keychain-settings", "-lut", "3600", keychain)
        run("security", "unlock-keychain", "-p", keypass, keychain)
        run("security", "import", p12, "-P", values["IOS_DISTRIBUTION_P12_PASSWORD"],
            "-f", "pkcs12", "-t", "agg", "-k", keychain, "-T", "/usr/bin/codesign",
            label="Import Apple Distribution P12. Check password and inclusion of its private key")
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:",
            "-s", "-k", keypass, keychain, label="Allow codesign on temporary keychain")
        run("security", "list-keychains", "-d", "user", "-s", keychain, *previous)
        identities = run("security", "find-identity", "-v", "-p", "codesigning", keychain).decode()
        require(any(identity in line and ("Apple Distribution:" in line or "iPhone Distribution:" in line)
                    for line in identities.splitlines()), "P12 and profile must contain the same valid distribution certificate.")
        installed_profile.write_bytes(mobile.read_bytes())
        yield signing
    finally:
        installed_profile.unlink(missing_ok=True)
        try:
            if previous:
                run("security", "list-keychains", "-d", "user", "-s", *previous)
        finally:
            run("security", "delete-keychain", keychain, label="Remove temporary keychain")


def export_ipa(tmp, ids, signing, target):
    options = tmp / "ExportOptions.plist"
    options.write_bytes(plistlib.dumps(export_options(ids[0], *signing)))
    dest = tmp / "Distribution"
    run("xcodebuild", "-exportArchive", "-archivePath", target, "-exportOptionsPlist", options,
        "-exportPath", dest, timeout=480, label="Internal-only IPA export")
    candidates = list(dest.glob("*.ipa"))
    require(len(candidates) == 1, "Expected a single IPA.")
    ipa = candidates[0]
    with zipfile.ZipFile(ipa) as z:
        require(z.testzip() is None, "IPA integrity failure.")
        info = plistlib.loads(z.read("Payload/EarbudLab.app/Info.plist"))
        verify_payload(info, ids)
        verify_privacy(z.read("Payload/EarbudLab.app/PrivacyInfo.xcprivacy"))
        verify_site(z.namelist(), z.read, "Payload/EarbudLab.app/Site/")
    note(f"IPA verified with {info['DTSDKName']}, minimum iOS {info['MinimumOSVersion']}. "
         "The signed IPA will not be published as a GitHub artifact.")
    return ipa


def altool(tmp, ipa, key, issuer, upload):
    command = "--upload-app" if upload else "--validate-app"
    args = ["xcrun", "altool", command, "-f", str(ipa), "-t", "ios",
            "--apiKey", key, "--apiIssuer", issuer, "--output-format", "xml"]
    try:
        output = run(*args, timeout=780, cwd=tmp, label="altool " + command)
    except subprocess.TimeoutExpired:
        raise ReleaseError(command + " timed out. Check the build in TestFlight before any further action.")
    xml = output.find(b"<?xml")
    if xml >= 0:
        end = output.rfind(b"</plist>")
        if end > xml:
            result = plistlib.loads(output[xml:end + len(b"</plist>")])
            require(not result.get("product-errors") and not result.get("errors"),
                    command + " returned an Apple delivery error.")


def authorize(mode, env):
    require(env.get("GITHUB_ACTIONS") == "true" and env.get("TF_RUNNER") == "github-hosted"
            and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch" and env.get("GITHUB_REF") == "refs/heads/main"
            and env.get("GITHUB_REPOSITORY") == "JoJoJoinme/ab1571am-pro3-native-iphone"
            and env.get("GITHUB_ACTOR") == env.get("GITHUB_TRIGGERING_ACTOR") == "JoJoJoinme"
            and env.get("GITHUB_RUN_ATTEMPT") == "1"
            and mode in ("validate", "upload", "status") and env.get("TF_MODE") == mode,
            "Signed actions require a fresh manual run by the owner from main in the original repository.")
    if mode == "status":
        require(env.get("TF_LOOKUP") and env.get("TF_LOOKUP") == env.get("TF_BUILD"),
                "Specify the existing build number to query.")


def send_once(client, app_id, ids, validate, upload, report):
    _, version, number = ids
    require(client.build(app_id, version, number) is None,
            "Build already exists. Use status or choose a new number.")
    validate()
    report("Apple validation passed.")
    if upload is None:
        report("Validation only. No build was delivered.")
        return
    report("Starting one TestFlight delivery. On missing receipt, use status with this exact build number.")
    upload()
    report("Upload accepted by altool. Checking Apple processing separately.")
    check_build(client, app_id, version, number, report, wait_seconds=900)


def main():
    os.umask(0o077)
    command = sys.argv[1]
    bundle = os.getenv("IOS_BUNDLE_ID", "") or DEFAULT_ID
    ids = identifiers(bundle, os.getenv("TF_BUILD", "1"))
    if command == "tools":
        tools()
        return
    if command == "check":
        with tempfile.TemporaryDirectory(prefix="earbud-check-") as folder:
            verify_signing_settings(Path(folder), ids)
            archive(Path(folder), ids)
        note("Credential-free check only. No Apple account was accessed and no upload was requested.")
        return
    mode = os.getenv("TF_MODE")
    require((command == "deliver" and mode in ("validate", "upload")) or
            (command == "status" and mode == "status"), "Unrecognized delivery mode.")
    authorize(mode, os.environ)
    keys = ASC_KEYS if mode == "status" else ASC_KEYS + SIGN_KEYS
    values = {k: os.environ.pop(k, "") for k in keys}
    missing = [k for k in keys if not values[k]]
    require(not missing, "Missing testflight environment secrets: " + ", ".join(missing))
    key, issuer = values["ASC_KEY_ID"].strip(), values["ASC_ISSUER_ID"].strip()
    require(re.fullmatch("[A-Z0-9]{10}", key) and
            re.fullmatch(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", issuer),
            "Check ASC_KEY_ID and ASC_ISSUER_ID. Use a team key.")
    note(f"Selected {bundle} · {ids[1]} ({ids[2]}) · {mode}.")
    with tempfile.TemporaryDirectory(prefix="earbud-private-") as folder:
        tmp = Path(folder)
        path = tmp / "private_keys"
        path.mkdir()
        private = write_secret(path / f"AuthKey_{key}.p8", values["ASC_KEY_P8_BASE64"], "ASC_KEY_P8_BASE64")
        client = Client(private, key, issuer)
        app_id = client.app(bundle)
        if mode == "status":
            check_build(client, app_id, ids[1], ids[2], note)
            return
        with installed(tmp, bundle, values) as signing:
            target = archive(tmp, ids, signing)
            ipa = export_ipa(tmp, ids, signing, target)
        send_once(client, app_id, ids, lambda: altool(tmp, ipa, key, issuer, False),
                  (lambda: altool(tmp, ipa, key, issuer, True)) if mode == "upload" else None, note)


if __name__ == "__main__":
    try:
        main()
    except ReleaseError as error:
        sys.exit("TestFlight: " + str(error))
    except Exception as error:
        sys.exit("TestFlight: unexpected " + type(error).__name__ + ". See the last completed phase. No automatic retry.")
