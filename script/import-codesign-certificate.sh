#!/bin/bash
# Used in GitHub Actions. Imports the certificate that the releases are signed with into a temporary keychain.
# If the certificate isn't configured, the release is ad-hoc signed.
set -e # Exit if one of commands exit with non-zero exit code
set -u # Treat unset variables and parameters other than the special parameters ‘@’ or ‘*’ as an error
set -o pipefail # Any command failed in the pipe fails the whole pipe

if test -z "${CODESIGN_P12_BASE64:-}"; then
    echo "::warning::CODESIGN_P12_BASE64 secret isn't configured. The release will be ad-hoc signed, and the users will have to grant the Accessibility permission again after the update"
    exit 0
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
keychain="${RUNNER_TEMP:-$HOME/Library/Keychains}/aeroshift-codesign.keychain-db"
keychain_password="$(uuidgen)"

base64 --decode <<< "$CODESIGN_P12_BASE64" > "$work_dir/certificate.p12"

security delete-keychain "$keychain" 2> /dev/null || true
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain" # Don't lock during the build
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work_dir/certificate.p12" -P "${CODESIGN_P12_PASSWORD:-}" -k "$keychain" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" > /dev/null

# Append to the search list
old_keychains=()
while IFS= read -r line; do old_keychains+=("$line"); done < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
security list-keychains -d user -s "$keychain" "${old_keychains[@]}"

identity="$(security find-identity -p codesigning "$keychain" | sed -nE 's/^ *1\) ([0-9A-F]{40}) .*/\1/p' | head -1)"
if test -z "$identity"; then
    echo "CODESIGN_P12_BASE64 doesn't contain any code signing identity" > /dev/stderr
    exit 1
fi
echo "AEROSHIFT_CODESIGN_IDENTITY=$identity" >> "${GITHUB_ENV:-/dev/stdout}"
