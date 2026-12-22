#!/usr/bin/env bash
cd "$(dirname "$0")"
source ./script/setup.sh

./format.sh "$@"

periphery_args=()
swift build --build-tests
if test -d .build/out/v5; then # Newer Swift versions store the index in a different directory than periphery expects
    periphery_args+=(--skip-build --index-store-path .build/out)
fi

# Disable superfluous comments detection because it's buggy. todo: report to periphery maintainer
periphery scan --quiet ${periphery_args[@]+"${periphery_args[@]}"} \
    --strict \
    --disable-redundant-public-analysis \
    --no-superfluous-ignore-comments \
    --exclude-targets ShellParserGenerated
