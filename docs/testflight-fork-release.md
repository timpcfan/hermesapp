# Hermes Pilot — fork 的 TestFlight 标准发布流程

命名约定：**Hermes Pilot 指本 fork 的自有 App**（子霆维护，`master-lzt`）；
上文与下文说的「上游仓库」始终指原作者仓库 `vburojevic/hermes`，两者不要混称。
以后口语里说 Hermes Pilot，就是指我们这个自有 App。

本文件是子霆 fork（`master-lzt`）用自己付费开发者账号走 TestFlight 的唯一标准流程。
官方发版看 `docs/releasing.md`（那套是上游团队、托管在 Infisical 的签名，
不要混用）；本文件只讲 fork 自己的账号与包，可直接当 checklist 执行。

## 身份与命名（定版，不要再改）

| 项 | 值 |
|---|---|
| 开发者团队（账号持有人） | 吴海霞 `<APPLE_ID_EMAIL>`，Team ID `NF76H859T3` |
| Release bundle id | `site.timpcfan.hermesapp` |
| Debug bundle id | `site.timpcfan.hermesapp.dev` |
| App Group | `group.site.timpcfan.hermesapp`（Debug `.dev`） |
| Keychain 前缀 | `NF76H859T3.`（工程里 `HERMES_KEYCHAIN_PREFIX`） |
| ASC 商店名 / 桌面显示名 | `Hermes Pilot`（`INFOPLIST_KEY_CFBundleDisplayName` Release） |
| ASC App 记录 ID | `6846014868`，bundle id `site.timpcfan.hermesapp` |
| 测试人员（子霆本人） | `<TESTER_EMAIL>`，团队角色 **Developer**，在内部组「自用」里 |

避坑：钥匙串里只应有属于 `NF76H859T3` 的两张证书
（`Apple Development: <APPLE_ID_EMAIL>` + `Apple Distribution: HAIXIA WU (NF76H859T3)`）。
不要选上游团队 `29ZNGBT83H`，不要选任何 `FK25NT692J` 的旧证书
（2026-12-11 已清理；若再次出现说明有旧 Xcode 登录残留，先删再打包）。

## 前置条件（发版前一次性确认）

1. Xcode 已登吴海霞账号，团队缓存为付费 `Individual`
   （`~/Library/Preferences/com.apple.dt.Xcode.plist` 的
   `IDEProvisioningTeamByIdentifier` 应显示 `isFreeProvisioningTeam=false`）。
   若还标 `Personal Team`，说明账号没刷新：Settings → Accounts 删掉重登。
2. 本机有 Distribution 证书：
   `security find-identity -v -p codesigning | grep Distribution`
   应能看到 `Apple Distribution: HAIXIA WU (NF76H859T3)`。
   没有则 Xcode → Settings → Accounts → Manage Certificates → `+` → Apple Distribution。
3. ASC 里应用已建好（`Hermes Pilot`，bundle id 选 `site.timpcfan.hermesapp`）。
4. 内部组「自用」已开 **自动分发 Xcode 构建版本**
   （TestFlight → 内部测试「自用」→ 设置 → 构建版本分发）。
   已核实当前为自动模式；若显示手动，每版需手动拖构建进组。

## 发一版的固定步骤

### 1. 同步主干

```bash
cd ~/workspace/hermesapp-master-lzt   # 或本会话 worktree
git fetch origin master-lzt
git status --short --branch           # 必须干净
```

新功能在会话 worktree 开发，完工后 rebase 到 `origin/master-lzt` 线性合并并 push，
不要在主干 worktree 里直接改（流程见 skill `hermesapp-contrib`）。

### 2. 改动范围检查（只有改身份/工程时才做）

正常发版只动业务代码，不要动签名配置。仅当要改 bundle id / 显示名 / 团队时改
`project.yml`（`bundleIdPrefix`、`DEVELOPMENT_TEAM`、`HERMES_KEYCHAIN_PREFIX`、
`HERMES_APP_BUNDLE_ID` / `HERMES_APP_GROUP` / `HERMES_KEYCHAIN_GROUP`、
主 App `PRODUCT_BUNDLE_IDENTIFIER` 与 Release `INFOPLIST_KEY_CFBundleDisplayName`），
然后 `xcodegen generate`，并用下面命令核对展开值：

```bash
xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Release \
  -destination 'generic/platform=iOS' -showBuildSettings 2>/dev/null \
  | grep -E "PRODUCT_BUNDLE_IDENTIFIER|DEVELOPMENT_TEAM|CODE_SIGN_STYLE|HERMES_APP_BUNDLE_ID|HERMES_APP_GROUP|HERMES_KEYCHAIN" | sort -u
```

期望：`PRODUCT_BUNDLE_IDENTIFIER = site.timpcfan.hermesapp`、
`DEVELOPMENT_TEAM = NF76H859T3`、`CODE_SIGN_STYLE = Automatic`、Keychain 前缀 `NF76H859T3.`。

### 3. Archive（构建号用 UTC 时间戳，避免重号）

```bash
BUILD=$(date -u +%y%m%d%H%M)   # 例：2612111117
mkdir -p build/TestFlight-$BUILD
xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData-testflight \
  -allowProvisioningUpdates archive \
  -archivePath build/TestFlight-$BUILD/Hermes.xcarchive \
  CURRENT_PROJECT_VERSION=$BUILD
```

### 4. 导出 IPA（App Store Connect 模式，自动签名重签为 Distribution）

`ExportOptions.plist` 固定模板（method `app-store-connect`、teamID `NF76H859T3`、
signingStyle `automatic`、`destination export`、`uploadSymbols true`）。

```bash
xcodebuild -exportArchive \
  -archivePath build/TestFlight-$BUILD/Hermes.xcarchive \
  -exportPath build/TestFlight-$BUILD/export \
  -exportOptionsPlist build/TestFlight-$BUILD/ExportOptions.plist \
  -allowProvisioningUpdates
```

导出后解包核对三件事（显示名 / bundle id / 签名）：

```bash
APP=/tmp/ipa-check/Payload/Hermes.app   # unzip Hermes.ipa 到 /tmp/ipa-check 后
/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Info.plist"   # Hermes Pilot
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist"    # site.timpcfan.hermesapp
codesign -dvv "$APP" 2>&1 | grep -E "Authority=Apple Distribution|TeamIdentifier"  # HAIXIA WU (NF76H859T3)
codesign -d --entitlements :- "$APP" 2>/dev/null | grep -A1 aps-environment        # production
```

### 5. 上传到 App Store Connect

上传有两把不同的 Key，别拿错：**推送 APNs Key**（只管发通知，存本机安全位置）**不能用来传包**；**ASC 上传 API Key** 需先在 ASC「用户和访问 → 集成 → App Store Connect API」建 Developer 角色 Key 并存本机安全位置、记 Issuer ID。没有上传 Key 时不要干等，直接用下面的专用密码应急上传；凭据位置和现状只以本机私有记录为准，不写进本仓库。

API Key 方式（推荐）：ASC → 用户和访问 → 集成 → App Store Connect API →
生成 Key（Developer 角色）→ 下载 `.p8`，拿到 Issuer ID 和 Key ID 后：

```bash
xcrun altool --upload-app -f build/TestFlight-$BUILD/export/Hermes.ipa -t ios \
  --api-issuer <ISSUER_ID> --api-key <KEY_ID> --p8-file-path <PATH_TO.p8>
```

专用密码方式（应急）：在 `appleid.apple.com`（**吴海霞账号**）→ 登录与安全性 →
App 专用密码，生成一枚（仅在本机安全保存和使用，不发到聊天）。然后：

```bash
xcrun altool --upload-app -f build/TestFlight-$BUILD/export/Hermes.ipa -t ios \
  --username '<APPLE_ID_EMAIL>' --app-password '<APP_SPECIFIC_PASSWORD>' \
  --provider-public-id <PROVIDER_NUMERIC_ID>
# 无 --provider-public-id 时以往实测也能传通，报错缺它时才补；
# Provider 数字编号在 ASC → 用户和访问 → 集成里看。
```

上传成功会打出 `UPLOAD SUCCEEDED` 和 Delivery UUID，记下构建号。

### 6. 确认进组与手机更新

1. ASC → `Hermes Pilot` → TestFlight → 内部测试「自用」：
   构建应已自动分发进来（组里能看到新构建号、`What to Test` 已填）。
   若没自动进（组被改成手动），点组内 `+` 添加构建并填 What to Test。
2. 手机端（子霆本人）：TestFlight App → `Hermes Pilot` → App Information →
   **Automatic Updates 打开**。打开后新版后台自动装；关着时点 TestFlight 里的
   **Update** 按钮手动装。Internal 组免 Beta 审核，处理完即可装；
   External 组（给外人）每个版本首包要过 Beta App Review，不要拿它等日常更新。

## 版本与验证记录

- 2026-12-26: 版本 `1.0`，构建号 `2612261605`，commit `a05a39fd57e23da6b384145e9d8d08d1c27b44cf`，Delivery `0f4609dc-af5d-4ae7-bf76-965652fe6037`（修复撤销后旧消息重现、切换会话时草稿被覆盖和上翻历史时消息混入的问题。）

- 2026-12-26: 版本 `1.0`，构建号 `2612261500`，commit `43737307e503bcbd620463e100bf59a909383bc5`，Delivery `8add5f85-eb2d-483f-b4d3-8cdb618819fa`（修复连续提问时回答归属错误和历史记录回退的问题。）

- 2026-12-26: 版本 `1.0`，构建号 `2612261216`，commit `20237f0b6772f8defd3f2e7aa15960cb593225e2`，Delivery `3a314b18-262b-42fd-b456-686e346dd699`（改进会话切换和未读消息定位，修复访问权限变化时的缓存处理。）

- 2026-12-25: 版本 `1.0`，构建号 `2612250828`，commit `064f26821d66bad58869279fa09d7fc15741a386`，Delivery `56f2d069-ecb6-4cda-a9da-e3d48f9526a7`（改善长对话历史加载、草稿保护、会话切换和窗口复用。）

- 2026-12-25: 版本 `1.0`，构建号 `2612250530`，commit `9cd11265150e900eb0b5a54cf65f4045abed7464`，Delivery `9727912b-a380-4beb-9d71-c64b1e37d85a`（审批前核对设备签名，未配对时显示指纹，等待网关确认后再显示批准结果。）

- 2026-12-23: 版本 `1.0`，构建号 `2612230657`，commit `bd448ff3947b35c61ed3acaae9d2a7d04f857e22`，Delivery `512dfd47-7861-41b5-be4d-16a908e81adc`（Open the matching chat from search results.）

- 2026-12-22: 版本 `1.0`，构建号 `2612221422`，commit `c59c5027bc812e6405ab7d4467a9b11ab110dac9`，Delivery `2764c530-c7f6-4542-9b45-8be57ca513c0`（修复朗读头像和图片边框，支持在文件检查器中横向滚动长行代码。）

- 2026-12-22: 版本 `1.0`，构建号 `2612221307`，commit `4d19198440ebcb2790b976abcb23cab0b39a67b3`，Delivery `65c0f7a2-3564-4783-b058-7b06b09cacb1`（在 iPhone 聊天里滑到底即可展开输入框，最后一条回复随输入框上移。）

- 2026-12-22: 版本 `1.0`，构建号 `2612220754`，commit `1ff206012563605a0287de2fa6b0e2cffb89a5f8`，Delivery `d298c611-4e5e-44cf-adbf-b4037274c58e`（按本轮发送客户端识别 Pilot 并显示原生卡片）

- 2026-12-18: 版本 `1.0`，构建号 `2612181648`，commit `df0aa1f0e5bc6b3d2af13ab9a4644d2a98a4305e`，Delivery `8fd49e72-ba75-4f72-b811-cfae8a1d88a1`（Keep model and photo pickers open when reading older messages）

- 2026-12-18: 版本 `1.0`，构建号 `2612181604`，commit `6debfc5cda1a0873e91b5fb54629e3404df7cba7`，Delivery `e2b0fa30-1013-4673-aea2-5baf031cf90c`（照片和视频分开选择，照片直接添加，视频支持预览和剪辑。）

- 2026-12-18: 版本 `1.0`，构建号 `2612181542`，commit `f63da54ff878d58f970469b343bb0cc5d9bbb7ec`，Delivery `5b7d255f-113a-4db6-8c6f-d67f675b8797`（将默认应用图标换成黑底米色派蒙）

- 2026-12-18: 版本 `1.0`，构建号 `2612181517`，commit `3e2d475b615a2257339dfe2c5bb614ea143e1c5f`，Delivery `e6133e57-4c4d-45ab-b85e-6b9f39ab5a28`（Choose videos from Photos or Files, preview and trim a clip locally before sending.）

- 2026-12-18: 版本 `1.0`，构建号 `2612181351`，commit `206ac4d02a5e2da30d3ea1e35883a1566a8d2234`，Delivery `d3c19bd1-244c-4f70-8a43-d4c1edf514d9`（常规更新）

- 2026-12-18: 版本 `1.0`，构建号 `2612180745`，commit `66960c2ec0b2c71edb4d75f4793ad067a6f42ed7`，Delivery `9e660d1b-827a-4a67-bd2f-c6f03efd60b2`（聊天输入框支持历史提示词补全，点击建议即可填入草稿）

- 2026-12-18: 版本 `1.0`，构建号 `2612180515`，commit `6c7036bef68d6ec25c91329e5439edb57ebafd44`，Delivery `c330424d-693a-414e-b3f3-df54933ce7e9`（保持流式回复在刷新和完成时连续可读）

- 2026-12-18: 版本 `1.0`，构建号 `2612171431`，commit `07e5f93197352c8ac78f93144d5ae6ff77ffe5b1`，Delivery `e7e83a1d-6df3-47f8-9ed5-32888fc47c05`（锁屏和灵动岛增加进度隐私选项，密钥不可用时可显示经验证的基础进度）

- 2026-12-17: 版本 `1.0`，构建号 `2612170946`，commit `3a32adb56313de8b44be90a411286b94079e7e0f`，Delivery `ddb6629e-3769-4a48-aa5b-d978044b1903`（修复切换关注后加密进度丢失的问题，新增实时活动刷新按钮。）

- 2026-12-17: 版本 `1.0`，构建号 `2612170818`，commit `7fb81b5963482047a69786598267780ab5350ba0`，Delivery `323ebb1d-9a39-4145-b886-7b4a090704ed`（修复实时活动在组件无法读取本地校验码时丢失进度的问题，保留隐私及审批限制。）

- 2026-12-17: 版本 `1.0`，构建号 `2612170738`，commit `7fd1e2e1a0a75ed357cf8a527188ed5f31010a70`，Delivery `b3636a60-7148-409c-acdc-26304f5c27fd`（优化锁屏实时活动的透明背景、计时排版及进度恢复，区分更新异常。）

- 2026-12-17: 版本 `1.0`，构建号 `2612170602`，commit `8d0c0c838e48b8411fca784115eca1b8647bec2b`，Delivery `f52d1e90-77a8-4a8a-9292-f4aaa26bb504`（优化锁屏实时活动和灵动岛，展示任务标题、并行会话与完成摘要。）

- 2026-12-16: 版本 `1.0`，构建号 `2612161709`，commit `25502a262b6ea2559091880e9e7519692f4fdb58`，Delivery `4bb66dc5-a5d4-48d6-8bbe-294452aa2442`（右侧检查器浮动显示，优化手机模型选择，统一查看子任务与后台进程。）

- 2026-12-16: 版本 `1.0`，构建号 `2612161522`，commit `526d072ec0d33b68ddf6dc6846c91cbb44a98cad`，Delivery `150563d7-db2a-4da8-ab2f-b5488b9623f0`（实时活动和灵动岛展示任务进度与最近动态，支持多任务关注及审批后恢复。）

- 2026-12-16: 版本 `1.0`，构建号 `2612161335`，commit `f48dd02997aa74b8b1d35851afa1dbc984244f7f`，Delivery `d6ec99ec-0da2-49f2-905f-7edd44cda950`（修复后台通知合并时聊天进度停止更新、追问被排到下一轮的问题）

- 2026-12-16: 版本 `1.0`，构建号 `2612151536`，commit `9161215206a1e14a945d85efe1d0f2d9c5fb3ce4`，Delivery `56206d84-3c31-4498-9f5e-d00bb88ca779`（优化划词评价的原文层级和输入区域，支持仅引用原文。）

- 2026-12-15: 版本 `1.0`，构建号 `2612151225`，commit `0e64f3d9732a1a82ba1b82ed980b96755090b528`，Delivery `5f8ab521-3cb6-4cd2-879b-e9a3b551519e`（后台任务批量完成时显示可展开摘要，保留失败详情）

- 2026-12-15: 版本 `1.0`，构建号 `2612151133`，commit `92f2d6051c7cb616535a54096d6ca7fd986beff7`，Delivery `118016d6-aa44-4228-bf13-a516935e79a9`（改进聊天与搜索、图片加载、语音通话和通知隐私，修复断线重连及消息队列问题）

- 2026-12-15: 版本 `1.0`，构建号 `2612150811`，commit `f41dcaa2defbf559fc34b939e392ee0d7d28c92a`，Delivery `7b733567-5036-4d73-956a-4116456e9c9b`（SVG 附件可在消息中直接查看并点开大图）

- 2026-12-14: 版本 `1.0`，构建号 `2612141458`，commit `1bc755dd93407530460329938084c1f7de00ff2f`，Delivery `049c4990-3730-4676-b72d-fa4a5f7789ad`（Detached oneshot sessions show Working）

- 2026-12-14: 版本 `1.0`，构建号 `2612141316`，commit `30c9af207bbc78902d2d0bdc1f5aee80c1e876bc`，Delivery `452adeb9-4dd8-4976-bb23-19baa790324f`（修复侧边栏 Working 实时同步、Plan 卡片折叠仍可见、Markdown 文件渲染预览、窗口 resize 后滚动错位、输入框收起时浮动按钮徽标被遮挡；移除新建聊天的快捷建议行）

- 2026-12-14: 版本 `1.0`，构建号 `2612140325`，commit `dc313c43f833fde8154b21de491dd9ac9cef604a`，Delivery `c1d7250a-8e24-485a-b3af-447ebaf419b7`（重建上下文改为直接覆盖当前 profile 的未发送草稿，可自行修改后发送。）

- 2026-12-13: 版本 `1.0`，构建号 `2612131615`，commit `1520566853514a7af3567b56d822f413ca114366`，Delivery `8d25f7b4-8ba1-4677-9a4d-ef92ebadea09`（支持多段划词分别评价，整体说明可留空；修复 Inspector 任务状态。）

- 2026-12-13: 版本 `1.0`，构建号 `2612131448`，commit `14190a21aac16d248f1e54d9e86805a9dff8e170`，Delivery `fc1792e3-6ab2-44e7-9632-a8e03d6892d6`（新增从历史回复重建会话草稿，可自行编辑后发送。）

- 2026-12-12: 版本 `1.0`，构建号 `2612121240`，commit `31a2775abae7c8812795e54c57cf11201f6df5ce`，Delivery `1b77153b-2443-481e-93dd-da9d7e78ed2b`（脚本验证正式发版：Chat 模型切换（ab40732）经 session.mutate；dry-run 全绿后正式上传）
- 2026-12-12: 版本 `1.0`，构建号 `2612121209`，commit `ab407322c6551f84c1477001778ec3c40e763432`，Delivery `126644a1-2cc4-44f2-9d8f-3dc9e271b0c2`（会话内切模型改走 `session.mutate`；macOS 端到端已验证：选 Minimax M4 → 发送确认 → 回复 OK，实际跑 minimax-m4）
- 2026-12-12: 版本 `1.0`，构建号 `2612121139`，commit `b8a023f1fb117cf3e0fa72fead9d951953c464d5`，Delivery `326ef609-a729-4277-bd26-8237b4304cdb`（issue #10 SOUL 修复；模拟器已验证 researcher 99 chars / default 39 chars）

- 每次发版回填：版本号（`1.0`）、构建号（`$BUILD`）、commit SHA、Delivery UUID。
- 真机验证（时序敏感、推送、扫码配对改动）按 skill `hermesapp-ios-verify-before-ship`
  执行，不要只凭模拟器绿测就报通过。

## 常见故障速查

| 症状 | 处理 |
|---|---|
| Archive 签名用开发证书、导出后还是开发签 | 团队没刷新成付费：删 Xcode 账号重登，看 `isFreeProvisioningTeam=false` |
| 选错证书 / 团队 | 钥匙串只留 `NF76H859T3` 两张；删 `FK25NT692J` 残留 |
| altool 报缺认证 | 补 API Key 或专用密码；专用密码必须吴海霞账号下生成 |
| 上传成功但组里没构建 | 组是手动分发：到组内手动添加；或打开自动分发后等处理完成 |
| 手机没弹更新 | TestFlight 内看 Automatic Updates 是否开；手动点 Update |
| Profile 过期/混乱 | 只保留 `site.timpcfan.hermesapp` 的 Team+Store 两套，旧前缀整套移到废纸篓 |
