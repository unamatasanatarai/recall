#!/usr/bin/env bash
# Release configuration for grel / ggrel. Sourced from the repository root before each release.
# ${target_version} in TEST_CMD, BUILD_CMD and RELEASE_ASSETS is replaced with the release version;
# keep those values in single quotes.

APP_NAME=Recall

# Pre-release tests; the release aborts if this fails.
TEST_CMD='./scripts/test.sh'

# Runs after the VERSION bump commit, so the app and DMG carry the new version. A release always
# compiles from scratch (no stale binary) and refuses to ship anything but a universal binary.
BUILD_CMD='FORCE_BUILD=1 ./scripts/build.sh && ./scripts/build_dmg.sh && lipo build/Recall.app/Contents/MacOS/Recall -verify_arch arm64 x86_64'

# Files to attach to the GitHub release.
RELEASE_ASSETS=(
    'build/Recall-v${target_version}.dmg'
)
