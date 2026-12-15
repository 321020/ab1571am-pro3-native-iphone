import base64
import copy
import datetime as dt
import json
import plistlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

from asc import Client, ReleaseError, check_build, jwt, signature_bytes
import testflight as tf


TEAM = "E123SAMPLE"
ID = tf.DEFAULT_ID
IDS = (ID, "1.11.0", "24")
UUID = "00000000-1234-1234-1234-1234567890ab"
VALID = {"expired": False, "processing": "VALID", "audience": "INTERNAL_ONLY",
         "internal": "READY_FOR_BETA_TESTING"}


class GuardTests(unittest.TestCase):
    def test_valid_processing_does_not_imply_available_testflight(self):
        for state in [None, "PROCESSING", "PROCESSING_EXCEPTION", "EXPIRED",
                      "IN_EXPORT_COMPLIANCE_REVIEW", "MISSING_EXPORT_COMPLIANCE"]:
            c = Mock()
            c.build.return_value = {**VALID, "internal": state}
            with self.assertRaises(ReleaseError):
                check_build(c, "1", IDS[1], IDS[2], Mock())
        for fields in [{"expired": None}, {"audience": None}]:
            c = Mock()
            c.build.return_value = {**VALID, **fields}
            with self.assertRaises(ReleaseError):
                check_build(c, "1", IDS[1], IDS[2], Mock())
        c = Mock()
        c.build.side_effect = [{**VALID, "internal":"PROCESSING"}, {**VALID, "internal":"IN_BETA_TESTING"}]
        with patch("asc.time.sleep") as pause:
            result = check_build(c, "1", IDS[1], IDS[2], Mock(), wait_seconds=90)
            self.assertEqual(result["internal"], "IN_BETA_TESTING")
            pause.assert_called_once()

    def test_privacy_manifest_and_iphone_product(self):
        data = (tf.ROOT / "Config" / "PrivacyInfo.xcprivacy").read_bytes()
        tf.verify_privacy(data)
        for field, value in [("Linked", False), ("Tracking", True), ("Purposes", [])]:
            changed = plistlib.loads(data)
            changed["NSPrivacyCollectedDataTypes"][0]["NSPrivacyCollectedDataType" + field] = value
            with self.assertRaises(ReleaseError):
                tf.verify_privacy(plistlib.dumps(changed))
        changed = plistlib.loads(data)
        changed["NSPrivacyCollectedDataTypes"].pop()
        with self.assertRaises(ReleaseError):
            tf.verify_privacy(plistlib.dumps(changed))
        changed = plistlib.loads(data)
        changed["NSPrivacyTracking"] = True
        with self.assertRaises(ReleaseError):
            tf.verify_privacy(plistlib.dumps(changed))
        info = plistlib.loads((tf.ROOT / "Config" / "Info.plist").read_bytes())
        info.update(CFBundleIdentifier=ID, CFBundleVersion=IDS[2], CFBundleShortVersionString=IDS[1],
                    CFBundleExecutable=tf.SCHEME, CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1],
                    DTSDKName="iphoneos27.2", MinimumOSVersion="16.0",
                    CFBundleIcons={"CFBundlePrimaryIcon":{"CFBundleIconName":"AppIcon"}})
        tf.verify_payload(info,IDS)
        for changes in [{"DTSDKName": "iphoneos26.5"}, {"DTSDKName": "iphonesimulator27.2"},
                        {"DTSDKName": None}, {"MinimumOSVersion": "27.2"},
                        {"NSBluetoothAlwaysUsageDescription":"read-only"}, {"UIDeviceFamily":[2]},
                        {"NSAppTransportSecurity":{"NSAllowsArbitraryLoads":True}}]:
            with self.assertRaises(ReleaseError):
                tf.verify_payload({**info,**changes},IDS)

    def test_pinned_studio_payload(self):
        import json
        folder = tf.ROOT.parent / "studio"
        base = folder / "ios/Site"
        keys = list(json.loads((folder / "mobile-assets.json").read_text()))
        prefix = "Payload/EarbudLab.app/Site/"
        members = [prefix + k for k in keys]
        def read(name):
            return (base / name[len(prefix):]).read_bytes()
        tf.verify_site(members, read, prefix)
        for case in (members[1:], members + members[:1], members + ["Payload/EarbudLab.app/private.bin"],
                     members + [prefix + "backup.up"]):
            with self.assertRaises(ReleaseError):
                tf.verify_site(case, read, prefix)
        with self.assertRaises(ReleaseError):
            tf.verify_site(members, lambda path: b"untrusted" if path.endswith(".bin") else read(path), prefix)

    def test_archive_identity(self):
        self.assertEqual(tf.identifiers(ID, "24"), IDS)
        for bid, n in [("com.example.EarbudLab", "1"), ("a/b", "4"), ("x.y a", "2"),
                       ("x.y", ""), (ID, "1\n2"), (ID, "0"), (ID, "1.999")]:
            with self.assertRaises(ReleaseError):
                tf.identifiers(bid, n)

    def test_internal_only_and_no_release(self):
        options = tf.export_options(ID, TEAM, UUID, "X")
        self.assertTrue(options["testFlightInternalTestingOnly"])
        self.assertFalse(options["manageAppVersionAndBuildNumber"])
        self.assertEqual(options["destination"], "export")
        self.assertEqual(options["provisioningProfiles"], {ID: UUID})

    def test_apple_signing_flags_are_scoped_to_the_app_target(self):
        args = tf.build_arguments(IDS, (TEAM, UUID, "B" * 40))
        self.assertIn("EARBUD_SIGN_STYLE=Manual", args)
        self.assertIn("EARBUD_PROFILE=" + UUID, args)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", args)
        self.assertNotIn("-allowProvisioningUpdates", args)
        self.assertFalse(any(str(x).startswith("PROVISIONING_PROFILE_SPECIFIER=") for x in args))
        unsigned = tf.build_arguments(IDS)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", unsigned)
        self.assertNotIn("EARBUD_SIGN_STYLE=Manual", unsigned)

    def test_signing_requires_owner_main_and_manual(self):
        env = dict(TF_MODE="upload", GITHUB_REF="refs/heads/main", GITHUB_ACTIONS="true",
                   TF_RUNNER="github-hosted", GITHUB_EVENT_NAME="workflow_dispatch",
                   GITHUB_ACTOR="JoJoJoinme", GITHUB_TRIGGERING_ACTOR="JoJoJoinme", GITHUB_RUN_ATTEMPT="1",
                   GITHUB_REPOSITORY="JoJoJoinme/ab1571am-pro3-native-iphone")
        tf.authorize("upload", env)
        for key, val in [("GITHUB_REF", "refs/heads/topic"), ("GITHUB_EVENT_NAME", "pull_request"),
                         ("GITHUB_REPOSITORY", "example/fork"), ("TF_MODE", "check"),
                         ("GITHUB_ACTOR", "collaborator"), ("GITHUB_TRIGGERING_ACTOR", "collaborator"),
                         ("GITHUB_RUN_ATTEMPT", "2"),
                         ("TF_RUNNER", "self-hosted")]:
            with self.assertRaises(ReleaseError):
                tf.authorize("upload", {**env, key: val})
        with self.assertRaises(ReleaseError):
            tf.authorize("status", {**env, "TF_MODE": "status"})
        tf.authorize("status", {**env, "TF_MODE": "status", "TF_LOOKUP": "2", "TF_BUILD": "2"})

    def test_provisioning_scope(self):
        now = dt.datetime(2026, 1, 1)
        profile = dict(TeamIdentifier=[TEAM], ApplicationIdentifierPrefix=["OLDPREFIX1"],
                       Platform=["iOS"], UUID=UUID, DeveloperCertificates=[b"der"],
                       ExpirationDate=now + dt.timedelta(days=1),
                       Entitlements={"com.apple.developer.team-identifier": TEAM,
                                     "application-identifier": "OLDPREFIX1." + ID,
                                     "get-task-allow": False, "beta-reports-active": True})
        team, uid, fingerprint = tf.read_profile(profile, ID, now)
        self.assertEqual((team, uid, len(fingerprint)), (TEAM, UUID, 40))
        for changes in ({"ProvisionedDevices": []}, {"ProvisionsAllDevices": True},
                        {"ExpirationDate": now}, {"UUID": "../x"}, {"DeveloperCertificates": []},
                        {"TeamIdentifier": ["A234567890"]}, {"Platform": ["macOS"]}):
            with self.assertRaises(ReleaseError):
                tf.read_profile({**profile, **changes}, ID, now)
        for key, value in [("application-identifier", "OLDPREFIX1.*"),
                           ("get-task-allow", True), ("beta-reports-active", False)]:
            changed = copy.deepcopy(profile)
            changed["Entitlements"][key] = value
            with self.assertRaises(ReleaseError):
                tf.read_profile(changed, ID, now)

    def test_no_private_data_in_product(self):
        tf.inspect_files(["Payload/EarbudLab.app/Info.plist"])
        for suffix in [".p8", ".bin", ".LOG", ".p12", ".zip", ".storekit"]:
            with self.assertRaises(ReleaseError):
                tf.inspect_files(["Payload/EarbudLab.app/file" + suffix])

    def test_missing_credentials_fails_before_accessing_apple(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ReleaseError):
                tf.write_secret(Path(tmp)/"invalid", "!@#bad", "key")
            path = tf.write_secret(Path(tmp)/"item", "YWJj\n", "key")
            self.assertEqual(path.read_bytes(), b"abc")

    def test_altool_validate_and_upload_are_separate(self):
        with patch.object(tf, "run", return_value=b"") as fake:
            tf.altool(Path("."), Path("a.ipa"), "abc", UUID, False)
            self.assertIn("--validate-app", fake.call_args.args)
            self.assertNotIn("--upload-app", fake.call_args.args)
            tf.altool(Path("."), Path("a.ipa"), "abc", UUID, True)
            self.assertIn("--upload-app", fake.call_args.args)

    def test_missing_or_duplicate_app(self):
        client = Client(None, None, None)
        for data in [[], [{"attributes": {"bundleId": "other"}}], [None, None]]:
            client.get = Mock(return_value={"data": data})
            with self.assertRaises(ReleaseError):
                client.app(ID)

    def test_specific_beta_state_lookup(self):
        client = Client(None, None, None)
        client.get = Mock(return_value={
            "data": [{"id": "123", "attributes": {"processingState": "VALID",
                      "version": "24", "expired": False, "buildAudienceType": "INTERNAL_ONLY"},
                      "relationships": {"buildBetaDetail": {"data": {"type": "buildBetaDetails", "id": "q"}}}}],
            "included": [{"type": "buildBetaDetails", "id": "q",
                          "attributes": {"internalBuildState": "READY_FOR_BETA_TESTING"}}]})
        self.assertEqual(client.build("123", "0.2.0", "24"), VALID)
        self.assertEqual(client.get.call_args.args[1]["filter[preReleaseVersion.platform]"], "IOS")

    def test_no_repeat_after_ambiguous_delivery_or_validation_error(self):
        for failure in ("validation", "lost_receipt", "duplicate"):
            client, validate, upload = Mock(), Mock(), Mock()
            client.build.return_value = VALID if failure == "duplicate" else None
            if failure == "validation":
                validate.side_effect = ReleaseError("validation failed")
            if failure == "lost_receipt":
                upload.side_effect = ReleaseError("receipt missing")
            with self.assertRaises(ReleaseError):
                tf.send_once(client, "1", IDS, validate, upload, Mock())
            self.assertEqual(upload.call_count, int(failure == "lost_receipt"))
            self.assertEqual(client.build.call_count, 1)

    def test_validation_only_and_processing(self):
        c = Mock()
        c.build.return_value = None
        verify = Mock()
        tf.send_once(c, "1", IDS, verify, None, Mock())
        verify.assert_called_once()
        upload = Mock()
        c.build.side_effect = [None, {**VALID, "processing": "PROCESSING"}, VALID]
        with patch("asc.time.sleep") as sleep:
            tf.send_once(c, "1", IDS, Mock(), upload, Mock())
            upload.assert_called_once()
            sleep.assert_called_once()
        for bad in [None, {**VALID, "processing": "INVALID"}, {**VALID, "processing": "PROCESSING"},
                    {**VALID, "internal": "MISSING_EXPORT_COMPLIANCE"},
                    {**VALID, "audience": "APP_STORE_ELIGIBLE"}, {**VALID, "expired": True}]:
            client = Mock()
            client.build.return_value = bad
            with self.assertRaises(ReleaseError):
                check_build(client, "1", "0.2.0", "24", Mock())

    @unittest.skipUnless(shutil.which("openssl"), "OpenSSL is included on the macOS runner")
    def test_ephemeral_es256_real_signature(self):
        with tempfile.TemporaryDirectory() as tmp:
            private = Path(tmp) / "key.p8"
            pub = Path(tmp) / "pub.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt",
                            "ec_paramgen_curve:prime256v1", "-out", str(private)], check=True, capture_output=True)
            subprocess.run(["openssl", "pkey", "-in", str(private), "-pubout", "-out", str(pub)],
                           check=True, capture_output=True)
            token = jwt(private, "DEMO123456", UUID)
            h, p, signature = token.split(".")
            claims = json.loads(base64.urlsafe_b64decode(p + "=="))
            self.assertEqual(claims["aud"], "appstoreconnect-v1")
            raw = base64.urlsafe_b64decode(signature + "==")
            self.assertEqual(len(raw), 64)
            def field(b):
                x = b.lstrip(b"\x00")
                if x[0] & 128:
                    x = b"\x00" + x
                return bytes([2, len(x)]) + x
            pair = field(raw[:32]) + field(raw[32:])
            der = bytes([48, len(pair)]) + pair
            self.assertEqual(signature_bytes(der), raw)
            path = Path(tmp) / "signature"
            path.write_bytes(der)
            subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(pub), "-signature", str(path)],
                           input=(h + "." + p).encode(), capture_output=True, check=True)
