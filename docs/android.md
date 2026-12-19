# Vellum on Android

Vellum builds as an Android app from the same Flutter sources. The library,
EPUB/MOBI/PDF reading, metadata lookup, shelves, Get Books (Library Genesis),
reading statistics, themes and handwriting annotations work on a phone or
tablet.

## Requirements

- Flutter 3.35+ (Dart 3.9+)
- JDK 17 or newer
- Android SDK with:
  - platform 36
  - build-tools 36.0.0
  - NDK 28.2.13676358
  - CMake 3.22.1

`flutter doctor` should report the Android toolchain before building.

## Build

```sh
flutter pub get
flutter build apk --release
```

The universal APK is written to
`build/app/outputs/flutter-apk/app-release.apk`. It contains `arm64-v8a`,
`armeabi-v7a` and `x86_64`, so it runs on phones, tablets and emulators.

For a smaller download, build per ABI:

```sh
flutter build apk --release --split-per-abi
```

## Signing

`android/app/build.gradle.kts` reads release signing from
`android/key.properties` (gitignored). Without it the build falls back to the
debug key, which is fine for local testing but not for updates users install.

A release key can be created and configured with:

```sh
keytool -genkeypair -v -keystore ~/.config/vellum-android-signing/vellum.jks \
  -alias vellum -keyalg RSA -keysize 4096 -validity 10000
```

```properties
# android/key.properties
storeFile=/home/you/.config/vellum-android-signing/vellum.jks
storePassword=…
keyAlias=vellum
keyPassword=…
```

Keep the keystore and passwords out of the repository. Every later APK must be
signed with the same key for `adb install -r` and Android's update flow to
accept it.

## SQLite

Android bundles SQLite through
`eu.simonbinder:sqlite3-native-library:3.52.0`, declared directly in
`android/app/build.gradle.kts`. The `sqlite3_flutter_libs` plugin is not used:
it also builds a desktop copy whose exported symbols conflict with the system
SQLite the app opens on Linux, which crashed the Linux build at startup.

## PDFium

PDF pages are rendered by PDFium. The prebuilt Android libraries come from
[bblanchon/pdfium-binaries](https://github.com/bblanchon/pdfium-binaries) and
live in `android/app/src/main/jniLibs/<abi>/libpdfium.so`:

| ABI | Source archive |
| --- | --- |
| `arm64-v8a` | `pdfium-android-arm64.tgz` |
| `armeabi-v7a` | `pdfium-android-arm.tgz` |
| `x86_64` | `pdfium-android-x64.tgz` |

`android/app/src/main/jniLibs/PDFIUM-VERSION` records the build, and
`PDFIUM-LICENSE.txt` carries its license. Replace the binaries and the version
file together when updating.

The Dart loader falls back to `libpdfium.so` on Android and finds the packaged
library without `PDFIUM_PATH`.

## Where data lives

Android keeps everything in the app's private storage, so no storage
permission is needed:

- Library database, config, covers, imported books:
  `/data/user/0/io.github.vellum.Vellum/files/vellum/`
- Reader caches: the app cache directory under `vellum/reader/`

Books added with **Add Books** are copied into `vellum/books/`; the system
picker only offers a cache copy, which Android may evict.

## Differences from the desktop build

| Feature | Android |
| --- | --- |
| Calibre Python plugins | Unavailable: there is no Python sidecar. The built-in metadata sources and the built-in Library Genesis store still work. |
| Calibre library import | Unavailable: `file_selector` cannot pick a directory tree. |
| Tesseract OCR reflow of scanned PDFs | Unavailable: no `tesseract` binary. Pages without a text layer fall back to the page image with a message. |
| Annotated PDF export | Hidden: saving through a desktop file dialog is not available. |
| Window management | Fullscreen uses Android immersive mode; closing/quitting uses the system back action. |

## Smoke test

With an emulator or device attached:

```sh
flutter run -d android
# or
adb install -r build/app/outputs/flutter-apk/app-release.apk
adb shell am start -n io.github.vellum.Vellum/.MainActivity
```

On a headless host, the emulator needs a working GPU mode; `-gpu off` is the
most reliable:

```sh
emulator -avd vellum -no-window -no-audio -gpu off -no-snapshot
```
