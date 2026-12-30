#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline checks for NanoOnSE packaging helpers."""
import os
import tempfile
import unittest
import zipfile
from pathlib import Path

import importlib.util
_spec = importlib.util.spec_from_file_location(
    "validate_package", Path(__file__).resolve().parent / "validate-package.py")
vp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(vp)


class FirmwareScan(unittest.TestCase):
    def test_rejects_firmware_name(self):
        with tempfile.TemporaryDirectory() as td:
            zpath = Path(td) / "bad.tipa"
            with zipfile.ZipFile(zpath, "w") as zf:
                zf.writestr("Payload/NanoOnSE.app/NanoOnSE", b"x")
                zf.writestr("Payload/NanoOnSE.app/Info.plist", b"x")
                zf.writestr("Payload/NanoOnSE.app/b0-build.txt", b"x")
                zf.writestr("Payload/NanoOnSE.app/nand.factory.n7pg", b"fw")
            with self.assertRaises(vp.PackageError) as cm:
                vp.validate(zpath, "tipa")
            self.assertIn("firmware", str(cm.exception))

    def test_missing_binary(self):
        with tempfile.TemporaryDirectory() as td:
            zpath = Path(td) / "empty.ipa"
            with zipfile.ZipFile(zpath, "w") as zf:
                zf.writestr("Payload/NanoOnSE.app/Info.plist", b"x")
            with self.assertRaises(vp.PackageError):
                vp.validate(zpath, "ipa")


class EntitlementPolicy(unittest.TestCase):
    def test_tipa_required_keys(self):
        self.assertIn("dynamic-codesigning", vp.TIPA_REQUIRED)
        self.assertIn("get-task-allow", vp.TIPA_REQUIRED)
        self.assertIn("platform-application", vp.TIPA_FORBIDDEN)

    def test_ipa_requires_get_task_allow_only(self):
        self.assertEqual(vp.IPA_REQUIRED, {"get-task-allow": True})
        self.assertIn("dynamic-codesigning", vp.IPA_FORBIDDEN)


if __name__ == "__main__":
    unittest.main()
