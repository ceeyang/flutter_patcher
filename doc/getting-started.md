# Getting Started

**English** | [简体中文](getting-started-zh.md)

> Change one line of text in a Flutter app and see the change reach an Android phone as a patch, without reinstalling the app.

Everything here runs on your computer and a phone connected over USB, so you need no server and no signing key. For an iPhone, see [Differences on iOS](#differences-on-ios).

How long it takes depends mostly on your network. The first `doctor` and the first `build android` download about 4 GB into `~/.flutter_patcher` (the engine, the tools, Gradle dependencies), and Gradle installs the NDK 27.0.12077973 and CMake 3.22.1 the plugin needs into your Android SDK, about 2 GB more (another 2 GB or so for NDK 28.2.13676358, the app's own, if it is not installed). At about 10 MB/s that is some 15 minutes in all; at about 1 MB/s, an hour or more. In a terminal, the first `doctor` and the first `build` stay on one `flutter_patcher: <step>...` line for a long time: they are downloading, not stuck. Later runs take a few minutes.

## Before you start

| You need | How to check |
|---|---|
| Linux x64, Windows x64 or an Apple Silicon Mac, with Git; on Linux also `curl`, `unzip`, `xz-utils` and `zip`, which Flutter itself needs | `git --version`; on Ubuntu, `sudo apt install curl git unzip xz-utils zip` |
| Flutter 3.47.0 to 3.50.1 on your `PATH`. A newer stable (such as 3.50.2) is not supported and `doctor` refuses it; see below | `flutter --version` |
| JDK 17 or later (the one bundled with Android Studio will do) | `java -version`, or the Java line of `flutter doctor -v` |
| An Android SDK with platform-tools, a platform and build-tools, all its licences accepted, in a directory you can write: the first build installs the NDK and CMake there | `sdkmanager --licenses` (or `flutter doctor --android-licenses`); the `android_sdk` check of `doctor` looks |
| An `arm64-v8a` Android phone on Android 9 or later, with USB debugging on. A 32-bit (`armeabi-v7a`) phone works too, with `build android --target-platform android-arm`; see [Android 32-bit and 64-bit](android-abis.md) | `adb devices` lists it |
| A Flutter project whose `pubspec.yaml` `version` has a build number, such as `1.0.0+1` | Projects from `flutter create` do |
| Access on the first run to GitHub (flutter_patcher's engine and tools), Google's storage and downloads (`storage.googleapis.com`, `dl.google.com`: the Dart SDK, Flutter's engine, Android components), and the Gradle and Maven repositories (`services.gradle.org`, `repo.maven.apache.org`, `maven.google.com`) | Downloads happen on the first run only; later runs read the cache |

**Install Flutter 3.50.1, not the latest stable.** The Flutter website offers the latest stable, which may be newer than flutter_patcher supports. To install a given version, use one of:

- [fvm](https://fvm.app): `fvm install 3.50.1`, then put `~/fvm/versions/3.50.1/bin` (`%USERPROFILE%\fvm\versions\3.50.1\bin` on Windows) first on your `PATH`, or run `fvm use 3.50.1` in the project and use `fvm flutter` and `fvm dart`.
- The [Flutter SDK archive](https://docs.flutter.dev/install/archive): download the 3.50.1 archive, extract it and add its `flutter/bin` to your `PATH`.
- Git: `git clone -b 3.50.1 https://github.com/flutter/flutter.git`.

**If `~/.flutter_patcher` does not fit**: the cache grows past 4 GB. On a small system disk, create it on another disk and link it back into your home with a symbolic link (a directory junction, `mklink /J`, on Windows), such as `ln -s /data/flutter_patcher ~/.flutter_patcher`. See the [CLI reference](cli.md#directories).

## Step 1: Add the dependency

```bash
flutter pub add flutter_patcher:1.1.3
dart run flutter_patcher init
dart run flutter_patcher doctor
```

The last line of `doctor` should start with `Toolchain ready`. If a line above says `[warning] android_sdk`, install the Android SDK and accept its licences as it says first, or `build android` in the next step fails. If `doctor` fails, look up its error code in [Troubleshooting](troubleshooting.md).

Then change `lib/main.dart`:

```dart
import 'package:flutter/material.dart';
import 'package:flutter_patcher/flutter_patcher.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterPatcher.init(); // Call it before runApp.
  runApp(const MyApp());
  checkForPatch();
}

Future<void> checkForPatch() async {
  try {
    final check = await FlutterPatcher.checkUpdate(); // Default address 127.0.0.1:8686.
    if (!check.hasUpdate) return;
    final result = await FlutterPatcher.applyPatch(check.patch!); // Takes effect on the next cold start.
    debugPrint('applyPatch: $result');
  } on PatcherException catch (e) {
    debugPrint('checkUpdate failed: $e');
  }
}
```

An app started with `flutter run` takes no patches and `checkUpdate` reports no update there, so this code stays as it is during development.

## Step 2: Build and install

```bash
dart run flutter_patcher build android
adb install <app>   # The "app" path in the output of build
```

The output has two warnings, `UNSIGNED` and `BASELINE_STORE_LOCAL`. Ignore them while you try things out locally; before you ship, see the [Production Deployment Guide](production-playbook.md).

## Step 3: Change the code and make a patch

Change some text you can see on screen in `lib/main.dart`, then run:

```bash
dart run flutter_patcher patch android
```

The output `"status":"patch_created"` means it worked.

> Do not change `version` in `pubspec.yaml`, or `patch` fails with `BASELINE_NOT_FOUND`.

## Step 4: Run the patch on the phone

Keep the phone connected over USB. In a second terminal, run this and leave it running:

```bash
dart run flutter_patcher serve
```

Close the app from recent apps and open it, twice: the first time it downloads the patch, the second time it runs it. The screen shows your change from Step 3 when it worked.

For each later change, keep `serve` running, run `patch android` again, and close and open the app twice.

Not working? See [Troubleshooting](troubleshooting.md#checkupdate-never-finds-an-update). To withdraw a patch, see [Delivering a rollback](production-playbook.md#delivering-a-rollback).

## Differences on iOS

| Stage | How it differs from Android |
|---|---|
| Build | `build ios` runs only on an Apple Silicon Mac with signing (Team and Bundle ID) set up in Xcode. To install on your own phone, add `--export-method development`, because the default `app-store` needs a distribution certificate. The output is `app-release.ipa` |
| Code signing | Run `build ios` in a terminal of the Mac's desktop session. Over SSH or in CI, unlock the keychain first, or signing fails with `errSecInternalComponent` |
| Install | For example, add the ipa in Xcode's Devices and Simulators window. With a free developer account, first trust the developer on the phone under Settings → General → VPN & Device Management |
| Make patches | `patch ios` runs on a Mac, Linux or Windows computer that can read the baseline `build ios` saved. The file is named like `1-ios-arm64.fptc` |
| Deliver patches | An iPhone cannot reach the computer's `127.0.0.1`, and `checkUpdate` allows plain HTTP only to the device itself. Expose `serve` over HTTPS with a tunnel, such as `cloudflared tunnel --url http://127.0.0.1:8686`, and pass that address: `checkUpdate(url: 'https://…')` |

## Next steps

- What a patch can and cannot change, and why it takes effect after a cold start: [How It Works](architecture.md)
- Shipping an app that takes patches: [Production Deployment Guide](production-playbook.md)
- What happens when a patch makes startup fail: [Crash Protection](crash-protection.md)
