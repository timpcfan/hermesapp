# AUDIT — Issue #17：Inspector 终态同步（后台任务与 Helper 结束后仍显示 Running）

> 审计基线：`4a597be22f392e0306d4f6c7c076aa1481bfa73`（worktree `pilot/7e8a99e821a04f5a`）
> 服务端只读参考：`/Users/timpcfan/.hermes/hermes-agent/`（commit `7529c0153a`，v1.0.0）

---

## 1. 两条服务端传输路径与本机实际运行路径判定

### 1.1 本机正在运行的真实网关（只读核查）

通过 `ps -ww -p 56741` 与 `lsof -nP -a -p 56741 -iTCP -sTCP:LISTEN` 核查（未重启、未杀进程、未读凭据）：

- **进程**：PID `56741`（启动于 `Fri Dec 11 16:10:44 2026`），入口命令 `hermes gateway run --external-supervisor`。
- **监听端口**：
  - `127.0.0.1:8642`：API Server + 原生 `/api/ws`（`gateway/run_api.py:519-674`）
  - `127.0.0.1:9120`：Webapp Listener（`gateway/webapp_listener.py:34`），通过 `hermes_cli/web_server_session_relay.py:28-45`（默认 `dashboard.sessions=gateway`）将 `/api/ws` 中继到同一 Session Authority。
- **多 Profile 托管事实**：`lsof` 显示该进程同时打开了 7 个 profile 的 `state.db`：`default`（`~/.hermes/state.db`）以及 `paimon`、`hacker`、`work`、`money`、`travel`、`phone`（`~/.hermes/profiles/<name>/state.db`）。
- **结论**：子霆的 Mac / iOS 实际连接的是 **路径 A：Session Authority 路径（`gateway/session_controls.py` → `gateway/session_ancillary.py`）**，且运行在 **multiplexed 多 profile** 模式下。

### 1.2 两条服务端实现对比

| 维度 | 路径 A：Session Authority（本机真实路径） | 路径 B：Legacy Sidecar |
|---|---|---|
| 入口 | `gateway/run_api.py:578-674` → `gateway/session_controls.py:359-462` → `gateway/session_ancillary.py:25-36` | `tui_gateway/methods_tools.py:283-297` / `tui_gateway/methods_tools_processes.py:20-33` / `tui_gateway/methods_subagents.py:53-64` |
| 多 Profile 路由规则 | `gateway/session_controls.py:382-395` + `_sibling_for`（`237-263`）：**仅当 `params["profile"]` 存在时路由到 sibling authority；缺省一律落到 launch/default profile，非 default 会话直接返回 `4001 not_found`** | `tui_gateway/ws_legacy_fallback.py:90-120` / 单进程 session 表 |
| `process.list` 参数 | `session_ancillary.py:229`：`fields = {'session_id', 'profile'}`；合约 `tui_gateway/contracts/tools_commands.py:89-91` 明确支持 `profile: str \| None = None` | `methods_tools.py:283` + 合约 `ProcessListParams` 支持 `profile: str \| None = None` |
| `process.list` 返回字段 | `session_ancillary.py:708-713`：`session_id`, `command`（前 200 字符）, `status` (`"exited"` / `"running"`), `exit_code`, **`started_epoch`**, `exited_at`, `completion_reason`, `output_tail`（32 KB）。**无 `uptime_seconds`、`cwd`、`pid`、`output_preview`** | `process_registry.py:1969-2000` + `methods_tools_processes.py:31`：`session_id`, `command`, `cwd`, `pid`, `owner_task_id`, `started_at`, `uptime_seconds`, `status`, `output_preview`, `output_tail`（4 KB）, `exit_code`, `exited_at`, `completion_reason`, `notify_on_complete`, `persist_on_release` |
| 服务端退出对账 | `_owned_locked`（`session_ancillary.py:693-697`）直接读 `(*registry._running.values(), *registry._finished.values())` 的 `p.exited`，**不调 `list_sessions()`**，故不做 `_refresh_detached_session()` 与 `_reconcile_local_exit()` | `methods_tools_processes.py:28` 调 `process_registry.list_sessions()`，会触发 `_refresh_detached_session()`（`594-608`）与 `_reconcile_local_exit()`（`1498-1569`） |
| 进程归属过滤 vs 输出事件路由 | `local_desktop_ui.py:112-135` 推 `agent.terminal.output` 只按 `p.session_key`；但 `session_ancillary.py:681-697` 过滤 `process.list` 同时要求 `p.session_key in keys and (p.owner_task_id or p.task_id) in owners`（`owners` 仅含 session lineage + 当前 agent + **当前仍活跃的** subagents） | `methods_tools_processes.py:28-30` 仅按 `p.session_key in keys` |
| `subagent.list` 参数与返回 | `session_ancillary.py:229, 287-288, 643-649`：接受 `{'session_id', 'profile'}`；缺 `profile` 且为非 default profile 时直接 `4001 not_found`。返回 `{'subagents': [...], 'delegations': []}` | `methods_subagents.py:53-64`：返回 `{'subagents': [...], 'delegations': _failed_delegations(...)}`；合约 `SessionParams`（`common.py:237-241`）同样声明 `profile: str \| None = None` |
| `subagent.roster` | 不在 `session_controls.py` 中，经 `tui_gateway/ws.py:442` → `ws_legacy_fallback.py` 回落到 `methods_subagents.py:133-178`，支持 `profile` 并调 `process_registry.list_sessions()` | 同左 |

---

## 2. 原始响应与事件抓包证据（Mock `--hermes-version 1.0.0 --session-authority`，端口 20119/20642）

完整抓包文件：`_brief/probe_capture.json`（由 `_brief/probe_mock.py` 运行生成）。

### 2.1 `agent.terminal.output` 事件帧（仅含 `process_id` 和 `chunk`，不含 `command` 与进程名）

```json
{
  "jsonrpc": "2.0",
  "method": "event",
  "params": {
    "type": "agent.terminal.output",
    "session_id": "ad54d7ef",
    "seq": 8,
    "payload": {
      "process_id": "proc_fcafe88d8dfa",
      "chunk": "\u001b[2m> hermes-docs@1.3.0 docs:dev\u001b[0m\n"
    },
    "replay_epoch": "f85f7ff3ede94320bd3e62a7c6233d1f",
    "authority_epoch": 1,
    "execution_generation": 1
  }
}
```

### 2.2 `process.list` 原始响应（Mock / Legacy Sidecar 形态 vs Session Authority 形态）

Mock 抓包（运行中 → `/api/mock/processes/exit` 后）：

```json
{
  "session_id": "proc_fcafe88d8dfa",
  "command": "cd /Users/timpcfan/Code/hermes-docs && npm run docs:dev",
  "cwd": "/Users/timpcfan/Code/hermes-docs",
  "pid": 40000,
  "started_at": "2026-12-13T23:24:59",
  "uptime_seconds": 1,
  "status": "exited",
  "output_preview": "\u001b[2m> hermes-docs@1.3.0 docs:dev\u001b[0m\n\u001b[2m> astro dev --port 4321\u001b[0m\n\n",
  "output_tail": "\u001b[2m> hermes-docs@1.3.0 docs:dev\u001b[0m\n\u001b[2m> astro dev --port 4321\u001b[0m\n\n",
  "exit_code": 0,
  "exited_at": 1797175501.421742,
  "completion_reason": "exited"
}
```

对比真实 Session Authority（`gateway/session_ancillary.py:708-713`）输出形态：

```python
{
  "session_id": p.id,
  "command": p.command[:200],
  "status": "exited" if p.exited else "running",
  "exit_code": p.exit_code,
  "started_epoch": p.started_at,          # 注意：无 uptime_seconds / cwd / pid / output_preview
  "exited_at": p.exited_at or None,
  "completion_reason": p.completion_reason if p.exited else None,
  "output_tail": p.output_buffer[-32768:]
}
```

### 2.3 `subagent.list` 原始响应与 `subagent.start` 事件帧

```json
{
  "jsonrpc": "2.0",
  "id": "7",
  "result": {
    "subagents": [
      {
        "subagent_id": "sa-0-2f6cfb95",
        "parent_id": null,
        "depth": 0,
        "goal": "Audit the app targets for strict concurrency",
        "delegation_id": "deleg_a3f44e00",
        "model": "anthropic/claude-sonnet-4.6",
        "started_at": 1797175503.030535,
        "status": "running",
        "tool_count": 0,
        "last_tool": null,
        "accepting_steer": true
      }
    ],
    "delegations": []
  }
}
```

---

## 3. 症状族 1 根因分析（Inspector → Terminal 57 条全叫 `Background process` 且永不退出 Running）

### 3.1 [P0 核心根因] `process.list` 与 `process.kill` 漏传 `profile`，非默认 Profile 100% 失败

- **代码位置**：
  - `App/Model/ConversationModel.swift:2898-2901`（`listProcesses()`）
  - `App/Model/ConversationModel.swift:2918-2930`（`stopProcess(_:)`）
- **现状代码**：
  ```swift
  guard let roster = gatewayRoster, let runtime = runtimeSessionID,
        let result = try? await roster.request("process.list", ["session_id": .string(runtime)]),
        case .array(let rows)? = result["processes"] else { return }
  ```
- **对比同文件其他 RPC**：`session.resume`（`5584`）、`command.dispatch`（`2800`）、`complete.path`（`2870`）、`mediaParams`（`3709`）全部携带 `if let profile = gatewayProfile { params["profile"] = .string(profile) }`。唯有 `process.list` 与 `process.kill` 遗漏 `profile`。
- **完整因果链（直接解释 macOS `Terminal · 57` 全部叫 `Background process` + iOS 10h54m Running）**：
  1. `session.resume` 带了 `profile`，成功订阅了非默认 profile（如 `paimon` / `work` / `hacker`）的事件流；
  2. 后台进程输出时，服务端 `local_desktop_ui.py:133` 推 `agent.terminal.output {process_id, chunk}`；
  3. 客户端 `ConversationModel.receive`（`6519-6537`）调用 `processTracker.receiveOutput(chunk, for: id)`，在本地创建默认名为 `"Background process"`（`BackgroundProcess.swift:50`）、状态 `.running` 的条目，随后触发 `Task { await refreshProcesses() }`；
  4. `listProcesses()` 发送 `process.list {"session_id": runtime}` **不带 `profile`**；
  5. 服务端 `gateway/session_controls.py:382-401` 将其路由到默认 profile 的 authority，`session_ancillary.py:236-237` 找不到该 session，返回 **`4001 not_found`**；
  6. `listProcesses()` 用 `try?` 吞掉错误并直接 `return`；`stopProcess()` 同样漏传 `profile`，点 Stop 也会失败；
  7. 于是所有 57 个进程**从未通过 `process.list` 获得命令/名称，也从未被 `process.list` 翻面或裁剪**，永久停留在 `Background process` + 绿点 + 无限累加计时 + `Stop`。
- **为什么 Mock 之前没拦住**：`Tools/mock-hermes/backend.py:3225-3237` 只对 `prompt.submit` 做了 `check_authority_scope(params, runtime)`；`Tools/mock-hermes/processes.py:67-95` 与 `Tools/mock-hermes/helpers.py:70-74` 从未校验 `profile`！

### 3.2 [P0 根因] `listProcesses()` 对 RPC 失败静默 `return`，无错误分类、无重挂、无收敛

- **代码位置**：`App/Model/ConversationModel.swift:2898-2901`, `2949-2968`
- 当 `process.list` 返回 `4001 not_found` / `stale_generation`（会话被 reap、压缩、或重连后旧 runtime 失效），客户端既不重新 attach，也不对连续失败做退避或有界收敛；`watchProcesses()` 只是无限轮询同一个必定失败的请求。
- 当 `session.reclaimed`（`ConversationModel.swift:6594-6606`）将 `runtimeSessionID` 清为 `nil` 时，本地仍有 `.running` 进程，但 `listProcesses()` 每次遇到 `runtimeSessionID == nil` 都直接 `return`，本地条目永远冻结在 Running。

### 3.3 [P1 根因] `ProcessTracker.update` 缺失 `started_epoch` 且 `status` 判定过脆

- **代码位置**：`Packages/HermesKit/Sources/HermesKit/Processes/BackgroundProcess.swift:219-261`
- **问题 1（字段差异）**：line `224-227` 只读 `uptime_seconds`，未读 Session Authority 返回的 `started_epoch`（`session_ancillary.py:711`）。
- **问题 2（状态判定脆弱）**：line `235` 写死 `guard row["status"]?.stringValue == "exited" else { 当作 running }`。若 `status` 缺失、大小写不同、为其他终态值（`completed` / `finished` / `failed` / `killed` / `stopped` / `lost` / `terminated` / `error`），或行已携带 `exited_at > 0` / `exit_code != nil` / `completion_reason != nil`，客户端全部误判为 `.running`。

### 3.4 [P1 根因] 仅由 `agent.terminal.output` 创建的条目与迟到输出的边界

- **代码位置**：`Packages/HermesKit/Sources/HermesKit/Processes/BackgroundProcess.swift:162-217`
- 进程结束瞬间可能存在时序竞态：
  1. 刚启动时发出的 in-flight `process.list` 返回旧列表，若不含仅由事件创建的新条目，单次空列表不应误杀刚启动的进程；但连续 N 次（如 2 次）权威成功列表均不含它时必须收敛为 `.ended`；
  2. 已由权威列表判 `.ended` 的进程，若最后一块管道残余 `agent.terminal.output` 晚到（或 `flushOutput` 批处理延迟 100ms 落在 `apply(list:)` 之后），`receiveOutput` line `166-169` 会将其复活为 `.running`。如果后续未立即刷新或无有界收敛，进程会再次卡死在 Running。
- **补充**：`ConversationModel.swift:2902` 虽在 `apply(list:)` 前调了 `flushOutput()`，但 `listProcesses()` 期间到达或 `apply(list:)` 之后晚到的输出仍会触发复活，需要 `ProcessTracker` 区分“未获 list 确认的纯事件条目”与“已确认条目”并确保复活后立刻重新核实并在连续未列出时收敛。

### 3.5 [服务端差异记录（不改 gateway 源码，客户端防御）]

1. `gateway/session_ancillary.py:693-713` 的 `process_snapshot` 不调用 `process_registry.list_sessions()`，因此：
   - 缺少 `uptime_seconds`、`cwd`、`pid`、`output_preview`，改用 `started_epoch`（客户端必须兼容）；
   - 不主动触发 `_refresh_detached_session()` 与 `_reconcile_local_exit()`（若是孤儿管道/重启残留进程，上游 `p.exited` 可能滞后于实际子进程退出，而 `subagent.roster` 调了 `list_sessions()`，会顺带触发对账并反映在侧边栏计数中）。
2. `local_desktop_ui.py:112-135` 按 `session_key` 广播 `agent.terminal.output`，而 `session_ancillary.py:681-697` 按 `(session_key, owner_task_id)` 过滤 `process.list`。因此已退出子 agent 遗留的进程可能发过 `agent.terminal.output` 但不在 `process.list` 中——只要 `process.list` 正常带 `profile` 成功返回，客户端有界收敛策略就能把它从 `Background process (Running)` 翻面为 `Ended`。

---

## 4. 症状族 2 根因分析（Helper / Subagent 卡片停在 `N helper · 1 running` / `0 of N done` 且计时无限累积）

两条症状族**共享同一核心根因（漏传 `profile`）**，但 Helper 侧额外叠加了 **5 个独立的客户端缺陷**：

### 4.1 [P0 核心根因] `HelpersClient` 所有 `subagent.*` 方法漏传 `profile`

- **代码位置**：`Packages/HermesKit/Sources/HermesKit/Helpers/HelpersClient.swift:20-67`
- `list(sessionID:)`、`tail(sessionID:helperID:)`、`interrupt(sessionID:helperID:)`、`steer(sessionID:helperID:text:)` 全都未传 `profile`。
- 在多 profile 的 Session Authority 网关上，非默认 profile 的 `subagent.list` 全部返回 `4001 not_found`，被 `HelperStore.reconcile()`（`App/Model/HelperStore.swift:209-211`）的空 `catch {}` 静默吞掉！

### 4.2 [P0 根因] `HelperStore` 没有任何周期性 `subagent.list` 对账机制

- **代码位置**：`App/Model/HelperStore.swift:200-212`、`App/Model/ConversationModel.swift:5611`
- 全仓只有 `attachGatewayChat()` 调用过一次 `helpers.reconcile()`！
- 只要在已连接的会话中发生任意一次 `subagent.complete` 丢失（网络抖动、`replay_gap`、压缩切换、服务端未发出或早于订阅发出），或者那唯一一次 `reconcile()` 失败，**之后永远不会再请求 `subagent.list`**！`HelperStateLabel` 的 `TimelineView` 每秒累加，于是卡片一直停在 `1 running`、`0 of N done`，计时从 `7:19` 跑到 `1:26:05`。
- 对比 Hermes Desktop 参考实现（`apps/desktop/src/app/chat/composer/status-stack/hidden-pane-subagent-polls.test.tsx:40`）：Desktop 在有活跃 helper 时每 5 秒轮询 `subagent.list`。

### 4.3 [P0 根因] `HelperTracker.reconcile` 在 `runtimeSessionID` 变更后永久跳过整个 Team

- **代码位置**：`Packages/HermesKit/Sources/HermesKit/Helpers/HelperTracker.swift:211-212`
  ```swift
  for teamID in teamOrder {
      guard var team = teams[teamID], sessionID == nil || team.sessionID == nil || team.sessionID == sessionID else { continue }
  ```
- `HelperStore` 本身就是每个 `ConversationModel` 独享的实例（所有 team 都属于当前聊天）。
- 当 socket 断连重连、gateway 重启或 session 压缩后，`session.resume` 返回了新的 `runtimeSessionID`（例如 `rt2 != rt1`）。此时 `attachGatewayChat()` 调 `helpers.reconcile()` 传入 `sessionID = "rt2"`，但旧 team 的 `team.sessionID` 仍是 `"rt1"`。
- line `212` 直接 `continue` 跳过整个旧 team！即使 `subagent.list` 成功返回 `{"subagents": [], "delegations": []}`，旧 team 里的所有 helper 也**永远停在 `.running`**。

### 4.4 [P0 根因] `BotChat` 直接跳过 `helpers.reconcile()`

- **代码位置**：`App/Model/ConversationModel.swift:5611`
  ```swift
  if !isBotChat { Task { await helpers.reconcile() } }
  ```
- 但 `ConversationModel.receive`（`6454-6460`）对 BotChat 和普通聊天一视同仁地接收 `subagent.*` 与 `delegate_task` 事件！因此 BotChat（如 Paimon / Work）中的 helper 在重连或重开时**彻底跳过对账**。

### 4.5 [P1 根因] `HelperTracker.reconcile` 对 `subagents` 中非 live 状态行处理错误

- **代码位置**：`Packages/HermesKit/Sources/HermesKit/Helpers/HelperTracker.swift:194-209`
- line `196` 在解析 `status` 之前就无条件 `live.insert(id)`，且 line `207` 无条件 `team.finishedAt = nil`。若快照中某行 `status` 已为终态（如 `completed` / `failed` / `timeout` / `interrupted`），它仍被当作 live 计入 `anyListed`，阻止同队 `queued` 成员收敛并抹掉 `team.finishedAt`。

### 4.6 [P1 根因] 缺少多处辅助对账入口

- `HelperStore.stop(_ helper:)`（`226-227`）：当 `subagent.interrupt` 返回 `found == false`（服务端明确回答 "It had already finished."）时，只设置 toast，既未收敛状态也未触发 `reconcile()`。
- `TeamView`（`App/Views/Helpers/TeamViews.swift:216`）：打开 Team 面板时仅调用 `store.loadStatus()`，未调用 `store.reconcile()`。
- `ConversationModel.screenChanged(shown: true)`（`2935-2947`）仅唤醒 `watchProcesses`，未唤醒 helper 对账。
- `LiveActivity.swift:647-652`（`LiveWorkRoster`）：当 `subagent.roster` 已新鲜确认某会话 `subagents == 0` / `processes == 0` 且时间戳晚于会话的 `lastEventAt` / `lastProcessListAt` 时，侧边栏已归零，但未通知该会话触发一次 `helpers.reconcile()` / `refreshProcesses()` 收敛卡片与 Inspector。

---

## 5. 为什么 #8 的 10 行修复（`6ca155af`）完全覆盖不到本次路径

`git show 6ca155af` 只修改了 `App/Model/ConversationModel.swift` 两处共 10 行：

1. `flushOutput()`（`355-357`）：当 `receiveOutput` 使进程处于 `.running` 时调 `watchProcesses(lookingNow: true)`；
2. `attachGatewayChat()`（`5682`）：重连 attach 后若 `processTracker` 有 `.running` 进程则调 `Task { await refreshProcesses() }`。

它未能解决 #17 的**四个决定性原因**：

1. **前置假设不成立**：`6ca155af` 假设 `refreshProcesses()` → `listProcesses()` 能够成功拿到 `process.list`。但在多 profile Session Authority 网关上，`listProcesses()` 漏传 `profile` 导致 100% 返回 `4001 not_found` 并被 `try?` 静默丢弃——无论 `watchProcesses` 轮询多少次、重连后触发多少次，状态永远不更新。
2. **完全未覆盖字段与状态防御**：未读取 Session Authority 的 `started_epoch`，未加固 `status` 缺失/非 `"exited"` 判定，未处理 `listProcesses()` 失败收敛与 `session.reclaimed` 断链。
3. **完全未触及症状族 2（Helpers）**：`HelpersClient` 漏传 `profile`、`HelperStore` 无周期对账、`HelperTracker.reconcile` 在 `runtimeSessionID` 变更后跳过旧 team、`BotChat` 跳过 `reconcile()` 全部原封不动。
4. **缺少失败路径回归测试与真实多 profile mock 校验**：`Tools/mock-hermes/processes.py` 与 `helpers.py` 未校验 `profile`，且 #8 验收未覆盖非默认 profile / 失败路径 / iOS 实机。

---

## 6. 修复方案设计摘要（客户端 + Mock + 测试）

1. **进程终态同步（`BackgroundProcess.swift` + `ConversationModel.swift` + `LiveActivity.swift`）**：
   - `listProcesses()` 与 `stopProcess()` 在有 `gatewayProfile` 时携带 `profile`（与 `session.resume` / `command.dispatch` 一致，并在老网关 `4000 invalid_params` 时回退不带 `profile` 重试一次，保证向后兼容）；
   - `ProcessTracker.update`：支持 `started_epoch`（无 `uptime_seconds` 时回退）与容错终态识别（终态状态词大小写无关、或存在 `exited_at > 0` / `exit_code != nil` / `completion_reason != nil`）；
   - `ProcessTracker` 引入“纯输出事件未获列表确认（`unconfirmed`）”跟踪：纯由 `receiveOutput` 创建、从未被 `process.list` 或 `link` 确认的条目，在连续 `unconfirmedMissLimit`（默认 2）次成功 `process.list` 均不含它后收敛为 `.ended`（避免第 1 次 in-flight 旧列表误杀刚启动进程，同时保证 5s 后必然收敛）；已有 list/link 确认的条目在成功列表不含它时立即收敛（保持与既有测试和规范一致）；
   - `ProcessTracker` 支持权威失败收敛（如 `not_found` / `stale_generation` 重挂后仍不在列表、或网关重启/连续不可恢复失败、或 `session.reclaimed` 后的终态收敛）；
   - `ConversationModel.listProcesses()` 区分错误类型：遇到 `not_found`/`stale_generation`/`permission_denied` 触发一次 re-attach（`attachGatewayChat`）后重试，连续失败带指数退避且在有界重试耗尽/不可恢复时收敛或停止虚假 Running；`stopProcess()` 返回 `already_exited` / `not_found` 时立即收敛并刷新列表；
   - `LiveActivity` 在 `subagent.roster` 刷新出某已 attach 会话计数低于本地运行数时，主动触发该会话的 `refreshProcesses()` / `helpers.reconcile()`。
2. **Helper 生命周期对账（`HelpersClient.swift` + `HelperTracker.swift` + `HelperStore.swift` + `ConversationModel.swift` + `TeamViews.swift`）**：
   - `HelpersClient` 的 `list` / `tail` / `interrupt` / `steer` 支持可选 `profile: String? = nil` 参数（并在老网关 4000 时回退不带 `profile` 重试）；`HelperStore` 传入 `conversation?.chatProfile`；
   - 修复 `HelperTracker.reconcile`：不再因 `team.sessionID != sessionID` 跳过当前会话的历史 team（`HelperStore` 本就按会话隔离，压缩/重连后新 `runtimeSessionID` 的快照同样权威代表本会话的活跃子 agent）；同时修复 `subagents` 含非 live 状态行时的 `live` 集合与 `finishedAt` 处理；新增 `reconcile(absentSession:)` / 失败收敛辅助；
   - `HelperStore` 增加周期性 `subagent.list` 轮询（有 live helper 时：在屏每 5s，后台/离屏每 30s，与 `watchProcesses` 一致；失败指数退避；`cancelAll()` / 断连清理，重连与 `screenChanged(shown: true)` 恢复）；
   - `ConversationModel.attachGatewayChat()` 移除 `!isBotChat` 限制，让 BotChat 同样执行 `helpers.reconcile()`；`session.reclaimed` 时收敛或重挂；
   - `HelperStore.stop(_:)` 收到 `found == false` 时立即将目标 helper 标记完成并触发 `reconcile()`；`TeamView` 打开时触发 `store.reconcile()`。
3. **Mock 忠实度补齐（`Tools/mock-hermes/processes.py` + `Tools/mock-hermes/helpers.py`）**：
   - 在 `--session-authority` 下对 `process.list` / `process.kill` / `subagent.list` / `subagent.tail` / `subagent.interrupt` / `subagent.steer` 校验 `profile`（与 `backend.py:check_authority_scope` 对齐，缺 `profile` 访问非默认 profile 返回 `4001 not_found`）；
   - `processes.py` 在 `--session-authority` 下返回 `started_epoch`（并支持模拟 Session Authority 精简字段形态）与 `/api/mock/helpers/drop-complete`（或模拟丢失 `subagent.complete`）用于端到端复现验收。
4. **Swift Testing 单测（`Packages/HermesKit/Tests/HermesKitTests/`）**：
   - 覆盖所有失败路径、字段差异、未确认纯事件条目有界收敛、重连换 `runtimeSessionID` 对账、终态 `subagents` 行、`HelpersClient` 携带 `profile` 等，并验证新单测在基线代码上失败、修复后通过。
