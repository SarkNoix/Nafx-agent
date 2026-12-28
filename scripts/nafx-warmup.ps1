# ============================================================
#  Nafx 预热（warmup）
#
#  为什么需要：
#    llama-server 的 KV 缓存只活在进程里，重启就清空。
#    而每个任务的第一步都要把 3900 多个 token 从头 prefill 一遍，
#    实测 36 tok/s 要 107 秒 —— 用户看到的就是「刚打开 Nafx，
#    第一个任务要等两分多钟」。
#
#  怎么预热才对：
#    Qwen3 的对话模板里，system 正文排在 tools 定义之前：
#        <system> prompt.md 正文 ... 附加段 # Tools </system>
#    所以只要先把 prompt.md 正文灌进 KV，真实任务的提示词从第一个
#    token 到第 2500 个都是同一串，缓存直接命中，只需要算剩下的
#    工具定义 + 任务文字。实测 cache_n=2505。
#
#  代价：
#    预热本身要跑约 70 秒（2500 token）。所以由 launcher 在服务就绪后
#    丢到后台跑，不和界面抢；用户打字那段时间刚好跑完。
#    就算用户手快，任务请求排在预热后面，总耗时也不比冷启动差。
#
#  ⚠ 两个踩过的坑（Windows PowerShell 5.1，别再踩）：
#    1) 本文件必须存成 UTF-8 带 BOM。5.1 读无 BOM 的 .ps1 会按 ANSI
#       解码，中文全变乱码，引号错位直接语法报错。
#    2) 读 prompt.md 要用 [IO.File]::ReadAllText，不能用 Get-Content -Raw：
#       5.1 下后者返回的字符串会被 ConvertTo-Json 序列化成
#       {"value":...,"Count":...} 这种对象，content 不再是字符串，
#       llama-server 直接 400 Bad Request。
#
#  用法：
#    nafx-warmup.ps1            预热一次
#    nafx-warmup.ps1 -Quiet     不打印（launcher 后台调用用这个）
# ============================================================

param(
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$NafxRoot = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { 'E:\Nafx' }
if (-not (Test-Path (Join-Path $NafxRoot 'config.json'))) { $NafxRoot = 'E:\Nafx' }

function Say {
    param([string]$Text)
    if (-not $Quiet) { Write-Output $Text }
}

# 预热状态：面板要能看见「还在预热、大概还要多久」。
# 没有这个文件的时候，面板只能看到一个几分钟不动的界面，第一次用的人会以为挂了。
$warmStatePath = Join-Path $NafxRoot 'logs\warmup-state.json'
function Write-WarmState($Obj) {
    try {
        $o = [ordered]@{}
        foreach ($k in $Obj.Keys) { $o[$k] = $Obj[$k] }
        $o['at'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        # 面板同时也在读这个文件，写 tmp 再换名，别让它读到半截 JSON
        $tmpW = $warmStatePath + '.tmp'
        [IO.File]::WriteAllText($tmpW, ($o | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmpW -Destination $warmStatePath -Force
    } catch { }
}

# 按 config.json 的 promptLang 选中文/英文提示词与工具定义
$promptLang = 'zh'
try {
    $cfgW = Get-Content (Join-Path $NafxRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfgW.promptLang) { $promptLang = ([string]$cfgW.promptLang).Trim().ToLower() }
} catch { }
$promptName = if ($promptLang -eq 'en') { 'prompt.en.md' } else { 'prompt.md' }
$schemaName = if ($promptLang -eq 'en') { 'tools-schema.en.json' } else { 'tools-schema.json' }
$promptPath = Join-Path $NafxRoot ('agent\' + $promptName)
if (-not (Test-Path $promptPath)) { Say ('找不到 agent\' + $promptName + '，跳过预热'); exit 0 }
$system = [IO.File]::ReadAllText($promptPath, [Text.Encoding]::UTF8)

# 只预热 prompt.md 不够：Qwen 的模板会把 tools 定义也塞进 system 前缀，
# 不带 tools 的预热和真实请求从 tools 段开始就分叉，第一步照样整段 prefill。
# 这里按 agent 的 create 流程复刻一份工具定义（最常见的写文件/建目录任务），
# 让「tools + prompt.md」这一段能命中缓存。
$toolsJson = ''
try {
    $schemaPath = Join-Path $NafxRoot ('agent\' + $schemaName)
    $flowsPath  = Join-Path $NafxRoot 'agent\flows.json'
    if ((Test-Path $schemaPath) -and (Test-Path $flowsPath)) {
        $map = @{}
        foreach ($s in ((Get-Content $schemaPath -Raw -Encoding UTF8 | ConvertFrom-Json))) {
            $n = [string]$s.function.name
            if ($n) { $map[$n] = (ConvertTo-Json -InputObject $s -Depth 10 -Compress) }
        }
        $flows = (Get-Content $flowsPath -Raw -Encoding UTF8 | ConvertFrom-Json).flows
        $flow = @($flows | Where-Object { $_.id -eq 'create' } | Select-Object -First 1)
        $names = @()
        if ($flow.Count -gt 0 -and $flow[0].tools) { $names = @($flow[0].tools) }
        foreach ($extra in @('finish', 'say', 'rethink')) {
            if ($names -notcontains $extra) { $names += $extra }
        }
        $parts = @()
        foreach ($n in $names) {
            if ($map.ContainsKey([string]$n)) { $parts += $map[[string]$n] }
        }
        if ($parts.Count -gt 0) { $toolsJson = '[' + ($parts -join ',') + ']' }
    }
} catch { $toolsJson = '' }


$port = 8080
try {
    $cfg = Get-Content (Join-Path $NafxRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfg.port) { $port = [int]$cfg.port }
} catch { }

# launcher 拉完进程就立刻起这个脚本，这时模型往往还在加载（health 返 503）。
# 以前是「不是 ok 就退出」，于是一部分重启干脆没预热，面板上看着像「这轮没跑」。
# 现在最多等 120 秒，等到就绪再动手；真等不到才放弃。
$ready = $false
for ($wi = 0; $wi -lt 40; $wi++) {
    try {
        $h = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 3
        if ($h.status -eq 'ok') { $ready = $true; break }
    } catch { }
    Start-Sleep -Seconds 3
}
if (-not $ready) { Say '模型服务 120 秒内没就绪，跳过预热'; exit 0 }

# ---- 先试磁盘缓存：上次预热把 slot 存到了 cache\slots\warmup.bin ----
# KV 缓存只活在进程里，重启就清空；重启后从盘里读回来，
# 下面那份重放请求就会直接命中，不再花 90~110 秒重算前缀。
# 读失败（文件不存在 / 参数变了 / 没开 --slot-save-path）就静默走正常预热。
$slotName = 'warmup.bin'
$restored = $false
try {
    $rb = [Text.Encoding]::UTF8.GetBytes('{"filename":"' + $slotName + '"}'); $null = Invoke-RestMethod ("http://127.0.0.1:$port/slots/0?action=restore") -Method Post -ContentType 'application/json; charset=utf-8' -Body $rb -TimeoutSec 90
    $restored = $true
    Say '已从磁盘恢复上次的 KV 缓存'
} catch { $restored = $false }

# 手工拼 JSON：tools 段必须和 agent 发的压缩 schema 逐字一致，
# 用 hashtable + ConvertTo-Json 重新序列化会改字段顺序，缓存就白做了。
$sysStr = (ConvertTo-Json -InputObject $system -Compress)
$body = '{"model":"nafx-warmup","messages":[{"role":"system","content":' + $sysStr + '},{"role":"user","content":"热身"}],"max_tokens":1,"temperature":0,"stream":false'
if ($toolsJson) { $body += ',"tools":' + $toolsJson }
$body += '}'

# ---- 优先：重放上一次任务「第一步真正发出去」的请求体 ----
#
# 上面那份手工拼的（prompt.md 原文 + create 流程的工具）和真实请求对不上：
# agent 发的是「精简后的 system（3125 → 1467 tok）+ 16 个默认工具 + 会话历史」。
# 实测 11-25 01:01：预热完 29 分钟后的第一个任务，4751 个输入 token 里
# 有 2764 个要重算，光等首字就 119 秒 —— 预热基本白做。
#
# agent 每次任务第一步都会把请求体原样存到 agent\logs\last-request.json。
# 这里只做字符串级替换（max_tokens → 1、stream → false），不解析再序列化：
# 重新序列化会改动工具定义里的空格，token 就不一样了，缓存照样不命中。
$replay = $false
try {
    $snap = Join-Path $NafxRoot 'agent\logs\last-request.json'
    if (Test-Path $snap) {
        # 提示词 / 工具定义改过之后，旧快照就过期了，别拿它预热。
        $newestSrc = (Get-Item $snap).LastWriteTime
        foreach ($dep in @(('agent\' + $promptName), ('agent\' + $schemaName), 'agent\flows.json')) {
            $dp = Join-Path $NafxRoot $dep
            if ((Test-Path $dp) -and ((Get-Item $dp).LastWriteTime -gt $newestSrc)) { $newestSrc = (Get-Item $dp).LastWriteTime }
        }
        $snapTime = (Get-Item $snap).LastWriteTime
        if ($snapTime -ge $newestSrc) {
            $raw = [IO.File]::ReadAllText($snap, [Text.Encoding]::UTF8)
            if ($raw.Length -gt 2000 -and $raw.Contains('"messages":[{"role":"system"')) {
                $r2 = [regex]::Replace($raw, '"max_tokens":\d+', '"max_tokens":1')
                $r2 = [regex]::Replace($r2, '"stream":true', '"stream":false')
                $r2 = [regex]::Replace($r2, '"temperature":[0-9.]+', '"temperature":0')
                $body = $r2
                $replay = $true
            }
        }
    }
} catch { $replay = $false }

# 明确按 UTF-8 发字节，交给 5.1 自己按 charset 编码容易出岔子
$bytes = [Text.Encoding]::UTF8.GetBytes($body)

# 粗估：中文约 3.3 字符 / token，CPU 实测 26–33 tok/s，再留 4 秒收尾。
$estTokens = [Math]::Round($body.Length / 3.3)
$estSeconds = [Math]::Round($estTokens / 26 + 4)
# 命中磁盘缓存时这一步只有零点几秒，估计值就别再写 100 秒了
$estOut = $(if ($restored) { 5 } else { [int]$estSeconds })
$warmStartIso = (Get-Date).ToString('o')
Write-WarmState @{
    status = 'running'
    mode = $(if ($replay) { 'replay' } else { 'synthetic' })
    started = (Get-Date).ToString('HH:mm:ss')
    startAt = $warmStartIso
    restored = $restored
    estTokens = [int]$estTokens
    estSeconds = $estOut
}

$t0 = Get-Date
try {
    $r = Invoke-RestMethod "http://127.0.0.1:$port/v1/chat/completions" -Method Post `
        -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 600
} catch {
    Write-WarmState @{ status = 'failed'; mode = $(if ($replay) { 'replay' } else { 'synthetic' })
        startAt = $warmStartIso; estSeconds = $estOut; error = $_.Exception.Message }
    Say ('预热失败：' + $_.Exception.Message)
    exit 0
}
$sec = ((Get-Date) - $t0).TotalSeconds

$warmPrompt = 0; $warmCache = 0
try { if ($r.timings.prompt_n) { $warmPrompt = [int]$r.timings.prompt_n } } catch { }
try { if ($r.timings.cache_n) { $warmCache = [int]$r.timings.cache_n } } catch { }
Write-WarmState @{
    status = 'done'
    mode = $(if ($replay) { 'replay' } else { 'synthetic' })
    startAt = $warmStartIso
    restored = $restored
    estSeconds = $estOut
    elapsed = [Math]::Round($sec, 1)
    promptN = $warmPrompt
    cacheN = $warmCache
}

$logDir = Join-Path $NafxRoot 'logs'
if (Test-Path $logDir) {
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  预热' + $(if ($replay) { '（重放上次真实请求）' } else { '（prompt.md 拼装）' }) + (' restore=' + $(if ($restored) { 'yes' } else { 'no' })) +
            ' prompt_n=' + $r.timings.prompt_n + ' cache_n=' + $r.timings.cache_n + '  用时 ' + [math]::Round($sec, 1) + ' 秒'
    [IO.File]::AppendAllText((Join-Path $logDir 'warmup.log'), $line + "`r`n", (New-Object Text.UTF8Encoding($false)))
}

# ---- 把这次的 KV 落盘，供下次启动直接 restore ----
# 只在这轮「真的重算了」的时候存：命中缓存说明磁盘上那份就是对的，
# 再写一遍 620MB 纯属白耗盘。prompt.md / 工具定义改过时 restore 会失败，
# 那就会走真正的 prefill，然后在这里重新存一份新的。
if (-not $restored) {
    try {
        $sb = [Text.Encoding]::UTF8.GetBytes('{"filename":"' + $slotName + '"}'); $null = Invoke-RestMethod ("http://127.0.0.1:$port/slots/0?action=save") -Method Post -ContentType 'application/json; charset=utf-8' -Body $sb -TimeoutSec 180
        $sf = Join-Path (Join-Path $NafxRoot 'cache\slots') $slotName
        if (Test-Path $sf) { Say ('KV 缓存已落盘：' + [math]::Round((Get-Item $sf).Length / 1MB, 1) + ' MB') }
    } catch { Say 'KV 缓存未能落盘（服务可能没带 --slot-save-path）' }
}
Say ('预热完成：已写入 ' + $r.timings.prompt_n + ' token，' + [math]::Round($sec, 1) + ' 秒')
