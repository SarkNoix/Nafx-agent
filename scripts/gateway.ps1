# ============================================================
#  Nafx 网关启动器（80 端口 · 负载均衡 · 监控）
#
#  对应脚本：scripts\gateway.js（Node 写的转发 + 限流 + 指标）
#
#  做的事：
#    1) 检查管理员权限（80 是系统端口，普通权限绑不上）
#    2) 检查 node 在不在、端口有没有被占用（占了就说清是谁占的）
#    3) 后台隐藏启动 gateway.js，等端口真的监听上再报成功
#    4) PID 写进 logs\gateway.pid，-Stop 用它来收
#
#  用法：
#    powershell -File scripts\gateway.ps1             # 后台启动（默认，只听 127.0.0.1）
#    powershell -File scripts\gateway.ps1 -Status     # 看状态 + 指标
#    powershell -File scripts\gateway.ps1 -Stop       # 停掉
#    powershell -File scripts\gateway.ps1 -Foreground # 前台跑（调试看日志）
#    powershell -File scripts\gateway.ps1 -Port 8088  # 换端口
#    powershell -File scripts\gateway.ps1 -Bind 0.0.0.0 -Token <一长串>   # 对外（必须带 token）
# ============================================================

param(
    [int]$Port = 80,
    [string]$Bind = '127.0.0.1',
    [string]$Token = $env:NFX_GATEWAY_TOKEN,
    [switch]$Stop,
    [switch]$Status,
    [switch]$Foreground,
    [string]$Node = 'E:\Node\node.exe'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
$GwJs = Join-Path $PSScriptRoot 'gateway.js'
$PidFile = Join-Path $Root 'logs\gateway.pid'
$OutLog = Join-Path $Root 'logs\gateway.out.log'
$ErrLog = Join-Path $Root 'logs\gateway.err.log'

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-GwPid {
    if (-not (Test-Path $PidFile)) { return 0 }
    $p = 0
    try { $p = [int]((Get-Content $PidFile -Raw).Trim()) } catch { }
    if ($p -le 0) { return 0 }
    if (-not (Get-Process -Id $p -ErrorAction SilentlyContinue)) { return 0 }
    return $p
}

function Test-PortUp {
    param([int]$P, [int]$Ms = 300)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $t = $c.BeginConnect('127.0.0.1', $P, $null, $null)
        $ok = $t.AsyncWaitHandle.WaitOne($Ms)
        return ($ok -and $c.Connected)
    } catch { return $false } finally { try { $c.Close() } catch { } }
}

function Get-Stats {
    try {
        $r = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $Port + '/__gateway/stats') -TimeoutSec 3
        return $r
    } catch { return $null }
}

# ---------------- -Status ----------------
if ($Status) {
    $pidGw = Get-GwPid
    "网关进程：" + $(if ($pidGw) { "运行中 pid=$pidGw" } else { '没在运行' })
    "端口 " + $Port + " 监听：" + (Test-PortUp -P $Port -Ms 500)
    $s = Get-Stats
    if ($s) {
        "运行时长：" + $s.gateway.uptimeSec + " 秒；空闲内存 " + $s.host.freeMB + "/" + $s.host.totalMB + " MB"
        foreach ($n in @('panel', 'local', 'api')) {
            $b = $s.backends.$n
            $label = $(if ($n -eq 'panel') { 'panel' } elseif ($n -eq 'api') { '接口' } else { '本地' })
            $mark = $(if ($b.active) { '*' } else { ' ' })
            ("{0}{1} 目标 {2,-34} 存活 {3,-5} 在途 {4}/{5} 排队 {6} 均延迟 {7}ms 错误率 {8} 累计 {9} 请求" -f `
                $mark, $label, $b.target, $b.alive, $b.inflight, $b.limit, $b.queued,
                $(if ($null -ne $b.ewmaMs) { $b.ewmaMs } else { '-' }), $b.errRate, $b.totalReq)
        }
    } else {
        '（拿不到指标：网关没起，或者 /__gateway/stats 不通）'
    }
    return
}

# ---------------- -Stop ----------------
if ($Stop) {
    $pidGw = Get-GwPid
    if ($pidGw) {
        Stop-Process -Id $pidGw -Force -ErrorAction SilentlyContinue
        Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
        "已停止 gateway（pid=$pidGw）"
    } else {
        # PID 文件丢了也尽量捞回来：找命令行里带 gateway.js 的 node
        $stray = Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'gateway\.js' }
        if ($stray) {
            foreach ($p in $stray) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
            "已停止残留的 gateway 进程：" + (($stray | ForEach-Object { $_.ProcessId }) -join ',')
        } else {
            '没有在运行的网关'
        }
    }
    return
}

# ---------------- 启动 ----------------

if (-not (Test-Path $Node)) { throw "找不到 node：$Node" }
if (-not (Test-Path $GwJs)) { throw "找不到 gateway.js：$GwJs" }

$publicBind = -not ($Bind -in @('127.0.0.1', 'localhost', '::1'))
if ($publicBind -and -not $Token) {
    throw "要把网关绑到 $Bind（局域网可达）必须同时给 -Token。只想本机用就别加 -Bind，默认就是 127.0.0.1。"
}

if ($Port -lt 1024 -and -not (Test-IsAdmin)) {
    throw "端口 $Port 是系统端口，需要管理员权限。请用「以管理员身份运行」打开 PowerShell 再执行。"
}

$existing = Get-GwPid
if ($existing) {
    "网关已经在跑（pid=$existing）。要重启先 -Stop。"
    return
}

if (Test-PortUp -P $Port -Ms 500) {
    $owner = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $name = if ($owner) { (Get-Process -Id $owner.OwningProcess -ErrorAction SilentlyContinue).ProcessName } else { '未知' }
    throw "端口 $Port 已被占用（$name）。先腾出来，或者用 -Port 换一个。"
}

New-Item -ItemType Directory -Force -Path (Join-Path $Root 'logs') | Out-Null

$gwArgs = @($GwJs, '--port', "$Port", '--bind', $Bind)
if ($Token) { $gwArgs += @('--token', $Token) }

if ($Foreground) {
    "前台运行网关，Ctrl+C 结束（$Bind`:$Port）"
    & $Node @gwArgs
    return
}

$proc = Start-Process -FilePath $Node -ArgumentList $gwArgs `
    -WorkingDirectory $Root -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog

Set-Content -Path $PidFile -Value $proc.Id -Encoding ASCII

$up = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 250
    if ($proc.HasExited) { break }
    if (Test-PortUp -P $Port -Ms 200) { $up = $true; break }
}

if ($up) {
    "网关已启动：http://$(if ($publicBind) { $Bind } else { '127.0.0.1' }):$Port  pid=$($proc.Id)"
    if ($publicBind) { "  对外绑定 $Bind · 已要求 token（浏览器首次访问需带 ?token=...）" }
    $st = Get-Stats
    if ($st) {
        # 两条模型通道同时在岗，modelMode 只决定 /v1/* 默认走哪条
        $lb = $st.backends.local; $ab = $st.backends.api
        if ($st.modelMode -eq 'api') {
            "  默认（/v1/*）→ 接口 $($ab.target)（$($st.modelLabel)）"
            "  强制本地 → /local/v1/*  $($lb.target)"
        } else {
            "  默认（/v1/*）→ 本地 $($lb.target)（$($st.modelLabel)）"
            "  强制接口 → /ext/v1/*   $($ab.target)（$($ab.model)）"
        }
        "  面板（/、/api/*）→ 8090"
    }
    $statsUrl = 'http://127.0.0.1:' + $Port + '/__gateway/stats'
    $consoleUrl = 'http://127.0.0.1:' + $Port + '/__gateway/'
    "  控制台：$consoleUrl（双通道 + 面板实时状态 / 延迟曲线 / 请求日志）"
    "  指标：$statsUrl  聚合健康：http://127.0.0.1:$Port/health"
    "  日志：logs\gateway.jsonl（请求级）、logs\gateway-stats.json（每 10 秒汇总）"
} else {
    $err = ''
    if (Test-Path $ErrLog) { $err = (Get-Content $ErrLog -Tail 8) -join "`n" }
    throw "网关没起来（pid=$($proc.Id) 已退出或端口未监听）。错误输出：`n$err"
}
