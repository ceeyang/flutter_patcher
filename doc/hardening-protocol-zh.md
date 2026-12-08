# FPTC 开放加固协议 v2

> 本文是规范性文档,面向实现者与安全评审者。关键词 **必须**/**不得**(MUST/MUST NOT)、**应当**/**不应**(SHOULD/SHOULD NOT)、**可以**(MAY)按 RFC 2119 解释。
>
> 状态:草案。本文描述的 L0 层是对现有 FPTC v1(见 [architecture-zh.md](architecture-zh.md#安全模型))的向后兼容扩展;L1–L3 层为可选。

---

## 0. 这份协议回答的问题,以及它拒绝回答的问题

问题:**能否设计一套完全公开的加固协议,使得攻击者即使掌握全部算法细节,也无法破解?**

答案必须拆成两半,因为两半的结论是相反的:

| 命题 | 结论 | 依据 |
|---|---|---|
| 攻击者掌握全部算法,仍**无法伪造、篡改、回滚、冻结或定向投递补丁** | **可以做到,且可证明** | 本文 L0 层。安全性仅依赖离线私钥与公开可审计的日志 |
| 攻击者掌握全部算法,仍**无法逆向或破解自己设备上的 App** | **理论上不可能** | Barak 等人,CRYPTO 2001:通用虚拟黑盒(VBB)混淆不存在 |

第二条不是工程未达成,而是数学上已关闭。Barak 等人的不可能性结果同时覆盖了三条常见的逃生路径:**允许混淆器运行超多项式时间、只要求近似保持功能、把计算模型限制到 TC⁰ 这样的浅层电路** —— 全部不成立。

更关键的是,**即使存在完美混淆也救不了客户端**。混淆保护的是密钥比特,不是能力:持有 `O(P)` 的攻击者就持有 `P` 的预言机。若 `P` 内嵌签名密钥并按需签名,攻击者就能永久地、在任意机器上按需签名。这叫**代码搬运(code lifting)**,与混淆强度无关。

因此本协议的全部设计压力集中在一句话上:

> **不要试图让代码不可读。要让读懂代码、甚至完全控制客户端,也拿不到任何有价值、可转移的东西。**

这正是 Kerckhoffs 原则(1883)和 Saltzer–Schroeder「开放设计」原则(1975)的本义:秘密应当只存在于少量、易更换的条目(密钥)中,而不在机制里。公开设计不会让你损失任何你本来真正拥有的东西 —— 它只是暴露出你原本并没有一个符合 Kerckhoffs 的秘密。

### 0.1 为什么不走白盒密码 / 商业加固那条路

公开战绩不支持那条路。WhibOx 竞赛四届(2017/2019/2021/2024)共 **265 份提交,零存活**:

| 届 | 目标 | 提交数 | 结果 |
|---|---|---|---|
| 2017 | AES | 94 | 全破,最强存活 28 天 |
| 2019 | AES | 27 | 3 份赛中未破,公开后 51 天全破 |
| 2021 | ECDSA P-256 | 97 | 全破,无一存活超过 2 天 |
| 2024 | ECDSA P-256 | 47 | 全破,最强存活约 5 天 |

其中最具说明力的一次:Ledger Donjon 用一个**完全通用、不读源码也不读二进制**的工具(在编译产物任意位置随机注入故障 + 对正确/错误签名对做差分故障分析),在数分钟内破掉 2021 年 97 份中的 84 份。截至本文撰写时,**不存在任何已公开且未被攻破的标准对称密码白盒实现,也从未公开过任何非对称白盒设计**。

另一个值得注意的结构性事实:最强的设计者同时是最强的攻击者(2024 年第一名设计队同时是第二名攻击队,德国 BSI 的队伍以「kerckhoffs」为名拿下攻击第一)。这说明该领域的安全性来自私藏的攻击知识,而不来自任何可归约的证明。

同时,混淆的剩余保护期正在塌缩:arXiv:2612.05213(2026-12-03)用前沿模型驱动 Ghidra / Binary Ninja,对经 Tigress 18 种混淆选项处理的二进制实现了**最高 91.7% 的功能等价重建**;唯一还有实质作用的虚拟化混淆也只把成功率压到 78.8%。

结论:把 L3(混淆/RASP)当作控制措施是错误的归类。本协议把它归为**有半衰期、须度量的延缓手段**,并要求实现者显式声明其半衰期。

---

## 1. 威胁模型

### 1.1 攻击者能力

| 编号 | 攻击者 | 能力 |
|---|---|---|
| **A1** | 网络 / CDN | 完全控制传输、DNS、对象存储;能取得受信 CA 签发的有效 TLS 证书;能任意丢弃、延迟、重放、替换响应 |
| **A2** | 分发服务端被控 | 取得全部**在线**密钥与服务器状态 |
| **A3** | 签名密钥泄露 | 取得补丁签名私钥(但未取得离线根密钥阈值) |
| **A4** | 构建环节被控 | 控制构建机,或恶意维护者,可在签名**之前**植入代码 |
| **A5** | 设备持有者(MATE) | 对自己设备有完整读写、root、调试、Frida、内存转储能力 |
| **A6** | 定向攻击者 | 希望只向某一台特定设备投递恶意补丁而不被任何人发现 |

### 1.2 必须先承认的前提

**传输层安全不可依赖。** Flutter/Dart 静态链接自带的 BoringSSL,不使用系统信任库,因此系统级证书固定配置对其无效。攻击者的标准做法是定位 `ssl_crypto_x509_session_verify_cert_chain`(BoringSSL `ssl/ssl_x509.cc`,返回布尔)并强制其返回真;`reFlutter` 已将该步骤产品化,通过引擎快照哈希表自动匹配并每周更新。

因此:**本协议的任何安全属性都不得依赖 TLS**。TLS 仅用于隐私与可用性。现有 FPTC v1 已正确地把 CDN、存储与传输移出信任域,本协议继承该前提。

**客户端藏不住任何秘密。** Dart AOT 快照的数据段中**字符串字面量以明文完整保留**;`--obfuscate` 只做标识符改名,不触碰字符串,也不加密 `assets/`。`strings libapp.so` 即可取出 API key、URL、JWT,MobSF 等主流扫描器已内置 Dart 字符串提取。`blutter`、`aotopsy`/`unflutter`、`Jadart` 等工具可恢复类层次、字段偏移、Object Pool 与伪代码。把密钥挪进 FFI 原生代码只是搬家:原生逆向是更成熟的学科,嵌入的密钥照样可提取,FFI 边界照样可 hook。

因此:**不得在 App 内放置任何对称密钥、API 密钥或共享秘密**,无论是否混淆、是否加密、是否放在原生侧。

---

## 2. 安全目标与可达性

| 目标 | 可达性 | 由哪一层保证 |
|---|---|---|
| 补丁不可被伪造或篡改(A1/A2) | ✅ 可证明 | L0 阈值签名 |
| 补丁不可被回滚到旧版本(A1/A2) | ✅ 可证明 | L0 单调序号 + 签名下限 |
| 不可把设备无限期冻结在旧补丁上(A1/A2) | ✅ 可检测 | L0 新鲜度角色(检测,非阻止) |
| 签名密钥泄露后不可**静默**投递(A3/A6) | ✅ 可证明 | L0 透明日志包含性证明 |
| 签名密钥泄露后可轮换恢复(A3) | ✅ 可达 | L0 离线根角色 |
| 构建产物与公开源码一致(A4) | ✅ 可验证 | L0 可复现构建 + 独立重建者 |
| 日志运营方不可对不同设备展示不同视图(A2+A3) | ✅ 可达 | L0 k-of-n 见证者联署 |
| 破解客户端后拿不到可转移凭证(A5) | ✅ 可达 | L1 硬件绑定密钥 |
| 篡改客户端不产生收益(A5) | ✅ 可达 | L2 服务端权威 |
| 阻止服务不可用 / 审查(A1) | ❌ **不可达** | 无。TUF 规范 §1.5.2 明确承认 DoS 永远可能 |
| 客户端代码不可被逆向(A5) | ❌ **不可达** | 无。见 §0 |
| 设备持有者不可在自己设备上破解(A5) | ❌ **不可达** | 无。见 §0 |

---

## 3. 协议总览

四层,每层解决一类不同的问题,**互不替代**:

```
L3  延缓层        混淆 / RASP / 多样化        不可证明,有半衰期,须度量
L2  权威层        服务端判定与权限            篡改客户端不产生收益
L1  证明层        硬件信任根 + 远程证明        破解不产生可转移凭证
L0  分发层        阈值签名 + 透明日志          可证明:不可伪造/回滚/静默投递
──────────────────────────────────────────────
平台              APK v2/v3 签名、iOS 代码签名   信任锚的完整性来源
```

L0 是**必需**层,也是本协议的核心。L1–L3 按应用的风险画像选用。

### 3.1 信任锚从哪来

L0 的全部安全性归约到烧进发布包的信任锚(Android: `assets/flutter_patcher/host-trust.json`;iOS: Info.plist)。该文件自身的完整性由**平台代码签名**保证:Android APK Signature Scheme v2/v3 覆盖除签名块外的全部字节;iOS 侧由 AMFI/CoreTrust 在 `exec` 时验证,未经 Apple 根链签名的代码不执行。

⚠️ **使用 Play App Signing 时的缺口**:交付给用户的 APK 由 Google 持有的 app signing key 重新签名,开发者持有的只是 upload key。因此「这些确切字节出自开发者」**无法再从 APK 签名本身证明**。需要该证明的项目**应当**同时启用 Android Code Transparency(开发者独有的 JWS,覆盖全部 DEX 与 `lib/*.so` 的 SHA-256),并把这些摘要一并写入 L0 透明日志。注意其硬限制:只覆盖 DEX 与 `lib/`,**不覆盖资源、assets 与 AndroidManifest**,且**操作系统不在安装时校验它**,验证是带外的。

---

## 4. L0:分发完整性协议(规范性)

### 4.1 角色与密钥

FPTC v1 把全部职责压在单一「补丁密钥」上。这导致两个无法在 v1 内修复的缺陷:密钥泄露即终局(文档已明确「已发布宿主的密钥不可替换」),且不存在新鲜度证明。v2 拆分为三个角色:

| 角色 | 签什么 | 密钥存放 | 阈值 |
|---|---|---|---|
| **root** | 其余角色的公钥集合与阈值 | **必须离线**(硬件令牌 / 离线介质) | **应当** ≥ 2 |
| **patch** | 补丁内容(FPTC 文件) | **应当**离线或 HSM/KMS | **应当** ≥ 2,最低 1 |
| **timestamp** | 短有效期的新鲜度声明 | 在线(自动续签) | 1 |

关键性质(源自 TUF 的密钥泄露分析):**仅泄露在线密钥(timestamp)只能换来冻结与元数据不一致,永远换不来新代码。投递新代码必须取得 patch 角色的阈值,或 root。**

root 与 patch **不得**使用同一密钥。timestamp 密钥**不得**具备 patch 角色权限。

### 4.2 信任锚格式(host-trust schema 3)

```json
{
  "schema": "3",
  "application_id": "com.example.app",
  "channel": "stable", "flavor": "prod",
  "version_code": "7", "abi": "arm64-v8a", "strategy": "bytecode",
  "root": {
    "version": 1,
    "threshold": 2,
    "keys": ["ed25519:BASE64", "ed25519:BASE64", "ed25519:BASE64"],
    "expires": "2029-01-01T00:00:00Z"
  },
  "log": {
    "origin": "patches.example.com/fptc",
    "keys": ["ed25519:BASE64"],
    "witnesses": ["ed25519:BASE64", "ed25519:BASE64", "ed25519:BASE64"],
    "witness_quorum": 2
  },
  "freshness": { "max_stale_seconds": 604800 }
}
```

- schema 2 的 `fptc_key` 字段被 `root` 取代。设备**必须**同时支持 schema 2 与 3,以免已发布宿主失效。
- `witness_quorum` 为 0 表示不要求见证者联署;此时**必须**在文档中说明日志运营方仍是被信任的第三方(见 §4.5)。
- `build` **不得**在未配置 `root` 的情况下产出发布模式宿主,除非显式传入 `--accept-unsigned-patches`,且该标志**必须**在构建输出中以错误级别持续告警。

> **这是对现状最高价值的单项改动。** 当前 `init` 默认 **signing off**([init_command.dart:78](../lib/src/cli/init_command.dart#L78)),仅在输出中提示发布前记得改开关。Shorebird 在 2025 年 10 月前的默认行为与此相同,后果是绝大多数线上 release 没有签名密钥,任何能冒充 CDN 的人都能向设备推送任意 Dart 代码;其修复方式正是把签名变为默认。**「安全依赖用户记得改一个开关」在工程上等于「默认不安全」。**

### 4.3 元数据文档

两份独立文档,均为 **RFC 8785 JCS 规范化 JSON**,签名为分离式。使用 JCS 是为了让签名在不同实现间确定可复现。

**root.json** —— 仅在轮换时变更:

```json
{
  "_type": "root", "version": 3, "expires": "2028-06-01T00:00:00Z",
  "threshold": 2,
  "keys": { "<keyid>": "ed25519:BASE64" },
  "roles": {
    "root":      { "keyids": ["..."], "threshold": 2 },
    "patch":     { "keyids": ["..."], "threshold": 2 },
    "timestamp": { "keyids": ["..."], "threshold": 1 }
  }
}
```

root 更新**必须**同时携带**旧版本(N)根密钥的阈值签名与新版本(N+1)根密钥的阈值签名**。版本号**必须**恰好递增 1 —— 这同时阻止了跳版攻击与密钥替换。

**timestamp.json** —— 短有效期,在线自动续签:

```json
{
  "_type": "timestamp", "version": 9124,
  "expires": "2026-12-08T00:00:00Z",
  "min_seq": 1764000000,
  "target": {
    "file_name": "7-arm64-v8a.fptc",
    "seq": 1765209600,
    "sha256": "HEX", "len": 184320
  }
}
```

- `expires` **应当**不超过 24 小时。这是冻结攻击的检测窗口。
- `min_seq` 是回滚下限。它使设备**无需依赖本地状态**即可拒绝旧补丁 —— 这一点很重要,因为清除应用数据会重置本地水位。
- `target` 为 `null` 表示该宿主当前**没有已发布补丁**。这与「撤回」语义不同:撤回是一份空载荷的已签名 FPTC 文件,指示设备移除补丁;`null` 只表示无发布。

### 4.4 FPTC v2 文件格式

v1 文件头为固定 82 字节 + 64 字节签名([seal.dart:72](../lib/src/cli/publish/seal.dart#L72))。v2 在载荷前插入可变长的已签名元数据块,并支持多签名:

```
偏移  长度   字段
0     4     magic = "FPTC"
4     2     version = 2
6     2     header_len(本固定头长度,= 96)
8     32    host fingerprint
40    4     seq (u32)
44    8     payload_len (u64)
52    32    payload_sha256
84    4     meta_len (u32)
88    4     sig_count (u32)
92    4     保留,必须为 0
96    meta_len          meta:JCS 规范化 JSON(见下)
…     sig_count × 72    每项 = keyid[8] || ed25519_sig[64]
…     payload_len       载荷
```

签名覆盖范围**必须**为 `固定头(0..96) || meta`。载荷不直接签名,其完整性由头中的 `payload_sha256` 承载 —— 这允许设备在下载完整载荷**之前**就验证签名与元数据,从而不必为了校验而先落盘 320 MiB。

> Shorebird 的实践印证了规范化校验时机的必要性:其早期版本在部分 Flutter 构建上以 `install_only` 模式**静默跳过校验**,直到后续 CLI 才拒绝在这些版本上发布。**校验时机属于协议的一部分,必须被规范化,不能留给实现决定。**

`meta` 字段:

```json
{
  "schema": 2,
  "fingerprint": "HEX", "seq": 1765209600,
  "payload_sha256": "HEX", "payload_len": 184320,
  "manifest_sha256": "HEX",
  "expires": "2027-01-01T00:00:00Z",
  "source": { "repo": "https://github.com/owner/repo", "rev": "GIT-SHA" },
  "build": { "flutter": "3.48.2", "tool": "flutter_patcher 2.0.0" },
  "log": {
    "origin": "patches.example.com/fptc",
    "leaf_index": 4471, "tree_size": 4472,
    "inclusion_proof": ["HEX", "HEX"],
    "checkpoint": "BASE64(signed-note)"
  }
}
```

Ed25519 的确定性签名性质(同一草案 + 序号 + 密钥产出同样字节)**必须**保留,它是 §4.6 可复现构建与日志条目可独立重算的前提。

### 4.5 透明日志

**要解决的问题:**阈值签名挡不住 A3+A6 —— 私钥一旦泄露,攻击者可以只向一台受害设备投递一份恶意补丁,受害者无法举证,你也无从发现。

**机制:**每一份发布的补丁,其记录追加进一棵只增 Merkle 树;补丁文件内携带**包含性证明 + 已签名检查点**;设备离线验证该证明,并**拒绝任何不带有效包含性证明的补丁**。

效果正是 Google Pixel Binary Transparency 给出的那句论证:因为**发布与签名解耦**,日志「把门槛提高到了密钥泄露之上」—— 即使签名密钥泄露、或有法庭命令要求签署一份恶意镜像,该镜像也必须被公开发布出来。

规范要求:

- 叶子与内部节点哈希**必须**采用 RFC 9162 §2.1.1 的域分隔:叶子以 `0x00` 前缀,内部节点以 `0x01` 前缀。省略域分隔会引入对树的第二原像攻击。
- 叶子内容**必须**为 `SHA256(0x00 || JCS(record))`,其中 `record` 为 §4.4 `meta` 去掉 `log` 字段后的全部内容。这使任何人都能从公开源码重算叶子。
- 检查点格式**应当**采用 `c2sp.org/tlog-checkpoint` 与 `c2sp.org/signed-note`;日志服务**应当**以 `c2sp.org/tlog-tiles` 形式提供(内容寻址、不可变、可被 CDN 缓存,无需可查询数据库)。沿用既有规范而非自创格式,是为了能直接复用 Tessera 等实现与现成的监控者生态。
- 设备**必须**校验检查点签名出自 `host-trust.log.keys`,并**必须**从**已验证的检查点**中取树根与树大小,**不得**采用证明结构里未经验证的字段。
- 若 `witness_quorum > 0`,设备**必须**校验达到法定数量的独立见证者联署(`c2sp.org/tlog-cosignature`;后量子场景选用 ML-DSA-44,类型 `0x06`)。

⚠️ **只有日志而没有见证者,等于你仍然必须信任日志运营方。** RFC 9162 §1 明确承认分叉视图(split view)是已知局限,并把补救手段置于规范范围之外:一个能对不同客户端展示不同树的日志,可以专门对你撒谎。把只增性转化为**不可分叉性**的唯一手段是独立见证者联署(或 gossip)。Sigsum 的威胁模型是这一思路最激进的表述:即使攻击者同时控制**签名者的密钥与基础设施、日志的密钥与基础设施、以及少于阈值数量的见证者**,安全性依然成立。

⚠️ 不要照抄 Rekor:截至其 v2 GA(2025-10-10),官方客户端文档 `rekor-tiles/CLIENTS.md` 明确说明**检查点在上线时尚未被见证**,等待公共见证者网络建立。有厂商博客称其已有多见证者法定数 —— 与官方文档矛盾,以官方文档为准。

**设备端能力的诚实边界:**设备自身**无法**检测分叉视图。设备端校验的真正作用是**迫使攻击者产出一条会被记入日志的条目**,而该条目会被独立监控者看到。检测由监控者完成,不由设备完成。因此项目**应当**运行(或委托运行)至少一个独立监控者,并公布其告警渠道。

### 4.6 可复现构建

透明日志证明「发布过什么」,阈值签名证明「谁签的」,**两者都不能证明「字节确实来自公开的那份源码」**。闭合这一缺口的唯一手段是可复现构建 + 独立重建者。

- `patch` 的输出**必须**在给定(源码修订、锁定的 Flutter SDK 版本、锁定的工具版本)时逐字节可复现。
- 项目**必须**公布重建配方,使第三方能重算 §4.5 的叶子哈希并与日志比对。
- Android 侧的具体陷阱(本项目构建 APK,直接相关):
  - `apksigner` 会**重写每个未压缩条目的对齐填充扩展字段**,用自己的 `0xd935` 扩展替换 AGP 的零字节填充,使每个未压缩条目偏移 4 字节,导致 `CHUNKED_SHA512` 摘要不匹配 —— 即使签名前的 APK 逐字节相同。**必须**使用 `apksigner sign --alignment-preserved`,且 `assemble` 之后**不得**再次运行 `zipalign`。
  - Android SDK build-tools **31.0.0 与 32.0.0** 的 `zipalign` 产出错误填充,**不得**使用。
  - 其他不确定性来源:ZIP 条目顺序、`resources.arsc`、`baseline.profm`、Windows/Linux 换行差异。

**诚实边界:**可复现构建证明二进制对应**那份源码**,不证明源码是好的;也不防御一个本身可复现地恶意的工具链;并且**在没有任何独立重建者时,它什么都不保证**。

### 4.7 设备更新周期(规范流程)

设备在每个更新周期开始时**必须**记录一个**固定起始时间**,该周期内所有有效期判断都对照该固定时间 —— 这阻止攻击者通过拉长单个周期来绕过有效期检查。

1. 若存在新的 `root.json`:校验新旧两组根密钥的阈值签名,且版本恰好递增 1。否则**必须**丢弃并继续使用已有 root。
2. 拉取 `timestamp.json`。校验 timestamp 角色签名;`expires` **必须**晚于固定起始时间;`version` **必须**严格递增。
3. 若 `target` 为 `null`:本周期无补丁可装,结束。
4. 下载 `target.file_name`,**按 `target.len` 设定字节上限**(防无尽数据攻击)。
5. 校验 FPTC 固定头 + `meta` 上的 patch 角色阈值签名。
6. 校验日志包含性证明与检查点(及见证者法定数,若启用)。检查点时间戳**必须**不早于 `now - max_stale_seconds`。
7. 校验 `meta.payload_sha256`、`meta.seq` 与 `payload_len` 等于 `timestamp.target` 中的对应值(**阻止混搭攻击**)。
8. 校验 `seq > max(本地已接受最高水位, timestamp.min_seq)`。
9. 校验载荷实际 SHA-256 与 `payload_sha256` 一致。
10. 校验 fingerprint 匹配本宿主;校验本地崩溃黑名单。
11. 全部通过后原子写入并提交。任一步失败则**不得**安装任何内容。

每次冷启动加载已安装补丁前的复校验,沿用 v1 行为。

**失败语义(必须明确,否则防御会变成自我拒绝服务):**当 `timestamp.json` 不可达或已过期,设备**不得**安装任何新补丁(对新安装 fail-closed),但**必须**继续运行已安装的补丁(对持续运行 fail-open)。设备**必须**通过 API 向应用暴露元数据陈旧状态,由应用决定是否降级功能。

> **冻结攻击的诚实定位:**有效期检查**检测**冻结,不**阻止**冻结。攻击者总能什么都不给 —— TUF 规范 §1.5.2 明确承认 DoS 永远可能。价值在于:设备不会把旧补丁当作「当前」,且陈旧状态可被观测,从而让你发现攻击。
>
> 另外,有效期检查依赖设备时钟,因此它防御的是**远程**冻结(A1/A2),**不防御设备持有者自己回拨时钟**(A5)。对 A5 而言有意义的是单调水位,而本地水位又会被清除数据重置 —— 这正是 `min_seq` 必须由服务端签名下发的原因。

### 4.8 密钥轮换与吊销

- patch 密钥泄露:用 root 阈值签发新的 `root.json`(patch 角色换用新 keyid),版本递增 1。**已发布宿主无需重新发版即可完成轮换** —— 这是 v2 相对 v1 的根本改进。
- root 密钥泄露但未达阈值:用剩余根密钥签发新 root,移除泄露的 keyid。
- root 达到阈值泄露:**无法在协议内恢复**,必须带外恢复(发版)。阈值**应当**选得足以让该情形极不可能。
- 快进攻击恢复:若 timestamp 密钥发生轮换,设备**必须**删除已缓存的 timestamp 元数据。否则攻击者可用泄露的在线密钥把版本号抬到极高,使轮换后的合法元数据显得过旧而被拒。

### 4.9 一个已存在的本地状态攻击面

当前的崩溃黑名单([blacklist.dart](../lib/src/blacklist.dart))在启动失败达阈值后将补丁拉黑。**能诱发崩溃的攻击者因此可以使一个修复安全漏洞的补丁被永久丢弃。** 建议:

- 拉黑事件**应当**上报服务端,使其可被观测。
- `meta` **可以**携带 `critical: true` 标记;对此类补丁,实现**应当**在拉黑后仍持续重试并上报,而非静默永久放弃。

---

## 5. L1:设备证明层(可选)

**定位必须精确:L1 不保护补丁完整性(那是 L0 的职责)。L1 解决的是「谁有资格领取补丁」与「请求是否来自一台未被篡改的真机」。**

- 证明链**必须**在服务端校验。Android 官方文档的理由值得直接引用:「不要在同一台设备上完成校验流程。若该设备的 Android 系统已被攻破,校验流程可能会信任不可信的东西。」
- **必须**校验链中**第一次出现**的证明扩展。后续出现的实例可能是攻击者延长证书链、为不可信密钥伪造证明的产物。
- **必须**逐张比对吊销列表(`https://android.googleapis.com/attestation/status`)。
- **必须**同时固定旧根(`SERIALNUMBER=f92009e853b6b045`)与自 **2026-02-01** 起开始签发的新根(`CN=Key Attestation CA1, O=Google LLC`,ECDSA P-384)。
- **应当**使用官方校验库 `github.com/android/keyattestation`,而非自写校验器。AOSP 明确建议迁离自写校验器,因其「常常遗漏」边界情形,尤其是有效期处理。
- 挑战值(`attestationChallenge`)**应当**不少于 16 字节;EAT 的 `eat_nonce` **应当**不少于 64 比特熵。
- **必须**对每个会话要求**持有性证明**(用被证明的密钥对服务端随机数签名)。

> **为什么最后一条不可省略。** Quarkslab(2026-08)没有破解任何密码学或硬件:在一台 root 过的手机上用 Frida 替换密钥生成调用,把服务端的挑战**转发给另一台干净设备**,再把那台设备的真实证明链交回 —— 后端接受了。原因仅仅是后端未校验 `attestationApplicationId`。作者的结论应当刻在每个实现者脑子里:**「硬件保证的强度,不会超过消费它的那个协议。」**
>
> 但同时注意一个反向陷阱:`attestationApplicationId` 本身是**软件强制**字段,它反映的是「平台所相信的」,而非 TEE 所保证的。它是 Android 密钥证明中**最被过度信任的字段**。它能挡住上述中继,但不能独立承担应用身份的全部重量。

- 请求绑定**应当**使用 DPoP(RFC 9449,强制服务端 nonce 与 `ath`)或带硬件密钥的 mTLS(RFC 8705)。**不得**使用 Token Binding(RFC 8471/8472/8473 已实质废弃,并已从 WebAuthn L3 移除)。其教训值得记取:**在应用层绑定,不要在传输层绑定。**
- Play Integrity API **可以**作为**一个**信号使用,但它是专有服务、非公开规范,**不得**作为协议安全性的基础。Google 自己的告诫同样明确:不要作为唯一的反滥用手段;不要缓存裁决;返回**一组分级响应而非二元放行/拒绝**,因为一组响应更难被复制。

### 5.1 硬件信任根的边界

理论站在这一侧:Goyal 等人(TCC 2010)证明了**无状态防篡改硬件令牌足以对所有多项式时间函数实现 VBB 混淆**,这是「硬件信任根是唯一出路」的形式化表述。

但边界同样要写明:

- TEE 是大型软件,会出问题。Shakevsky 等人(USENIX Security 2022)在约 **1 亿台** Galaxy 设备上发现:普通世界的客户端被允许为密钥封装的 AES-GCM 指定 IV,IV 重用导致硬件保护的密钥材料可被恢复,并可用降级攻击扩展到更多机型;后果包括 FIDO2/WebAuthn 绕过与密钥证明误用。该文作者的结论本身就是一个 Kerckhoffs 论证:关键密码学设计应采用**开放、经过验证的标准**,而非专有封闭设计。
- 硬件证明根终究是**硅片里的一把密钥**。TEE.fail(2025 披露)用**不足 1000 美元**的 DDR5 内存总线插入器,从生产系统中提取了 PCK 并伪造了任意 SGX/TDX 证明。Intel 与 AMD 的回应恰好是这条边界的诚实表述:**物理插入攻击不在其威胁模型内**。而这正是 MATE 攻击者所处的位置。

---

## 6. L2:服务端权威层

**原则:任何有价值的判定都在服务端做。**

- 验收标准(取自 OWASP M7 指引,建议作为本项目的验收用例):**一个被篡改或未通过证明的客户端,必须由后端限制或拒绝,且独立于任何应用内检查。**
- **不得**接受客户端提交的布尔裁决。后端必须接收**完整性证据**本身,在服务端校验,**校验其与本次请求的绑定**(nonce / requestHash / `ath`),再从已验证结果导出策略。
- 离线场景:把离线授权视为**租约**,重连时在服务端复核;需要硬回滚抵抗时使用 AVB 风格的单调计数器(其机制是把已见索引存入防篡改存储,并拒绝索引更低的镜像)。

> **反模式实证。** Ostorlab 对 5 个生产银行 App、4 款商业加固产品的实测中,某个 App 的**八个强制执行点全部比对同一个方法的返回值** —— hook 掉那一个方法即全线失效,随机 nonce 也无济于事,因为回传值由攻击者控制。另有七个 iOS 保护相关二进制**没有一个校验自己的代码签名**。还有一个 App 正确检测到 root,然后照常继续运行。
>
> 他们的结论值得作为本层的格言:**「检测是输入,不是控制。」** 应当统计「裁决抵达行为」的位置数量,避免单一可变裁决点。

---

## 7. L3:延缓层(非规范)

本层**不提供可证明的保证**。实现者**必须**以「有半衰期的延缓手段」对待,并**应当**显式声明与度量该半衰期。

可做的:

- `--obfuscate --split-debug-info`。**明确其不覆盖范围**:字符串字面量、`assets/`、枚举名均不处理。符号映射文件**必须**保密(它同时是崩溃符号化所必需的)。
- 高价值逻辑移入 FFI 原生代码:可废掉 Flutter 专用工具链,提高成本。**但它不是秘密存储方案。**
- RASP 作为**上报信号**而非本地控制;设置多个相互独立的强制执行点。
- 按构建多样化 + 可更新性(renewability),把「一次破解」变成**不断折旧的资产**。这是商业厂商真正在卖的东西 —— 2016 年 WhibOx 厂商座谈会上没有任何厂商给出过「破解耗时」数字,也不存在任何认证体系;Irdeto 实际的产品主张就是「安全必须被持续更新」。
- 唯一仍有实质作用的混淆变换是**虚拟化**(把前沿模型的重建成功率从 91.7% 压到 78.8%)。

不可做的:

- **不得**把 L3 当作 L0–L2 的替代。OWASP MASVS-RESILIENCE 的措辞直接可引:反篡改与混淆技术**「不得用于替代正确的安全架构」**;安全必须依赖可验证的设计、强密码学与服务端校验。值得注意的是该标准把「未实施混淆」列为缺陷(MASWE-0059),但**不把「已实施混淆」当作一项控制**,并明确写了「韧性不是一个二元命题」。
- **不得**声称任何形式的「无法破解」。

度量指标(建议纳入发布检查单):可用破解的市场价格、攻击者单次破解的时间/算力成本、公开竞赛中的存活天数、以及**从发现到完成吊销的时间**。CheckMATE '24 的研究给出了这类指标有意义的最强独立证据:在 11 款竞技射击游戏上,**反作弊强度与破解它的作弊器市场价格存在强相关** —— 更强的 MATE 防护确实会转化为攻击者成本。

---

## 8. 本协议不保护什么

这一节是协议的一部分,不是免责声明。开源加固方案最需要它。

1. **不保护客户端代码不被逆向。** 见 §0。任何相反的声明都是错的。
2. **不保护设备持有者无法在自己设备上破解应用。** A5 拥有执行基底;本协议的目标是让他这么做没有收益,而不是让他做不到。
3. **不防御拒绝服务与审查。** 攻击者总能什么都不给。
4. **不防御恶意但真实的发布。** 透明日志证明「发布过」,不证明「是好的」;Sigstore 的表述最直接:一个有效签名并不表明签名者本应认证、本应签署,或该产物是安全的。闭合这一缺口需要可复现构建加人工评审。
5. **没有独立重建者时,可复现构建不保证任何东西;没有见证者时,透明日志的运营方仍是被信任的第三方。**
6. **不防御 root 阈值泄露。** 需带外恢复。
7. **证明是快照。** 证明反映测量时刻的状态;证明与被授权动作之间永远存在 TOCTOU 窗口。
8. **不防御合法付费用户提取已交付的内容。**

### 8.1 一条与安全无关但会先决定架构的约束

Google Play 的「设备和网络滥用」政策把「从 Google Play 以外的来源下载可执行代码,例如 dex 文件或原生代码」列为常见违规。例外是**在虚拟机或解释器中运行、仅能间接访问 Android API 的代码**(政策举例为 webview 或浏览器中的 JavaScript)。

本项目的 `so` 策略在 Android 上以新的 `.so` 替换 Dart 机器码 —— **这正落在该政策所禁止的范围内**;`bytecode` 策略(解释执行)在性质上更接近政策的例外情形。

Apple 侧的现行审核规则是 **2.5.2**:下载的代码不得引入或变更功能;新功能必须通过送审的新构建发布。两家商店的限制**性质不同**:Apple 限制「下载的代码可以改变什么」,Google 问的是「被加载的代码是否可能违反政策」。

这不是安全属性,但它会先决定架构。**应当**在文档中如实告知使用者两种策略在商店政策上的风险差异。

---

## 9. 对本仓库的迁移路径

按价值密度排序。每一项都可独立落地。

| 优先级 | 改动 | 对应缺口 |
|---|---|---|
| **P0** | `init` 默认开启签名;`build` 在无信任锚时拒绝产出发布宿主(除非显式危险标志) | 默认不安全(§4.2) |
| **P0** | host-trust schema 3:单密钥 → root 密钥集 + 阈值;patch 密钥可轮换 | 密钥泄露即终局(§4.1) |
| **P1** | 引入 `timestamp.json`、固定起始时间与 `min_seq` | 冻结攻击、清数据后回滚(§4.3/§4.7) |
| **P1** | FPTC v2 文件格式:载荷下载前即可校验签名;支持多签名 | 校验时机未规范化(§4.4) |
| **P2** | 透明日志 + 包含性证明;设备拒收无证明的补丁 | 密钥泄露后的静默定向投递(§4.5) |
| **P2** | 可复现 `patch` 输出 + 公布重建配方 | 字节与源码无绑定(§4.6) |
| **P3** | k-of-n 见证者联署 | 日志分叉视图(§4.5) |
| **P3** | 崩溃黑名单上报 + `critical` 标记 | 可诱导丢弃安全补丁(§4.9) |

### 9.1 必需的否定测试(验收标准)

实现**必须**包含针对以下每一项的否定测试。L0 的价值完全体现在这些测试上:

| 测试 | 期望 |
|---|---|
| 回放一份序号低于 `min_seq` 的、签名正确的补丁 | 拒绝 |
| 扣住 `timestamp.json`,只提供已过期的那一份 | 不安装新补丁;已装补丁继续运行;陈旧状态可被应用读取 |
| 混搭:合法的 timestamp + 另一序号的合法补丁文件 | 拒绝(§4.7 第 7 步) |
| 仅泄露 timestamp 密钥,尝试投递新代码 | 拒绝 |
| 泄露 patch 阈值密钥,但不写入透明日志 | 拒绝(启用日志时) |
| 签名有效但检查点时间戳过旧 | 拒绝 |
| root 版本跳号(N → N+2) | 拒绝 |
| root 更新仅有新密钥签名,缺旧密钥阈值签名 | 拒绝 |
| 声明的 `payload_len` 远小于实际流长度 | 在上限处中止下载 |
| 清除应用数据后回放旧补丁 | 拒绝(依靠 `min_seq`,不依靠本地水位) |
| 在设备上校验证明链(而非服务端) | 该实现方式本身即为不合规 |

---

## 10. 参考文献

**不可能性与理论边界**
- Barak, Goldreich, Impagliazzo, Rudich, Sahai, Vadhan, Yang. *On the (Im)possibility of Obfuscating Programs.* CRYPTO 2001;J. ACM 59(2), 2012. https://eprint.iacr.org/2001/069
- Goyal, Ishai, Sahai, Venkatesan, Wadia. *Founding Cryptography on Tamper-Proof Hardware Tokens.* TCC 2010. https://eprint.iacr.org/2010/153
- Delerablée, Lepoint, Paillier, Rivain. *White-Box Security Notions for Symmetric Encryption Schemes.* SAC 2013.

**白盒密码与混淆的实证**
- WhibOx 竞赛(2017/2019/2021/2024)。https://whibox.io/contests/
- Bos, Hubain, Michiels, Teuwen. *Differential Computation Analysis: Hiding Your White-Box Designs is Not Enough.* CHES 2016.
- Goubin, Rivain, Wang. *Defeating State-of-the-Art White-Box Countermeasures with Advanced Gray-Box Attacks.* TCHES 2020(3).
- Ledger Donjon,WhibOx 2021 通用故障攻击。https://www.ledger.com/blog/whitebox_ecdsa
- Schmidt 等. *From Binary to Source Code: Measuring LLMs Reverse Engineering Capabilities on Obfuscated Binaries.* arXiv:2612.05213(2026-12-03)

**分发协议与透明性**
- The Update Framework 规范 v1.0.37(2026-10-08)。https://theupdateframework.github.io/specification/latest/
- Uptane Standard 2.1.0(2023-06)。https://uptane.org/docs/latest/standard/uptane-standard
- RFC 9162,*Certificate Transparency Version 2.0*(2021-12,Experimental)
- RFC 9943,*An Architecture for Trustworthy and Transparent Digital Supply Chains*(SCITT,2026-06)
- RFC 9942,*COSE Receipts*(2026-06)
- C2SP:`tlog-checkpoint`、`signed-note`、`tlog-tiles`、`tlog-cosignature`、`tlog-witness` v1.1.0、`tlog-policy`。https://c2sp.org/
- Sigsum 设计文档。https://git.glasklar.is/sigsum/project/documentation
- Google Pixel Binary Transparency。https://developers.google.com/android/binary_transparency/pixel_tech_details
- RFC 8785,*JSON Canonicalization Scheme*

**证明与凭证绑定**
- RFC 9334,*RATS Architecture*(2023-01)
- RFC 9711,*Entity Attestation Token*(2025-04)
- RFC 9449,*DPoP*(2023-09);RFC 8705,*OAuth 2.0 mTLS*(2020-02)
- Android 密钥证明。https://developer.android.com/privacy-and-security/security-key-attestation
- Le Guevel(Quarkslab). *Bypassing Android Hardware Attestation from the Analyst's Chair.*(2026-08-11)https://blog.quarkslab.com/bypassing-android-hardware-attestation.html
- Shakevsky, Ronen, Wool. *Trust Dies in Darkness: Shedding Light on Samsung's TrustZone Keymaster Design.* USENIX Security 2022.
- TEE.fail(2025)。https://tee.fail/

**原则与标准**
- Kerckhoffs. *La cryptographie militaire.* 1883.
- Saltzer, Schroeder. *The Protection of Information in Computer Systems.* 1975(开放设计原则)
- OWASP MASVS-RESILIENCE。https://mas.owasp.org/MASVS/11-MASVS-RESILIENCE/
- CWE-656(依赖隐蔽性的安全)、CWE-602(客户端强制服务端安全)
- Collins, Poulopoulos, Muench, Chothia. *Anti-Cheat: Attacks and the Effectiveness of Client-Side Defences.* CheckMATE '24.
- Ostorlab. *Bypassing Mobile App Shielding: Where Detection Ends and Enforcement Fails.*

**Flutter/Dart 逆向现状**
- Phrack #71. *Reversing Dart AOT snapshots.* https://phrack.org/issues/71/reversing-dart-aot-snapshots_md.html
- reFlutter https://github.com/Impact-I/reFlutter · blutter https://github.com/worawit/blutter · aotopsy https://github.com/BroNils/aotopsy
- Shorebird 补丁签名文档。https://docs.shorebird.dev/code-push/guides/patch-signing/

**可复现构建**
- https://reproducible-builds.org/docs/definition/
- F-Droid 可复现构建(Android APK 具体陷阱)。https://f-droid.org/docs/Reproducible_Builds/
