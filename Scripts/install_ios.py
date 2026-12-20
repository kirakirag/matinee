#!/usr/bin/python3 -I
"""Build and sign Matinee with your own Apple team, then install it on a paired iPhone or iPad."""
import argparse
import datetime
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build" / "ios"
APP = BUILD / "Build/Products/Release-iphoneos/MatineeiOS.app"


def signing_team():
    """Match public Apple Development certificates to usable signing identities in Keychain."""
    identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"])
    certificates = subprocess.run(
        ["security", "find-certificate", "-a", "-c", "Apple Development:", "-p"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    teams = set()
    for pem in re.findall(b"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", certificates.stdout, re.S):
        info = subprocess.check_output([
            "/usr/bin/openssl", "x509", "-noout", "-subject", "-nameopt", "sep_multiline",
            "-fingerprint", "-sha1",
        ], input=pem)
        fingerprint = re.search(rb"(?i)fingerprint=([0-9a-f:]+)", info)
        team = re.search(rb"(?m)^\s*OU\s*=\s*([A-Z0-9]{10})\s*$", info)
        if team and fingerprint and fingerprint[1].replace(b":", b"").upper() in identities:
            teams.add(team[1].decode())
    if not teams:
        sys.exit("No Apple Development identity found. In Xcode → Settings → Apple Accounts, "
                 "sign in and create an Apple Development certificate under Manage Certificates, or pass --team.")
    if len(teams) > 1:
        sys.exit("Choose a team with --team from " + ", ".join(sorted(teams)))
    return teams.pop()


def options(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--team", help="Apple team ID if you have multiple teams or no local certificate yet")
    parser.add_argument("--bundle-id", help="unique app ID, keep the same one for updates")
    parser.add_argument("--device", help="device name or UDID, required if several devices are connected")
    parser.add_argument("--profile", help="name or UUID of an installed manual profile. Omit for Xcode-managed profiles")
    parser.add_argument("--identity", help="Keychain signing identity or fingerprint for --profile")
    parser.add_argument("--build-only", action="store_true", help="sign and verify without installing")
    parser.add_argument("--no-provisioning-updates", action="store_true",
                        help="use existing Xcode signing assets without registering devices or creating profiles")
    args = parser.parse_args(argv)
    if args.team is not None and not re.fullmatch(r"[A-Z0-9]{10}", args.team):
        parser.error("--team must be a 10-character Apple team ID")
    if args.identity and not args.profile:
        parser.error("--identity requires --profile for manual signing")
    if args.profile and not args.bundle_id:
        parser.error("use --bundle-id with the app ID covered by your profile")
    if args.bundle_id is not None and not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", args.bundle_id):
        parser.error("--bundle-id must be a reverse-DNS identifier such as com.example.matinee")
    if args.team is None:
        args.team = signing_team()
    if args.bundle_id is None:
        args.bundle_id = "local.matinee." + args.team.lower()
    return args


def devicectl(*args):
    data = subprocess.check_output(["xcrun", "devicectl", *args, "--quiet", "--json-output", "-"])
    return json.loads(data)["result"]


def choose_device(devices, requested):
    matches = []
    for device in devices:
        hardware = device["hardwareProperties"]
        connection = device["connectionProperties"]
        properties = device["deviceProperties"]
        if hardware["reality"] != "physical" or hardware["deviceType"] not in ("iPhone", "iPad"):
            continue
        if requested:
            if requested not in (hardware["udid"], properties.get("name"), device["identifier"]):
                continue
        elif connection.get("tunnelState") not in ("connected", "available"):
            continue
        matches.append((hardware["udid"], properties.get("developerModeStatus")))
    if not matches:
        sys.exit("Connect and unlock your iPhone or iPad, pair it in Xcode, and check --device.")
    if len(matches) > 1:
        sys.exit("Several devices match. Use --device with a unique name or UDID from xcrun devicectl list devices.")
    udid, mode = matches[0]
    if mode == "disabled":
        sys.exit("Enable Developer Mode in Settings → Privacy & Security on the device, then restart it.")
    return udid


def build_command(args, device):
    destination = "platform=iOS,id=" + device if device else "generic/platform=iOS"
    command = [
        "xcodebuild", "-quiet", "-project", "Matinee/Matinee.xcodeproj", "-scheme", "MatineeiOS",
        "-configuration", "Release", "-destination", destination, "-derivedDataPath", str(BUILD),
        "-disableAutomaticPackageResolution", "DEVELOPMENT_TEAM=" + args.team,
        "MATINEE_IOS_BUNDLE_ID=" + args.bundle_id,
    ]
    if args.profile:
        # Scope the profile to the app. Frameworks and Swift packages have no provisioning profiles.
        command.extend(["CODE_SIGN_STYLE=Manual", "MATINEE_IOS_PROFILE=" + args.profile,
                        "CODE_SIGN_IDENTITY=" + (args.identity or "Apple Development")])
    elif not args.no_provisioning_updates:
        command.append("-allowProvisioningUpdates")
        if device:
            command.append("-allowProvisioningDeviceRegistration")
    return command + ["build"]


def verify(app, args, device):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != args.bundle_id:
        sys.exit("The built app has a different bundle ID. Nothing was installed.")
    profile = plistlib.loads(subprocess.check_output(
        ["security", "cms", "-D", "-i", app / "embedded.mobileprovision"]))
    if args.team not in profile["TeamIdentifier"]:
        sys.exit("The embedded profile belongs to a different Apple team.")
    if device and device not in profile.get("ProvisionedDevices", []):
        sys.exit("This profile does not include your device. Register it and refresh the profile in Xcode.")
    expires = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
    if expires <= datetime.datetime.now(datetime.timezone.utc):
        sys.exit("The provisioning profile has expired. Renew it in Xcode.")
    print(f"Signature verified. Profile expires {expires.astimezone():%Y-%m-%d %H:%M %Z}.")


def main(argv):
    args = options(argv)
    os.chdir(ROOT)
    device = None
    if args.device or not args.build_only:
        device = choose_device(devicectl("list", "devices")["devices"], args.device)
    if not args.build_only:
        existing = devicectl("device", "info", "apps", "--device", device, "--bundle-id", args.bundle_id)
        if any(app["name"] not in ("Matinee", "MatineeiOS") for app in existing["apps"]):
            sys.exit("Another app uses this bundle ID. Choose a different --bundle-id.")
    subprocess.run(["Scripts/fetch_runtime_ios.sh"], check=True)
    print("Building the signed iOS app…", flush=True)
    subprocess.run(build_command(args, device), check=True)
    verify(APP, args, device)
    if args.build_only:
        print(f"Built {APP.relative_to(ROOT)}. Nothing was installed.")
        return
    result = devicectl("device", "install", "app", "--device", device, str(APP))
    if not any(item["bundleID"] == args.bundle_id for item in result["installedApplications"]):
        sys.exit("The device did not confirm the requested installation.")
    print("Matinee installed. Open it on your device.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except subprocess.CalledProcessError as error:
        sys.exit(f"{error.cmd[0]} failed. Check the message above and the iOS setup in README.md.")
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Could not complete the installation: {error}")
