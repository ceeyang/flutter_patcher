# Android 32 位与 64 位

[English](android-abis.md) | **简体中文**

> 决定一个版本带哪些 Android 架构，分别构建、打补丁，并确认 32 位手机能拿到它的补丁。

你发布的 Android App 除了 64 位手机，还要覆盖 32 位手机；或者你想知道一个包同时含两种架构时有什么不同。本页讲 64 位 ARM（`arm64-v8a`）和 32 位 ARM（`armeabi-v7a`）的完整流程。文中提到的选项都在 [CLI 参考](cli-zh.md)中有说明。

## 该带哪些架构

Android 手机运行这两种架构中的一种或两种原生代码。一个包只能装在能运行它所含某个架构的手机上。

| 手机 | 能运行 | 查看方法 |
|---|---|---|
| 仅 64 位（近年的新机越来越多是这种） | 只有 `arm64-v8a` | `adb shell getprop ro.product.cpu.abilist32` 没有输出 |
| 64 位，也能运行 32 位 App | `arm64-v8a` 和 `armeabi-v7a` | `ro.product.cpu.abilist64` 和 `ro.product.cpu.abilist32` 都列出架构 |
| 32 位（32 位 CPU，或 64 位 CPU 上装的 32 位 Android） | 只有 `armeabi-v7a` | `adb shell getprop ro.product.cpu.abilist64` 没有输出 |

按你的用户所用的手机选择包：

| 你的用户 | 构建时 | 包里含 |
|---|---|---|
| 只有 64 位手机 | 不加选项（默认 `--target-platform android-arm64`） | `arm64-v8a`，和有这个选项之前完全一样 |
| 64 位和 32 位手机都有 | `--target-platform android-arm64,android-arm` | 两种架构，每种各是一个宿主 |
| 只有 32 位手机，例如一批老设备 | `--target-platform android-arm` | 只有 `armeabi-v7a`。装不了仅 64 位的手机；在其他 64 位手机上以 32 位 App 运行 |

- **Google Play** 要求含原生代码的 App 必须带 64 位代码，所以只含 `armeabi-v7a` 的包上不了 Google Play。Play 从 App Bundle（`build appbundle`）给每台手机只下发一种架构的原生代码，所以含两种架构的 bundle 不会让下载变大。
- **含两种架构的 APK** 带着两套原生代码（Flutter 的和你的 App 的），比只含一种架构的大。
- **其他应用商店**有各自的规则，不少也要求 64 位代码。按你发布的商店的规则确认。

## 构建各个版本

```bash
dart run flutter_patcher build android                                                # arm64-v8a（默认）
dart run flutter_patcher build android --target-platform android-arm                  # 只有 armeabi-v7a
dart run flutter_patcher build android --target-platform android-arm64,android-arm    # 两种架构，一个 APK
dart run flutter_patcher build appbundle --target-platform android-arm64,android-arm  # 两种架构，一个 App Bundle
```

- 列表的顺序无关紧要：架构总是按 `arm64-v8a`、`armeabi-v7a` 的顺序构建和报告。
- 一次构建生成一个包。包中每种架构各是一个宿主，有各自的宿主策略（`abi`）、指纹、基线和补丁文件。其他选项（flavor、构建号、渠道、策略、编译期变量）对每种架构都一样。
- 只构建 `android-arm64` 时，产物和有 `--target-platform` 之前完全一致。
- `build ios` 不接受此选项，因为 iOS 宿主固定是 `ios-arm64`。
- 使用[自定义宿主策略](advanced-zh.md#自定义宿主策略)时，策略的 `abi` 必须是构建的第一个架构（两种都构建时为 `arm64-v8a`），另一个架构的策略由它派生。
- 加上 `armeabi-v7a` 会改变安装包，所以要像其他原生代码改动一样，用新的构建号发一个新的商店版本。

### `build` 输出什么

只有一个架构时，stdout 和以前一样，含 `fingerprint`。有多个架构时，stdout 用 `abis` 和 `fingerprints` 代替它：

```json
{"command":"build","status":"build_archived","app":".../app-release.apk","application_id":"com.example.app","version_code":"7","strategy":"bytecode","signed":true,"abis":["arm64-v8a","armeabi-v7a"],"fingerprints":{"arm64-v8a":"…","armeabi-v7a":"…"},"report":".../build.json"}
```

| 位置 | 含多个架构时 |
|---|---|
| stdout | `abis`（构建的架构）和 `fingerprints`（每个架构的指纹），代替 `fingerprint` |
| `build.json` | `abis`、`host_fingerprints`，以及 `hosts`：每个架构各自的报告 |
| 安装包 | `lib/arm64-v8a/` 和 `lib/armeabi-v7a/`，每个架构一份宿主策略：`arm64-v8a` 为 `assets/flutter_patcher/host-trust.json`，`armeabi-v7a` 为 `assets/flutter_patcher/host-trust-armeabi-v7a.json` |
| 基线存储 | 每个架构一份基线，位置为 `<flavor>-<version_code>-<abi>`（对象 `release-<flavor>-<version_code>-<abi>.tar.gz`） |

包里只保留你要求的架构的原生代码。某个插件或 Gradle 设置加入了其他架构的原生代码时，`build` 以 `BUILD_APK_INVALID` 失败；去掉加入 `message` 所列文件的那项设置即可。

## 设备运行哪个宿主

设备运行的是它的 App 进程所属架构的宿主：64 位进程运行 `arm64-v8a` 宿主，32 位进程运行 `armeabi-v7a` 宿主。进程的架构由 Android 在安装 App 时决定：从包里含的、手机能运行的架构中选，优先 64 位。

| 安装包 | 手机 | App 进程 | 宿主和补丁文件（构建号 7） |
|---|---|---|---|
| `arm64-v8a` | 64 位 | 64 位 | `arm64-v8a`，`7-arm64-v8a.fptc` |
| `arm64-v8a` | 32 位 | 装不上 | |
| 两种 | 64 位 | 64 位 | `arm64-v8a`，`7-arm64-v8a.fptc` |
| 两种 | 32 位 | 32 位 | `armeabi-v7a`，`7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 能运行 32 位 App 的 64 位手机 | 32 位 | `armeabi-v7a`，`7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 32 位 | 32 位 | `armeabi-v7a`，`7-armeabi-v7a.fptc` |
| `armeabi-v7a` | 仅 64 位 | 装不上 | |

在 App 中，[`FlutterPatcher.deviceAbi`](api-reference-zh.md#deviceabi) 返回进程的架构，[`patchTarget`](api-reference-zh.md#patchtarget) 给出该宿主的 `abi` 和 `fileName`。补丁在 Android 9（API 28）及以上版本生效；在 Android 7 和 8 上，无论哪种架构，App 都按原安装包运行。

## 给每个架构打补丁

```bash
dart run flutter_patcher patch android                                   # 构建存档的每个架构
dart run flutter_patcher patch android --target-platform android-arm     # 只处理 armeabi-v7a 宿主
dart run flutter_patcher patch android --withdraw                        # 给每个架构生成撤回文件
```

`patch android` 和以前一样按 flavor 和构建号找到那次构建，并给它存档的每个架构打补丁。有多个架构时，每个架构各有一份完整的输出：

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

此时 stdout 输出一行 JSON，`status` 为 `patches_created`（加 `--withdraw` 时为 `withdrawals_created`），并含 `output` 和 `patches`，后者以架构为键，值是[补丁输出](cli-zh.md#输出)的常规字段；某个架构要下发的文件是 `patches.<abi>.file`。只有一个架构的宿主，或用 `--target-platform` 缩小到一个架构时，沿用常规的布局和输出。

- **要么全部，要么没有**：任何一个架构失败，命令就失败，不留下输出。
- **`--target-platform`** 把这次运行限定在它列出的架构。列出的架构没有基线时，以 `BASELINE_NOT_FOUND` 失败。
- **`WARNING: PATCH_PACKAGE_INCOMPLETE`**：不带 `--target-platform` 时，包里还有一个架构的基线不见了（例如从基线存储中被删掉了）。找到的宿主照常生成补丁，运行缺失架构的设备拿不到这次的补丁。
- **同一个引擎发布**：一个包里的宿主用同一次引擎构建生成，所以一起打补丁。如果它们的基线记录的发布不同，`patch` 以 `PATCH_BASELINE_INCOMPATIBLE` 失败（`… were built with different … releases; patch each alone with --target-platform.`），这时分别给每个架构打补丁。
- **SO 宿主**：SO 补丁每次运行重新构建一次整个包，并从中取出各架构的 `libapp.so`。

## 下发各架构的文件

每个架构的文件名不同，所以同一构建的几个文件可以并排存放，设备只下载它自己宿主的那个文件。

| 下发方式 | 怎么做 |
|---|---|
| `serve`（开发） | 无需额外操作：它提供每个架构最新的文件，32 位 App 取走文件时打印 `A device downloaded 7-armeabi-v7a.fptc` |
| `publish` | 以同一个序号发布最新输出（或 `--patch <dir>`）中的每个架构。写入任何文件之前先对照存储检查所有架构，只询问一次。stdout 含 `publications`（每个架构一项结果）和 `status`：各架构共有的值，各架构不同时为 `mixed`，例如一个 `published`、一个 `already_published` |
| 自己的 HTTPS 服务器 | 把每个架构的文件按原名上传到 `<url>`。`checkUpdate()` 按当前运行的宿主请求 `<url>/<fileName>`，32 位进程中例如 `<url>/7-armeabi-v7a.fptc` |
| [自定义下发](advanced-zh.md#由自家服务端自定义下发) | 按 `patchTarget.fileName`（或 `abi`）选文件，它指的就是进程运行的宿主 |

回滚同样按架构进行：`patch android --withdraw` 给每个架构生成撤回文件，每台设备取它自己宿主的那一个。只撤回一个架构时加 `--target-platform`。如果 `publish` 写入期间存储发生变化，它以 `PUBLISH_CONFLICT` 停止，并列出已写入的架构，重新运行即可。

## 引擎与电脑

flutter_patcher 为每个架构下载经过校验的引擎发布。`armeabi-v7a` 引擎是独立的发布 `engine-armeabi-v7a`，与 `arm64-v8a` 的发布并列；它包含对 Dart VM ARM32 解释器调用桩的修复，没有这个修复，字节码补丁会在 32 位 ARM 上崩溃。你的 Flutter 版本必须已发布这个引擎，用 `doctor` 确认：

```bash
dart run flutter_patcher doctor
```

| `engine_armeabi_v7a` | 含义 |
|---|---|
| `passed` | 该发布已发布并通过校验，其 `gen_snapshot` 能在本机运行 |
| `not_run` | 你的 Flutter 版本没有 `armeabi-v7a` 引擎发布：只构建 `android-arm64`，或换用有该发布的 Flutter 版本 |
| `warning` | 该发布在本机用不了，`message` 说明原因，例如没有适用于本机的 `gen_snapshot`。doctor 本身不会失败 |

每个发布只为部分操作系统提供 `gen_snapshot`，其中总有 Linux x64。各项工作对电脑的要求：

| 工作 | 需要（适用于本机操作系统的） |
|---|---|
| `build` | 每个请求的架构的引擎发布及其 `gen_snapshot` |
| 字节码补丁 | 只需要它所补的那些架构的 |
| SO 补丁 | 包中每个架构的，即使用了 `--target-platform` |
| `patch ios`，以及只为 `arm64-v8a` 构建的宿主 | 没有新要求 |

| 错误 | 原因 | 解决 |
|---|---|---|
| `ENGINE_ARTIFACT_MISSING` | 这个 Flutter 版本没有 `engine-armeabi-v7a` 发布，或该发布没有适用于本机的 `gen_snapshot`（`Engine release has no gen_snapshot for host windows-x64 (release provides …)`）。`build` 在动用 Gradle 之前就停止 | 去掉 `android-arm`，换用有该发布的 Flutter 版本，或换一台该发布支持的电脑（例如 Linux x64）构建和打补丁 |
| `ENGINE_MANIFEST_INVALID` | 请求的各个架构的发布出自不同的引擎构建 | 使用出自同一次引擎构建的发布 |

> **Windows**：`armeabi-v7a` 引擎发布起初可能没有 Windows 版的 `gen_snapshot`。在它补上之前，请在 Linux 或 macOS 上构建 `armeabi-v7a` 宿主并为其打补丁；这时 Windows 上的 `doctor` 把 `engine_armeabi_v7a` 显示为 `warning`。

制品索引把 `armeabi-v7a` 引擎列在 `current_abis` 下，flutter_patcher 1.1.3 及更早版本会忽略它，因此它们的 `build` 和 `doctor` 照常工作。

## 检查安装包

`doctor --apk` 把 APK 或 App Bundle 中每个架构的引擎与该架构的引擎发布逐一比对：

```bash
dart run flutter_patcher doctor --apk <app>   # build 输出中 "app" 字段的路径
```

对含两种架构的包，检查项 `apk_engine` 通过时显示 `The APK or app bundle arm64 and armeabi-v7a engine hashes match the selected engine manifests`；只含一种架构的包则只列出那一种。

要查看包里含哪些架构和宿主策略，列出它的内容即可，例如 `unzip -l <app> | grep -E "libflutter.so|host-trust"`。App Bundle 中同样的文件位于 `base/` 下。

## 在 64 位手机上测试 32 位版本

能运行 32 位 App 的 64 位手机就能运行 `armeabi-v7a` 宿主，测试它不需要专门找一台 32 位手机：

1. 构建含 `armeabi-v7a` 的包，例如两种架构都含：

   ```bash
   dart run flutter_patcher build android --target-platform android-arm64,android-arm
   ```

2. 以 32 位 App 安装。手机上已装有这个 App 时，先卸载：

   ```bash
   adb uninstall <application id>
   adb install --abi armeabi-v7a <app>
   ```

3. 确认它以 32 位运行：`adb shell dumpsys package <application id> | grep primaryCpuAbi` 输出 `primaryCpuAbi=armeabi-v7a`，`FlutterPatcher.deviceAbi` 返回 `armeabi-v7a`。
4. 修改代码，运行 `patch android` 和 `serve`，再开关 App 两次，同[快速上手](getting-started-zh.md#第-4-步在手机上运行补丁)。`serve` 打印 `A device downloaded 7-armeabi-v7a.fptc`（构建号以你的为准）。

要重新测试 64 位宿主，卸载 App 后不加 `--abi` 安装。

### 已验证的范围

在一台 64 位手机（骁龙 662，Android 14）上，App 以 32 位进程运行，补丁文件开启签名：

| 场景 | 结果 |
|---|---|
| 含两种 ABI 的包，用 `adb install --abi armeabi-v7a` 安装 | 设备下载 `armeabi-v7a` 的文件，冷启动后运行 |
| 修改代码和资源的字节码补丁：await、Stream、异常、mixin、闭包、超过 31 位的整数 | 正常运行，结果与 64 位一致 |
| 在第一个补丁之上再打字节码补丁，使用宿主已有的纯 Dart 包 | 正常运行 |
| 在 `runApp` 之前抛异常的字节码补丁 | [崩溃保护](crash-protection-zh.md)在当次启动丢弃它，下次启动运行安装包自带的版本 |
| 撤回（`patch android --withdraw`，每个 ABI 一个文件） | 下次启动运行安装包自带的版本 |
| 修改代码和资源的 SO 补丁 | 正常运行 |
| 只含 `armeabi-v7a` 的包，不加 `--abi` 安装，并打补丁 | 以 32 位安装；补丁（单 ABI 输出）正常运行 |

## 限制

- **x86 和 x86_64** 的设备与模拟器不支持，因为没有它们的引擎。请使用 ARM 手机，或 `arm64` 的模拟器镜像。
- **Android 9（API 28）** 或更新版本才能使用补丁，两种架构都一样。在 Android 7 和 8 上，App 按原安装包运行。
- **iOS** 不受影响：iOS 宿主固定是 `ios-arm64`。
- **Windows** 可能有一段时间需要借助 Linux 或 macOS 处理 `armeabi-v7a` 宿主，见[引擎与电脑](#引擎与电脑)。

## 升级须知

- 只为 `arm64-v8a` 构建的宿主不受影响：不加 `--target-platform` 的构建，生成的安装包、基线和文件名都和以前一样。
- 含 `armeabi-v7a` 的宿主，请用这个版本或更新的版本构建和打补丁。flutter_patcher 1.1.3 及更早版本读不了含多个架构的宿主的基线，所以要在每台运行 `patch` 的电脑和每个 CI 任务中固定版本。
- [`deviceAbi`](api-reference-zh.md#deviceabi) 现在返回 App 进程的架构，而不是手机偏好的架构。按 `deviceAbi` 选文件的服务端代码，对 64 位手机上的 32 位 App 会得到 `armeabi-v7a`，这正是那个 App 需要的文件。ARM 手机上的 64 位 App 不受影响。
- 完整的变更见[更新日志](../CHANGELOG-zh.md)。

## 相关

- CLI 参考中的 [`build`](cli-zh.md#build) 和 [`patch`](cli-zh.md#patch)：所有选项和输出。
- [补丁文件](cli-zh.md#补丁文件)：各架构的文件名。
- [工作原理](architecture-zh.md#宿主能接收补丁的安装包)：宿主是什么。
