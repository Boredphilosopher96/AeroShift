#!/bin/bash
cd "$(dirname "$0")"
source ./script/setup.sh

build_version="0.0.0-SNAPSHOT"
codesign_identity="aeroshift-codesign-certificate"
is_codesign_identity_explicit=0
while test $# -gt 0; do
    case $1 in
        --build-version) build_version="$2"; shift 2;;
        --codesign-identity) codesign_identity="$2"; is_codesign_identity_explicit=1; shift 2;;
        *) echo "Unknown option $1" > /dev/stderr; exit 1 ;;
    esac
done

# Don't pass -v to find-identity. It hides self-signed certificates that aren't explicitly trusted, but codesign accepts them
if test "$codesign_identity" != "-" && ! security find-identity -p codesigning | grep -qF "$codesign_identity"; then
    if test $is_codesign_identity_explicit = 1; then
        echo "codesign identity '$codesign_identity' is unavailable" > /dev/stderr
        exit 1
    fi
    echo "warning: codesign identity '$codesign_identity' is unavailable. Falling back to ad-hoc signing." > /dev/stderr
    echo "warning: macOS forgets the Accessibility permission of ad-hoc signed apps after every update." > /dev/stderr
    codesign_identity="-"
fi

#############
### BUILD ###
#############

./build-docs.sh
./build-shell-completion.sh

./generate.sh
./script/check-uncommitted-files.sh
# Generated files must be reverted even if the build fails. It's safe because there were no uncommitted files
trap 'git checkout --quiet .' EXIT
# The app is signed separately after the build, because xcodebuild refuses to use self-signed certificates that aren't trusted
./generate.sh --build-version "$build_version" --codesign-identity "-" --generate-git-hash

cli_build_args=(-c release --arch arm64 --arch x86_64 --product "$cli_name" -Xswiftc -warnings-as-errors)
swift build "${cli_build_args[@]}" # CLI
cli_bin_path="$(swift build "${cli_build_args[@]}" --show-bin-path)" # The path depends on the Xcode version

# todo: make xcodebuild use the same toolchain as swift
# toolchain="$(plutil -extract CFBundleIdentifier raw ~/Library/Developer/Toolchains/swift-6.1-RELEASE.xctoolchain/Info.plist)"
# xcodebuild -toolchain "$toolchain" \
# Unfortunately, Xcode 16 fails with:
#     2025-05-05 15:51:15.618 xcodebuild[4633:13690815] Writing error result bundle to /var/folders/s1/17k6s3xd7nb5mv42nx0sd0800000gn/T/ResultBundle_2025-05-05_15-51-0015.xcresult
#     xcodebuild: error: Could not resolve package dependencies:
#       <unknown>:0: warning: legacy driver is now deprecated; consider avoiding specifying '-disallow-use-new-driver'
#     <unknown>:0: error: unable to execute command: <unknown>

rm -rf .release && mkdir .release

xcode_configuration="Release"
xcodebuild -version
xcodebuild-pretty .release/xcodebuild.log clean build \
    -scheme Aeroshift \
    -destination "generic/platform=macOS" \
    -configuration "$xcode_configuration" \
    -derivedDataPath .xcode-build

git checkout --quiet .

cp -r ".xcode-build/Build/Products/$xcode_configuration/$app_bundle_name.app" .release
cp -r "$cli_bin_path/$cli_name" .release

############
### SIGN ###
############

codesign --force --sign "$codesign_identity" ".release/$cli_name"
codesign --force --sign "$codesign_identity" --entitlements resources/Aeroshift.entitlements ".release/$app_bundle_name.app"

################
### VALIDATE ###
################

expected_layout=$(cat <<EOF
.release/$app_bundle_name.app
.release/$app_bundle_name.app/Contents
.release/$app_bundle_name.app/Contents/_CodeSignature
.release/$app_bundle_name.app/Contents/_CodeSignature/CodeResources
.release/$app_bundle_name.app/Contents/MacOS
.release/$app_bundle_name.app/Contents/MacOS/$app_bundle_name
.release/$app_bundle_name.app/Contents/Resources
.release/$app_bundle_name.app/Contents/Resources/default-config.toml
.release/$app_bundle_name.app/Contents/Resources/AppIcon.icns
.release/$app_bundle_name.app/Contents/Resources/Assets.car
.release/$app_bundle_name.app/Contents/Info.plist
.release/$app_bundle_name.app/Contents/PkgInfo
EOF
)

# The order of files returned by find is unspecified
if ! diff <(sort <<< "$expected_layout") <(find ".release/$app_bundle_name.app" | sort); then
    echo "!!! Expect/Actual layout don't match !!!"
    exit 1
fi

check-universal-binary() {
    if ! file "$1" | grep --fixed-string -q "Mach-O universal binary with 2 architectures: [x86_64:Mach-O 64-bit executable x86_64] [arm64"; then
        echo "$1 is not a universal binary"
        exit 1
    fi
}

check-contains-hash() {
    hash=$(git rev-parse HEAD)
    if ! strings "$1" | grep --fixed-string "$hash" > /dev/null; then
        echo "$1 doesn't contain $hash"
        exit 1
    fi
}

check-universal-binary ".release/$app_bundle_name.app/Contents/MacOS/$app_bundle_name"
check-universal-binary ".release/$cli_name"

check-contains-hash ".release/$app_bundle_name.app/Contents/MacOS/$app_bundle_name"
check-contains-hash ".release/$cli_name"

codesign -v --strict ".release/$app_bundle_name.app"
codesign -v ".release/$cli_name"

if test "$codesign_identity" != "-" && ! codesign -d -r- ".release/$app_bundle_name.app" 2> /dev/null | grep -q "certificate"; then
    echo "The signature isn't tied to the certificate. The Accessibility permission would be lost after the update" > /dev/stderr
    exit 1
fi

############
### PACK ###
############

mkdir -p ".release/$release_root_prefix$build_version/manpage" && cp .man/*.1 ".release/$release_root_prefix$build_version/manpage"
cp -r ./legal ".release/$release_root_prefix$build_version/legal"
cp -r .shell-completion ".release/$release_root_prefix$build_version/shell-completion"
cd .release
    mkdir -p "$release_root_prefix$build_version/bin" && cp -r "$cli_name" "$release_root_prefix$build_version/bin"
    cp -r "$app_bundle_name.app" "$release_root_prefix$build_version"
    rm -f "$release_root_prefix$build_version.zip"
    zip -qry "$release_root_prefix$build_version.zip" "$release_root_prefix$build_version"
cd -

#################
### Brew Cask ###
#################
for cask_name in "$primary_cask_name" "$dev_cask_name"; do
    ./script/build-brew-cask.sh \
        --cask-name "$cask_name" \
        --zip-uri ".release/$release_root_prefix$build_version.zip" \
        --build-version "$build_version"
done
