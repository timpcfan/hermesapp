# DELIVERY — Issue #17：Inspector 终态同步（后台任务与 Helper 结束后仍显示 Running）

- **工作分支**：`pilot/7e8a99e821a04f5a`
- **基线提交**：`4a597be22f392e0306d4f6c7c076aa1481bfa73`
- **根因审计**：[AUDIT-issue17.md](AUDIT-issue17.md)

---

## 1. 根因总结（客户端 vs 服务端）

本机 `8642` / `9120` 端口运行的是 `hermes gateway run --external-supervisor`（PID `56741`，v1.0.0，托管 `default`/`paimon`/`hacker`/`work`/`money`/`travel`/`phone` 共 7 个 profile），实际走 **Session Authority 路径**（`gateway/session_controls.py` → `gateway/session_ancillary.py`）。

### 1.1 客户端根因（本次已全部修复）

1. **[共同 P0 根因] `process.list`、`process.kill` 与所有 `subagent.*` RPC 漏传 `profile`**：
   - `ConversationModel.swift:2900, 2923` 与 `HelpersClient.swift:20-67` 未携带 `profile`，导致非默认 profile 会话在 Session Authority 上 100% 路由到 launch/default profile 并返回 `4001 not_found`，被 `try?` / 空 `catch {}` 静默吞掉；
   - 而 `session.resume` 携带了 `profile`，因此 `agent.terminal.output` 与 `subagent.*` 事件正常推送进来，客户端不断创建无命令的默认条目（全部名为 `Background process`）并永远无法通过列表刷新或收敛（直接解释 macOS `Terminal · 57` 全部叫 `Background process` 与 iOS 10h+ Running，也解释了为何 #8 的 `6ca155af` 10 行补丁完全无效）。
2. **[进程侧 P0/P1 根因]**：
   - `listProcesses()` 对 RPC 失败直接 `return`，既不区分 `4001 not_found`/`stale_generation` 重挂，也不做退避或有界收敛；
   - `ProcessTracker.update` 只读 `uptime_seconds` 不读 Session Authority 返回的 `started_epoch`，且 `guard status == "exited"` 对 `status` 缺失、其他终态词或仅有 `exit_code`/`exited_at` 的行全部误判为 `.running`；
   - 纯由 `agent.terminal.output` 创建、从未被 `process.list` 或 `tool.complete` 确认的条目缺少有界收敛策略；
   - `stopProcess()` 在收到 `4044`/`4001 process_not_found` 时误走 `stopFailed` 把进程弹回 `.running`；
   - `flushOutput()` 复活 `.ended → .running` 时若 `processWatch` 已在跑则不会立刻触发 `refreshProcesses()`；
   - `session.reclaimed` 把 `runtimeSessionID` 置空后，本地 `.running` 进程和 live helper 永久冻结。
3. **[Helper 侧 P0/P1 根因]**：
   - `HelperStore` 完全没有周期性 `subagent.list` 轮询（全仓只在 `attachGatewayChat` 调过一次 `reconcile()`），一旦 `subagent.complete` 丢失就永久停在 `1 running`；
   - `HelperTracker.reconcile` 按 `team.sessionID == sessionID` 过滤，重连/压缩换了新 `runtimeSessionID` 后永久跳过旧 team；
   - `ConversationModel.attachGatewayChat` 用 `if !isBotChat` 跳过了 BotChat 的 `helpers.reconcile()`；
   - `HelperTracker.reconcile` 对 `subagents` 中终态行仍加入 `live` 并清空 `team.finishedAt`，且可能被陈旧 `running` 行覆盖已确认的 `subagent.complete`；
   - `HelperStore.stop` 收到 `found: false` 时只弹提示未翻面，`TeamView` 打开未触发 `reconcile()`，`LiveActivity` 拿到更低的新鲜 `subagent.roster` 计数时未唤醒会话对账。

### 1.2 服务端差异（只读记录 + 客户端防御，未修改 gateway 源码）

1. `gateway/session_ancillary.py:708-713`（`process_snapshot`）仅返回 `started_epoch`，不返回 `uptime_seconds`/`cwd`/`pid`/`output_preview` —— 客户端已兼容优先读 `started_epoch`。
2. `session_ancillary.py:693-697` 直接读 `p.exited` 而未调用 `process_registry.list_sessions()`，因此不做 `_refresh_detached_session` / `_reconcile_local_exit`；而 `subagent.roster` 会调用 `list_sessions()`，客户端现已在 `LiveActivity` 观察到更低的 `subagent.roster` 计数时主动唤醒聊天对账。
3. `local_desktop_ui.py:112-135` 按 `session_key` 推 `agent.terminal.output`，而 `session_ancillary.py:681-697` 按 `(session_key, owner_task_id)` 过滤 `process.list` —— 客户端现对“纯输出事件未获列表确认”条目执行连续 2 次成功列表未列出即判 `Ended` 的有界收敛，既不误杀刚启动撞上旧列表的进程，又能防止永久滞留。

---

## 2. 修改文件与行为变更

| 文件 | 变更内容 |
|---|---|
| `Packages/HermesKit/Sources/HermesKit/Networking/GatewaySocket.swift` | 新增 `GatewayRPCError.isStaleSessionProjection`、`isProcessNotFound`、`isInvalidParams` 错误分类器 |
| `Packages/HermesKit/Sources/HermesKit/Processes/BackgroundProcess.swift` | 新增 `ProcessRPC`（携带 `profile` + 老网关 `4000` 自动回退）；`ProcessTracker.update` 兼容 `started_epoch` 及容错终态识别；对纯事件未确认条目实现连续 2 次空列表收敛（`unconfirmedMissThreshold = 2`）；新增 `hasUnconfirmedRunning`、`settleAfterSessionLost`、`applyKillOutcome` |
| `Packages/HermesKit/Sources/HermesKit/Helpers/HelpersClient.swift` | `list`、`tail`、`interrupt`、`steer` 增加可选 `profile` 参数及 `4000` 自动回退 |
| `Packages/HermesKit/Sources/HermesKit/Helpers/HelperTracker.swift` | 修复 `reconcile` 在 `runtimeSessionID` 轮换后跳过旧 team 的 Bug；修复终态 `subagents` 行误标 live 及陈旧列表覆盖确认终态的问题；新增 `markEndedUnseen` 与 `settleAllLive` |
| `App/Model/ConversationModel.swift` | `listProcesses`/`stopProcess` 改走 `ProcessRPC` 携带 `gatewayProfile`；区分 `isStaleSessionProjection`（重挂重试 + 不可恢复收敛）、`isMethodNotFound`、瞬时错误指数退避；未确认纯事件条目 2s 快速二次确认；`stopProcess` 正确处理 `already_exited`/`process_not_found`；`flushOutput` 复活立即刷新；BotChat 纳入 `helpers.reconcile()`；`screenChanged`/`cancelAll`/`session.reclaimed` 同步处理进程与 helper |
| `App/Model/HelperStore.swift` | 所有 `subagent.*` 传入 `profile`；新增有 live helper 时的周期 `subagent.list` 轮询（在屏 5s / 离屏 30s + 失败退避 + `stale_generation` 重挂收敛）；`stop` 返回 `found: false` 时立即标记结束并触发 `reconcile()`；新增 `screenShown()` / `cancelWatch()` |
| `App/Views/Helpers/TeamViews.swift` | 打开 `TeamView` 时同步调用 `store.reconcile()` |
| `App/Model/LiveActivity.swift` | 新鲜 `subagent.roster` 计数低于本地运行数时主动触发已 attach 会话的 `refreshProcesses()` / `helpers.reconcile()` |
| `Tools/mock-hermes/processes.py`、`Tools/mock-hermes/helpers.py` | `--session-authority` 下对齐真实网关的 `profile` 路由校验（非 default 缺 `profile` 返回 `4001 not_found`）；新增 `started_epoch` 及 `/api/mock/processes/shape`、`/api/mock/processes/fail-list`、`/api/mock/processes/emit-output`、`/api/mock/helpers/drop-complete` |
| `Packages/HermesKit/Tests/HermesKitTests/BackgroundProcessTests.swift`、`HelpersTests.swift` | 新增 9 组回归单测覆盖所有失败路径与状态机边界 |
| `docs/background-processes.md`（§1）、`docs/helpers.md`（§1） | 更新行为契约：`profile` 路由、Session Authority `started_epoch`、未确认纯事件条目 2 次列表收敛、helper 周期 5s/30s 轮询与跨 runtimeSessionID 对账 |

---

## 3. 单元测试与「旧代码失败 / 新代码通过」验证

### 3.1 新测试在旧代码（`4a597be`）上失败验证

验证方式：仅将 `BackgroundProcess.swift` 与 `HelperTracker.swift` 临时恢复到基线 `4a597be`，运行调用既有公开 API 的 4 个新回归用例（其余 5 个新用例覆盖本次新增的 `ProcessRPC` / `profile` / `hasUnconfirmedRunning` / `settleAfterSessionLost` / `applyKillOutcome` / `markEndedUnseen` / `settleAllLive` 接口）：

```sh
swift test --no-parallel --filter "sessionAuthorityRowUsesStartedEpochAndMinimalFields|terminalStatusVariantsAndMissingStatusWithExitEvidenceNeverStayRunning|reconcileConvergesTeamsAfterRuntimeSessionIDRotates|reconcileHandlesTerminalRowsAndNeverResurrectsConfirmedCompletion"
```

在基线 `4a597be` 上的真实运行结果：**4 个测试全部失败，共 23 条断言失败（`EXIT: 1`）**：
- `sessionAuthorityRowUsesStartedEpochAndMinimalFields()`：3 条失败（`startedAt` 为 `nil`，无法解析 `started_epoch`）
- `terminalStatusVariantsAndMissingStatusWithExitEvidenceNeverStayRunning()`：9 条失败（`p1`–`p8` 全部错误保持 `.running`）
- `reconcileConvergesTeamsAfterRuntimeSessionIDRotates()`：6 条失败（换 `rt-new` 后 `sa-0-a` 仍 `.running`、`sa-1-b` 仍 `.queued`、`isFinished == false`）
- `reconcileHandlesTerminalRowsAndNeverResurrectsConfirmedCompletion()`：5 条失败（终态行阻塞 `sa-1-b` 留在 `.queued`，已确认完成的 `sa-0-done` 被旧列表倒退回 `.running`）

### 3.2 新代码（`HEAD`）全量测试结果

命令：
```sh
cd Packages/HermesKit && swift test --no-parallel
```

实际执行数与通过数（**非 `Executed 0 tests`**）：
- `HermesMarkdownTests`：**97 tests in 11 suites passed**（0.929 s）
- `HermesKitTests`：**2,769 tests in 302 suites passed**（14.599 s）
- **合计：执行 2,866 个测试，2,866 个通过，0 个失败**。
  （注：在并发 CPU 重负载下 `swift test` 默认并行模式曾出现 1 次无关的 `MonitoringReviewTests.pingOnlyConnectionCheckTimesOutAndStopsTheConsumer` 43ms 超时抖动；`--no-parallel` 连续两次全量执行均为 2,866/2,866 全绿。）

---

## 4. 构建验证（独立 DerivedData，零警告）

1. **macOS Debug**：
   ```sh
   xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Debug \
     -destination 'platform=macOS' -derivedDataPath build/DerivedData-issue17-mac build
   bash Scripts/check-build-warnings.sh _brief/build-mac.log
   ```
   结果：`MAC_BUILD_RC=0`，`** BUILD SUCCEEDED **`，`No warnings in our code.`
2. **iOS Simulator Debug**：
   ```sh
   xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Debug \
     -destination 'generic/platform=iOS Simulator' -derivedDataPath build/DerivedData-issue17-ios build
   bash Scripts/check-build-warnings.sh _brief/build-ios.log
   ```
   结果：`IOS_BUILD_RC=0`，`** BUILD SUCCEEDED **`，`No warnings in our code.`

---

## 5. 端到端 Mock 复现与修前 / 修后证据

Mock 启动命令（端口 `20119/20642`）：
```sh
python3 -I Tools/mock-hermes/backend.py --port 20119 --gateway-port 20642 \
  --hermes-version 1.0.0 --session-authority --quiet-world --app-plugins current
```

所有截图与无障碍树证据存放在 `_brief/evidence/`：

| 场景 | 修前（`4a597be`） | 修后（`HEAD`） | 证据路径 |
|---|---|---|---|
| **1. 非默认 Profile（`bot:ops`）+ Session Authority 精简字段（`started_epoch`、无 `uptime_seconds`）+ 2 次 `fail-list` + 纯事件幽灵进程 + `processes/exit`** | 退出 14s 后 3 个进程全部停在 `Running`，`Stop Release build` / `Stop Docs site` / `Stop Background process` 按钮全部仍在，无 `Finished` | 2 次 `fail-list` 失败后自动恢复：`Release build` 与 `Docs site` 转为 `Finished`（绿点/计时/Stop 全部消失），纯事件 `Background process` 连续 2 次未列出后转为 `Ended` | 修前：`_brief/evidence/ios-before-terminal-stuck.png` / `.txt` / `ios-before-result.json`<br>修后：`_brief/evidence/ios-after-terminal-running.png` / `.txt`、`_brief/evidence/ios-after-terminal-finished.png` / `.txt` / `ios-e2e-results.json` |
| **2. Helper 丢弃 `subagent.complete`（`POST /api/mock/helpers/drop-complete {"drop": true}`）** | 无周期 `subagent.list` 对账，卡片永久停在 `running` | 4 个 helper 全部在零 `subagent.complete` 事件下通过周期 `subagent.list` 对账收敛，卡片折叠为 `Worked with 4 helpers`（无任何 running 文本） | `_brief/evidence/ios-after-helpers-running.png` / `.txt`<br>`_brief/evidence/ios-after-helpers-converged.png` / `.txt` / `ios-helpers-result.json` |
| **3. Gateway 重启（`POST /api/mock/restart-gateway` + 重置服务端进程表）** | 断连重挂后因缺 `profile` 导致列表失败仍卡 Running | 自动重连重挂后 `process.list` 收敛，所有原 Running 进程转为 `Ended` 且无 `Stop` 按钮 | `_brief/evidence/ios-after-restart-ended.png` / `.txt` / `ios-e2e-results.json` |

（测试结束后已将使用的 `iPhone 17` 模拟器正常 `shutdown`。）

---

## 6. 未验证部分与剩余风险

1. **iOS 实机与真实 gateway 长时间运行**：受限于本任务环境约束（不得连接真实 gateway 跑测试、不读凭据/Keychain、无真机部署），尚未在 iOS 真机上连接本机 8642 长跑数小时复验；待子霆部署 TestFlight / Mac Dev 后在真实多 profile 网关上做一次长跑确认。
2. **macOS GUI 实时无障碍树截屏**：自动化跑 macOS Hermes Dev 时宿主机处于 `screen_locked` 状态（`cua-driver` 返回 `screen_locked`，仅在其中一次抓到了锁屏前 `mac-before-terminal-*.png`），因此端到端 UI/AX 修前修后对比主要在 iOS Simulator 上完成（两平台共用同一套 `ConversationModel`、`HelperStore`、`ProcessTracker`、`HelperTracker`、`TerminalTabView`、`TeamView`）。
3. **服务端上游局限**：真实 `gateway/session_ancillary.py:693-713` 的 `process_snapshot` 不调 `process_registry.list_sessions()`。若某后台进程发生「直接子进程已退出但孙进程仍占着 stdout 管道（orphaned pipe）」或 gateway 重启恢复后的 detached PID 已死，在 `subagent.roster` 或显式 `process.poll` 触发服务端对账前，`session_ancillary.py` 自身仍可能上报 `status: "running"`。本次已在客户端接入 `LiveActivity` 侧 `subagent.roster`（服务端调了 `list_sessions()`）的交叉唤醒，但彻底消除该服务端窗口仍需上游 `hermes-agent` 在 `session_ancillary.py` 补齐对账。

---

## 7. 最终 Git 记录与工作树状态

`git log --oneline 4a597be..HEAD`（本交付文档提交前）：
```text
2f564f6 Docs: 更新 background-processes 与 helpers §1 行为契约（profile 路由、周期对账与有界收敛）
8acb4de Tests: 补齐后台进程与 Helper 终态同步及失败路径回归单测
518395b Mock: 对齐 Session Authority profile 校验与终态复现控制端点
45c7218 App: 修复 Inspector 后台进程与 Helper 卡片周期对账和异常收敛
d24ef04 HermesKit: 补齐 process/subagent 的 profile 路由与终态状态机收敛
cb8d419 Docs: 记录 issue #17 Inspector 与 Helper 终态同步根因审计
```

`git status --short`（未追踪临时脚本与证据均在 `_brief/`，已由 `.gitignore` 或隔离目录管理，工作树无多余改动）。

---

## 8. Rebase 后复验（父代理追加，2026-12-14 00:0x）

派单期间主干前进了 8 个提交（`68d8a87`「划词逐条评价」，同样修改 `ConversationModel.swift`）。本任务分支已 rebase 到 `68d8a87`，无冲突。

- **最终代码提交**：`c83720d`；本文件追加为 docs-only 提交。
- **全量测试**（rebase 后）：`HermesMarkdownTests` 97 + `HermesKitTests` **2,789**（主干新增 20 个测试）= **2,886 passed，0 failed**。
- **双端构建**（rebase 后）：macOS Debug 与 iOS Simulator Debug 均 `** BUILD SUCCEEDED **`，`Scripts/check-build-warnings.sh` 均为 `No warnings in our code.`。
- **iOS E2E**（rebase 后、最终代码树重跑）：3 个场景全部通过——`scenario1_processes.converged=true`、`scenario2_helpers_drop_complete.converged_without_complete_event=true`、`scenario3_gateway_restart.converged_after_restart=true`。
- **macOS 行为实测仍缺失**：宿主机屏幕锁定，`cua-driver` 无法驱动 GUI；macOS 仅有构建与共享模型代码的测试覆盖，需解锁后在真实多 profile 网关上补一次。

