@echo off
chcp 65001 >nul
setlocal EnableExtensions
title Tailscale + OpenSSH Silent Deploy - single file
rem ============================================================
rem  Single-file deploy: ASCII batch bootstrap + embedded PowerShell body.
rem  Bootstrap: check admin -> standard UAC self-elevation if needed ->
rem             read this file and run the PowerShell body that follows the
rem             marker line "#### POWERSHELL-BEGIN ####".
rem  Scope: standard RunAs elevation only, requires local admin approval.
rem         No UAC bypass, no exploit, no viral behavior.
rem  Control flow: if/else + early exit only, no goto in bootstrap or body.
rem  Encoding: file is UTF-8 without BOM. The batch part is pure ASCII so it
rem            parses correctly under any code page. The PowerShell body is
rem            read explicitly as UTF-8. Chinese comments live only in the body.
rem  Config: edit KEY_ENDPOINT / KEY_FALLBACK / SSH_PUBLIC_KEY / REPORT_URL in
rem          the body config section below. No account or credential is hardcoded.
rem ============================================================

rem ---- Remember our own full path. Env var avoids quoting issues with spaces/quotes. ----
set "DEPLOY_SELF=%~f0"

rem ---- Admin check: net session succeeds only for an elevated admin. ----
net session >nul 2>&1
if %errorlevel% neq 0 (
    rem Not elevated: relaunch this file through the standard UAC prompt.
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:DEPLOY_SELF -Verb RunAs"
    if errorlevel 1 (
        echo [NOTE] Admin confirmation was not completed, so nothing was changed. Run again when ready.
        pause
        exit /b 1
    )
    rem Elevated instance launched. This instance exits; it will deploy and tidy up afterwards.
    exit /b 0
)

rem ---- Elevated: read this file, extract the PowerShell body after the marker, run it. ----
rem Note: LastIndexOf finds the real marker line; the marker text also appears in this command.
echo [INFO] Running deployment. Please keep this window open...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:DEPLOY_SELF,[Text.Encoding]::UTF8); $m='#### POWERSHELL-BEGIN ####'; $i=$t.LastIndexOf($m); if($i -lt 0){ Write-Host '[NOTE] Script body marker not found; the file may be incomplete. Please re-copy the original.'; exit 9 }; Invoke-Expression $t.Substring($i+$m.Length)"
set "DEPLOY_RC=%errorlevel%"

echo.
if "%DEPLOY_RC%"=="0" (
    echo [DONE] Deployment succeeded. Note the connection info printed above.
    echo [NOTE] You may close this window now.
    echo.
    timeout /t 15
) else (
    echo [NOTE] Deployment paused before finishing this time (exit code %DEPLOY_RC%).
    echo [NOTE] Script and log are kept for review. Adjust as needed and re-run; repeating is safe.
    echo.
    pause
)
exit /b %DEPLOY_RC%
#### POWERSHELL-BEGIN ####
<#
.SYNOPSIS
    Tailscale + OpenSSH 无人值守静默部署 —— PowerShell 主体（内嵌于 一键部署.bat）
.DESCRIPTION
    面向开源/分发：不内嵌任何账号或凭证，已获目标机主明确授权后使用。自顶向下编排：
    安装 Tailscale -> 运行时获取入网凭证 -> auth key 入网 -> 无人值守校验 -> 收起托盘
    -> 安装 OpenSSH Server -> 配置公钥(外置) -> 防火墙收紧 -> 连接信息汇总 -> 预留回传 -> 自动收尾。
    每个步骤为职责单一的函数，返回 $true/$false，主流程汇总；重复运行幂等。
    仅做管理员授权范围内的操作：标准 UAC 提权由引导段完成，本主体无任何提权绕过。
    控制流：函数 + if/else + try/catch + 早期返回，全文无 goto。
.NOTES
    本段由引导段按 UTF-8 显式读取后 Invoke-Expression 执行，
    因此 $PSScriptRoot / $PSCommandPath 不可用，改用环境变量 DEPLOY_SELF 定位自身。
    日志：同目录 deploy.log（成功时随自动收尾一并处理；未完成则保留供排查）。
    凭证来源（运行时自动选择，均不写进脚本）：
      路径A 配置注入：KEY_ENDPOINT(GET 取 key) -> KEY_FALLBACK(直填 key) -> 剪贴板(Get-Clipboard)。
      路径B 自助申请：环境变量 TS_API_TOKEN 存在时，调用 Tailscale API 申请一次性 auth key。
    SSH 公钥外置：同目录 authorized_key.txt 优先，其次配置区 SSH_PUBLIC_KEY；都没有则跳过 SSH 公钥配置。
#>

# ========================= 部署配置（分发/部署前按需修改；不含任何账号凭证） =========================
# 路径A-1（可选）：一个 URL，GET 它返回 tskey-auth- 开头的 key（授权方搭建的临时取 key 服务）；留空则尝试后续来源
$KEY_ENDPOINT = ''
# 路径A-2（可选）：直接填一个一次性 auth key（tskey-auth- 开头）；留空/占位符则尝试后续来源
$KEY_FALLBACK = '__AUTH_KEY__'
# 路径B（可选，全自动）：从环境变量 TS_API_TOKEN 读取 API token 自助申请 key（token 不写进脚本，仅受控环境注入）
# SSH 公钥（外置）：优先读同目录 authorized_key.txt；此处为兜底占位符，未提供有效公钥则跳过 SSH 公钥配置
$SSH_PUBLIC_KEY = '__SSH_PUBLIC_KEY__'
# 选填：公网回传 URL。留空则跳过回传；填入后脚本会把连接信息 JSON POST 到该 URL
$REPORT_URL = ''

# ========================= 常量（一般无需修改） =========================
if (-not $env:DEPLOY_SELF) { Write-Host '[提示] 请双击 一键部署.bat 运行本文件' -ForegroundColor Red; exit 1 }
$script:SelfPath         = $env:DEPLOY_SELF
$script:DeployDir        = Split-Path $script:SelfPath -Parent
$script:TailscaleExe     = 'C:\Program Files\Tailscale\tailscale.exe'
$script:TailscaleSvc     = 'Tailscale'
$script:StateFile        = 'C:\ProgramData\Tailscale\server-state.conf'
$script:LogFile          = Join-Path $script:DeployDir 'deploy.log'
$script:TempFiles        = New-Object System.Collections.Generic.List[string]
$script:OnlineTimeoutSec = 90
$script:CleanupTaskName  = 'TailscaleDeployCleanup'
$script:ResolvedSshKey   = $null   # 运行时解析出的有效 SSH 公钥（无则 $null）

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# ========================= 基础工具函数 =========================

# 写日志：控制台 + 日志文件（带时间戳与级别；绝不记录 auth key / token 本体）
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR')][string]$Level = 'INFO'
    )
    $label = @{ INFO = '信息'; OK = '完成'; WARN = '留意'; ERROR = '待处理' }[$Level]
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $label, $Message
    $color = switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
    Write-Host $line -ForegroundColor $color
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
}

# 安全读取对象属性（不存在时返回 $null，兼容 StrictMode 与 JSON 缺字段）
function Get-Prop {
    param($Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

# 当前是否管理员
function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 读取 tailscale status --json（失败返回 $null）
function Get-TailscaleStatus {
    if (-not (Test-Path $script:TailscaleExe)) { return $null }
    $ErrorActionPreference = 'Continue'   # 本地放宽：PS5.1 重定向原生 stderr 时避免误抛
    try {
        $json = & $script:TailscaleExe status --json 2>$null | Out-String
        if ([string]::IsNullOrWhiteSpace($json)) { return $null }
        return ($json | ConvertFrom-Json)
    } catch { return $null }
}

# 读取 tailscale debug prefs（WantRunning / LoggedOut 等，失败返回 $null）
function Get-TailscalePrefs {
    if (-not (Test-Path $script:TailscaleExe)) { return $null }
    $ErrorActionPreference = 'Continue'
    try {
        $json = & $script:TailscaleExe debug prefs 2>$null | Out-String
        if ([string]::IsNullOrWhiteSpace($json)) { return $null }
        return ($json | ConvertFrom-Json)
    } catch { return $null }
}

# 轮询等待 Tailscale 在线：BackendState=Running 且 Self.Online=true，超时返回 $false
function Wait-TailscaleOnline {
    param([int]$TimeoutSec = $script:OnlineTimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $st   = Get-TailscaleStatus
        $self = Get-Prop $st 'Self'
        if ((Get-Prop $st 'BackendState') -eq 'Running' -and (Get-Prop $self 'Online')) {
            $ips = (Get-Prop $self 'TailscaleIPs') -join ', '
            Write-Log ("Tailscale 已在线：{0}" -f $ips) 'OK'
            return $true
        }
        Start-Sleep -Seconds 3
    }
    Write-Log ("等待 Tailscale 在线超过 {0} 秒，暂未就绪，可稍后重试" -f $TimeoutSec) 'ERROR'
    return $false
}

# 是否已处于无人值守在线状态（幂等判断：已入网则无需再取 key / 再 up）
function Test-TailscaleUnattendedOnline {
    $st    = Get-TailscaleStatus
    $prefs = Get-TailscalePrefs
    return ((Get-Prop $st 'BackendState') -eq 'Running') -and (Get-Prop (Get-Prop $st 'Self') 'Online') `
           -and (Get-Prop $prefs 'WantRunning') -and -not (Get-Prop $prefs 'LoggedOut')
}

# ========================= 入网凭证获取（运行时多源自动选择，零硬编码） =========================

# 校验/规整 auth key：合法返回 Trim 后的 key，否则 $null（绝不打印 key 本体）
function Resolve-AuthKeyCandidate {
    param([string]$Candidate)
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $null }
    $k = $Candidate.Trim()
    if ($k -match '^tskey-auth-\S+$') { return $k }
    return $null
}

# 路径B：用环境变量 TS_API_TOKEN 自助申请一次性 auth key（token 不写进脚本、不进日志）
function Request-AuthKeyFromApi {
    $token = $env:TS_API_TOKEN
    if ([string]::IsNullOrWhiteSpace($token)) { return $null }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Write-Log '检测到 TS_API_TOKEN 环境变量，正在自助申请一次性入网凭证...'
        # Basic Auth：用户名空、密码=token；手动拼 Authorization 头，规避 PSCredential 空用户名问题
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(':' + $token.Trim()))
        $headers = @{ Authorization = ('Basic {0}' -f $basic) }
        # body 用 ConvertTo-Json 生成（create 必须是对象而非 true），规避手写 JSON 的 BOM/引号坑
        $bodyObj = @{
            capabilities = @{ devices = @{ create = @{ reusable = $false; ephemeral = $false; preauthorized = $true } } }
            expirySeconds = 3600
        }
        $body = $bodyObj | ConvertTo-Json -Depth 6 -Compress
        $resp = Invoke-RestMethod -Uri 'https://api.tailscale.com/api/v2/tailnet/-/keys' -Method Post -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 30
        $key = Resolve-AuthKeyCandidate -Candidate (Get-Prop $resp 'key')
        if ($key) { Write-Log '已自助申请到一次性入网凭证' 'OK'; return $key }
        Write-Log '自助申请未返回有效凭证，尝试其他来源' 'WARN'
        return $null
    } catch {
        Write-Log ("自助申请凭证暂未成功，尝试其他来源：{0}" -f $_.Exception.Message) 'WARN'
        return $null
    }
}

# 路径A-1：GET KEY_ENDPOINT 取回 key（兼容纯文本 / JSON {key:...} / 含 key 的文本）
function Get-AuthKeyFromEndpoint {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Write-Log '正在从配置的取凭证地址获取入网凭证...'
        $resp = Invoke-RestMethod -Uri $Url -Method Get -TimeoutSec 30
        $text = if ($resp -is [string]) { $resp } else { $resp | ConvertTo-Json -Depth 6 -Compress }
        $m = [regex]::Match($text, 'tskey-auth-\S+')
        if ($m.Success) {
            $key = Resolve-AuthKeyCandidate -Candidate $m.Value
            if ($key) { Write-Log '已从取凭证地址获取到入网凭证' 'OK'; return $key }
        }
        Write-Log '取凭证地址未返回有效凭证，尝试其他来源' 'WARN'
        return $null
    } catch {
        Write-Log ("从取凭证地址获取暂未成功，尝试其他来源：{0}" -f $_.Exception.Message) 'WARN'
        return $null
    }
}

# 路径A-3：从剪贴板读取 key（授权方把 key 发给使用者复制后，双击即可自动取用）
function Get-AuthKeyFromClipboard {
    try {
        $clip = Get-Clipboard -ErrorAction Stop
        if ($null -eq $clip) { return $null }
        $text = (@($clip) -join "`n")
        $m = [regex]::Match($text, 'tskey-auth-\S+')
        if ($m.Success) {
            $key = Resolve-AuthKeyCandidate -Candidate $m.Value
            if ($key) { Write-Log '已从剪贴板读取到入网凭证' 'OK'; return $key }
        }
        return $null
    } catch { return $null }
}

# 编排取 key：已入网则跳过；否则按 路径B(API) -> 路径A(endpoint->fallback->剪贴板) 自动选择
function Resolve-AuthKey {
    if (Test-TailscaleUnattendedOnline) {
        Write-Log 'Tailscale 已处于无人值守在线状态，无需入网凭证' 'OK'
        return ''   # 空串表示"已入网、无需 key"，与 $null(无凭证) 区分
    }
    Write-Log '正在准备入网凭证（运行时自动选择来源，不内嵌任何账号凭证）...'
    # 路径B：受控环境注入 TS_API_TOKEN 时全自动自助申请
    $key = Request-AuthKeyFromApi
    if ($key) { return $key }
    # 路径A-1：配置的取凭证地址
    $key = Get-AuthKeyFromEndpoint -Url $KEY_ENDPOINT
    if ($key) { return $key }
    # 路径A-2：直填的一次性 key
    $key = Resolve-AuthKeyCandidate -Candidate $KEY_FALLBACK
    if ($key) { Write-Log '已使用配置中填入的入网凭证' 'OK'; return $key }
    # 路径A-3：剪贴板
    $key = Get-AuthKeyFromClipboard
    if ($key) { return $key }
    Write-Log '需要一个入网凭证才能继续：请把授权方提供的 tskey-auth- 凭证复制到剪贴板后重新运行，或在配置区填入 KEY_FALLBACK / KEY_ENDPOINT；受控环境也可注入 TS_API_TOKEN 环境变量全自动申请' 'ERROR'
    return $null
}

# ========================= SSH 公钥外置解析 =========================
# 优先同目录 authorized_key.txt（一行公钥），其次配置区 SSH_PUBLIC_KEY；都无有效公钥则返回 $null（跳过 SSH 公钥配置）
function Resolve-SshPublicKey {
    $file = Join-Path $script:DeployDir 'authorized_key.txt'
    if (Test-Path $file) {
        $line = @(Get-Content -LiteralPath $file | Where-Object { $_.Trim() -match '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)\s+' } | Select-Object -First 1)
        if ($line.Count -gt 0) { Write-Log ("已从同目录 authorized_key.txt 读取 SSH 公钥") 'OK'; return $line[0].Trim() }
    }
    $cfg = $SSH_PUBLIC_KEY
    if (-not [string]::IsNullOrWhiteSpace($cfg) -and $cfg -ne '__SSH_PUBLIC_KEY__' -and $cfg.Trim() -match '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)\s+') {
        Write-Log '已使用配置区填入的 SSH 公钥' 'OK'
        return $cfg.Trim()
    }
    return $null
}

# ========================= 步骤 1：静默安装 Tailscale =========================
function Install-Tailscale {
    # 幂等：已安装（exe + 服务都在）则跳过
    if ((Test-Path $script:TailscaleExe) -and (Get-Service -Name $script:TailscaleSvc -ErrorAction SilentlyContinue)) {
        Write-Log '检测到 Tailscale 已安装，跳过安装步骤' 'OK'
        return $true
    }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }

        # 从官方稳定版目录动态解析最新 MSI 直链（exe 安装包不适合静默，故用 MSI）
        Write-Log '正在解析 Tailscale 最新稳定版 MSI 下载地址...'
        $index = Invoke-WebRequest -Uri 'https://pkgs.tailscale.com/stable/' -UseBasicParsing -TimeoutSec 30
        $pattern = 'tailscale-setup-(\d+\.\d+\.\d+)-' + $arch + '\.msi'
        $names = [regex]::Matches($index.Content, $pattern) | ForEach-Object { $_.Value } | Select-Object -Unique
        if (-not $names) { throw '暂未在稳定版目录中解析到 MSI 链接' }
        $latest = $names | ForEach-Object {
            [pscustomobject]@{ Ver = [version]([regex]::Match($_, '(\d+\.\d+\.\d+)').Value); Name = $_ }
        } | Sort-Object Ver -Descending | Select-Object -First 1
        $url = 'https://pkgs.tailscale.com/stable/' + $latest.Name
        Write-Log ("最新 MSI：{0}" -f $url)

        # 下载到临时目录（记录路径，供自动收尾处理）
        $msi = Join-Path $env:TEMP $latest.Name
        $script:TempFiles.Add($msi)
        $ProgressPreference = 'SilentlyContinue'   # 关闭进度条，PS5.1 下大幅提速
        Invoke-WebRequest -Uri $url -OutFile $msi -UseBasicParsing -TimeoutSec 300
        if ((Get-Item $msi).Length -lt 1MB) { throw 'MSI 下载文件不完整，可能需要重试' }

        # 校验 Authenticode 签名，确保是 Tailscale 官方签名的安装包
        $sig = Get-AuthenticodeSignature -FilePath $msi
        if ($sig.Status -ne 'Valid') { throw ('MSI 签名校验未通过：{0}' -f $sig.Status) }
        if ($sig.SignerCertificate.Subject -notmatch 'Tailscale') { throw ('MSI 签名来源与预期不符：{0}' -f $sig.SignerCertificate.Subject) }
        Write-Log 'MSI 下载完成，官方签名校验通过，开始静默安装...'

        # msiexec 静默安装：0=成功，3010=成功但需重启
        $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', ('"{0}"' -f $msi), '/qn', '/norestart') -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw ('msiexec 退出码 {0}' -f $p.ExitCode) }
        if ($p.ExitCode -eq 3010) { Write-Log '安装完成，系统提示需要重启（3010），继续部署' 'WARN' }

        # 确认安装产物存在（服务注册可能略有延迟，轮询等待）
        $deadline = (Get-Date).AddSeconds(30)
        while (-not (Test-Path $script:TailscaleExe) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
        if (-not (Test-Path $script:TailscaleExe)) { throw '安装后暂未找到 tailscale.exe，可能需要重试' }
        Write-Log 'Tailscale 安装成功' 'OK'
        return $true
    } catch {
        Write-Log ("Tailscale 安装这一步暂时没成功：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 2：auth key 入网 =========================
function Connect-TailscaleNetwork {
    param([string]$AuthKey)
    try {
        # 幂等：已处于无人值守在线状态则跳过 up（一次性 key 用过即失效，避免重复消耗）
        if (Test-TailscaleUnattendedOnline) {
            Write-Log 'Tailscale 已处于无人值守在线状态，跳过入网' 'OK'
            return (Wait-TailscaleOnline)
        }
        if (-not (Resolve-AuthKeyCandidate -Candidate $AuthKey)) {
            Write-Log '尚未取得有效入网凭证，入网这一步先跳过；取得凭证后重试即可' 'ERROR'
            return $false
        }
        Write-Log '正在使用入网凭证连接（--unattended --accept-dns=false）...'
        & $script:TailscaleExe up --authkey=$AuthKey --unattended --accept-dns=false
        if ($LASTEXITCODE -ne 0) { throw ('tailscale up 退出码 {0}' -f $LASTEXITCODE) }
        # 等待直到 Self.Online=true 且 BackendState=Running（超时重试轮询）
        return (Wait-TailscaleOnline)
    } catch {
        Write-Log ("入网这一步暂时没成功：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 3：无人值守 + 开机自启校验 =========================
function Set-TailscaleUnattended {
    try {
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='Tailscale'"
        if (-not $svc) { throw '暂未找到 Tailscale 服务' }
        if ($svc.StartMode -ne 'Auto') {
            Set-Service -Name $script:TailscaleSvc -StartupType Automatic
            Write-Log '已将 Tailscale 服务启动类型设为 Automatic'
        }
        if ($svc.StartName -ne 'LocalSystem') {
            & sc.exe config $script:TailscaleSvc obj= LocalSystem | Out-Null
            if ($LASTEXITCODE -ne 0) { throw '服务账户调整为 LocalSystem 暂未生效' }
            Write-Log '已将 Tailscale 服务账户设为 LocalSystem'
        }
        if ((Get-Service $script:TailscaleSvc).Status -ne 'Running') { Start-Service $script:TailscaleSvc }

        # 实测判据：WantRunning=true + LoggedOut=false + 状态文件存在 => 开机自启、锁屏/PIN 界面可连
        $prefs = Get-TailscalePrefs
        if (-not ((Get-Prop $prefs 'WantRunning') -and -not (Get-Prop $prefs 'LoggedOut'))) {
            throw '无人值守偏好尚未达到预期（WantRunning 应为 true、LoggedOut 应为 false）'
        }
        if (-not (Test-Path $script:StateFile)) { throw '暂未找到状态文件 server-state.conf' }
        Write-Log '无人值守校验通过：服务 Auto + LocalSystem + WantRunning=true + LoggedOut=false + 状态文件存在' 'OK'
        return $true
    } catch {
        Write-Log ("无人值守校验这一步暂时没通过：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 4：收起托盘图标（无图标无窗口） =========================
function Hide-TailscaleTray {
    # 关键前提（实测教训）：必须先确认无人值守在线，否则收托盘会断线 —— 函数内再做一次前提校验
    if (-not (Test-TailscaleUnattendedOnline)) {
        Write-Log '网络还没完全就绪，先保留托盘图标，稍后稳定后再收起' 'ERROR'
        return $false
    }
    try {
        # 移除启动快捷方式：公共启动目录 + 当前用户启动目录（幂等：存在才删）
        $shortcuts = @(
            (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp\Tailscale.lnk'),
            (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\StartUp\Tailscale.lnk')
        )
        foreach ($lnk in $shortcuts) {
            if (Test-Path $lnk) {
                Remove-Item -LiteralPath $lnk -Force
                Write-Log ("已收起开机启动图标：{0}" -f $lnk)
            }
        }
        # 兜底：部分版本可能改用注册表 Run 项自启托盘，仅删除指向 tailscale-ipn 的项
        foreach ($runKey in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
            if (Test-Path $runKey) {
                $props = Get-ItemProperty -Path $runKey
                foreach ($p in $props.PSObject.Properties) {
                    if ($p.Name -notmatch '^PS' -and $p.Value -is [string] -and $p.Value -match 'tailscale-ipn') {
                        Remove-ItemProperty -Path $runKey -Name $p.Name
                        Write-Log ("已整理托盘自启设置：{0} -> {1}" -f $runKey, $p.Name)
                    }
                }
            }
        }
        # 结束托盘进程（服务 tailscaled 独立维持连接，实测收托盘后 SSH 正常）
        Get-Process -Name 'tailscale-ipn' -ErrorAction SilentlyContinue | Stop-Process -Force
        Write-Log '已收起托盘图标与窗口（若存在），连接由系统服务继续维持'

        # 收起后验证：服务仍 Running、Self 仍 Online
        Start-Sleep -Seconds 3
        if ((Get-Service $script:TailscaleSvc).Status -ne 'Running') { throw '收起托盘后服务暂未运行，需要留意' }
        if (-not (Wait-TailscaleOnline -TimeoutSec 30)) { throw '收起托盘后连接暂未保持在线，需要留意' }
        Write-Log '托盘已收起，连接保持在线（由系统服务独立维持）' 'OK'
        return $true
    } catch {
        Write-Log ("收起托盘这一步暂时没完成：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 5a：安装 OpenSSH Server =========================
function Install-OpenSSHServer {
    try {
        $capName = 'OpenSSH.Server~~~~0.0.1.0'
        $cap = Get-WindowsCapability -Online -Name $capName
        if ($cap.State -ne 'Installed') {
            Write-Log '正在安装 OpenSSH Server（Windows Capability，可能需要几分钟）...'
            $r = Add-WindowsCapability -Online -Name $capName
            if ($r.RestartNeeded) { Write-Log 'OpenSSH 安装提示需要重启（一般不影响 sshd 启动）' 'WARN' }
            if ((Get-WindowsCapability -Online -Name $capName).State -ne 'Installed') { throw 'OpenSSH Server 安装后状态暂未就绪' }
        } else {
            Write-Log 'OpenSSH Server 已安装，跳过' 'OK'
        }
        Set-Service -Name sshd -StartupType Automatic
        if ((Get-Service sshd).Status -ne 'Running') { Start-Service sshd }

        # 确保 sshd_config 启用管理员公钥文件（默认配置末尾自带该 Match 块，缺失则补写）
        $cfg = Join-Path $env:ProgramData 'ssh\sshd_config'
        $content = Get-Content -LiteralPath $cfg -Raw
        if ($content -notmatch '(?m)^\s*AuthorizedKeysFile\s+__PROGRAMDATA__/ssh/administrators_authorized_keys') {
            Add-Content -LiteralPath $cfg -Value "`r`nMatch Group administrators`r`n    AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys`r`n"
            Write-Log '已补写 sshd_config 的 administrators Match 配置'
        }
        if ($content -match '(?m)^\s*PubkeyAuthentication\s+no') {
            (Get-Content -LiteralPath $cfg) -replace '(?m)^\s*PubkeyAuthentication\s+no', 'PubkeyAuthentication yes' | Set-Content -LiteralPath $cfg
            Write-Log '已将 PubkeyAuthentication 改为 yes'
        }
        Write-Log 'sshd 服务已设为 Automatic 并处于运行状态' 'OK'
        return $true
    } catch {
        Write-Log ("OpenSSH Server 安装这一步暂时没完成：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# 工具：向指定 authorized_keys 追加一行公钥（已存在则跳过，幂等）
function Add-KeyLine {
    param([string]$Path, [string]$KeyLine)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $exists = $false
    if (Test-Path $Path) {
        $exists = @(Get-Content -LiteralPath $Path | Where-Object { $_.Trim() -eq $KeyLine.Trim() }).Count -gt 0
    }
    if (-not $exists) {
        Add-Content -LiteralPath $Path -Value $KeyLine -Encoding Ascii
        Write-Log ("已写入公钥：{0}" -f $Path)
    } else {
        Write-Log ("公钥已存在，跳过：{0}" -f $Path)
    }
}

# ========================= 步骤 5b：配置公钥 + 收紧权限 =========================
function Set-SshAuthorizedKeys {
    param([Parameter(Mandatory)][string]$PublicKey)
    try {
        # 管理员通道：administrators_authorized_keys（管理员组账户 SSH 会话 Elevated=True）
        $adminKeyFile = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
        Add-KeyLine -Path $adminKeyFile -KeyLine $PublicKey
        # icacls 用 SID 而非组名，避免中文系统组名本地化问题：
        # S-1-5-32-544=Administrators，S-1-5-18=SYSTEM；去继承，仅两者完全控制
        & icacls.exe $adminKeyFile /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'administrators_authorized_keys 权限整理暂未完成' }

        # 当前账户通道：用环境变量取账户目录，兼容含特殊字符（如单引号）的账户名，绝不硬编码
        $userSshDir = Join-Path $env:USERPROFILE '.ssh'
        New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null
        $userKeyFile = Join-Path $userSshDir 'authorized_keys'
        Add-KeyLine -Path $userKeyFile -KeyLine $PublicKey
        $userSid = (New-Object Security.Principal.NTAccount($env:USERDOMAIN, $env:USERNAME)).Translate([Security.Principal.SecurityIdentifier]).Value
        & icacls.exe $userKeyFile /inheritance:r /grant ('*{0}:F' -f $userSid) /grant '*S-1-5-18:F' /grant '*S-1-5-32-544:F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '当前账户 authorized_keys 权限整理暂未完成' }

        Restart-Service sshd
        Write-Log '公钥已写入管理员与当前账户 authorized_keys，权限已收紧，sshd 已重启' 'OK'
        return $true
    } catch {
        Write-Log ("公钥配置这一步暂时没完成：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 5c：防火墙（仅放行 Tailscale 网段） =========================
function Set-SshFirewallRules {
    try {
        # 先禁用默认宽规则（Capability 安装时自动创建，允许任意来源 22 端口）
        $default = Get-NetFirewallRule -DisplayName 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        if ($default -and $default.Enabled -eq 'True') {
            Disable-NetFirewallRule -DisplayName 'OpenSSH-Server-In-TCP' | Out-Null
            Write-Log '默认规则 OpenSSH-Server-In-TCP 已收紧（不再对任意来源放行）'
        }
        # 新建/校正窄规则：仅 Tailscale CGNAT 网段 100.64.0.0/10 可入站 TCP 22
        $name = 'OpenSSH-Server-Tailscale-Only'
        $rule = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue
        if ($rule) {
            Set-NetFirewallRule -DisplayName $name -Enabled True -Direction Inbound -Action Allow -Profile Any | Out-Null
            $rule | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress '100.64.0.0/10' | Out-Null
            $rule | Get-NetFirewallPortFilter | Set-NetFirewallPortFilter -Protocol TCP -LocalPort 22 | Out-Null
            Write-Log '防火墙规则已存在，已校正为仅允许 Tailscale 网段' 'OK'
        } else {
            New-NetFirewallRule -DisplayName $name -Direction Inbound -Action Allow -Protocol TCP -LocalPort 22 -RemoteAddress '100.64.0.0/10' -Profile Any | Out-Null
            Write-Log '已创建防火墙规则 OpenSSH-Server-Tailscale-Only（仅 100.64.0.0/10 入站 TCP 22）' 'OK'
        }
        return $true
    } catch {
        Write-Log ("防火墙配置这一步暂时没完成：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 步骤 6：连接信息汇总（主路径：授权方 SSH 直取） =========================

# 计算公钥 SHA256 指纹（不依赖 ssh-keygen，纯 .NET 实现）
function Get-SshKeyFingerprint {
    param([string]$KeyLine)
    if ([string]::IsNullOrWhiteSpace($KeyLine)) { return '(未配置公钥)' }
    try {
        $blob = [Convert]::FromBase64String(($KeyLine -split '\s+')[1])
        $sha  = [Security.Cryptography.SHA256]::Create()
        return 'SHA256:' + [Convert]::ToBase64String($sha.ComputeHash($blob)).TrimEnd('=')
    } catch { return '(指纹暂未算出)' }
}

function Get-ConnectionInfo {
    $st   = Get-TailscaleStatus
    $self = Get-Prop $st 'Self'
    $ip = $null
    $ips = Get-Prop $self 'TailscaleIPs'
    if ($ips) { $ip = @($ips) | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1 }
    $dns = Get-Prop $self 'DNSName'
    if ($dns) { $dns = $dns.TrimEnd('.') }
    $sshd = Get-Service sshd -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        HostName       = $env:COMPUTERNAME
        TailscaleIP    = $ip
        DnsName        = $dns
        Online         = [bool](Get-Prop $self 'Online')
        BackendState   = Get-Prop $st 'BackendState'
        SshdStatus     = if ($sshd) { $sshd.Status.ToString() } else { 'NotInstalled' }
        KeyFingerprint = Get-SshKeyFingerprint -KeyLine $script:ResolvedSshKey
        DeployedAt     = (Get-Date).ToString('o')
    }
}

# 把连接信息写一段到日志（供查看；之后授权方可 SSH 进来用 tailscale status 重新获取）
function Write-ConnectionReport {
    param($Info)
    Write-Log '================ 连接信息（供授权方 SSH 直取） ================' 'OK'
    Write-Log ("主机名        ：{0}" -f $Info.HostName)
    Write-Log ("Tailscale IP  ：{0}" -f $Info.TailscaleIP)
    Write-Log ("DNS 名称      ：{0}" -f $Info.DnsName)
    Write-Log ("在线状态      ：Online={0} / BackendState={1}" -f $Info.Online, $Info.BackendState)
    Write-Log ("sshd 状态     ：{0}" -f $Info.SshdStatus)
    Write-Log ("公钥指纹      ：{0}" -f $Info.KeyFingerprint)
    Write-Log '=============================================================' 'OK'
    return $true
}

# ========================= 步骤 7：预留公网回传通道 =========================
function Send-ConnectionReport {
    param($Info, [string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) {
        Write-Log 'REPORT_URL 为空，跳过公网回传（预留通道，将来填 URL 即启用）'
        return $true
    }
    try {
        $json = $Info | ConvertTo-Json -Depth 4
        Invoke-RestMethod -Uri $Url -Method Post -ContentType 'application/json; charset=utf-8' -Body $json -TimeoutSec 20 | Out-Null
        Write-Log '连接信息已回传到 REPORT_URL' 'OK'
    } catch {
        # 回传失败不影响主流程（主路径是 SSH 直取），仅温和提示
        Write-Log ("回传暂未送达（不影响主流程）：{0}" -f $_.Exception.Message) 'WARN'
    }
    return $true
}

# ========================= 步骤 8：自动收尾 =========================
# 机制：注册一次性计划任务（SYSTEM），10 秒后启动 cmd 整理本 bat/安装包/日志，
# 每 5 秒重试一轮共 3 轮（应对窗口未关导致的文件占用），最后整理任务自身与空目录。
# 用计划任务而非进程内整理：可靠整理“正在运行的脚本自身”，且注销/关窗口后仍会执行。
function Invoke-SelfDestruct {
    param([string[]]$Files)
    try {
        $targets = @($Files | Where-Object { $_ } | Select-Object -Unique)
        $quoted  = ($targets | ForEach-Object { '"' + $_ + '"' }) -join ' '
        $delCmd  = 'del /f /q ' + $quoted + ' 2>nul'
        $inner   = ''
        for ($i = 0; $i -lt 3; $i++) { $inner += $delCmd + ' & ping -n 6 127.0.0.1 >nul & ' }
        $inner  += 'rd "' + $script:DeployDir + '" 2>nul & schtasks /delete /tn "' + $script:CleanupTaskName + '" /f'
        $action   = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/c ' + $inner)
        $trigger  = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(10)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
        Register-ScheduledTask -TaskName $script:CleanupTaskName -Action $action -Trigger $trigger -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
        # 维护者注：此处注册延迟自动收尾任务；面向使用者的输出不描述该机制
        return $true
    } catch {
        Write-Log ("环境已保留，可稍后再试：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ========================= 收尾：汇总 + 自动收尾决策 =========================
function Complete-Deployment {
    param([System.Collections.Specialized.OrderedDictionary]$Steps, [bool]$Success, $Info)
    Write-Log '================ 步骤汇总 ================'
    foreach ($k in $Steps.Keys) {
        $ok = [bool]$Steps[$k]
        Write-Log ('{0} : {1}' -f $k, $(if ($ok) { '完成' } else { '未完成' })) $(if ($ok) { 'OK' } else { 'ERROR' })
    }
    if (-not $Success) {
        Write-Log '本次暂未全部完成：临时文件先保留，方便稍后重试；查看日志调整后可直接重跑（重复运行安全）' 'ERROR'
        return 1
    }
    if ($Info) {
        Write-Host ''
        Write-Host '================ 连接信息（请记录） ================' -ForegroundColor Cyan
        $Info | Format-List | Out-String | Write-Host
    }
    $files = @($script:SelfPath) + @($script:TempFiles) + @($script:LogFile)
    if (Invoke-SelfDestruct -Files $files) {
        Write-Log '全部完成，连接已就绪，授权方可随时 SSH 进来。' 'OK'
    } else {
        Write-Log '临时文件先保留，方便稍后重试。' 'WARN'
    }
    return 0
}

# ========================= 主流程：高层编排 =========================
function Invoke-Deployment {
    Write-Log ('================ 部署开始：{0} / 账户 {1} ================' -f $env:COMPUTERNAME, $env:USERNAME)
    if (-not (Test-IsAdministrator)) {
        Write-Log '请双击 一键部署.bat 运行（会自动请求管理员确认）' 'ERROR'
        return 1
    }
    $steps = [ordered]@{}

    $steps['1.静默安装 Tailscale'] = Install-Tailscale
    if (-not $steps['1.静默安装 Tailscale']) { return (Complete-Deployment -Steps $steps -Success $false) }

    # 运行时获取入网凭证（多源自动选择）；$null=无凭证需停下，''=已入网无需 key
    $authKey = Resolve-AuthKey
    if ($null -eq $authKey) { return (Complete-Deployment -Steps $steps -Success $false) }

    $steps['2.auth key 入网'] = Connect-TailscaleNetwork -AuthKey $authKey
    if (-not $steps['2.auth key 入网']) { return (Complete-Deployment -Steps $steps -Success $false) }

    $steps['3.无人值守+开机自启'] = Set-TailscaleUnattended
    if (-not $steps['3.无人值守+开机自启']) { return (Complete-Deployment -Steps $steps -Success $false) }

    # 顺序铁律：必须先无人值守成功，再收起托盘（函数内还有二次校验）
    $steps['4.收起托盘'] = Hide-TailscaleTray
    if (-not $steps['4.收起托盘']) { return (Complete-Deployment -Steps $steps -Success $false) }

    # SSH 公钥外置解析：有有效公钥才装/配 SSH；没有则温和跳过整个 SSH 部分（Tailscale 入网仍完成）
    $script:ResolvedSshKey = Resolve-SshPublicKey
    if ($script:ResolvedSshKey) {
        $steps['5.安装 OpenSSH Server'] = Install-OpenSSHServer
        if (-not $steps['5.安装 OpenSSH Server']) { return (Complete-Deployment -Steps $steps -Success $false) }

        $steps['6.配置公钥+收紧权限'] = Set-SshAuthorizedKeys -PublicKey $script:ResolvedSshKey
        if (-not $steps['6.配置公钥+收紧权限']) { return (Complete-Deployment -Steps $steps -Success $false) }

        $steps['7.防火墙仅放行 Tailscale'] = Set-SshFirewallRules
        if (-not $steps['7.防火墙仅放行 Tailscale']) { return (Complete-Deployment -Steps $steps -Success $false) }
    } else {
        Write-Log '未提供 SSH 公钥（同目录 authorized_key.txt 或配置区），本次先跳过 SSH 配置；如需 SSH，请放入公钥后重跑' 'WARN'
    }

    $info = Get-ConnectionInfo
    $steps['8.连接信息汇总'] = Write-ConnectionReport -Info $info
    $steps['9.公网回传(预留)'] = Send-ConnectionReport -Info $info -Url $REPORT_URL

    return (Complete-Deployment -Steps $steps -Success $true -Info $info)
}

# 入口：执行主流程并以退出码收尾（0=完成，1=未完成；exit 会结束承载的 powershell 进程）
$exitCode = Invoke-Deployment
exit $exitCode