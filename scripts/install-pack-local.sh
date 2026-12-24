#!/usr/bin/env bash
# Install a local pack directory directly into the nono package store.
#
# Bypasses the registry entirely — copies files into the store layout that
# `nono pull` would produce, then writes a lockfile entry so nono treats the
# pack as installed.
#
# Usage:
#   scripts/install-pack-local.sh <pack-dir> [namespace]
#
#   pack-dir   Directory containing package.json (e.g. claude, opencode)
#   namespace  Registry namespace (default: local)
#
# The pack name is suffixed with "-dev" in the store so it can't be confused
# with a real registry package, and is addressable as
# <namespace>/<pack-name>-dev (e.g. local/kilo-dev) in nono commands.
# Local installs are unsigned (no .nono-trust.bundle), so pass
# --trust-override to `nono run`/`nono why` when using them.

set -euo pipefail

PACK_DIR="${1:-}"
NAMESPACE="${2:-local}"

if [[ -z "$PACK_DIR" || ! -f "$PACK_DIR/package.json" ]]; then
    echo "Usage: $0 <pack-dir> [namespace]" >&2
    echo "  pack-dir must contain a package.json" >&2
    exit 1
fi

PACK_DIR="$(cd "$PACK_DIR" && pwd)"
PACK_NAME=$(jq -r '.name' "$PACK_DIR/package.json")
DEV_PACK_NAME="${PACK_NAME}-dev"
VERSION=$(jq -r '.version' "$PACK_DIR/package.json")

# Locate the nono config dir
NONO_CONFIG="${NONO_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/nono}"
PACKAGES_DIR="$NONO_CONFIG/packages"
DEST="$PACKAGES_DIR/$NAMESPACE/$DEV_PACK_NAME"
LOCKFILE="$PACKAGES_DIR/lockfile.json"

# Copy each artifact to its correct location in the store.
# Profiles are installed as profiles/<install_as>.json, where the pack's public
# profile (the one named after the pack) gets the -dev suffix too.
# Plugins keep their source path relative to the pack dir.
sha256_for() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

validate_profile_path_kinds() {
    local profile="$1"
    local conflicts

    conflicts=$(jq -r '
        def paths($entries):
            [($entries // [])[] | if type == "object" then .path else . end];

        .filesystem as $fs
        | [
            { directory: "allow", file: "allow_file" },
            { directory: "read", file: "read_file" },
            { directory: "write", file: "write_file" }
          ][] as $pair
        | paths($fs[$pair.directory]) as $directories
        | paths($fs[$pair.file]) as $files
        | $directories[] as $path
        | select($files | index($path))
        | "\($pair.directory)/\($pair.file): \($path)"
    ' "$profile")

    if [[ -n "$conflicts" ]]; then
        echo "ERROR: profile grants the same path as both a directory and a file: $profile" >&2
        while IFS= read -r conflict; do
            echo "  $conflict" >&2
        done <<< "$conflicts"
        exit 1
    fi
}

# Reject invalid profiles before creating a partial package installation.
while IFS= read -r profile_path; do
    [[ -f "$PACK_DIR/$profile_path" ]] && validate_profile_path_kinds "$PACK_DIR/$profile_path"
done < <(jq -r '.artifacts[] | select(.type == "profile") | .path' "$PACK_DIR/package.json")

echo "Installing $NAMESPACE/$DEV_PACK_NAME@$VERSION → $DEST"

rm -rf "$DEST"
mkdir -p "$DEST"

# nono resolves <namespace>/<name> only when the manifest `name` and a profile's
# `install_as` both equal the package name, so both take the -dev suffix.
jq --arg name "$PACK_NAME" --arg dev "$DEV_PACK_NAME" '
    .name = $dev
    | (.artifacts[] | select(.type == "profile" and .install_as == $name) | .install_as) = $dev
' "$PACK_DIR/package.json" > "$DEST/package.json"

# Build the artifacts JSON blob for the lockfile as we copy files
ARTIFACTS_JSON="{"
FIRST=1

while IFS= read -r artifact; do
    type=$(echo "$artifact" | jq -r '.type')
    path=$(echo "$artifact" | jq -r '.path')
    src="$PACK_DIR/$path"

    if [[ ! -f "$src" ]]; then
        echo "  WARNING: artifact not found, skipping: $path" >&2
        continue
    fi

    sha=$(sha256_for "$src")

    if [[ "$type" == "profile" ]]; then
        install_as=$(echo "$artifact" | jq -r '.install_as // (.path | gsub(".json$"; ""))')
        dest_path="profiles/$install_as.json"
    else
        dest_path="$path"
    fi

    mkdir -p "$DEST/$(dirname "$dest_path")"
    cp "$src" "$DEST/$dest_path"
    echo "  copied $type: $path → $dest_path"

    [[ $FIRST -eq 0 ]] && ARTIFACTS_JSON+=","
    ARTIFACTS_JSON+=$(printf '"%s":{"sha256":"%s","type":"%s"}' "$dest_path" "$sha" "$type")
    FIRST=0

done < <(jq -c '.artifacts[]' "$DEST/package.json")

ARTIFACTS_JSON+="}"

# Update (or create) the lockfile
NOW=$(date -u +"%Y-%m-%dT%H:%M:%S.000000+00:00" 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ")

if [[ ! -f "$LOCKFILE" ]]; then
    echo '{"lockfile_version":4,"registry":"https://registry.nono.sh","packages":{}}' > "$LOCKFILE"
fi

# Merge this pack entry into the lockfile using jq
ENTRY=$(jq -n \
    --arg version "$VERSION" \
    --arg installed_at "$NOW" \
    --argjson artifacts "$ARTIFACTS_JSON" \
    '{
        version: $version,
        installed_at: $installed_at,
        pinned: false,
        artifacts: $artifacts,
        wiring_record: []
    }')

PACK_KEY="$NAMESPACE/$DEV_PACK_NAME"
tmp=$(mktemp)
jq --arg key "$PACK_KEY" --argjson entry "$ENTRY" \
    '.packages[$key] = $entry' "$LOCKFILE" > "$tmp"
mv "$tmp" "$LOCKFILE"

echo "Done. Pack registered as '$PACK_KEY' in $LOCKFILE"
