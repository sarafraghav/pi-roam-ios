#!/bin/sh
set -eu

# Xcode Cloud post-clone script: generates PiRoam.xcodeproj from project.yml before archiving.
cd "$CI_PRIMARY_REPOSITORY_PATH"

if ! command -v xcodegen >/dev/null 2>&1; then
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install xcodegen
fi

xcodegen generate
