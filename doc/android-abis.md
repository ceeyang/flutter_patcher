# Android 32-bit and 64-bit

**English** | [简体中文](android-abis-zh.md)

> Choose which Android ABIs a release carries, build and patch each of them, and check that 32-bit phones get their patch.

You ship an Android app and need to reach 32-bit phones as well as 64-bit ones, or want to know what changes when a package carries both. This page covers the whole flow for 64-bit ARM (`arm64-v8a`) and 32-bit ARM (`armeabi-v7a`). Every option it names is described in the [CLI Reference](cli.md).

## Which ABIs to ship

An Android phone runs native code for one or both of these ABIs. A package installs only on a phone that runs one of the ABIs it carries.

| Phone | Runs | Check with |
|---|---|---|
| 64-bit only (more and more recent phones) | `arm64-v8a` only | `adb shell getprop ro.product.cpu.abilist32` prints nothing |
| 64-bit that also runs 32-bit apps | `arm64-v8a` and `armeabi-v7a` | Both `ro.product.cpu.abilist64` and `ro.product.cpu.abilist32` list an ABI |
| 32-bit (a 32-bit CPU, or 32-bit Android on a 64-bit CPU) | `armeabi-v7a` only | `adb shell getprop ro.product.cpu.abilist64` prints nothing |

Choose the package by the phones your users have:

| Your users | Build with | Package carries |
|---|---|---|
| 64-bit phones only | No option (the default `--target-platform android-arm64`) | `arm64-v8a`, exactly as before this option existed |
| 64-bit and 32-bit phones | `--target-platform android-arm64,android-arm` | Both ABIs, each a host of its own |
| 32-bit phones only, such as a fleet of older devices | `--target-platform android-arm` | `armeabi-v7a` only. It does not install on 64-bit-only phones, and on other 64-bit phones it runs as a 32-bit app |

- **Google Play** requires apps with native code to include 64-bit code, so an `armeabi-v7a`-only package is not accepted there. From an App Bundle (`build appbundle`) Play delivers each phone the native code of one ABI only, so a bundle with both ABIs does not make the download larger.
- **An APK with both ABIs** carries both sets of native code, Flutter's and your app's, so it is larger than one with a single ABI.
- **Other stores** have their own rules, and several also require 64-bit code. Check the rules of the stores you ship in.

## Build each variant

```bash
dart run flutter_patcher build android                                                # arm64-v8a (the default)
dart run flutter_patcher build android --target-platform android-arm                  # armeabi-v7a only
dart run flutter_patcher build android --target-platform android-arm64,android-arm    # both, in one APK
dart run flutter_patcher build appbundle --target-platform android-arm64,android-arm  # both, in one App Bundle
```

- The order in the list does not matter: ABIs are always built and reported in the order `arm64-v8a`, `armeabi-v7a`.
- One build makes one package. Each ABI in it is a host of its own, with its own host policy (`abi`), fingerprint, baseline and patch file. The other options (flavor, build number, channel, strategy, defines) apply to every ABI alike.
- A build for `android-arm64` only makes exactly what a build made before `--target-platform` existed.
- `build ios` rejects the option, because an iOS host is always `ios-arm64`.
- With a [custom host policy](advanced.md#custom-host-policy), the policy's `abi` must be the first ABI built (`arm64-v8a` when both are built); the other ABI gets a policy derived from it.
- Adding `armeabi-v7a` changes the package, so ship it as a new store release with a new build number, as for any other change of native code.

### What `build` prints

With one ABI, stdout is the same line as always, with `fingerprint`. With several, stdout holds `abis` and `fingerprints` instead:

```json
{"command":"build","status":"build_archived","app":".../app-release.apk","application_id":"com.example.app","version_code":"7","strategy":"bytecode","signed":true,"abis":["arm64-v8a","armeabi-v7a"],"fingerprints":{"arm64-v8a":"…","armeabi-v7a":"…"},"report":".../build.json"}
```

| Where | With several ABIs |
|---|---|
| stdout | `abis` (the ABIs built) and `fingerprints` (each ABI's fingerprint), instead of `fingerprint` |
| `build.json` | `abis`, `host_fingerprints`, and `hosts`: each ABI's own report |
| The package | `lib/arm64-v8a/` and `lib/armeabi-v7a/`, and one host policy per ABI: `assets/flutter_patcher/host-trust.json` for `arm64-v8a`, `assets/flutter_patcher/host-trust-armeabi-v7a.json` for `armeabi-v7a` |
| The baseline store | One baseline per ABI, in the slot `<flavor>-<version_code>-<abi>` (the object `release-<flavor>-<version_code>-<abi>.tar.gz`) |

The package keeps native code only for the ABIs you asked for. When a plugin or a Gradle setting adds native code for another ABI, `build` fails with `BUILD_APK_INVALID`; remove the setting that adds the files `message` names.

## Which host a device runs

A device runs the host of the ABI its app process runs as: a 64-bit process runs the `arm64-v8a` host, a 32-bit process the `armeabi-v7a` host. Android chooses the process ABI when it installs the app, from the ABIs the package carries and the phone runs, preferring 64-bit.

| Package | Phone | App process | Host and patch file (build 7) |
|---|---|---|---|
| `arm64-v8a` | 64-bit | 64-bit | `arm64-v8a`, `7-arm64-v8a.fptc` |
| `arm64-v8a` | 32-bit | Does not install | |
| Both | 64-bit | 64-bit | `arm64-v8a`, `7-arm64-v8a.fptc` |
| Both | 32-bit | 32-bit | `armeabi-v7a`, `7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 64-bit that runs 32-bit apps | 32-bit | `armeabi-v7a`, `7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 32-bit | 32-bit | `armeabi-v7a`, `7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 64-bit only | Does not install | |

In the app, [`FlutterPatcher.deviceAbi`](api-reference.md#deviceabi) returns the ABI of the process, and [`patchTarget`](api-reference.md#patchtarget) gives that host's `abi` and `fileName`. Patches apply on Android 9 (API 28) and later; on Android 7 and 8 the app runs as built, whatever its ABI.

## Patch every ABI

```bash
dart run flutter_patcher patch android                                   # Every ABI the build archived
dart run flutter_patcher patch android --target-platform android-arm     # The armeabi-v7a host only
dart run flutter_patcher patch android --withdraw                        # A withdrawal for every ABI
```

`patch android` finds the build by flavor and build number, as always, and patches every ABI that build archived. With several ABIs, each gets a complete output of its own:

```text
.dart_tool/flutter_patcher/patches/<timestamp>/
├── arm64-v8a/
│   ├── 7-arm64-v8a.fptc
│   ├── patch.json
│   └── patch.draft
└── armeabi-v7a/
    ├── 7-armeabi-v7a.fptc
    ├── patch.json
    └── patch.draft
```

stdout then holds one JSON line with `status` `patches_created` (`withdrawals_created` with `--withdraw`), `output`, and `patches`, an object from each ABI to the usual fields of [the patch output](cli.md#output); the file to deliver for an ABI is `patches.<abi>.file`. A host of one ABI, or a run narrowed to one ABI with `--target-platform`, keeps the usual layout and output.

- **Every ABI or none**: when one ABI fails, the command fails and writes no output.
- **`--target-platform`** narrows the run to the ABIs it names. A named ABI without a baseline fails with `BASELINE_NOT_FOUND`.
- **`WARNING: PATCH_PACKAGE_INCOMPLETE`**: without `--target-platform`, the package also carries an ABI whose baseline is missing (for example, it was deleted from the baseline store). The hosts that were found are patched, and devices running the missing ABI get no patch from this run.
- **One engine release**: the hosts of a package are built with one engine build, so they are patched together. If their baselines name different releases, `patch` fails with `PATCH_BASELINE_INCOMPATIBLE` (`… were built with different … releases; patch each alone with --target-platform.`); patch each ABI alone.
- **SO hosts**: an SO patch rebuilds the whole package once per run and takes each ABI's `libapp.so` from it.

## Deliver each ABI's file

Each ABI has its own file name, so the files of one build sit side by side, and a device downloads only the file of its own host.

| Delivery | What to do |
|---|---|
| `serve` (development) | Nothing more: it offers the newest file of every ABI, and prints `A device downloaded 7-armeabi-v7a.fptc` when a 32-bit app takes its file |
| `publish` | Publishes every ABI of the newest output (or of `--patch <dir>`) with one sequence. It checks every ABI against the store before it writes any, and asks once. stdout holds `publications`, one result per ABI, and `status`: the shared value, or `mixed` when the ABIs differ, for example one `published` and one `already_published` |
| Your own HTTPS server | Upload every ABI's file to `<url>` under its own name. `checkUpdate()` requests `<url>/<fileName>` for the host it runs, such as `<url>/7-armeabi-v7a.fptc` in a 32-bit process |
| [Custom delivery](advanced.md#custom-delivery-from-your-own-server) | Choose the file by `patchTarget.fileName` (or `abi`), which names the host the process runs |

A rollback works per ABI too: `patch android --withdraw` writes a withdrawal for every ABI, and each device takes the one of its own host. To withdraw one ABI only, add `--target-platform`. If the store changes while `publish` writes, it stops with `PUBLISH_CONFLICT`, names the ABIs already written, and you run it again.

## Engines and computers

flutter_patcher downloads a verified engine release for each ABI. The `armeabi-v7a` engine is a release of its own, `engine-armeabi-v7a`, beside the `arm64-v8a` release, and it includes a fix to the Dart VM's ARM32 interpreter-call stub, without which bytecode patches crash on 32-bit ARM. It must be published for your Flutter version: check with `doctor`.

```bash
dart run flutter_patcher doctor
```

| `engine_armeabi_v7a` | Meaning |
|---|---|
| `passed` | The release is published, verified, and its `gen_snapshot` runs on this computer |
| `not_run` | Your Flutter version has no `armeabi-v7a` engine release: build `android-arm64` only, or use a Flutter version that has one |
| `warning` | The release cannot be used here; `message` says why, for example no `gen_snapshot` for this computer. Doctor itself does not fail |

Each release carries a `gen_snapshot` for some operating systems, always including Linux x64. What a computer needs:

| Task | Needs, for this computer's operating system |
|---|---|
| `build` | Each requested ABI's engine release and its `gen_snapshot` |
| A bytecode patch | Those of the ABIs it patches only |
| An SO patch | Those of every ABI of the package, even with `--target-platform` |
| `patch ios`, and hosts built for `arm64-v8a` only | Nothing new |

| Error | Cause | Fix |
|---|---|---|
| `ENGINE_ARTIFACT_MISSING` | No `engine-armeabi-v7a` release for this Flutter version, or the release has no `gen_snapshot` for this computer (`Engine release has no gen_snapshot for host windows-x64 (release provides …)`). `build` stops before any Gradle work | Build without `android-arm`, use a Flutter version that has the release, or build and patch on a computer the release provides for, such as Linux x64 |
| `ENGINE_MANIFEST_INVALID` | The releases of the requested ABIs come from different engine builds | Use releases of one engine build |

> **Windows**: an `armeabi-v7a` engine release can at first lack a Windows `gen_snapshot`. Until it has one, build and patch `armeabi-v7a` hosts on Linux or macOS; `doctor` on Windows then shows `engine_armeabi_v7a` as a `warning`.

The artifact index lists the `armeabi-v7a` engine under `current_abis`, which flutter_patcher 1.1.3 and older ignore, so their `build` and `doctor` keep working.

## Check a package

`doctor --apk` checks the engine of every ABI an APK or App Bundle carries against that ABI's engine release:

```bash
dart run flutter_patcher doctor --apk <app>   # The "app" path in the output of build
```

The check `apk_engine` passes with `The APK or app bundle arm64 and armeabi-v7a engine hashes match the selected engine manifests` for a package with both ABIs, and names one ABI for a package with one.

To see which ABIs and host policies a package carries, list its contents, for example with `unzip -l <app> | grep -E "libflutter.so|host-trust"`. In an App Bundle the same files are under `base/`.

## Test a 32-bit build on a 64-bit phone

A 64-bit phone that also runs 32-bit apps can run the `armeabi-v7a` host, so you need no 32-bit phone to test it:

1. Build a package with `armeabi-v7a`, for example with both ABIs:

   ```bash
   dart run flutter_patcher build android --target-platform android-arm64,android-arm
   ```

2. Install it as a 32-bit app. If the app is already installed, uninstall it first:

   ```bash
   adb uninstall <application id>
   adb install --abi armeabi-v7a <app>
   ```

3. Check that it runs as 32-bit: `adb shell dumpsys package <application id> | grep primaryCpuAbi` prints `primaryCpuAbi=armeabi-v7a`, and `FlutterPatcher.deviceAbi` returns `armeabi-v7a`.
4. Change the code, run `patch android` and `serve`, and close and open the app twice, as in [Getting Started](getting-started.md#step-4-run-the-patch-on-the-phone). `serve` prints `A device downloaded 7-armeabi-v7a.fptc` (your build number).

To test the 64-bit host again, uninstall the app and install it without `--abi`.

### What has been verified

On a 64-bit phone (Snapdragon 662, Android 14) running the app as a 32-bit process, with signed patch files:

| Case | Result |
|---|---|
| Package with both ABIs, installed with `adb install --abi armeabi-v7a` | The device downloads the `armeabi-v7a` file and runs it after a cold start |
| Bytecode patch changing code and an asset: awaits, streams, exceptions, mixins, closures, integers beyond 31 bits | Runs, with the same results as on 64-bit |
| A second bytecode patch over the first, using a pure-Dart package the host already has | Runs |
| Bytecode patch that throws before `runApp` | [Crash protection](crash-protection.md) drops it on that start; the next start runs the installed version |
| Withdrawal (`patch android --withdraw`, one file per ABI) | The next start runs the installed version |
| SO patch changing code and an asset | Runs |
| `armeabi-v7a`-only package, installed without `--abi`, and its patch | Installs as 32-bit; the patch (single-ABI output) runs |

## Limitations

- **x86 and x86_64** devices and emulators are not supported, because there is no engine for them. Use an ARM phone, or an `arm64` emulator image.
- **Android 9 (API 28)** or later is needed for patches, on both ABIs. On Android 7 and 8 the app runs as built.
- **iOS** is unaffected: an iOS host is always `ios-arm64`.
- **Windows** may need Linux or macOS for `armeabi-v7a` hosts for a while; see [Engines and computers](#engines-and-computers).

## Upgrading

- Hosts built for `arm64-v8a` only are unchanged: a build without `--target-platform` makes the same package, baseline and file name as before.
- Build and patch hosts with `armeabi-v7a` with this version or newer. flutter_patcher 1.1.3 and older cannot read the baseline of a host of several ABIs, so pin the version on every computer and CI job that runs `patch`.
- [`deviceAbi`](api-reference.md#deviceabi) now returns the ABI of the app's process, not the phone's preferred ABI. Server code that chose a file by `deviceAbi` gets `armeabi-v7a` from a 32-bit app on a 64-bit phone, which is the file that app needs. For a 64-bit app on an ARM phone, nothing changes.
- The full list of changes is in the [changelog](../CHANGELOG.md).

## Related

- [`build`](cli.md#build) and [`patch`](cli.md#patch) in the CLI Reference: every option and output.
- [Patch files](cli.md#patch-files): file names per ABI.
- [How It Works](architecture.md#the-host-an-app-that-accepts-patches): what a host is.
