# ETSInject.dylib —— 把逻辑内嵌进 E听说 本体

## 为什么这条路更省事

dylib 注入后**跑在 EtsStudent 自己的进程里**：

| | 旁路 App（worse_query） | dylib 内嵌 |
|---|---|---|
| 读 `Documents` | 要逃逸、要 App Group、要 token | 直接 `NSHomeDirectory()/Documents` |
| iOS 27.3 修补 | worse_query 失效就没辙 | 不受影响（不碰 MCM） |
| 需要 App Group | 需要 | **不需要** |
| UI | 要自己画 | 无，启动即跑 |

## 它做什么

`ETSInject` 注入后（constructor → 启动 3 秒 → 再在回前台时补 2 次）：

1. 扫 `Documents/common/papers/*`：
   - `res.json` → 模板（总分）
   - `content.json` → `collector.choose` 的 `xtlist[].answer`（客观题标准答案）
2. 打开 `Documents/**/*.db`：
   ```sql
   UPDATE paperQuest SET finishTime=strftime('%s','now'), score=COALESCE(maxScore,0),
          result=COALESCE(NULLIF(result,''),'injected'), isSync=0
    WHERE finishTime IS NULL OR finishTime=0;
   -- homeworkQuest / paperFile.completion / homework.completion 同理
   ```
3. 全过程写 `Documents/etsinject.log`（用 WQFiles / Filza 就能看）：

```
[21:03:11] ETSInject 已加载（pid 1234）
[21:03:14] ==== 自动注入开始（启动 3s）====
[21:03:14] 试卷：模板 3 个，内容包 13 个，客观题答案 12 条
[21:03:14]   template:24545d5a 总分 40
[21:03:14] paperQuest：更新 6 行
[21:03:14] 合计更新 6 行
```

## 安装（两条路）

### A. Sideloadly 直接注入（Windows 可用）

1. Sideloadly 选 **解密后的 E听说 ipa**（`EtsStudent.app` 的 `cryptid=0` 那个，不能是 App Store 加密包）
2. 在 Sideloadly 的 **Advanced Options → Inject dylibs/frameworks** 里选 `ETSInject.dylib`
3. 用你的 Apple ID 签名安装（bundle id 相同，会覆盖——先备份/接受数据重建）

### B. 先注入再装（macOS）

```bash
brew install optool ldid
cd tweak
./inject.sh /path/to/Payload/EtsStudent.app ./ETSInject.dylib
# 产出 EtsStudent-injected.ipa，再用 Sideloadly/AltStore 安装
```

## 限制

- 当前版本把「已作答 / 分数」写进本地库，**不产生真实作答内容**；
  如果服务端要求重新评测，分数仍会被覆盖。
- 真正「自动答题」还需要 hook 试卷 WebView（`PapersView` 里的 H5 用 `window.templateApp` 桥），
  下一步在 `PaperWebViewController` 的 `webView:didFinishNavigation:` 后注入 JS：
  读 `templateApp.questions` → 选标准答案 → 调页面自己的提交函数。
