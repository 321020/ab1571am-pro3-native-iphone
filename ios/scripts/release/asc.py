"""Small read-only App Store Connect client. Only altool can deliver a build."""
import base64
import http.client
import json
import subprocess
import time
import urllib.parse


class ReleaseError(Exception):
    pass


def require(ok, message):
    if not ok:
        raise ReleaseError(message)


def encode(obj):
    if isinstance(obj, dict):
        obj = json.dumps(obj, separators=(",", ":")).encode()
    return base64.urlsafe_b64encode(obj).rstrip(b"=")


def signature_bytes(der):
    """Convert an OpenSSL P-256 signature from ASN.1 DER to JOSE R || S."""
    require(8 <= len(der) <= 72 and der[:2] == bytes([48, len(der) - 2]), "Invalid ES256 signature.")
    raw = bytearray()
    pos = 2
    for _ in range(2):
        require(pos + 2 <= len(der) and der[pos] == 2, "Invalid ES256 field.")
        size = der[pos + 1]
        val = der[pos + 2:pos + 2 + size]
        require(0 < size <= 33 and len(val) == size and val[0] < 128, "Invalid ES256 integer.")
        n = int.from_bytes(val, "big")
        require(0 < n < 2**256, "Invalid ES256 value.")
        raw += n.to_bytes(32, "big")
        pos += size + 2
    require(pos == len(der), "Unexpected ES256 data.")
    return bytes(raw)


def jwt(key_path, key_id, issuer):
    now = int(time.time())
    head = encode({"alg": "ES256", "kid": key_id, "typ": "JWT"})
    claims = encode({"iss": issuer, "iat": now - 5, "exp": now + 300, "aud": "appstoreconnect-v1"})
    unsigned = head + b"." + claims
    signed = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(key_path)],
                            input=unsigned, capture_output=True, timeout=15)
    require(signed.returncode == 0, "Cannot use the App Store Connect team API key.")
    return (unsigned + b"." + encode(signature_bytes(signed.stdout))).decode()


class Client:
    def __init__(self, key_path, key_id, issuer):
        self.signer = (key_path, key_id, issuer)

    def get(self, path, query):
        conn = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=30)
        try:
            conn.request("GET", "/v1/" + path + "?" + urllib.parse.urlencode(query),
                         headers={"Authorization": "Bearer " + jwt(*self.signer),
                                  "Accept": "application/json"})
            response = conn.getresponse()
            data = response.read(1024 * 1024)
            if response.status != 200:
                raise ReleaseError("App Store Connect GET " + path + " returned HTTP " +
                                   str(response.status) + ". Check the key, team, role and API access.")
            return json.loads(data)
        finally:
            conn.close()

    def app(self, bundle):
        rows = self.get("apps", {"filter[bundleId]": bundle, "limit": 2,
                                 "fields[apps]": "bundleId"})["data"]
        require(len(rows) == 1 and rows[0]["attributes"]["bundleId"] == bundle,
                "Create the iOS App Store Connect app record first, matching IOS_BUNDLE_ID.")
        app_id = rows[0]["id"]
        require(app_id.isdigit(), "Unexpected app identifier.")
        return app_id

    def build(self, app_id, version, number):
        resp = self.get("builds", {
            "filter[app]": app_id, "filter[preReleaseVersion.platform]": "IOS",
            "filter[preReleaseVersion.version]": version, "filter[version]": number,
            "limit": 2, "include": "buildBetaDetail,preReleaseVersion",
            "fields[builds]": "version,processingState,expired,buildAudienceType,buildBetaDetail,preReleaseVersion",
            "fields[buildBetaDetails]": "internalBuildState",
            "fields[preReleaseVersions]": "platform,version",
        })
        rows = resp["data"]
        if not rows:
            return None
        require(len(rows) == 1, "Ambiguous build number. Inspect App Store Connect.")
        row = rows[0]
        a = row["attributes"]
        require(a["version"] == number, "Build result did not match the requested number.")
        included = {(i["type"], i["id"]): i["attributes"] for i in resp.get("included", [])}

        def related(field):
            ref = row.get("relationships", {}).get(field, {}).get("data") or {}
            return included.get((ref.get("type"), ref.get("id")), {})

        release = related("preReleaseVersion")
        if release:
            require(release["version"] == version and release["platform"] == "IOS",
                    "Build version or platform mismatch.")
        return {"processing": a["processingState"], "audience": a.get("buildAudienceType"),
                "expired": a.get("expired"), "internal": related("buildBetaDetail").get("internalBuildState")}


def check_build(client, app_id, version, number, report, wait_seconds=0):
    """Poll only GET. A timeout or a lost receipt never triggers another upload."""
    end = time.monotonic() + wait_seconds
    previous = None
    while True:
        data = client.build(app_id, version, number)
        if data and data != previous:
            report("Apple processing: " + str(data["processing"]) +
                   " · audience: " + str(data["audience"]) +
                   " · internal testing: " + str(data["internal"]))
            previous = data
        if data:
            require(data["expired"] is not True, "TestFlight build has expired.")
            require(data["processing"] not in ("FAILED", "INVALID"), "Apple rejected the uploaded build.")
            require(data["audience"] in (None, "INTERNAL_ONLY"),
                    "Unexpected build audience. Inspect App Store Connect.")
            state = data["internal"]
            if state == "MISSING_EXPORT_COMPLIANCE":
                raise ReleaseError("Apple requires an export compliance answer in App Store Connect.")
            if state == "IN_EXPORT_COMPLIANCE_REVIEW":
                raise ReleaseError("Apple is reviewing export compliance. Check status later without resending.")
            require(state not in ("PROCESSING_EXCEPTION", "EXPIRED"),
                    "Apple reported an internal testing problem. Inspect the build in App Store Connect.")
            if (data["processing"] == "VALID" and data["audience"] == "INTERNAL_ONLY"
                    and data["expired"] is False and state in ("READY_FOR_BETA_TESTING", "IN_BETA_TESTING")):
                report("Internal processing complete. Check that your tester group has this build and your account.")
                return data
        if time.monotonic() >= end:
            raise ReleaseError("Internal build readiness unconfirmed. Use status with this build number. Do not upload again.")
        time.sleep(min(30, max(0, end - time.monotonic())))
