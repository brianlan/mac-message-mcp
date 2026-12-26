# mac-message-mcp

原生 Swift 实现的 macOS Apple Messages（信息）只读本地 MCP Server，完整落地 **“三层收口”安全架构**，同时适配 `agy`（Google Antigravity CLI）与 `codex`。零第三方 Swift 依赖。

---

## 架构概览（三层收口）

```text
agy / codex
   │  stdio (JSON-RPC 2.0)
   ▼
mac-message-mcp  (无 FDA 权限，仅负责 MCP 协议转发，不直接碰磁盘数据库)
   │  Unix Domain Socket (~/.local/state/mac-message-mcp/helper.sock, mode 0600, getpeereid UID 校验)
   ▼
MacMessageHelper.app  (由 launchd 独立拉起，独立签名 + 唯一持有 FDA 权限)
   │  SQLite3 ?mode=ro + PRAGMA query_only=ON (WAL 兼容)
   ▼
~/Library/Messages/chat.db  (只读；解码 attributedBody；时间窗 + 验证码过滤)
```

### 第一层：权限隔离（FDA 隔离 + 菜单栏总闸）
- **什么是 FDA？** FDA = **Full Disk Access（完全磁盘访问权限）**，位于 macOS `系统设置 → 隐私与安全性 → 完全磁盘访问权限`。
- macOS TCC 校验的是**责任进程（Responsible Process）**而不是子进程。如果终端直接拉起 `stdio` MCP 脚本，必须给整个终端开 FDA。
- 本项目将特权读取拆成独立签名的原生应用 `~/Applications/MacMessageHelper.app`，通过 `LaunchAgent` 由 `launchd` 独立启动，仅给该 Helper 授予 FDA；`agy`/`codex` 拉起的 `mac-message-mcp` 不需要任何 FDA 权限。
- **顶部菜单栏一键总闸 & 时间窗切换**：Helper 启动后会在 macOS 顶部菜单栏显示原生气泡图标（无 Dock 图标），并在 Finder/系统设置中配有专属 App 图标（[AppIcon.png](assets/AppIcon.png)）：
  - **实心气泡**：读取已开启；**带斜线气泡**：读取已暂停（所有 `list_chats` / `get_messages` / `search_messages` 请求直接返回 `READING_PAUSED`，完全不碰 `chat.db`，且 MCP/IPC 不提供远程恢复接口，只能由本机人工点击恢复）。
  - **时间窗快捷切换**：菜单栏可直接切换 **最近 1 天 / 最近 7 天 / 最近 30 天 / 所有时间（不限，对应 `max_lookback_days: 0`）**，即时生效并自动写回 `policy.json`。
  - **点击图标**：打开菜单切换「暂停读取 / 开启读取」、调整时间窗、查看策略与 FDA 状态、热重载 `policy.json` 或安全退出 Helper（退出后 `launchd` 不会强制复活）。
  - **快捷切换**：按住 `⌥ (Option)` 点击菜单栏图标可直接一键切换「开启 / 暂停读取」。
- Unix Socket 强制 `0700` 目录、`0600` 权限，且每次连接通过 `getpeereid()` 校验对端 UID 与当前用户一致。
- **闭环提醒**：安装并确认 Helper 正常工作后，请撤销日常终端（如 Terminal / iTerm2 / Ghostty / `zellij`）的 FDA 权限，第一层隔离才真正闭合。

### 第二层：数据最小化（在 Helper 内强制执行）
- **时间窗硬上限**：默认仅允许读取过去 **7 天**（`max_lookback_days: 7`）内的消息。即使 MCP 调用方传入 `days: 365` 或更早的 `after`，Helper 也会强制截断到最近 7 天。
- **自动剔除验证码（可选叠加短号过滤）**：先用纯 Swift `typedstream` 解析器解码 `attributedBody`（不调用不安全的 `NSUnarchiver`），再执行：
  - 内容过滤（默认开启 `filter_otp: true`）：中英文常见验证码/OTP 规则（如“验证码”“校验码”“verification code”“OTP”“G-123456”等），同时保留快递取件码、航班、账单等非验证码通知。
  - 短号过滤（默认关闭 `filter_short_codes: false`，可按需开启）：开启后一并拦截 `106*`、3~6 位短号（如 `10086`、`95533`、`22000`）、字母发件人等服务号。
- **支持 Unknown Senders 筛选**：`list_chats`、`get_messages`、`search_messages` 均支持可选参数 `sender_filter`（`"all"` / `"known"` / `"unknown"`），返回结果包含 `is_unknown_sender` 标记（对应 `chat.is_filtered == 1`）。
- **可选白名单/黑名单**：默认不启用按手机号/ID 的白名单（`allowlist_enabled: false`），随时可在 `policy.json` 按需开启或配置 `blocked_chat_identifiers`、`contact_aliases`。
- **不支持附件**：不访问 `~/Library/Messages/Attachments`，自动剔除 `U+FFFC` 附件占位符及纯附件空消息。

### 第三层：只读优先
- Helper 使用 `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI`（`file:...?mode=ro`）并执行 `PRAGMA query_only = ON`，兼容 WAL 模式实时读取最新消息且零写入风险。
- 代码中完全不包含任何发消息（AppleScript / Messages 自动化）逻辑。
- 所有 MCP 工具均标记 `readOnlyHint: true`：
  - `get_policy`：查看当前生效的安全策略摘要
  - `list_chats`：列出时间窗内有非过滤文本消息的会话
  - `get_messages`：按会话/时间范围读取消息（最新优先）
  - `search_messages`：对解码后的正文执行大小写不敏感检索（覆盖 `attributedBody`，绝不泄露验证码）

---

## 快速安装与使用

### 1. 构建、签名并安装 LaunchAgent

```bash
./scripts/install.sh
```

脚本会自动完成：
1. `swift build -c release` 编译 `MacMessageHelper` 与 `mac-message-mcp`
2. 打包 `~/Applications/MacMessageHelper.app` 并自动使用本机 `Apple Development` 证书签名（也可通过 `CODESIGN_IDENTITY="..."` 指定）
3. 安装无特权 CLI 到 `~/.local/bin/mac-message-mcp`
4. 生成默认策略 `~/.config/mac-message-mcp/policy.json`
5. 注册并启动 `~/Library/LaunchAgents/com.brianlan.mac-message-mcp.helper.plist`

### 2. 给 Helper 授予完全磁盘访问权限（FDA）

1. 打开 **系统设置 → 隐私与安全性 → 完全磁盘访问权限**
2. 点击左下角 **`+`**，选择 `~/Applications/MacMessageHelper.app` 并开启开关
3. 重启 Helper 进程让权限生效：
   ```bash
   launchctl kickstart -k gui/$(id -u)/com.brianlan.mac-message-mcp.helper
   ```
4. 验证连通性与策略：
   ```bash
   ~/.local/bin/mac-message-mcp --ping
   ```

### 3. 挂载到 `agy` 与 `codex`

预览命令或直接自动挂载：

```bash
./scripts/configure-clients.sh          # 仅打印命令
./scripts/configure-clients.sh --apply  # 自动注册到 agy 与 codex
```

手动命令参考：

```bash
# Antigravity CLI (agy)
agy mcp add imessage ~/.local/bin/mac-message-mcp

# Codex CLI (codex)
codex mcp add imessage -- ~/.local/bin/mac-message-mcp
```

---

## 策略配置（`policy.json`）

默认配置文件位于 `~/.config/mac-message-mcp/policy.json`（修改后需重启 Helper 生效）：

```json
{
  "max_lookback_days": 7,
  "default_lookback_days": 7,
  "filter_otp": true,
  "filter_short_codes": false,
  "allowlist_enabled": false,
  "allowed_chat_identifiers": [],
  "allowed_handles": [],
  "blocked_chat_identifiers": [],
  "contact_aliases": {},
  "max_limit": 50,
  "max_message_chars": 2000
}
```

### 进阶加固：防止本地 Agent 篡改策略文件

如果日常 Agent 拥有当前用户的 shell/文件写权限，可将策略放到系统目录并设为 `root` 只读。只要该文件存在，Helper 会**优先读取系统级策略**，忽略用户目录下的 `~/.config/mac-message-mcp/policy.json`：

```bash
sudo mkdir -p "/Library/Application Support/MacMessageMCP"
sudo cp ~/.config/mac-message-mcp/policy.json "/Library/Application Support/MacMessageMCP/policy.json"
sudo chown root:wheel "/Library/Application Support/MacMessageMCP/policy.json"
sudo chmod 644 "/Library/Application Support/MacMessageMCP/policy.json"
launchctl kickstart -k gui/$(id -u)/com.brianlan.mac-message-mcp.helper
```

---

## 开发与测试

```bash
./scripts/test.sh   # 自动适配仅安装 Command Line Tools 或完整 Xcode 的环境
```

卸载：

```bash
./scripts/uninstall.sh          # 保留 policy.json
./scripts/uninstall.sh --purge  # 同时清理策略与日志
```
