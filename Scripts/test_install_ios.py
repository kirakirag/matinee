"""Offline installer checks. No Keychain, network or iPhone access."""
import datetime
import io
import plistlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import install_ios as installer


TEAM = "EXAMPLETEA"
BUNDLE = "com.example.matinee"


def phone(name="Phone", reality="physical", state="connected", mode="enabled"):
    return {
        "identifier": name + "-id",
        "hardwareProperties": {"deviceType": "iPhone", "udid": name + "-udid", "reality": reality},
        "connectionProperties": {"tunnelState": state},
        "deviceProperties": {"name": name, "developerModeStatus": mode},
    }


class InstallerTests(unittest.TestCase):
    def setUp(self):
        output = patch("sys.stdout", new_callable=io.StringIO)
        output.start()
        self.addCleanup(output.stop)

    def test_device_selection(self):
        devices = [phone("Simulator", "simulated"), phone("Offline", state="disconnected"), phone()]
        self.assertEqual(installer.choose_device(devices, None), "Phone-udid")
        self.assertEqual(installer.choose_device(devices + [phone("Work")], "Work"), "Work-udid")
        for choices in ([], [phone("Simulator", "simulated")], [phone(), phone("Work")],
                        [phone(mode="disabled")]):
            with self.assertRaises(SystemExit):
                installer.choose_device(choices, None)

    @patch.object(installer.subprocess, "run")
    @patch.object(installer.subprocess, "check_output")
    def test_team_selection_matches_usable_identities(self, capture, certificates):
        pem = b"-----BEGIN CERTIFICATE-----\nexample\n-----END CERTIFICATE-----\n"
        certificates.return_value.stdout = pem * 2
        first = b"subject=\n    OU=EXAMPLETEA\nSHA1 Fingerprint=AA:00\n"
        second = b"subject=\n    OU=EXAMPLETEB\nSHA1 Fingerprint=BB:11\n"
        capture.side_effect = [b"AA00", first, second]
        self.assertEqual(installer.signing_team(), TEAM)
        for identities in (b"", b"AA00\nBB11"):
            capture.side_effect = [identities, first, second]
            with self.assertRaises(SystemExit):
                installer.signing_team()

    def test_automatic_signing_has_stable_id_and_scopes_device_registration(self):
        with patch.object(installer, "signing_team", return_value=TEAM):
            args = installer.options([])
        command = installer.build_command(args, "Phone-udid")
        self.assertIn("MATINEE_IOS_BUNDLE_ID=local.matinee.exampletea", command)
        self.assertIn("-allowProvisioningDeviceRegistration", command)
        self.assertNotIn("-allowProvisioningDeviceRegistration", installer.build_command(args, None))
        args.no_provisioning_updates = True
        self.assertNotIn("-allowProvisioningUpdates", installer.build_command(args, "Phone-udid"))

    def test_manual_profile_is_app_only_and_does_not_contact_the_portal(self):
        args = installer.options(["--team", TEAM, "--profile", "Development Profile",
                                  "--identity", "Apple Development", "--bundle-id", BUNDLE])
        command = installer.build_command(args, "Phone-udid")
        self.assertIn("MATINEE_IOS_PROFILE=Development Profile", command)
        self.assertIn("CODE_SIGN_IDENTITY=Apple Development", command)
        self.assertIn("CODE_SIGN_STYLE=Manual", command)
        self.assertNotIn("-allowProvisioningUpdates", command)
        self.assertFalse(any(arg.startswith("PROVISIONING_PROFILE_SPECIFIER=") for arg in command))

    @patch.object(installer.subprocess, "run")
    @patch.object(installer.subprocess, "check_output")
    def test_profile_checks(self, capture, run):
        args = installer.options(["--team", TEAM, "--bundle-id", BUNDLE])
        profile = {"TeamIdentifier": [TEAM], "ProvisionedDevices": ["Phone-udid"],
                   "ExpirationDate": datetime.datetime(2099, 1, 1)}
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder)
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": BUNDLE}))
            for change in ({"TeamIdentifier": []}, {"ProvisionedDevices": []},
                           {"ExpirationDate": datetime.datetime(2001, 1, 1)}):
                capture.return_value = plistlib.dumps({**profile, **change})
                with self.assertRaises(SystemExit):
                    installer.verify(app, args, "Phone-udid")
            capture.return_value = plistlib.dumps(profile)
            installer.verify(app, args, "Phone-udid")
            run.assert_called_with(["codesign", "--verify", "--deep", "--strict", app], check=True)

    @patch.object(installer, "devicectl")
    @patch.object(installer.subprocess, "run")
    @patch.object(installer, "verify")
    def test_build_only_never_touches_a_device(self, verify, run, device):
        installer.main(["--team", TEAM, "--build-only"])
        verify.assert_called_once()
        device.assert_not_called()

    @patch.object(installer, "devicectl")
    @patch.object(installer.subprocess, "run")
    @patch.object(installer, "verify")
    def test_rejects_unrelated_app_and_only_installs_a_verified_build(self, verify, run, device):
        args = ["--team", TEAM, "--bundle-id", BUNDLE]
        devices = {"devices": [phone()]}
        device.side_effect = [devices, {"apps": [{"name": "Other"}]}]
        with self.assertRaises(SystemExit):
            installer.main(args)
        run.assert_not_called()
        device.side_effect = [devices, {"apps": []}]
        verify.side_effect = SystemExit("Failed verification")
        with self.assertRaises(SystemExit):
            installer.main(args)
        verify.side_effect = None
        device.side_effect = [devices, {"apps": [{"name": "Matinee"}]}, {"installedApplications": [{"bundleID": BUNDLE}]}]
        installer.main(args)
        device.assert_called_with("device", "install", "app", "--device", "Phone-udid", str(installer.APP))


if __name__ == "__main__":
    unittest.main()
