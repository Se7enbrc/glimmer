#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

"""Require the tvOS consumer to build this checkout's complete engine package."""

import argparse
import importlib.util
from pathlib import Path
import subprocess
import sys

SPEC = importlib.util.spec_from_file_location("engine_boundary", Path(__file__).with_name("check-engine-boundary.py"))
BOUNDARY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BOUNDARY)

TARGETS = {"Glimmer-tvOS": "Glimmer", "GlimmerTests-tvOS": "GlimmerTests"}


def validate_project(project, expected):
    objects = project["objects"]
    references = {key: item for key, item in objects.items()
                  if item["isa"] in ("XCLocalSwiftPackageReference", "XCRemoteSwiftPackageReference")}
    if len(references) != 1:
        raise ValueError("tvOS must have one local engine package reference")
    package_id, package = next(iter(references.items()))
    if package["isa"] != "XCLocalSwiftPackageReference" or package.get("relativePath") != "..":
        raise ValueError("tvOS engine package must be the repository root (..), never a remote pin or override")
    if objects[project["rootObject"]].get("packageReferences") != [package_id]:
        raise ValueError("tvOS project must use its local engine reference")
    products = {key: item for key, item in objects.items() if item["isa"] == "XCSwiftPackageProductDependency"}
    if len(products) != len(TARGETS) or any(item.get("package") != package_id
                                            or item.get("productName") != "GlimmerEngine"
                                            for item in products.values()):
        raise ValueError("tvOS targets must each consume the canonical GlimmerEngine product")
    paths = BOUNDARY.file_paths(project)
    targets = {item["name"]: item for item in objects.values() if item["isa"] == "PBXNativeTarget"}
    if set(targets) != set(TARGETS):
        raise ValueError("Unexpected tvOS native targets")
    for name, target in targets.items():
        actual = set(BOUNDARY.target_sources(target, objects, paths))
        if actual != expected[name]:
            raise ValueError(f"tvOS {name} source membership mismatch: missing={sorted(expected[name] - actual)}, "
                             f"unexpected={sorted(actual - expected[name])}")
        deps = target.get("packageProductDependencies", [])
        if len(deps) != 1 or deps[0] not in products:
            raise ValueError(f"tvOS {name} must depend on GlimmerEngine exactly once")
        if any(path.startswith("../GlimmerEngine/") for path in actual):
            raise ValueError(f"tvOS {name} must consume the engine as a package product, never compiled sources")


def expected_sources(root):
    tvos = root / "tvOS"
    expected = {name: {str(path.relative_to(tvos)) for path in (tvos / directory).rglob("*.swift")}
                for name, directory in TARGETS.items()}
    if any(not sources for sources in expected.values()):
        raise ValueError("Missing tvOS app or test sources")
    return expected


def check(root):
    tvos = root / "tvOS"
    expected = expected_sources(root)
    validate_project(BOUNDARY.load_project(tvos / "Glimmer.xcodeproj/project.pbxproj"), expected)
    lock = tvos / "Glimmer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    if lock.exists():
        raise ValueError("tvOS must not keep a separate engine package lock")
    return sum(map(len, expected.values()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    args = parser.parse_args()
    try:
        count = check(args.repo.resolve())
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        print(f"tvOS boundary check failed: {error}", file=sys.stderr)
        return 1
    print(f"tvOS boundary verified: {count} native sources, same-checkout engine dependency")
    return 0


if __name__ == "__main__":
    sys.exit(main())
