#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

# Prove the unsigned Release payload is reproducible (docs/RELEASE.md, "Reproducible
# payload"): build HEAD twice in fresh clones and compare, or compare two bundles.
# Usage: compare-builds.sh [WORKDIR] | compare-builds.sh [--normalize] A.app B.app
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP=build/Build/Products/Release/Glimmer.app

# actool stamps the catalog and names Icon Composer renditions after temporary files (their
# digests change with them), so an asset catalog is compared through assetutil without those.
catalog() {
    python3 - "$1" <<'PY'
import json, subprocess, sys
entries = json.loads(subprocess.check_output(["xcrun", "assetutil", "--info", sys.argv[1]]))
for entry in entries:
    entry.pop("Timestamp", None)
    if "_NSAppearanceName" in entry.get("RenditionName", ""):
        entry.pop("RenditionName")
        entry.pop("SHA1Digest", None)
print(json.dumps(entries, indent=1, sort_keys=True))
PY
}

# Mode, path and link target of every entry, then a digest of every regular file.
manifest() {
    (cd "$1" && find . -print0 | sort -z | xargs -0 stat -f '%Sp %N %Y' \
        && find . -type f ! -name Assets.car -print0 | sort -z | xargs -0 shasum -a 256 \
        && find . -name Assets.car | sort | while read -r car; do echo "$car"; catalog "$car"; done)
}

# Drop the seals, profiles, ticket and Mach-O signatures a shipped copy carries. strip then
# relays __LINKEDIT, which removal leaves sized for the old signature.
normalize() {
    find "$1" \( -name _CodeSignature -o -name CodeResources -o -name embedded.provisionprofile \) \
        -prune -exec rm -rf {} +
    find "$1" -type f -print0 | while IFS= read -r -d '' binary; do
        if grep -q '^Mach-O' <<< "$(file -b "$binary")"; then
            codesign --remove-signature "$binary"
            xcrun strip -D -S "$binary"
        fi
    done
}

compare() (
    local report manifests
    manifests="$(mktemp -d "${TMPDIR:-/tmp}/glimmer-manifests.XXXXXX")"
    trap 'rm -rf "$manifests"' EXIT
    manifest "$1" > "$manifests/a"
    manifest "$2" > "$manifests/b"
    if report="$(diff -u "$manifests/a" "$manifests/b")"; then
        echo "identical: $1 and $2 ($(find "$1" -type f | wc -l | tr -d ' ') files)"
    else
        printf 'different: %s and %s\n%s\n' "$1" "$2" "$report" >&2
        return 1
    fi
)

build_twice() {
    local work="${1:-$(mktemp -d "${TMPDIR:-/tmp}/glimmer-repro.XXXXXX")}"
    local rev
    rev="$(git -C "$REPO_ROOT" rev-parse HEAD)"
    git -C "$REPO_ROOT" diff --quiet HEAD || echo "note: uncommitted changes stay out of both clones" >&2
    # Build both copies in the same directory, sequentially. Anything that embeds
    # the source path (DWARF, __FILE__, module caches) then sees identical
    # inputs, so a difference is a real nondeterminism, not a path artifact.
    rm -rf "${work:?}/build" "${work:?}/a" "${work:?}/b"
    git clone -q --no-checkout "$REPO_ROOT" "$work/build"
    git -C "$work/build" checkout -q "$rev"
    make -C "$work/build" CONFIG=Release app embed-helper
    cp -Rp "$work/build/$APP" "$work/a"
    make -C "$work/build" clean >/dev/null
    make -C "$work/build" CONFIG=Release app embed-helper
    cp -Rp "$work/build/$APP" "$work/b"
    compare "$work/a" "$work/b"
}

case "${1:-}" in
    --normalize)
        copies="$(mktemp -d "${TMPDIR:-/tmp}/glimmer-normalized.XXXXXX")"
        trap 'rm -rf "$copies"' EXIT
        for n in a b; do
            cp -Rp "${2:?usage: --normalize A.app B.app}" "$copies/$n.app"
            shift
            normalize "$copies/$n.app"
        done
        compare "$copies/a.app" "$copies/b.app"
        ;;
    *)
        if [ $# -eq 2 ]; then compare "$1" "$2"; else build_twice "${1:-}"; fi
        ;;
esac
