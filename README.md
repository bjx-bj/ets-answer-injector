# EtsAnswerInjector

利用 [forcequitOS/worse_query](https://github.com/forcequitOS/worse_query) 的沙盒逃逸，越权进入 **E听说中学（`com.ets100.ets`）** 的容器，把试卷包里的**标准答案**写进它的**作答记录**，从数据层面「改答案」。

- 目标：`Payload/EtsStudent.app`，8.0.5 / build 1661（已解密包，`cryptid = 0`）
- 目标系统：iOS 26.0 – 26.7.2 / 27.2（worse_query 的有效区间）
- 本工程：SwiftUI app + Objective-C 原语，`xcodegen` + `xcodebuild` 出 `ipa`

---

## 1. 漏洞怎么用在这里

`worse_query` 不是内存破坏，是 **containermanagerd 的路径混淆**：

```
worse_query(target, group, flags, 0):
  <AppGroup>/Library/Caches  ← symlink(target)          // 1. 换掉自己组容器里的 Caches
  container_query(class = 7 appGroup, part = 3)          // 2. 问 containermanagerd 要自己组的 Caches
      → containermanagerd 解析 symlink，落到 target
  container_copy_sandbox_token(result)                   // 3. 拿到的 token 是 target 的
  sandbox_extension_consume(token)                       // 4. 本进程获得 target 子树访问权
  clean_symlink(group)                                   // 5. 收尾，extension 仍然有效
```

关键参数（`Sources/worse_query.m`）：

| 项 | 值 | 说明 |
|---|---|---|
| `container_query_set_class` | `7` | appGroup 类，落到 containermanagerd |
| `container_query_operation_set_part` | `3` | `Library/Caches` 这一 part |
| `container_query_operation_set_flags` | iOS 26.x：`0x0000000800000000`，旧版：`0x0000008000000000` | `alt_flags` 开关 |

**一次调用 = 一条以该路径为根的 sandbox extension**，句柄由本进程持有，`worse_query_release` 释放。
本工程把句柄按路径缓存在 `EscapeSession` 里，所以可以对「容器根 / Documents / 某个试卷目录」分别开权限。

拿到 extension 之后，E听说 的沙盒对我们就等于不存在了：

```
/var/mobile/Containers/Data/Application/<UUID>/Documents/common/zip/<name>.zip      试卷压缩包
/var/mobile/Containers/Data/Application/<UUID>/Documents/common/papers/<name>/      解压后的试卷包
/var/mobile/Containers/Data/Application/<UUID>/Documents/<MD5(uid)>/xml/*.xml       用户作答 XML
/var/mobile/Containers/Data/Application/<UUID>/Documents/<MD5(uid)>/record/*.wav    作答录音
/var/mobile/Containers/Data/Application/<UUID>/Documents/**/action_user.db          本地库（paperQuest 等）
```

这些路径来自对 `EtsStudent` 二进制里 `CacheConfig` / `PaperFileUtil` 的反汇编（`+[Sandbox docPath]` =
`NSSearchPathForDirectoriesInDomains(9,1,1)[0]`，`-[PaperFileUtil zipPath:]`/`unzipPath:` 拼出来的），
不是猜的。详见 `../evidence/sandbox_paths.md`。

---

## 2. 「改答案」到底改哪一层

E听说 的客观题在本地只存**用户作答**，分数由服务端评测后回写。所以能改的、且真的会影响上传内容的，是这三处：

| 层 | 位置 | 手法 | 影响 |
|---|---|---|---|
| ① 试卷包标准答案 | `Documents/common/papers/<模板或内容包>/` | `res.json` 给整卷结构，`content.json` 给题目：`collector.choose` 的 `xtlist[].answer` 就是正确选项，`collector.role/picture/read` 的 `std[]`/`value` 就是评分文本 | 本地比对/讲解显示为对 |
| ② 用户作答 XML | `Documents/<MD5(uid)>/xml/*.xml` | 把 `<answer>` 换成 ① 里的值 | **上传给服务端的就是改后的作答** |
| ③ 本地库 | `action_user.db` 的 `paperQuest` / `homeworkQuest` | `SET result=?, score=maxScore, isSync=0` | 触发重新同步 + 本地显示满分 |

`isSync` 是「待同步」标志：`0` 表示这条作答还没交给服务端。改完 ② / ③ 后打开 App 进一次试卷或交卷，
App 的 `-[PaperDB getNeedUploadXmlQuestRecord]` / `getNeedSyncAudioQuestRecord` 会把它捞出来上传。

> 服务端拿到什么，才决定最终分数。这也是本方案只做「把答案改成标准答案」而**不伪造响应**的原因：
> 改响应只能骗本地界面，改请求才能改结果。

---

## 3. 前置条件

1. **系统**：iOS 26.0 – 26.7.2 或 27.2（`container_query` 的 flags 只在区间内有效）。
2. **App Group**：本 app 的 entitlements 必须有 `com.apple.security.application-groups`，
   且 `group.com.ets.injector` 要在你的 App ID 上勾选、写进描述文件。
   - 免费个人号无法创建 App Group；
   - **TrollStore 安装未签名包可以直接带任意 entitlement**，这是最省事的路径；
   - 或者付费开发者证书 + 带 App Group 的 profile。
3. **目标 App 已安装并登录**，且**至少下载过一份试卷**（否则 `common/papers` 是空的）。
4. 编译机：macOS + Xcode + `brew install xcodegen ldid`。

---

## 4. 目录结构

```
injector/
├── project.yml                     XcodeGen 工程描述
├── Info.plist
├── EtsAnswerInjector.entitlements  ← App Group 在这里
├── build.sh                        出 ipa
└── Sources/
    ├── Bridging-Header.h
    ├── worse_query.h / .m          ← 沙盒逃逸（vendored, GPL-3.0）
    ├── pathleak.h / .m             ← inode 暴力枚举 + 根 fsid 变体
    ├── EscapeSession.swift         extension 句柄管理
    ├── TargetLocator.swift         找 com.ets100.ets 的容器
    ├── AnswerIndex.swift           解析试卷包，建「题号→标准答案」表
    ├── AnswerWriter.swift          改写作答 XML（带备份、支持 dry-run）
    ├── DBPatcher.swift             SQLite：result / score / isSync
    ├── InjectorEngine.swift        串流程
    ├── Log.swift / InjectorApp.swift / ContentView.swift
```

## 5. 构建

```bash
cd injector
./build.sh
# 产物: EtsAnswerInjector.ipa
```

安装：TrollStore 直接装；或 Sideloadly/AltStore 签名安装（前提是 profile 里带 App Group）。

## 6. 使用

App 里四个按钮，按顺序：

1. **定位容器** —— 先试 `/var/mobile/Containers/Data/Application` 整体列目录；
   不行就 `pathleak` 暴力枚举 inode（4 线程，默认上限 400 万），逐个 `worse_query` 拿权限，
   读 `.com.apple.mobile_container_manager.metadata.plist` 比对 `MCMMetadataIdentifier == com.ets100.ets`。
2. **扫描试卷** —— 解析 `Documents/common/papers/*` 里所有 `json` / `xml` / `paper.res`，
   抽「id 类键 + 答案类键」组合，打印样例。
3. **注入答案** —— 按 `<quest id="…">` 分块，把块内 `<…answer…>` 换成标准答案；先备份到
   `Documents/.injector_backup/<时间戳>/`。
4. **库改分** —— `UPDATE paperQuest/homeworkQuest SET result=?, score=maxScore, isSync=0`。

「演练模式」默认开着，只打印不落盘；确认扫描结果对得上再关掉。

## 7. 限制与注意

- **schema 已用真实包验证**：`papers/` 里模板包（`res.json`，`{{stN}}` 槽位 + 题型 + 分值）与内容包
  （`content.json`，四种 `structure_type`）的字段已核对，见 `../evidence/paper_package_schema.md`。
  仍可能有别的题型（如写作）用不同 collect 名，遇到未识别的 `structure_type` 会落到兜底白名单解析。
- **服务端可能重算**：`isSync` 只是客户端标志；如果服务端已经收过这条作答并归档，重传可能被忽略。
  改之前最好只动「还没交卷」的试卷。
- **改库是权宜**：`score` 会被下一次评测结果覆盖，真正的收益在 ② 层。
- **一次一条 extension**：`worse_query` 每次只处理一个路径，容器多了要循环；句柄记得释放（按钮 4）。
- **文件一致性**：App 正在跑的时候改 XML/库有概率写冲突，操作前先退到后台/杀掉 App 更稳。

## 8. 已验证 / 未验证

| 项 | 状态 |
|---|---|
| worse_query 机制、flags、class/part 常量 | 与上游源码一致（`Sources/worse_query.m`） |
| E听说 容器内路径与文件名 | 已由反汇编确认（见 `evidence/sandbox_paths.md`） |
| `paperQuest` / `homeworkQuest` 表结构 | 已从二进制里的 `CREATE TABLE` 原文确认 |
| 容器定位成功率（pathleak 能否 statfs 到 apps 根） | **未在真机验证**，代码里做了两条回退 |
| 试卷包内层字段名 | **未验证**，靠白名单 + dry-run |
| 服务端是否接受重传的作答 | **未验证** |

## 9. 许可

`worse_query.m` / `pathleak.m` 来自 GPL-3.0 的 worse_query，本工程整体按 **GPL-3.0** 分发。
仅用于你自己设备上的研究；改的是别的 App 的数据目录，出事自己负责。

---

## 10. 仓库 / 预编译包 / CI

- 仓库：<https://github.com/bjx-bj/ets-answer-injector>
- 预编译（未签名 IPA）：<https://github.com/bjx-bj/ets-answer-injector/releases/tag/v1.0.0>
- 产物：EtsAnswerInjector.ipa，150,343 B，sha256 597a2ae2e6d380d858e743da9a1299a0b00987e43bdb16405656f28cbc2531c9

CI 说明（.github/workflows/build-ipa.yml）：

- `runs-on: macos-15` —— **不要用 `macos-14`**：该标签会解析成 `macos-14-arm64-us-default`/`-xl`，
  个人账号没有这类 larger runner，作业会立刻 `cancelled` 并报
  `The configuration 'macos-14-arm64-us-xl' is not supported`。
- 免费账号的 macOS 分钟只在**公开仓库**可用；私有仓库会一直 queued。
- 流程：xcodegen generate → xcodebuild … CODE_SIGNING_ALLOWED=NO → ldid -S → zip → artifact。

---

## 11. 容器定位（1.0.1 修正「扫了 0 个容器」）

第一版一直报 0 个，是两个 bug 叠在一起：

1. **`fsgetpath` 返回真实路径** `/private/var/...`，而前缀写的是 `/var/...` → `strncmp` 永远不匹配。
2. 回退分支用 `statfs("/")` 取 fsid，但 `/` 是只读系统卷、App 容器在 **data 卷**，fsid 不同 → 一个都扫不到。

现在的顺序（前一步成功就不往下走）：

| 步骤 | 手段 | 说明 |
|---|---|---|
| ① | 手动路径 | 设置里填 `/private/var/mobile/Containers/Data/Application/<UUID>`，排查用 |
| ② | **LaunchServices** | `LSApplicationProxy applicationProxyForIdentifier:` → `dataContainerURL`；失败再走 `LSApplicationWorkspace.allApplications`。iOS 26 一条调用即得，做法取自 WQFiles（kolbicz/WQFiles，GPL-3.0） |
| ③ | `fsgetpath` 枚举 | 前缀统一成 `/private/var/...`；fsid 从 `/private/var/mobile/Containers/Data/Application` 取，失败退 `/private/var` |

另外一条结构性结论：容器父目录 `/var/mobile/Containers/Data/Application` **本身拿不到扩展**
（containermanagerd 只对"容器根"签发 token），所以"先列父目录"这条路不存在，必须靠 ② 或 ③。

---

## 12. 1.0.2：为什么「扫描完还是找不到」

1.0.1 的枚举仍然会 0 结果，因为 `fsid` 取错了卷：

- `fsgetpath()` 只对**同一个文件系统**有效。E听说 的容器在 **data 卷**（`/private/var`），
  而 `/` 是只读系统卷（`/System/Volumes/...` 那套），fsid 完全不同。
- 目标目录 `/private/var/mobile/Containers/Data/Application` 本身 `statfs()` 会被沙盒拒绝，
  于是 1.0.1 的兜底退到了 `"/"` → 扫的是系统卷 → 一个都找不到。
- 1.0.2 改成用**自己容器的路径**（`NSHomeDirectory()`，必然在 data 卷、必然可 stat）取 fsid；
  并且在 `pathleak.m` 里删掉了 `"/"` 兜底，宁可报错也不静默返回 0。

### worse_query 返回码对照

日志里 `worse_query(<path>) -> <code>` 直接说明问题在哪：

| 返回码 | 含义 | 处理 |
|---|---|---|
| `-1` | 拿不到 App Group 容器 | 签名没保留 `group.com.ets.injector`（免费证书 / 某些签名工具会丢）。换 TrollStore 或带 App Group 的 profile |
| `-2` | `libsystem_containermanager.dylib` 打不开或符号缺失 | 系统版本不支持（iOS 27.3 beta 2 起 Apple 已修补） |
| `-4` | 无法在 App Group 的 `Library/Caches` 建符号链接 | 另一个 App 共用同一 group 并占用了该目录 |
| `-5` | containermanagerd 拒绝查询 | **路径不是容器根**，或该系统版本已修补 |
| `-6` | 内核没签发 extension | 权限/策略问题，通常同 `-5` |
| `-255` | `lstat()` 被拒 | 已自动用 `create_dir=true` 重试 |
| `>=0` | 成功 | 后面看容器标识是否等于 `com.ets100.ets` |

### 手动路径

如果 ②③ 都不行，直接贴：

```
/private/var/mobile/Containers/Data/Application/1B594407-7F38-4AC3-A636-4FCD78CC3A44
```

App 里「手动容器路径」→ 应用。这一步会立刻打印 `worse_query(...) -> <code>`，
据此对照上表即可判断是签名问题还是系统已修补。

---

## 13. 1.0.3：`-1` 不是路径问题，是 App Group

日志：

```
worse_query(/var/.../Application/1B594407-...) -> -1 App Group 容器取不到
```

`-1` 唯一含义：`containerURLForSecurityApplicationGroupIdentifier:` 返回 nil。
路径对不对都无关，worse_query 第一步就没走通。

### 两个原因

1. **签名没给 App Group**。entitlements 里写 `com.apple.security.application-groups` 只是"申请"，
   最终以描述文件/签名工具给的为准。
2. **名字被改写**。AltStore / SideStore / Sideloadly / ESign 等会把你写的 group 换成它自己那套
   （常见 `group.<TeamID>.<bundleid>`）。硬编码 `group.com.ets.injector` 去查 → nil → -1。

所以 1.0.3 改成**运行时读取实际 entitlements**：

```objc
SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
CFTypeRef v = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
```

日志开头现在会打印：

```
App Group：group.XXXXXXXX.com.ets.injector        ← 有，用这个
App Group：**没有**（签名没给 …）                  ← 没有，换签名方式
```

### 签名方式对照

| 方式 | App Group | 备注 |
|---|---|---|
| Sideloadly + 免费 Apple ID | 通常 **没有** | 这是最常见的 `-1` 来源 |
| Sideloadly + 付费账号 | 有 | 已验证可行 |
| AltStore / SideStore（免费或付费 Apple ID） | 有 | 会自己创建 App Group |
| ESign / Feather + .p12 | 取决于描述文件 | 通配符 App ID 无法带 App Group |
| 自有开发者账号 | 有 | 需在 App ID 上勾 App Groups capability |
| TrollStore | 有（任意 entitlement） | iOS 26 无 TrollStore |

装完 1.0.3 后，日志第一行就是实际 group；把那一行发我即可确认。

---

## 14. 1.0.4：不需要 App Group 的「自身容器模式」

worse_query 必须借一个容器的 `Library/Caches` 做符号链接。原版借的是 **App Group 容器**，
所以没有 App Group 就 `-1`。但**自己的 app 容器**同样是容器，`Library/Caches` 同样可写：

```
<self>/Library/Caches  →  symlink(目标容器根)
container_query(class = 1..9, identifiers = <self bundle id>, part = 3)
    → containermanagerd 解析 symlink，落到目标
    → container_copy_sandbox_token() 签发的就是目标路径的 extension
```

`Sources/worse_query_self.m` 就是这么干的：

- `part = 3` 正好是 `Library/Caches` 那一层；
- `container_query_set_class` 的枚举值在不同 iOS 版本不一定一样，所以 **class 1..9 全试**；
- identifier setter 两种都试（`set_group_identifiers` 传 string，`set_identifiers` 传单元素数组）；
- flags 两个分支都试（`0x0000000800000000` / `0x0000008000000000`）；
- 每次尝试前后都把 `Library/Caches` 换出去再换回来（`.wqbackup`）。

`EscapeSession.open` 的顺序：**有 group 先走 group，失败自动退到自身容器模式**。
日志：

```
自身容器模式可用（无需 App Group）
worse_query_self(/private/var/.../1B594407-...) -> handle 12  class=7 setter=ids alt=26
```

如果两种都失败，会打印 `自身容器全部组合失败（最后 -5）：…`，那说明是 MCM 层面拒绝，
只能换签名方式（AltStore）或降系统。




