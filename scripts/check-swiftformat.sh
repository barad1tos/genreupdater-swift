#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

version=0.63.0
# Digests of the official macOS archive and its extracted executable.
archive_sha256=28c7802e11fa5ae113d903066439c6bb1be20a8ac1ad9709c42616a7e273fb0f
binary_sha256=4cb54c31a889282e7f2473515d498f07c71f3aa0a66bbc056837c006149a8af1
tool_directory="$repo_root/.build/tools/SwiftFormat/$version"
formatter="$tool_directory/swiftformat"

check_digest() {
    local expected_digest="$1"
    local file_path="$2"

    printf '%s  %s\n' "$expected_digest" "$file_path" | shasum --algorithm 256 --check --status
}

if [[ -d "$formatter" && ! -L "$formatter" ]] && ! rmdir "$formatter"; then
    printf 'Move the directory at %s out of the SwiftFormat cache and retry.\n' "$formatter" >&2
    exit 1
fi

if [[ ! -f "$formatter" || ! -x "$formatter" ]] || ! check_digest "$binary_sha256" "$formatter"; then
    mkdir -p "$tool_directory"
    staging_directory="$(mktemp -d "$tool_directory/install.XXXXXX")"
    trap 'rm -rf -- "$staging_directory"' EXIT
    archive="$staging_directory/swiftformat.zip"
    candidate="$staging_directory/swiftformat"

    curl --disable --fail --location --proto '=https' --proto-redir '=https' --silent --show-error \
        --output "$archive" \
        "https://github.com/nicklockwood/SwiftFormat/releases/download/$version/swiftformat.zip"
    if ! check_digest "$archive_sha256" "$archive"; then
        printf 'SwiftFormat %s archive checksum mismatch\n' "$version" >&2
        exit 1
    fi
    unzip -p "$archive" swiftformat > "$candidate"
    if ! check_digest "$binary_sha256" "$candidate"; then
        printf 'SwiftFormat %s executable checksum mismatch\n' "$version" >&2
        exit 1
    fi
    chmod +x "$candidate"
    mv -f "$candidate" "$tool_directory/"
    rm -rf -- "$staging_directory"
    trap - EXIT
fi

printf 'Checking Swift formatting with SwiftFormat %s\n' "$version"
exec "$formatter" \
    App Agent Packages/Core/Sources Packages/DesignUI/Sources Packages/Services/Sources Packages/SharedUI/Sources \
    --lint --cache ignore
