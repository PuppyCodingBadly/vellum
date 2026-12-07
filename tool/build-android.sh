#!/usr/bin/env bash
# Build a release APK. See docs/android.md.
#
# Requires Flutter, a JDK and the Android SDK (platform 36, build-tools 36.0.0,
# NDK 28.2.13676358, CMake 3.22.1). Release signing is read from
# android/key.properties; without it the build uses the debug key.
set -eu
set -o pipefail

ROOT=$(unset CDPATH; cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"

command -v flutter >/dev/null 2>&1 ||
  { printf 'build-android: flutter is not on PATH\n' >&2; exit 1; }

flutter pub get
flutter build apk --release "$@"

APK=$ROOT/build/app/outputs/flutter-apk/app-release.apk
[ -f "$APK" ] || { printf 'build-android: no APK at %s\n' "$APK" >&2; exit 1; }

VERSION=$(sed -n 's/^version:[[:space:]]*\([^+]*\).*/\1/p' pubspec.yaml)
printf 'APK: %s\n' "$APK"
printf 'sha256: %s\n' "$(sha256sum "$APK" | cut -d' ' -f1)"
printf 'version: %s\n' "$VERSION"
