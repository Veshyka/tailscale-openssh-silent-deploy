# Tailscale + OpenSSH 无人值守一键部署（单文件 · 可分发/开源版）

给 **Windows 10/11 电脑**用的静默部署脚本：自动安装 Tailscale 并入网、收起托盘、按需安装配置 OpenSSH Server（仅放行 tailnet 内 SSH）。**面向分发与开源**——脚本不内嵌任何账号、凭证或公钥，使用者按需注入自己的配置。仅在获得目标机主明确授权后使用；提权走 Windows 标准 UAC 弹窗（`Start-Process -Verb RunAs`，需本机管理员确认），**无任何提权漏洞 / UAC 绕过 / 病毒式行为**。

> **交付形态**：单个脚本 `一键部署.bat` + 本 `README.md`，共两个文件。脚本前半为批处理引导段，标记行 `#### POWERSHELL-BEGIN ####` 之后为内嵌 PowerShell 主体（全部部署逻辑）。
>
> **本 README 面向维护者/授权方**。脚本运行时打印给使用者的文字已柔和化，成功路径不描述后台收尾机制（见第七节）。

## 文件清单

| 文件 | 作用 |
|---|---|
| `一键部署.bat` | 单文件脚本：批处理引导段（管理员检测 + 标准 UAC 自提权）+ 内嵌 PowerShell 主体 |
| `README.md` | 本说明 |
| `authorized_key.txt`（可选，使用者自备） | 一行 SSH 公钥；放脚本同目录即被自动读取（见第五节） |

> **编码与语言**：文件整体 UTF-8（无 BOM）、CRLF。**批处理引导段为纯 ASCII 英文**（cmd 逐行按当前代码页解析，纯 ASCII 在 GBK/UTF-8 下都正确，杜绝中文被拆字节导致乱码命令）；`chcp 65001` 本身是 ASCII。**中文只在标记行之后的 PowerShell 主体**，由 PowerShell 按 UTF-8 显式读取，不受代码页影响。
>
> **不要改动标记行及其之前的引导段**；配置只改主体顶部「部署配置」区。

## 一、零硬编码设计（开源安全）

脚本**不含任何特定账号、token、公钥或主机标识**，全部凭证运行时注入：

- **入网凭证（auth key）**：不写死，运行时按多个来源自动选择（见第二节）。
- **API token**：绝不内嵌；仅路径 B 从环境变量 `TS_API_TOKEN` 读取（受控环境注入）。
- **SSH 公钥**：不写死；从同目录 `authorized_key.txt` 或配置区读取（见第五节）。没有有效公钥则**跳过 SSH 配置**，不会把任何人的公钥写进目标机。
- 全文不含特定邮箱、tailnet 名、主机名、账户名等标识；账户路径一律用环境变量（`%USERPROFILE%` 等）动态获取，兼容含特殊字符的账户名。

## 二、入网凭证如何获取（运行时自动选择）

主流程在装好 Tailscale 后调用 `Resolve-AuthKey`，**按以下顺序自动取第一个有效来源**；若机器已处于无人值守在线状态则直接跳过取 key（幂等，不重复消耗一次性 key）：

| 顺序 | 来源 | 函数 | 说明 |
|---|---|---|---|
| 路径 B | 环境变量 `TS_API_TOKEN` | `Request-AuthKeyFromApi` | 存在则 POST `https://api.tailscale.com/api/v2/tailnet/-/keys` 自助申请一次性 key。**全自动，仅限授权方在自己受控环境注入 token 时用**；token 不写进脚本、不进日志 |
| 路径 A-1 | 配置 `$KEY_ENDPOINT` | `Get-AuthKeyFromEndpoint` | 非空则 GET 该 URL，从返回内容提取 `tskey-auth-` key（授权方搭建的临时取 key 服务） |
| 路径 A-2 | 配置 `$KEY_FALLBACK` | `Resolve-AuthKeyCandidate` | 是合法 `tskey-auth-` 则直接用（分发前预填的一次性 key） |
| 路径 A-3 | 剪贴板 | `Get-AuthKeyFromClipboard` | `Get-Clipboard` 内容含合法 `tskey-auth-` 则用（**朋友复制 key 后双击即可，零手工粘贴**） |
| 都没有 | — | — | 温和提示「需要一个入网凭证才能继续…」，退出码 1，**不触发收尾**，保留现场可重试 |

**路径 B 申请格式**（已验证）：Basic Auth 用户名空、密码=token（手动拼 `Authorization: Basic base64(":"+token)`，规避 PSCredential 空用户名问题）；body 用 `ConvertTo-Json` 生成（无 BOM）：

```json
{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":true}}},"expirySeconds":3600}
```

> `create` 必须是**对象**而非 `true`；`preauthorized:true` 让设备免审批入网；`expirySeconds:3600` 即 key 一小时有效。

**配置区**（`一键部署.bat` 标记行之后主体顶部）：

```powershell
$KEY_ENDPOINT   = ''                  # 路径A-1：取 key 服务 URL，留空跳过
$KEY_FALLBACK   = '__AUTH_KEY__'      # 路径A-2：直填一次性 key，占位符/留空跳过
$SSH_PUBLIC_KEY = '__SSH_PUBLIC_KEY__' # SSH 公钥兜底占位符（优先 authorized_key.txt）
$REPORT_URL     = ''                  # 选填：公网回传 URL，留空跳过
# 路径B：环境变量 TS_API_TOKEN（不写在脚本里）
```

## 三、如何给朋友用（推荐：剪贴板零粘贴）

授权方（维护者）侧：

1. 在 Tailscale 管理后台（Settings → Keys）生成一个 **Auth key**：建议勾 Pre-approved（免审批）、一次性（Reusable 关）、设较短有效期。复制以 `tskey-auth-` 开头的 key。
2. 把 `一键部署.bat` 发给朋友；把 key 文本也发给朋友（任意聊天工具）。
3. （可选，要 SSH 的话）把自己的 SSH **公钥**发给朋友，让朋友存成 `authorized_key.txt` 放在 bat 同目录（见第五节）。

朋友侧：

1. **复制**授权方发来的 `tskey-auth-` key（整段复制即可，脚本会自动从中提取）。
2. 把 `一键部署.bat`（及可选的 `authorized_key.txt`）放任意文件夹，**双击** → UAC 点「是」。
3. 脚本自动从剪贴板取 key 入网，全程无需手工粘贴/编辑脚本。成功后窗口显示连接信息，约 15 秒后自动关闭。

> 也可由授权方预填 `$KEY_FALLBACK` 或搭 `$KEY_ENDPOINT` 取 key 服务，朋友连复制都省了；但预填 key 会随脚本分发，注意一次性 key 的有效期与泄露面。开源仓库里**不要**填真实 key。

## 四、如何配置自己的公钥（SSH 外置）

脚本按以下顺序取 SSH 公钥（`Resolve-SshPublicKey`）：

1. **同目录 `authorized_key.txt`**（优先）：一行标准公钥，如 `ssh-ed25519 AAAA... comment`。支持 ed25519 / rsa / ecdsa / sk- 类型。
2. **配置区 `$SSH_PUBLIC_KEY`**：把占位符 `__SSH_PUBLIC_KEY__` 换成自己的公钥。
3. 两者都没有有效公钥 → **温和跳过整个 SSH 部分**（Tailscale 入网仍完成），不会写入任何人的公钥。

生成自己的密钥对（在授权方自己机器上）：

```powershell
ssh-keygen -t ed25519 -C "your-comment"      # 生成 id_ed25519(私钥,自己留好) + id_ed25519.pub(公钥)
Get-Content $env:USERPROFILE\.ssh\id_ed25519.pub   # 这一行公钥放进 authorized_key.txt
```

- **授权方自用**：把自己的公钥放 `authorized_key.txt`。
- **开源给别人**：别人放**他们自己的**公钥；仓库里不要带任何真实公钥。
- 公钥不是秘密，但私钥务必自己保管；脚本只处理公钥。

## 五、部署流程（主流程按序编排，每步独立函数、返回成败并汇总）

| # | 函数 | 做什么 |
|---|---|---|
| 1 | `Install-Tailscale` | 从 `https://pkgs.tailscale.com/stable/` 动态解析最新 MSI 直链，下载并校验 Tailscale 官方 Authenticode 签名，`msiexec /i <msi> /qn /norestart` 静默安装；确认 `tailscale.exe` 存在。已安装则跳过 |
| — | `Resolve-AuthKey` | 运行时多源取入网凭证（第二节）；无凭证则温和停下 |
| 2 | `Connect-TailscaleNetwork` | `tailscale up --authkey=<key> --unattended --accept-dns=false`；轮询 `status --json` 直到 `Self.Online=true` 且 `BackendState=Running`（90 秒超时）。已在线则跳过 |
| 3 | `Set-TailscaleUnattended` | 校验/修正服务 `Tailscale`：Automatic + LocalSystem；校验 `WantRunning=true`、`LoggedOut=false`、`server-state.conf` 存在 → 开机自启、锁屏/PIN 界面可连 |
| 4 | `Hide-TailscaleTray` | **前提：第 2、3 步已成功**（函数内二次校验）。收起公共/当前账户启动目录的 `Tailscale.lnk`，兜底整理注册表 Run 项，收起托盘进程；随后验证服务仍 Running、Self 仍 Online |
| 5 | `Install-OpenSSHServer` / `Set-SshAuthorizedKeys` / `Set-SshFirewallRules` | **仅当有有效公钥时执行**（见下）；无公钥则整段跳过 |
| 6 | `Get-ConnectionInfo` / `Write-ConnectionReport` | 把 Tailscale IP、hostname、DNS name、sshd 状态、公钥指纹写日志并展示。**主路径：授权方入网后 SSH 直取** |
| 7 | `Send-ConnectionReport` | 预留公网回传：`$REPORT_URL` 非空时 POST 连接信息 JSON；留空跳过；失败仅温和提示 |
| 8 | `Invoke-SelfDestruct` | 全部成功后自动收尾（第七节，对使用者静默）；未完成则不触发，保留现场 |

### SSH 部分细节（第 5 步，有公钥才执行）

- `Get-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0`，未装则 `Add-WindowsCapability`（走 Windows Update，需联网）。
- `sshd` 设 Automatic 并启动；确保 `sshd_config` 含 `Match Group administrators → AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys`（缺失自动补写）。
- 公钥写入 `C:\ProgramData\ssh\administrators_authorized_keys` 和 `%USERPROFILE%\.ssh\authorized_keys`（环境变量取账户，兼容特殊字符账户名）。已存在则跳过（幂等）。
- `icacls` 收紧权限：`administrators_authorized_keys` 去继承、仅 Administrators + SYSTEM 完全控制；**用 SID（`*S-1-5-32-544` / `*S-1-5-18`）避免中文系统组名本地化问题**。
- 防火墙：先收紧默认宽规则 `OpenSSH-Server-In-TCP`（禁用），再建 `OpenSSH-Server-Tailscale-Only`：Inbound / Allow / TCP 22 / RemoteAddress `100.64.0.0/10` / Profile Any。**公网无法直接 SSH，只有 tailnet 内可连**。
- 管理员组账户 + 公钥在 `administrators_authorized_keys` ⇒ SSH 会话 Elevated=True。

## 六、如何验证成功

```powershell
& "C:\Program Files\Tailscale\tailscale.exe" status          # 应在线
Get-Service Tailscale, sshd                                   # 均应 Running（装了 SSH 时）
Get-CimInstance Win32_Service -Filter "Name='Tailscale'" | Select StartMode, StartName
Get-NetFirewallRule -DisplayName 'OpenSSH-Server-Tailscale-Only' | Select DisplayName, Enabled
```

- 托盘无图标无窗口；注销/重启到 PIN 界面后仍在线（无人值守生效）。
- 授权方侧：`ssh <账户名>@<Tailscale IP>` 免密登录（需配置了公钥）。
- tailnet 外 `Test-NetConnection <IP> -Port 22` 应失败（防火墙只放行 100.64.0.0/10）。

**提示**：
- SSH config 里含单引号的账户名必须写双引号：`User "name'with'quote"`（否则解析错）。
- 远程执行复杂 PowerShell 用 `-EncodedCommand`（UTF-16LE Base64）避免中文/引号问题：

```powershell
$cmd = 'Get-Service sshd; & "C:\Program Files\Tailscale\tailscale.exe" status'
[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
# 远程：powershell -EncodedCommand <Base64>
```

## 七、自动收尾机制（维护者技术说明）

> 仅供维护者了解。**脚本运行时打印给使用者的文字不描述此机制**：成功路径只显示「部署完成 + 连接信息」。

- **触发条件**：全部关键步骤成功才触发；任何一步未完成则保留脚本、临时安装包和 `deploy.log`（温和提示「临时文件先保留，方便稍后重试」），可重跑（幂等）。
- **实现**：`Invoke-SelfDestruct` 注册一次性计划任务 `TailscaleDeployCleanup`（SYSTEM），**10 秒后**启动 `cmd.exe` 处理脚本自身、临时 MSI（`%TEMP%`）、`deploy.log`，并尝试整理已空的部署目录（`rd` 只处理空目录）。
- **为什么用计划任务**：可靠处理"正在运行的脚本自身"，关窗/注销后仍执行。
- **重试**：每 5 秒一轮、共 3 轮（约 15 秒窗口）；最后 `schtasks /delete` 处理任务自身。引导段成功分支停留约 15 秒供记录连接信息后关窗。
- 函数名 `Invoke-SelfDestruct`、任务名 `TailscaleDeployCleanup` 为内部标识，保留不变；面向使用者文案一律柔和、不提机制。

## 八、如何回滚

```powershell
# 1. 退出 tailnet 并卸载 Tailscale
& "C:\Program Files\Tailscale\tailscale.exe" logout
# 卸载：设置→应用 找 Tailscale；或 msiexec /x <产品码> /qn

# 2. 恢复托盘：手动启动 tailscale-ipn.exe，或重装恢复启动快捷方式

# 3. 防火墙还原
Remove-NetFirewallRule -DisplayName 'OpenSSH-Server-Tailscale-Only'
Enable-NetFirewallRule -DisplayName 'OpenSSH-Server-In-TCP'   # 如需恢复默认宽规则

# 4. SSH 还原
Stop-Service sshd; Set-Service sshd -StartupType Disabled
Remove-Item 'C:\ProgramData\ssh\administrators_authorized_keys'
Remove-Item "$env:USERPROFILE\.ssh\authorized_keys"
# 彻底移除：Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0

# 5. 若自动收尾任务尚未执行，取消它
schtasks /delete /tn "TailscaleDeployCleanup" /f
```

另建议在 Tailscale 管理后台删除该设备节点、吊销用过的 auth key。脚本未改 Windows 登录密码、未动其他系统设置。

## 九、维护者复核要点

1. **凭证零硬编码**：脚本不含任何 token/key/公钥/账号标识；分发或开源前确认配置区是占位符（`__AUTH_KEY__` / `__SSH_PUBLIC_KEY__`）、`$KEY_ENDPOINT`/`$REPORT_URL` 为空、同目录无真实 `authorized_key.txt`。
2. **取 key 优先级**：路径 B(TS_API_TOKEN) → A-1(KEY_ENDPOINT) → A-2(KEY_FALLBACK) → A-3(剪贴板)；已入网则跳过。给朋友推荐剪贴板路径。
3. **路径 B 仅限受控环境**：`TS_API_TOKEN` 由环境变量注入，绝不写进脚本；开源仓库不带 token。
4. **SSH 公钥外置**：无有效公钥则跳过 SSH，不会误写他人公钥。
5. **单文件结构**：标记行前纯 ASCII 引导段、后中文主体；编辑只改主体顶部，保存保持 UTF-8。
6. **自动收尾**：成功才触发、10 秒延迟 + 3 轮重试、对使用者静默；未完成保留现场。
7. **收起托盘前提**：双重校验（主流程顺序 + 函数内），未就绪先保留托盘。
8. **MSI 动态解析 + 官方签名校验**：依赖 `pkgs.tailscale.com` 可达；签名异常中止。
9. **OpenSSH Capability 依赖 Windows Update**：WSUS/禁更新环境可能 0x800f0954，需放行或离线安装。

## 十、幂等与常见故障

- 已装 Tailscale → 跳过安装；已无人值守在线 → 跳过取 key/入网；公钥已存在 → 跳过写入；防火墙规则已存在 → 校正而非重复新建。未完成后直接重跑安全。

| 现象 | 排查 |
|---|---|
| 提示"未找到 PowerShell 主体标记" | 文件被截断/标记行被改；重新拷贝原始文件 |
| 中文乱码 | 文件被另存为 ANSI/GBK；改回 UTF-8 |
| 「需要一个入网凭证才能继续」 | 剪贴板无合法 key、配置未填、未注入 TS_API_TOKEN；按第二节提供凭证 |
| 第 1 步下载失败 | 能否访问 `pkgs.tailscale.com`；代理/防火墙 |
| msiexec 1603 | 看 `%TEMP%` MSI 日志；是否有残留旧版本/未提权 |
| 第 2 步 up 失败 | key 过期/已用过/格式错；后台 key 设置 |
| 第 5 步 0x800f0954 | WSUS 拦截 Capability，需放行 Windows Update |
| SSH 连不上 | tailnet 内是否 ping 通；防火墙是否只放行 100.64.0.0/10；公钥文件 ACL 是否被改宽（sshd StrictModes 拒绝） |
| 未配置公钥 | 正常：脚本跳过 SSH；如需 SSH 放 authorized_key.txt 后重跑 |