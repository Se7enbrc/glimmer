# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

"""A remote engine pin, a duplicated product or an injected engine source must fail verification."""

import copy
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("tvos_boundary", ROOT / "scripts/check-tvos-boundary.py")
BOUNDARY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BOUNDARY)


class TVOSBoundaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.project = BOUNDARY.BOUNDARY.load_project(ROOT / "tvOS/Glimmer.xcodeproj/project.pbxproj")
        cls.expected = BOUNDARY.expected_sources(ROOT)

    def validated(self, mutate):
        value = copy.deepcopy(self.project)
        mutate(value["objects"])
        BOUNDARY.validate_project(value, self.expected)

    def reference(self, objects):
        return next(item for item in objects.values()
                    if item["isa"] == "XCLocalSwiftPackageReference")

    def test_canonical_checkout_passes(self):
        self.assertGreater(BOUNDARY.check(ROOT), 0)

    def test_remote_engine_pin_rejected(self):
        def mutate(objects):
            item = self.reference(objects)
            item["isa"] = "XCRemoteSwiftPackageReference"
        with self.assertRaises(ValueError):
            self.validated(mutate)

    def test_engine_source_membership_rejected(self):
        def mutate(objects):
            reference = next(item for item in objects.values()
                             if item["isa"] == "PBXFileReference"
                             and item.get("path", "").endswith("GlimmerApp.swift"))
            reference["path"] = "../GlimmerEngine/Session/Engine.swift"
            reference["sourceTree"] = "SOURCE_ROOT"
        with self.assertRaises(ValueError):
            self.validated(mutate)


if __name__ == "__main__":
    unittest.main()
