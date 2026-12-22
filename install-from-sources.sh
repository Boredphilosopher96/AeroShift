#!/bin/bash
cd "$(dirname "$0")"
source ./script/setup.sh

rebuild=1
while test $# -gt 0; do
    case $1 in
        --dont-rebuild) rebuild=0; shift ;;
        *) echo "Unknown option $1"; exit 1 ;;
    esac
done

if test $rebuild == 1; then
    ./build-release.sh
fi

PATH="$PATH:$(brew --prefix)/bin"
export PATH

brew list "$dev_cask_name" > /dev/null 2>&1 && brew uninstall "$dev_cask_name"
brew list "$primary_cask_name" > /dev/null 2>&1 && brew uninstall "$primary_cask_name"

# Homebrew only installs casks from taps. Use a dedicated temporary tap to keep the tap with the released version intact
local_tap_owner="aeroshift-local"
brew_tap_root="$(brew --repository)/Library/Taps/$local_tap_owner/homebrew-build"
cleanup-brew-tap() {
    rm -rf "$brew_tap_root"
    rmdir "$(dirname "$brew_tap_root")" 2> /dev/null || true
}
trap cleanup-brew-tap EXIT

cleanup-brew-tap
mkdir -p "$brew_tap_root/Casks"
cp "./.release/$dev_cask_name.rb" "$brew_tap_root/Casks/$dev_cask_name.rb"

HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask "$local_tap_owner/build/$dev_cask_name"
