# ============================================================
#  Nafx · 本地 AI 智能体
#  模型：Qwen3-4B（llama.cpp 本地推理）
#  用标准 function calling 调工具，能读写文件、跑 cmd/ps1、上网查
#
#  设计取向（v4）：
#   · 意图路由：先判断任务类型，只给相关的工具子集，模型不容易选错
#   · 软约束：只做技术性修复（JSON 转义），不纠正模型的"想法"
#   · 无兜底：不预判任务、不自动生成脚本、不替模型做决定
#   · 唯一硬保护：连续空转 3 次就收尾，避免烧步数
# ============================================================

param(
    [string]$Task = '',
    [int]$MaxSteps = 0,
    # 三种模式，决定「想多深、能走多远、能不能问人」：
    #   normal  常规：日常问答和简单任务。步数少、直接给结果，别绕
    #   work    工作：复杂任务。步数多、强制先列计划、允许用技能
    #   auto    自主：无人值守。**禁止 say（问了也没人答）**，
    #           卡住就自己想办法，实在不行 finish 说清楚卡在哪
    [string]$Mode = 'normal',
    # 推理力度：0 关闭 / 1 弱 / 2 标准 / 3 强 / 4 MAX
    # 决定「动手前想多深、做完自检几次」——面板那个滑块传进来的。
    # 本地模式：非 0 才打开 llama 的思考服务（请求里传 chat_template_kwargs.enable_thinking，
    # 思考从 reasoning_content 回来），不再强制模型先调 think 工具；
    # 接口模式会额外带 reasoning_effort 字段给支持的服务端。
    [int]$Reasoning = 2,
    [switch]$ShowRaw
)

$ErrorActionPreference = 'Stop'

# 进程启动计时：从脚本第一行跑到第一次把请求发给模型用了多久。
# 排查「准备请求很慢」时靠它区分：是 agent 自己慢，还是在等模型吐第一个字。
$script:BootWatch = [Diagnostics.Stopwatch]::StartNew()

$AgentDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Root     = Split-Path -Parent $AgentDir
# 配置文件名优先取环境变量（面板启动 agent 时会传），默认 config.json
$cfgName  = if ($env:NAFX_CONFIG) { [string]$env:NAFX_CONFIG } else { 'config.json' }
$cfgPath  = if ([IO.Path]::IsPathRooted($cfgName)) { $cfgName } else { Join-Path $Root $cfgName }
$Cfg      = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json

# 推理力度：面板滑块传 0-4，传超范围的一律夹回边界，别让一个脏参数把任务弄崩
$Reasoning = [Math]::Max(0, [Math]::Min(4, [int]$Reasoning))
$script:ReasoningLevel = $Reasoning
$ReasoningNames = @('关闭', '弱', '标准', '强', 'MAX')

# 这次跑的是「分片」（面板把 MAX 拆出来的子任务排进队列，一片一片跑）。
# 分片里不许再拆 —— 不然一片套一片永远拆不完。
# 由面板通过环境变量传进来；手跑 agent 时自然为 $false。
$script:NoSplit = ($env:NAFX_NOSPLIT -eq '1')
# 分片/续跑时读的是同一条任务的计划与进度文件（见下面「计划落盘」）。
$script:PlanFile = Join-Path $AgentDir 'logs\plan.md'
$script:ProgressFile = Join-Path $AgentDir 'logs\progress.md'
# 新任务开跑先把上一轮的这两个文件清掉；分片自己跑时保留 ——
# 那正是同一条任务的接力棒，清掉就等于让后一片从零开始。
if (-not $script:NoSplit) {
    try { if (Test-Path -LiteralPath $script:PlanFile) { Remove-Item -LiteralPath $script:PlanFile -Force } } catch { }
    try { if (Test-Path -LiteralPath $script:ProgressFile) { Remove-Item -LiteralPath $script:ProgressFile -Force } } catch { }
}

# 字符估 token 的「校准系数」。
# Get-CtxTokens 是按经验估的（中文 1.47 字/token、英文 3.5 字/token），
# 但实际请求里 JSON 转义、工具 schema、消息包装都会让它偏低。
# 实测本地 6144 上下文：估 5111、实发 5962，差 851 —— 于是预算算得「够用」，
# 请求一出去 llama 直接回 400 Bad Request，整个任务就这么挂了。
# 这里用 llama 每次回报的真实 prompt_n 反推系数（指数平滑），
# 再用它去收预算：估得不准就按比例收紧，不靠拍脑袋留余量。
$script:TokBias   = 1.0
$script:LastEstIn = 0

# api-key.json 顶部带 # 填写说明，直接 ConvertFrom-Json 会失败。
# 这里只剥整行注释，正文仍是严格 JSON。
function Read-JsonFile([string]$Path) {
    $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $clean = (($text -split "`r?`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
    return ($clean | ConvertFrom-Json)
}

function Save-ConfigFileAtomic([string]$Path, $Config) {
    # 写 config.json：先把旧版备份成 .bak，再写临时文件改名。
    # 断电/被杀时不会留下半截 JSON；改坏了还能从 .bak 找回上一版。
    try {
        if (Test-Path -LiteralPath $Path) { Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') -Force -ErrorAction SilentlyContinue }
    } catch { }
    $tmpCfg = $Path + '.tmp'
    [IO.File]::WriteAllText($tmpCfg, ($Config | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmpCfg -Destination $Path -Force
}

# ---- 加载 mod（<项目根>\mod\*.mod.json）----
# mod 能在不改源码的前提下改配置、改工具、加人设、塞文档。
# 必须在读 Cfg 之后、用 Cfg.maxSteps 之前，否则 mod 改的 maxSteps 不生效。
$modsLoader = Join-Path $AgentDir 'mods.ps1'
if (Test-Path -LiteralPath $modsLoader) {
    . $modsLoader
    $script:ActiveMods = @(Get-Mods -Root $Root)
    if ($script:ActiveMods.Count -gt 0) {
        $cfgRes = Apply-ModConfig -Mods $script:ActiveMods -Cfg $Cfg
        $Cfg = $cfgRes.Cfg
        foreach ($ap in $cfgRes.Applied) { Write-Host ("  [mod] 配置 " + $ap) -ForegroundColor DarkCyan }
        Write-Host ("  已加载 " + $script:ActiveMods.Count + " 个 mod：" + (($script:ActiveMods | ForEach-Object { $_.name }) -join '、')) -ForegroundColor DarkCyan
    } else { $script:ActiveMods = @() }
} else { $script:ActiveMods = @() }

if (-not $Task) { $Task = [string]$env:NAFX_TASK }
if (-not $Task) { $Task = '你好' }

# ----
# 模式：normal / work / auto
#
# 三种模式调的其实是同一套东西（同一个模型、同一批工具），
# 差别只在"给多少预算、要它想多深、允不允许问人"：
#
#   normal（常规）  日常问答、简单任务。就是现在这套，不加负担。
#   work（工作）    复杂任务。步数翻倍、强制每步先列计划、
#                   允许用技能和脚本。慢但能把多步任务走完。
#   auto（自主）    无人值守。**say 直接禁掉** —— 自主模式下没人看着，
#                   问了也没人答，只会卡 60 秒然后超时。
#                   卡住就自己换路子，实在不行 finish 说清卡在哪。
#
# 模式没设或者写错，一律当 normal —— 别因为一个参数拼错就跑不起来。
$Mode = ([string]$Mode).Trim().ToLower()
if ($Mode -notin @('normal', 'work', 'auto')) { $Mode = 'normal' }
$script:AgentMode = $Mode

# auto 模式下不能问人
$script:AllowAsk = ($Mode -ne 'auto')
# work 模式要求先列计划（plan），normal 不强制
$script:WantPlan = ($Mode -eq 'work')

if ($MaxSteps -le 0) {
    $MaxSteps = [int]$Cfg.maxSteps
    if ($Mode -eq 'work') { $MaxSteps = [int][Math]::Min(60, $MaxSteps * 2) }
    if ($Mode -eq 'auto') { $MaxSteps = [int][Math]::Min(40, $MaxSteps + 10) }
}

# ---- 模型来源：本地 llama / 外部 API ----
#
# 两种模式共用同一套请求体和解析逻辑（都是 OpenAI 兼容的 /chat/completions），
# 差别只有四处：
#   · URL        本地 http://host:port    API  https://api.deepseek.com/v1
#   · 鉴权        本地不要                   API  要 Authorization: Bearer
#   · model 名    本地固定 qwen             API  按配置
#   · 上下文      本地问 /props 拿真实值     API  按配置（服务商的额度）
#
# 模式从 config.modelMode 读，面板顶栏能切。
$script:ModelMode = ([string]$Cfg.modelMode).Trim().ToLower()
if ($script:ModelMode -notin @('local', 'api')) { $script:ModelMode = 'local' }
$script:IsApiMode = ($script:ModelMode -eq 'api')

if ($script:IsApiMode) {
    # 接口模式：地址从 apiBase 读，去掉结尾多余的斜杠
    $Api = ([string]$Cfg.apiBase).TrimEnd('/').Trim()
    if (-not $Api) { $Api = 'https://api.deepseek.com/v1' }

    # 密钥单独放 api-key.json，不进仓库、不进 config。
    # 读不到就报错退出 —— 接口模式没有 key 一定跑不通，早点说清楚比每步报 401 强。
    $script:ApiKey = ''
    $keyFile = Join-Path $Root 'api-key.json'
    try {
        if (Test-Path -LiteralPath $keyFile) {
            $kj = Read-JsonFile $keyFile
            $script:ApiKey = ([string]$kj.apiKey).Trim()
        }
    } catch { }
    if (-not $script:ApiKey) {
        Write-Host '  [错误] 接口模式需要 API 密钥，但 api-key.json 里是空的。' -ForegroundColor Red
        Write-Host ('         编辑 ' + $keyFile + '，把 apiKey 填上。') -ForegroundColor Red
        Write-Host '         或者把 config.json 里的 modelMode 改回 local。' -ForegroundColor Red
        exit 1
    }
    $script:ApiModelName = [string]$Cfg.apiModel
    if (-not $script:ApiModelName) { $script:ApiModelName = 'deepseek-chat' }

    # 各家的 reasoning_effort 取值不统一：
    #   智谱 GLM-5.3 这类「始终思考」的模型只认 low / high / max，
    #   发 medium 直接 400（实测 {"code":"1210","message":"该模型始终思考…"}），
    #   而框架又会把这个 400 当成「上下文超了」去砍历史，越砍越糟。
    # 这里按 base 地址给一张映射表，认不出来就用 OpenAI 的三档。
    $script:ApiEffortMap = @('', 'low', 'medium', 'high', 'high')
    if ($Api -match 'bigmodel|zhipu') {
        $script:ApiEffortMap = @('', 'low', 'high', 'high', 'max')
    }
} else {
    $Api = "http://$($Cfg.host):$($Cfg.port)"
    $script:ApiKey = ''
    $script:ApiModelName = 'qwen'
}

$Workspace = if ([IO.Path]::IsPathRooted([string]$Cfg.workspace)) { [string]$Cfg.workspace } else { Join-Path $Root ([string]$Cfg.workspace) }
$LogDir    = Join-Path $AgentDir 'logs'
$StateFile = if ($env:NAFX_STATE) { $env:NAFX_STATE } else { Join-Path $AgentDir 'state.json' }
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }

# ---- 实时进度通道 ----
# 模型吐字很慢（CPU 上约 3.7 tok/s），一步 60-180 秒。
# Write-LivePhase 在这期间每 1.5 秒覆盖写一次 state，
# 让面板显示成「正在想… 已 42 字」，而不是一个死掉的「思考中」。
$script:LiveStateFile = $StateFile
$script:LiveHbFile    = $StateFile.Replace('.json', '.hb.json')   # 心跳专用，不跟主 state 抢
$script:LiveState     = $null    # 主循环开始后指向当前 state 对象
$script:LiveClock     = $null    # 指向 $clock，用来算已用时间
$script:LiveChars     = 0
# 上一个任务「第一步真正发给模型的请求体」存在这里。
# 预热脚本照着它原样重放：开机预热和真实请求逐字一致，第一个任务不用从头 prefill
# （实测缓存没命中时第一步要等 119 秒）。
$script:PrefixFile = Join-Path $LogDir 'last-request.json'

# ---- 累计用量 ----
# 面板顶栏的「总用量」靠这个文件：每发一次请求就把输入/输出 token 累加进去，
# 接口模式再按 config.json 里的单价折成钱。落盘是故意的 —— 重启不清零。
$script:UsageFile = Join-Path $LogDir 'usage.json'
$script:LastUsage = $null

function Get-UsageTotals {
    $u = @{
        since = ''; reqs = 0; inTok = 0; outTok = 0; cacheTok = 0
        apiInTok = 0; apiOutTok = 0; apiCacheTok = 0; cost = 0.0; currency = '¥'
    }
    try {
        if (Test-Path -LiteralPath $script:UsageFile) {
            $o = [IO.File]::ReadAllText($script:UsageFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($k in @($u.Keys)) { if ($null -ne $o.$k) { $u[$k] = $o.$k } }
        }
    } catch {
        # 主文件读坏了就读 .bak（Add-Usage 每次写盘前留的旧版），别直接把用量清零
        try {
            $ub = $script:UsageFile + '.bak'
            if (Test-Path -LiteralPath $ub) {
                $o = [IO.File]::ReadAllText($ub, [Text.Encoding]::UTF8) | ConvertFrom-Json
                foreach ($k in @($u.Keys)) { if ($null -ne $o.$k) { $u[$k] = $o.$k } }
            }
        } catch { }
    }
    if (-not $u['since']) { $u['since'] = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    return $u
}

# 记一次请求的用量。只累加，不覆盖。
function Add-Usage([int]$InTok, [int]$OutTok, [int]$CacheTok) {
    if ($InTok -le 0 -and $OutTok -le 0) { return }
    try {
        $u = Get-UsageTotals
        $u['reqs']     = [int]$u['reqs'] + 1
        $u['inTok']    = [int]$u['inTok'] + [Math]::Max(0, $InTok)
        $u['outTok']   = [int]$u['outTok'] + [Math]::Max(0, $OutTok)
        $u['cacheTok'] = [int]$u['cacheTok'] + [Math]::Max(0, $CacheTok)
        $cost = [double]$u['cost']
        if ($script:IsApiMode) {
            # 单价单位是「元 / 百万 token」，配在 config.json 里（默认 DeepSeek 官方价）。
            $pIn  = [double]$Cfg.apiPriceIn
            $pOut = [double]$Cfg.apiPriceOut
            $pHit = [double]$Cfg.apiPriceCacheHit
            if ($pIn -le 0)  { $pIn = 2.0 }
            if ($pOut -le 0) { $pOut = 3.0 }
            if ($pHit -le 0) { $pHit = 0.2 }
            $miss = [Math]::Max(0, $InTok - $CacheTok)
            $cost += ($miss * $pIn + $CacheTok * $pHit + $OutTok * $pOut) / 1000000.0
            $u['apiInTok']    = [int]$u['apiInTok'] + [Math]::Max(0, $InTok)
            $u['apiOutTok']   = [int]$u['apiOutTok'] + [Math]::Max(0, $OutTok)
            $u['apiCacheTok'] = [int]$u['apiCacheTok'] + [Math]::Max(0, $CacheTok)
        }
        $u['cost'] = [Math]::Round($cost, 6)
        # 原子写：usage.json 被截成半截时，下一次 Get-UsageTotals 解析失败，累计数字直接归零
        $uTmp = $script:UsageFile + '.tmp'
        [IO.File]::WriteAllText($uTmp, ($u | ConvertTo-Json -Depth 3), (New-Object Text.UTF8Encoding($false)))
        # 旧的一份留成 .bak：主文件真坏了还能从备份读回来
        try { if (Test-Path -LiteralPath $script:UsageFile) { Copy-Item -LiteralPath $script:UsageFile -Destination ($script:UsageFile + '.bak') -Force -ErrorAction SilentlyContinue } } catch { }
        Move-Item -LiteralPath $uTmp -Destination $script:UsageFile -Force
    } catch { }
}

# ---- 真实上下文长度 ----
# 问 llama 一次要它实际的 n_ctx，拿 config.json 的值当兜底。
#
# 为什么不能直接用 config：内存脚本会按可用内存把 -c 降档
# （配置写 5000，实际起 -c 4000 → n_ctx 4096），但 config.json 不会跟着改。
# agent 照着 5000 算预算，就会以为能塞 4340 token 输入，比实际多出 844 ——
# 一超就是 400（实测 prompt 4009 ok、4209 直接 400，body 还是空的，很难查）。
if ($script:IsApiMode) {
    # 接口模式的上下文是服务商给的，没法问 —— 直接按配置。
    # 默认 64000（deepseek-chat 的实际额度），配置里能改。
    $script:RealCtx = [int]$Cfg.apiContext
    if ($script:RealCtx -le 0) { $script:RealCtx = 64000 }
} else {
    $script:RealCtx = [int]$Cfg.context
    try {
        $propsResp = Invoke-WebRequest -Uri ($Api + '/props') -UseBasicParsing -TimeoutSec 5
        $propsObj = $propsResp.Content | ConvertFrom-Json
        $realCtx = [int]$propsObj.default_generation_settings.n_ctx
        if ($realCtx -gt 0) {
            $script:RealCtx = $realCtx
            if ($realCtx -ne [int]$Cfg.context) {
                Write-Host ("  上下文按 llama 实际值 " + $realCtx + "（配置里是 " + [int]$Cfg.context + "）") -ForegroundColor DarkYellow
            }
        }
    } catch {
        # 问不到就用配置值。这种情况一般说明模型还没起来，
        # 后面每步开头还有 Test-ModelAlive 兜着。
    }
}

# 日志要定期清理。每次任务生成一个 run_*.txt，跑几十轮训练就是几百个，
# 实测已经堆到 560 个（0.7 MB）。虽然不大，但会一直涨，
# 而且面板/排查时翻目录也慢。保留最近 200 个，其余的删掉。
try {
    $oldLogs = @(Get-ChildItem (Join-Path $LogDir 'run_*.txt') -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending | Select-Object -Skip 200)
    if ($oldLogs.Count -gt 0) {
        $oldLogs | Remove-Item -Force -ErrorAction SilentlyContinue
    }
} catch { }

$TaskText = $Task.Trim()
$logFile  = Join-Path $LogDir ("run_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
$clock    = [Diagnostics.Stopwatch]::StartNew()

# 载入工具实现
. (Join-Path $AgentDir 'tools.ps1')
# 载入流程模板
$FlowsLoaded = $false
try {
    . (Join-Path $AgentDir 'flows.ps1')
    Set-FlowsPath (Join-Path $AgentDir 'flows.json')
    $FlowsLoaded = ($script:Flows.Count -gt 0)
} catch { Write-Log ('  流程模板加载失败：' + $_.Exception.Message) }

# 载入经验记忆
$MemoryLoaded = $false
try {
    . (Join-Path $AgentDir 'memory.ps1')
    Set-MemoryDir (Join-Path $AgentDir 'memory')
    $MemoryLoaded = $true
} catch { Write-Log ('  经验记忆加载失败：' + $_.Exception.Message) }
Set-AiRoot -Path $Workspace -TimeoutSeconds ([int]$Cfg.stepTimeoutSeconds) -MaxOutput ([int]$Cfg.maxOutputChars) -AllowAnyPath:([bool]$Cfg.allowAnyPath) -AllowGui:([bool]$Cfg.allowGui)
Initialize-AiWorkspace

# 提示词语言：config.json 的 promptLang = zh(默认) / en，en 用 prompt.en.md + tools-schema.en.json
$PromptLang = if ($Cfg.promptLang) { ([string]$Cfg.promptLang).Trim().ToLower() } else { 'zh' }
$PromptFile = if ($PromptLang -eq 'en') { 'prompt.en.md' } else { 'prompt.md' }
$SchemaFile = if ($PromptLang -eq 'en') { 'tools-schema.en.json' } else { 'tools-schema.json' }
$SystemPrompt   = Get-Content (Join-Path $AgentDir $PromptFile) -Raw -Encoding UTF8

# project.md 分段加载。
# 原来整个 1826 token 全塞进去，而 context 只有 4096 ——
# build 类任务（写脚本）要发 11 个工具 schema（1749 tok）+ project.md（1826）+ prompt.md（1410）
# 一算就是 4985，直接 400 Bad Request。实测 local-script 那题每次都是 3 秒 error。
# 现在按任务内容挑段：写脚本只给「写脚本 / 写小项目 / 处理 jsonl」这几段，
# 「做项目：先想清楚」584 token 只有真要做完整项目时才加载。
$ProjectSections = @()
$ProjectPrompt   = ''
try {
    $projPath = Join-Path $AgentDir 'project.md'
    if (Test-Path -LiteralPath $projPath) {
        $projLines = [IO.File]::ReadAllLines($projPath, [Text.Encoding]::UTF8)
        # 按 ## 标题切段，保留标题和正文
        $cur = $null
        foreach ($pl in $projLines) {
            if ($pl -match '^##\s+(.+)') {
                if ($cur) { $ProjectSections += $cur }
                $cur = [pscustomobject]@{ Title = $matches[1]; Body = $pl + "`n" }
            } elseif ($cur) {
                $cur.Body += $pl + "`n"
            }
        }
        if ($cur) { $ProjectSections += $cur }
    }
} catch { }

# 按任务挑段。没命中就全给（宁可多花 token 也别缺信息）。
function Get-ProjectPromptFor {
    param([string]$Task)
    if ($ProjectSections.Count -eq 0) { return '' }
    $pick = @()
    $t = $Task

    # 写脚本类：只要「写脚本」那段的代码示例
    # 「"写个工具"就是写脚本」那段 297 token 讲的是「别手动一个个干」，
    # build flow 的目标说明已经覆盖同样意思，重复给等于白烧上下文。
    if ($t -match '脚本|\.ps1|\.bat|工具|命令|统计|数一下|多少行|行数') {
        $pick += @('写脚本')
    }
    # 「写小项目」讲的是 param/try-catch/完整项目骨架（280 tok），
    # 「写个脚本数行数」用不上。真说「做个XX工具/程序/系统」才加载。
    if ($t -match '做个|做一个|实现一个|开发一个|管理系统|完整|小程序' -or $t -match '工具|程序' -and $t -notmatch '写一个脚本|\.ps1') {
        $pick += @('写小项目')
    }
    # 处理数据文件
    if ($t -match 'jsonl|json|csv|日志|数据|表格') {
        $pick += @('处理 jsonl 这类文件')
    }
    # 文件类型、编辑、运行
    if ($t -match '文件类型|后缀|扩展名|多文件|运行.*(脚本|程序|文件)|\.(ps1|bat|cmd|py|js|mjs|cjs|sh|exe|json|html|zip)\b') {
        $pick += @('文件类型与运行')
    }
    # Git / 版本管理
    if ($t -match '(?i)git|提交|暂存|commit|diff|版本|仓库|push|pull|分支|clone') {
        $pick += @('Git 与提交')
    }
    # 真要做完整项目才给设计方法论（最贵的那段，585+312 tok）
    # 这个关键词原来含「小项目」「完整」，结果「在 mini 目录下建个小项目，
    # 包含 main.ps1、config.txt、README.md」也命中 —— 但那题只是建三个文件，
    # 白送 897 tok 直接把上下文撑爆（实测 400 Bad Request，3 秒 error）。
    # 判据：任务已经把要建的东西列清楚了就不给方法论，
    # 只有「做个X系统/工具」这种得自己想架构的才给。
    $hasFileList = ($t -match '包含|包括|三个文件|两个文件|这几个文件')
    if (-not $hasFileList -and $t -match '做个|做一个|实现一个|开发一个|管理系统') {
        $pick += @('做项目：先想清楚，再动手', '多步任务：计划里要带方法')
    }

    if ($pick.Count -eq 0) { return '' }   # 都不沾边就不给，别占上下文

    $sel = @()
    foreach ($sec in $ProjectSections) {
        $tt = [string]$sec.Title
        $hit = $false
        foreach ($p in $pick) {
            # 判断「标题以关键词开头」用 IndexOf(...) -eq 0。这里踩过两个坑：
            # ① 原来用 -like '*x*'，「写脚本」会连「"写个工具"就是写脚本」一起匹配（多背 215 tok）
            # ② 改成 [string]$sec.Title.StartsWith($p) 反而六个段落全命中 ——
            #    PowerShell 把 StartsWith 当成对参数数组逐个判断、任一命中就 True，
            #    实测直接变成 2788 字符，system 撑爆。
            # IndexOf 做显式比较没有这个歧义。
            if ($tt.IndexOf([string]$p) -eq 0) { $hit = $true; break }
        }
        if ($hit) { $sel += $sec.Body }
    }
    return (($sel -join "`n").Trim())
}

$ProjectPrompt = ''
$ToolsSchemaRaw = (Get-Content (Join-Path $AgentDir $SchemaFile) -Raw -Encoding UTF8).Trim()

# ------------------------------------------------------------
#  流式输出：面板靠读这个文件实现逐字效果
#  写在 agent\log 目录下，一行一个 JSON 事件，前端轮询取增量。
#  用追加写 + 每片 flush：面板能实时看到，不需要等任务结束。
# ------------------------------------------------------------
$script:StreamFile = Join-Path $AgentDir 'stream.jsonl'
$script:StreamSeq  = 0
# 上一次已经吐过的参数指纹，防止同一条工具调用被重复播报
$script:lastArgTool = ''
$script:lastArgLen  = -1
# 流式写入句柄：以前每个 token 都 Open/Flush/Close 一次 stream.jsonl，
# 一条几百 token 的回复就是几百次开关文件，白烧 I/O。
# 改成进程内复用同一个 FileStream（AutoFlush 仍然逐片落盘，面板照常实时读到）。
$script:StreamWriter = $null
function Reset-Stream {
    try {
        if ($script:StreamWriter) {
            try { $script:StreamWriter.Close() } catch { }
            $script:StreamWriter = $null
        }
        [IO.File]::WriteAllText($script:StreamFile, '', (New-Object Text.UTF8Encoding($false)))
        $script:StreamSeq = 0
        # 指纹也要清。不然新任务第一次调 write_file，
        # 要是参数长度恰好和上个任务的相同，会被判成「已经吐过」而静默跳过。
        $script:lastArgTool = ''
        $script:lastArgLen  = -1
    } catch { }
}

# 进程一启动就清一次流。
#
# 原来只在「拼完 prompt、准备发第一个请求」时清（那已经过了好几秒）。
# 面板每 700ms 拉一次，这几秒里拉到的全是【上一条任务】的残字 ——
# 用户看到的就是「上次的正在输入串到了新对话里」。
# 现在启动第一件事就清，把这个窗口压到 0。
Reset-Stream

function StreamPiece {
    param([string]$Text, [string]$Kind = 'text')
    if (-not $Text) { return }
    $script:StreamSeq++
    try {
        $ev = [pscustomobject]@{ seq = $script:StreamSeq; kind = $Kind; text = $Text }
        $line = (ConvertTo-Json -InputObject $ev -Depth 4 -Compress) + "`n"
        if (-not $script:StreamWriter) {
            $fs = [IO.File]::Open($script:StreamFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            $sw = New-Object System.IO.StreamWriter($fs, (New-Object Text.UTF8Encoding($false)))
            $sw.AutoFlush = $true
            $script:StreamWriter = $sw
        }
        $script:StreamWriter.Write($line)
    } catch {
        # 句柄失效就丢掉，下一片重开，别让一次异常把整轮流都掐死
        try { if ($script:StreamWriter) { $script:StreamWriter.Close() } } catch { }
        $script:StreamWriter = $null
    }
}

# 解析模型的直出文本块：
#   .//think
#   思考内容
#   ./think
#   .//note
#   进度
#   ./note
#   .//answer
#   最终回答
#   ./answer
# 其他 .//xxx ... ./xxx 当通用文本块。未闭合的块吃到下一个块开头/文本结尾。
# 关键：这里只解析「完整一轮模型输出」，不会在流式看到 ./answer 时就中途掐断；
# 模型可能说完 answer 还继续吐内容，必须等整轮 end 后再决定收尾。
function Remove-ProtocolMetaLines {
    # 小模型偶尔把工具调用的字段原文写进 say / finish 文本块里：
    #   answer: "……"
    #   final: true
    # 这些是协议字段，不是给用户看的话；留在会话里会被面板当正文显示。
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $keep = @()
    foreach ($ln in ($Text -split "`r?`n")) {
        $t = $ln.Trim()
        if ($t -match '^(?:answer|final|reply|finish|tool_calls?|tool_call_id|function_call)\s*:\s*') { continue }
        if ($t -match '^"(?:answer|final|reply|finish|tool_calls?|tool_call_id)"\s*:') { continue }
        $keep += $ln
    }
    return (($keep -join "`n").Trim())
}

function Remove-OrphanClosingTags {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    # 模型经常不写开标签，直接输出 ./note、./finish 当分隔/收尾：
    # 这些孤立闭合标记不能原样落进会话气泡。
    $out = [regex]::Replace($Text, '(?m)^[ \t]*\./(?:think|thinking|reason|note|answer|final|reply|finish)[ \t]*(?:\r?\n|$)', '')
    $out = [regex]::Replace($out, '[ \t]*\./(?:think|thinking|reason|note|answer|final|reply|finish)(?![A-Za-z0-9_-])[ \t]*', '')
    return $out.Trim()
}

function Get-OutputTagBlocks {
    param([string]$Text)
    $blocks = @()
    if ([string]::IsNullOrEmpty($Text)) { return $blocks }
    $pos = 0
    while ($pos -lt $Text.Length) {
        $rest = $Text.Substring($pos)
        $m = [regex]::Match($rest, '\.//([A-Za-z0-9_\-\u4e00-\u9fff]+)')
        if (-not $m.Success) {
            $tail = Remove-OrphanClosingTags $rest
            if ($tail) { $blocks += [pscustomobject]@{ type = 'text'; text = $tail; closed = $true } }
            break
        }
        if ($m.Index -gt 0) {
            $pre = Remove-OrphanClosingTags ($rest.Substring(0, $m.Index))
            if ($pre) { $blocks += [pscustomobject]@{ type = 'text'; text = $pre; closed = $true } }
        }
        $tagType = $m.Groups[1].Value.ToLowerInvariant()
        $bodyStart = $pos + $m.Index + $m.Length
        $afterOpen = $Text.Substring($bodyStart)
        $closeM = [regex]::Match($afterOpen, '\./' + [regex]::Escape($tagType) + '(?![A-Za-z0-9_\-\u4e00-\u9fff])', 'IgnoreCase')
        $nextOpen = [regex]::Match($afterOpen, '\.//[A-Za-z0-9_\-\u4e00-\u9fff]+')
        $closed = $false
        if ($closeM.Success) {
            # 闭合标签优先：块正文里可能会提到 `.//answer` 这类字样（比如解释协议），
            # 不能把它当成新块开头，否则 think 会被拦腰截断、答案残缺。
            $body = $afterOpen.Substring(0, $closeM.Index)
            $pos = $bodyStart + $closeM.Index + $closeM.Length
            $closed = $true
        } elseif ($nextOpen.Success) {
            # 没写闭合标签就又开了新块：当前块到下一个 .// 为止，不吞掉后面的内容。
            $body = $afterOpen.Substring(0, $nextOpen.Index)
            $pos = $bodyStart + $nextOpen.Index
        } else {
            $body = $afterOpen
            $pos = $Text.Length
        }
        $body = Remove-OrphanClosingTags $body
        if ($body) {
            $blocks += [pscustomobject]@{ type = $tagType; text = $body; closed = $closed }
        }
    }
    return $blocks
}

# 把累积到一半的 tool_call 参数 JSON 翻成「人读的那一段」。
#
# 目标是：用户看到的是
#   → move_path  note.txt → test\note.txt
# 而不是
#   → move_path  {"path": "note.txt", "command": "test\\note.txt"}
#
# 做法：每次拿到新分片，先试着把整段 JSON 解析出来。
#   解析成功 → 把关键字段拼成一行，只吐出「比上次多出来的那部分」
#             （这样 stream 里是追加语义，前端直接拼，不用重画）
#   解析失败 → JSON 还没写完，退回逐字吐原始分片，保留「正在打字」的观感
#
# 参数各工具的字段名不一样，这里按工具挑最该看的 1-2 个：
#   路径类看 path，move/copy 还看 command（目标），write 类看内容开头
function Get-ReadableArgPiece {
    param([string]$Tool, [string]$Raw, [int]$PrevLen = 0)

    if ([string]::IsNullOrWhiteSpace($Raw)) { return '' }

    # think / note / finish / say / plan 这几个，参数本身就是一段纯文本。
    # 不用等 JSON 完整 —— 直接把 content 后面引号里的内容抠出来，
    # 边生成边显示，用户看到的就是模型在「想」的过程。
    # 原来一律走「JSON 没写完就吐原文」，于是屏幕上全是
    #   → think {"content": "要统计 data 目录文件数量，
    # 引号冒号一大串，没用。
    if ($Tool -in @('think', 'note', 'finish', 'say', 'plan')) {
        $mm = [regex]::Match($Raw, '"(?:content|message|answer|steps|reason)"\s*:\s*"((?:[^"\\]|\\.)*)')
        if ($mm.Success) {
            $txt = $mm.Groups[1].Value
            # 还原转义
            $txt = $txt -replace '\\n', "`n" -replace '\\t', "`t" -replace '\\"', '"' -replace '\\\\', '\'
            if ($PrevLen -ge 0 -and $PrevLen -lt $txt.Length) { return $txt.Substring($PrevLen) }
            return ''
        }
        # 还没出到引号内容，什么都不显示（别吐 {"content": 这半截）
        return ''
    }

    $obj = $null
    try { $obj = $Raw | ConvertFrom-Json } catch { $obj = $null }

    if (-not $obj) {
        # 写类工具的参数里塞着整段代码，还没写完时逐字吐原文，
        # 面板上就是 `{"name": "write_script", "arguments": {"path": ..., "content": "param(\n [Para…`，
        # 用户看着像模型在胡说八道。这里只报一次「正在写 xx」，后面不再刷屏。
        if ($Tool -in @('write_file', 'append_file', 'write_script')) {
            if ($PrevLen -gt 0) { return '' }
            $mp = [regex]::Match($Raw, '"path"\s*:\s*"([^"]{0,120})')
            if ($mp.Success) { return ('写文件 ' + $mp.Groups[1].Value) }
            return '写文件'
        }
        # 其它工具的 JSON 还没写完：吐新增的原始分片（保持逐字效果）
        if ($PrevLen -ge 0 -and $PrevLen -lt $Raw.Length) { return $Raw.Substring($PrevLen) }
        return ''
    }

    # 解析成功：按工具挑字段拼成一行
    $parts = @()
    $get = {
        param($n)
        if ($obj.PSObject.Properties.Name -contains $n) {
            $v = [string]$obj.$n
            if ($v.Trim()) { return $v.Trim() }
        }
        return ''
    }
    $p    = & $get 'path'
    $cmd  = & $get 'command'
    $cont = & $get 'content'
    $find = & $get 'find'
    $rep  = & $get 'replace'

    switch -Regex ($Tool) {
        '^move_path$|^copy_path$' {
            if ($p -and $cmd) { $parts += ($p + ' → ' + $cmd) }
            elseif ($p)       { $parts += $p }
        }
        '^write_file$|^append_file$|^write_script$' {
            if ($p) { $parts += $p }
            if ($cont) {
                $one = ($cont -replace '\s+', ' ')
                if ($one.Length -gt 40) { $one = $one.Substring(0, 40) + '…' }
                $parts += ('「' + $one + '」')
            }
        }
        '^replace_in_file$' {
            if ($p) { $parts += $p }
            if ($find -and $rep) {
                $f2 = if ($find.Length -gt 20) { $find.Substring(0, 20) + '…' } else { $find }
                $r2 = if ($rep.Length -gt 20)  { $rep.Substring(0, 20) + '…' }  else { $rep }
                $parts += ($f2 + ' → ' + $r2)
            }
        }
        '^run_cmd$|^run_ps$|^run_ps1$|^syshelp$|^skill$|^web_search$' {
            if ($cmd) { $parts += $cmd }
        }
        '^think$|^note$|^finish$' {
            if ($cont) {
                $one = ($cont -replace '\s+', ' ')
                if ($one.Length -gt 80) { $one = $one.Substring(0, 80) + '…' }
                $parts += $one
            }
        }
        default {
            if ($p) { $parts += $p }
            if ($cmd) { $parts += $cmd }
        }
    }

    if ($parts.Count -eq 0) { return '' }
    $line = ($parts -join '  ')

    # 只吐一次。
    #
    # 这里没法做"纯追加"：JSON 是流式到的，
    # {"path": "note.txt"} 先到、{"path": "note.txt", "command": "test\note.txt"} 后到，
    # 解析出来的行会从「note.txt」变成「note.txt → test\note.txt」——
    # 追加的话用户会看到「note.txtnote.txt → test\note.txt」这种叠加。
    # 所以用「参数长度过阈值才算稳定」来判断：
    #   还没稳定 → 返回空（等它把 JSON 写完）
    #   稳定了   → 一次性给完整那行
    # 前端把同一工具的多次 tool 片段拼起来时，最后那条会盖掉前面，
    # 面板那边已经按 kind 累积，这里只要保证「稳定后只发一次」即可。
    if ($script:lastArgLen -ne $null -and $script:lastArgTool -eq $Tool -and $Raw.Length -eq $script:lastArgLen) {
        return ''
    }
    $script:lastArgTool = $Tool
    $script:lastArgLen = $Raw.Length
    return $line
}

# 工具描述瘦身：原始 schema 每个工具 200+ token，12 个就顶掉 2700 token，
# 把 system + 历史的预算挤没了，运行时会一路「降档」砍到只剩 2 个工具，
# 模型当场不会干活；而且每砍一次工具表，KV 前缀缓存全部作废，下一步整段重算。
# 这里只保留「名字 + 一句描述 + 参数名/类型/必填 + 短说明」，
# 语义够模型判断怎么调，又省下三分之二空间。
function Compress-ToolSchema($s) {
    $fn = $s.function
    if (-not $fn -or -not $fn.name) { return $null }
    $desc = [string]$fn.description
    $first = ($desc -split '[。\n]')[0].Trim()
    if ($first.Length -gt 56) { $first = $first.Substring(0, 56) }

    $props = @{}
    $req = @()
    $pObj = $fn.parameters
    if ($pObj) {
        if ($pObj.required) { $req = @($pObj.required) }
        $pProps = $pObj.properties
        if ($pProps) {
            foreach ($pp in $pProps.PSObject.Properties) {
                $v = $pp.Value
                $o = @{ type = [string]$v.type }
                if ($v.enum) { $o.enum = @($v.enum) }
                if ($v.items -and $v.items.type) { $o.items = @{ type = [string]$v.items.type } }
                $pd = [string]$v.description
                # 参数说明只留前 36 字：够说清「填什么」，长篇解释交给自己悟
                if ($pd) {
                    $pd = ($pd -split '[。\n]')[0].Trim()
                    if ($pd.Length -gt 36) { $pd = $pd.Substring(0, 36) }
                    if ($pd) { $o.description = $pd }
                }
                $props[$pp.Name] = $o
            }
        }
    }
    $prm = @{ type = 'object'; properties = $props }
    if ($req.Count -gt 0) { $prm.required = $req }

    return @{
        type = 'function'
        function = @{ name = [string]$fn.name; description = $first; parameters = $prm }
    }
}

# 把 schema 按工具名拆开，路由时只发相关的几个
$script:ToolSchemaMap = @{}
$script:ToolSchemaRawMap = @{}
try {
    foreach ($s in ($ToolsSchemaRaw | ConvertFrom-Json)) {
        $n = [string]$s.function.name
        if (-not $n) { continue }
        $full = ConvertTo-Json -InputObject $s -Depth 10 -Compress
        $script:ToolSchemaRawMap[$n] = $full
        $compact = Compress-ToolSchema $s
        $script:ToolSchemaMap[$n] = if ($compact) { ConvertTo-Json -InputObject $compact -Depth 10 -Compress } else { $full }
    }
} catch {
    # 这里失败是致命的：ToolSchemaMap 空掉之后，按 flow 筛出来的工具全变成 undefined，
    # 模型拿不到任何工具定义，等于完全瘫痪。以前是 catch {} 静默吞掉，
    # 表现成「模型突然不会用工具了」，很难查。
    Write-Log ('  [严重] tools-schema.json 解析失败：' + $_.Exception.Message)
    Write-Log ('         可用工具数 = ' + $script:ToolSchemaMap.Count + '，模型将无法调用任何工具。')
}

# mod 改工具：禁用按钮、改描述
if ($script:ActiveMods -and $script:ActiveMods.Count -gt 0) {
    $toolLog = Apply-ModTools -Mods $script:ActiveMods -ToolMap $script:ToolSchemaMap
    foreach ($tl in $toolLog) { Write-Host ("  [mod] " + $tl) -ForegroundColor DarkCyan }
}

$SessionFile = Join-Path $LogDir 'session.jsonl'
$script:sessWrites = 0   # 写了几条会话，每 20 条才检查一次截断
$HistFile    = Join-Path $LogDir 'history.jsonl'

# ============================================================
#  基础工具
# ============================================================

function To-JsonStr {
    param([string]$s)
    if ($null -eq $s) { return '""' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"'  { [void]$sb.Append('\"'); continue }
            '\'  { [void]$sb.Append('\\'); continue }
            "`n" { [void]$sb.Append('\n'); continue }
            "`r" { [void]$sb.Append('\r'); continue }
            "`t" { [void]$sb.Append('\t'); continue }
            default {
                if ([int]$ch -lt 32) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) }
                else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Get-LineDiffForPanel {
    # 给面板用的行级 diff：返回 @{ add=新增行数; del=删除行数; lines=@(' ','-旧行','+新行'...) }
    # 目的只有一个：用户能直接看出「这次改文件到底动了哪儿」——
    # 新加的字绿、删掉的字红，而不是只有一句「已写入」。
    #
    # 用 LCS 对齐而不是 Compare-Object 集合比较：后者会把「改了一行」
    # 显示成一删一增两行独立条目，看不出它们在同一位置。
    # 文件很大（>1200 行）时 LCS 的矩阵在 PowerShell 里太慢，
    # 退回「只报增删条数」的粗粒度结果，不阻塞任务。
    param([string]$Before, [string]$After, [int]$MaxLines = 400, [int]$Context = 3)
    $res = [ordered]@{ add = 0; del = 0; lines = @(); truncated = $false }
    if ($null -eq $Before -or $null -eq $After -or $Before -ceq $After) { return $res }

    # 注意：这里必须显式赋值，不能用 `$a = if (...) { @() } else { @($x) }` ——
    # 单元素数组经过 if 表达式会被 PowerShell 展开成字符串，
    # 后面 $a[0] 拿到的是第一个字符（实测 diff 里出现「-W」这种鬼东西）。
    $a = @()
    $b = @()
    if (-not [string]::IsNullOrEmpty($Before)) { $a = @($Before -split "`r?`n") }
    if (-not [string]::IsNullOrEmpty($After))  { $b = @($After -split "`r?`n") }
    # 文件末尾换行会 split 出一个空元素，不想要「凭空多一行空行」的假改动
    if ($a.Count -gt 0 -and $a[$a.Count - 1] -eq '') { if ($a.Count -eq 1) { $a = @() } else { $a = @($a[0..($a.Count - 2)]) } }
    if ($b.Count -gt 0 -and $b[$b.Count - 1] -eq '') { if ($b.Count -eq 1) { $b = @() } else { $b = @($b[0..($b.Count - 2)]) } }

    # 先掐掉公共前缀/后缀，只对真正不同的那一段做 LCS。
    # 改代码通常只动几行，整文件做 O(n*m) 在 PowerShell 里能跑到几秒，
    # 掐完常见情况就剩几十行，毫秒级。
    $p = 0
    $minLen = [Math]::Min($a.Count, $b.Count)
    while ($p -lt $minLen -and $a[$p] -ceq $b[$p]) { $p++ }
    $s = 0
    while ($s -lt ($minLen - $p) -and $a[$a.Count - 1 - $s] -ceq $b[$b.Count - 1 - $s]) { $s++ }

    $aMid = @(); $bMid = @()
    if ($a.Count - $p - $s -gt 0) { $aMid = $a[$p..($a.Count - 1 - $s)] }
    if ($b.Count - $p - $s -gt 0) { $bMid = $b[$p..($b.Count - 1 - $s)] }

    if ($aMid.Count -gt 600 -or $bMid.Count -gt 600) {
        $cmp = @(Compare-Object -ReferenceObject $aMid -DifferenceObject $bMid)
        $res.add = @($cmp | Where-Object { $_.SideIndicator -eq '=>' }).Count
        $res.del = @($cmp | Where-Object { $_.SideIndicator -eq '<=' }).Count
        $res.truncated = $true
        return $res
    }

    $ops = New-Object System.Collections.Generic.List[object]
    for ($k = 0; $k -lt $p; $k++) { $ops.Add(@(' ', $a[$k])) }

    $n = $aMid.Count; $m = $bMid.Count
    if ($n -gt 0 -or $m -gt 0) {
        # dp[i][j] = aMid[i..] 与 bMid[j..] 的 LCS 长度
        $dp = New-Object 'int[][]' ($n + 1)
        for ($i = 0; $i -le $n; $i++) { $dp[$i] = New-Object 'int[]' ($m + 1) }
        for ($i = $n - 1; $i -ge 0; $i--) {
            for ($j = $m - 1; $j -ge 0; $j--) {
                if ($aMid[$i] -ceq $bMid[$j]) { $dp[$i][$j] = $dp[$i + 1][$j + 1] + 1 }
                else { $dp[$i][$j] = [Math]::Max($dp[$i + 1][$j], $dp[$i][$j + 1]) }
            }
        }
        $i = 0; $j = 0
        while ($i -lt $n -and $j -lt $m) {
            if ($aMid[$i] -ceq $bMid[$j]) { $ops.Add(@(' ', $aMid[$i])); $i++; $j++ }
            elseif ($dp[$i + 1][$j] -ge $dp[$i][$j + 1]) { $ops.Add(@('-', $aMid[$i])); $i++ }
            else { $ops.Add(@('+', $bMid[$j])); $j++ }
        }
        while ($i -lt $n) { $ops.Add(@('-', $aMid[$i])); $i++ }
        while ($j -lt $m) { $ops.Add(@('+', $bMid[$j])); $j++ }
    }

    if ($s -gt 0) {
        for ($k = $a.Count - $s; $k -lt $a.Count; $k++) { $ops.Add(@(' ', $a[$k])) }
    }

    foreach ($o in $ops) { if ($o[0] -eq '+') { $res.add++ } elseif ($o[0] -eq '-') { $res.del++ } }
    if ($res.add -eq 0 -and $res.del -eq 0) { return $res }

    # 只保留变更点前后 Context 行，中间大段没动的不往面板塞（省 token 也更好读）
    $keep = New-Object 'bool[]' $ops.Count
    for ($k = 0; $k -lt $ops.Count; $k++) {
        if ($ops[$k][0] -ne ' ') {
            $lo = [Math]::Max(0, $k - $Context); $hi = [Math]::Min($ops.Count - 1, $k + $Context)
            for ($q = $lo; $q -le $hi; $q++) { $keep[$q] = $true }
        }
    }
    $out = New-Object System.Collections.Generic.List[string]
    $skipped = 0
    for ($k = 0; $k -lt $ops.Count; $k++) {
        if ($keep[$k]) {
            if ($skipped -gt 0) { $out.Add('…'); $skipped = 0 }
            $out.Add($ops[$k][0] + $ops[$k][1])
        } else { $skipped++ }
    }
    if ($out.Count -gt $MaxLines) {
        $res.truncated = $true
        $out = $out.GetRange(0, $MaxLines)
        $out.Add('…（还有更多改动，面板只显示前 ' + $MaxLines + ' 行）')
    }
    $res.lines = @($out)
    return [pscustomobject]$res
}

function Get-PanelFileText([string]$RelPath) {
    # 读一份用于 diff 的文本快照；二进制/不存在/读不动都返回 $null（不显示 diff）
    try {
        if ([string]::IsNullOrWhiteSpace($RelPath)) { return $null }
        $full = Resolve-AiPath $RelPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
        $fi = Get-Item -LiteralPath $full
        if ($fi.Length -gt 2MB) { return $null }
        if ($full -match '\.(png|jpe?g|gif|webp|zip|7z|rar|pdf|docx|xlsx|exe|dll|gguf|mp4|mp3|wav)$') { return $null }
        return [IO.File]::ReadAllText($full)
    } catch { return $null }
}

function Write-Log {
    param([string]$Text)
    try { Add-Content -Path $logFile -Value $Text -Encoding UTF8 } catch { }
}

# 状态文件。面板按这个渲染，字段名不能随便改。
function Write-State {
    param($St)
    try {
        # ⚠ 这里不要动 steps 里的 think。
        # 试过在终态把 think 清成空串 —— 面板上「思考」块就剩一个空壳，
        # 步骤卡的排版直接坏掉（标签在、内容没了），用户第一眼看到的就是残行。
        # 思考不进上下文这件事在落盘层解决（session 的 raw 跳过 think 步、
        # history 抽屉 think 留空），状态文件保持原样，界面才不会缺块。
        $json = $St | ConvertTo-Json -Depth 10
        # 原子写：先写临时文件再改名。
        # 直接 WriteAllText 有个坑 —— 面板正好在这时候读会读到半截 JSON，
        # ConvertFrom-Json 抛异常被 catch 掉，面板就显示上一次的状态，
        # 看起来像"卡住了"。任务跑得快的时候（每步都要写一次）很容易撞上。
        # 改名在同一个卷上是原子操作，读的一方要么看到旧的完整文件，要么看到新的。
        $tmpState = $StateFile + '.tmp'
        [IO.File]::WriteAllText($tmpState, $json, (New-Object Text.UTF8Encoding($false)))
        # 真正的原子替换。
        # 原来是「先 Delete 再 Move」——这两步之间文件是不存在的，
        # 面板正好在这几毫秒里读就会读到不存在 / 空文件，
        # 表现就是「气泡突然没了，过一会儿又出现」。
        # 而 Write-LivePhase 每 1.5 秒也在写同一个文件，撞上的概率比以前高得多。
        # ⚠ 不能用 [IO.File]::Replace —— 这台机器上它直接抛「路径的形式不合法」，
        # 于是每次写状态都失败，state.json 永远停在最初那个初始值。
        # 实测：「任务跑完了，面板还是第1路 准备 / 0s」就是这个原因。
        # 改用 Move-Item -Force：同卷覆盖是原子的，而且这里能用。
        if (Test-Path -LiteralPath $StateFile) {
            Move-Item -LiteralPath $tmpState -Destination $StateFile -Force -ErrorAction SilentlyContinue
        } else {
            [IO.File]::Move($tmpState, $StateFile)
        }
    } catch {
        # 写不进状态 = 面板收不到任何更新，表现出来的就是「卡在思考中不动」。
        # 以前这里静默吞，用户看到的是假死面板。至少记一笔，能查。
        # 注意不能调 Write-Log（它自己也写文件，可能同样失败），直接往 stderr 打。
        try { [Console]::Error.WriteLine('  [警告] 写 state.json 失败：' + $_.Exception.Message) } catch { }
    }
}

# 只修技术性的转义损坏，不改模型的意思。
# 例："data\resources\x" 在 JSON 里会被吃成带回车的东西。
function Repair-ActionStrings {
    param($Act)
    foreach ($f in @('path', 'find', 'replace', 'command')) {
        $v = [string]$Act.$f
        if (-not $v) { continue }
        $v = $v -replace '\\([a-zA-Z])', '\$1'
        $v = $v -replace "`r", ''
        $Act | Add-Member -NotePropertyName $f -NotePropertyValue $v -Force
    }
    # content 保留原样（里面的 \n 是模型想要的换行）
    return $Act
}

# ============================================================
#  意图路由
#  目的：任务简单时别给 19 个工具，模型反而挑得准。
# ============================================================

function Test-ProjectDeliverable {
    # 项目验收器：只做静态检查 + 看执行痕迹，不擅自运行未知脚本。
    # 目的是在 finish 前发现「能跑但没说明」「写了但没落盘」「只有文件没有用法」
    # 这类小模型最常见的半成品，而不是用固定文件名把项目判死。
    param([string]$Root, [object]$State, [string]$Answer)

    $missing = @()
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Missing = @('项目里一个文件都没有'); Count = 0 }
    }

    $code = @($files | Where-Object { $_.Extension -in @('.ps1', '.bat') })
    $docs = @($files | Where-Object { $_.Name -match '(?i)^README(\.|$)|\.md$' })
    $data = @($files | Where-Object { $_.Extension -in @('.jsonl', '.json', '.csv', '.txt', '.log') })

    if ($code.Count -eq 0) { $missing += '没有可执行入口（.ps1 / .bat）' }
    if ($docs.Count -eq 0) {
        $missing += '没有 README 或用法说明'
    } else {
        $docText = ''
        foreach ($d in $docs) { try { $docText += "`n" + [IO.File]::ReadAllText($d.FullName) } catch { } }
        if ($docText.Length -lt 30 -or $docText -notmatch '(?i)用法|运行|Usage|命令') {
            $missing += 'README 内容太短或没有写用法'
        } else {
            # 小模型写 README 常被截断：代码块/行内反引号没闭合，最后一行是 ".\"。
            $docLines = @($docText -split "`r?`n" | Where-Object { $_.Trim() })
            if ($docLines.Count -gt 0) {
                $lastDoc = $docLines[$docLines.Count - 1]
                $ticks = @($lastDoc.ToCharArray() | Where-Object { $_ -eq [char]96 }).Count
                if (($ticks % 2) -eq 1) { $missing += 'README 最后一行的反引号没闭合，说明没写完' }
            }
            if ((([regex]::Matches($docText, '(?m)^\s*```')).Count % 2) -eq 1) {
                $missing += 'README 的代码块没闭合，说明没写完'
            }
        }
    }
    if ($data.Count -eq 0) { $missing += '没有数据/记录文件' }

    $codeText = ''
    foreach ($f in $code) {
        try { $codeText += "`n" + [IO.File]::ReadAllText($f.FullName) } catch { }
    }
    if ($code.Count -gt 0 -and $codeText -notmatch '(?i)Add-Content|Set-Content|Out-File|ConvertTo-Json|Export-Csv|>>') {
        $missing += '入口里没有看到保存数据的动作'
    }

    $ran = @($State.steps | Where-Object {
        [string]$_.tool -in @('run_ps1', 'write_script')
    }).Count -gt 0
    if (-not $ran) { $missing += '没有真正运行过入口脚本' }
    # ok 只代表“调用发出去了”，write_script/run_ps1 的退出码在 note/obs 里。
    # 看最后一次主动 run_ps1，而不是 write_script 的自动空跑：
    # 前者才是“用户会怎么用”，后者只能证明脚本能启动。
    $runSteps = @($State.steps | Where-Object { [string]$_.tool -eq 'run_ps1' })
    if ($runSteps.Count -eq 0) {
        $missing += '没有用 run_ps1 主动跑一次'
    } else {
        $lastRun = $runSteps[$runSteps.Count - 1]
        $lastNote = [string]$lastRun.note
        $lastObs  = [string]$lastRun.obs
        $lastCmd  = [string]$lastRun.fp2
        $lastOk = ($lastNote -match '退出码\s+0') -and ($lastObs -notmatch '运行出错|错误：|错误输出|CommandNotFound|无法将.*识别|不是.*cmdlet|ParserError|MissingArgument|缺少参数')
        if (-not $lastOk) { $missing += '最后一次主动运行没有成功（看退出码/错误输出）' }
        # 脚本声明了 param() 却空跑，只能证明“能启动”，不能证明“能记录”。
        if ($codeText -match 'param\s*\(' -and [string]::IsNullOrWhiteSpace($lastCmd)) {
            $missing += '最后一次主动运行没有传入真实参数'
        }
    }

    if ($code.Count -gt 0 -and $codeText -notmatch '(?i)try\s*\{|catch\s*\{|Validate|Mandatory|throw|if\s*\([^\r\n]*(-not|-eq|-lt|-gt)|IsNullOrEmpty|IsNullOrWhiteSpace|Write-Error|错误：|用法|Usage') {
        $missing += '没有看到失败提示或参数校验'
    }
    if ($Answer -notmatch '用法|运行|命令|输入|记录|查看') {
        $missing += '最终答复没有告诉用户怎么用'
    }

    return [pscustomobject]@{
        Ok      = ($missing.Count -eq 0)
        Missing = $missing
        Count   = $files.Count
    }
}

function Get-NamedFiles {
    # 从任务文本里抠出「文件名」，而且要把目录前缀一起带上。
    # 只抓 `[\w\-.]+\.ext` 会把 "data/orders.jsonl" 抓成 "orders.jsonl"，
    # 于是「写到 paid.jsonl」这种题会被判成「根目录少了 orders.jsonl」——
    # 实测 pipe-filter-paid 就是被这条假警报打回的：模型明明写对了根目录的
    # paid.jsonl，却被要求去补一个 data\orders.jsonl，接着 make_dir、重写、
    # 空转，最后答案都写坏了。
    # 另一头也得管：任务说「在 mini 目录下建三个文件：main.ps1、config.txt、README.md」，
    # 光抓文件名会去查根目录，同样误报。所以按「句」处理：一句话里出现
    # 「在 X 目录下」，这一句剩下的裸文件名都补上 X 前缀。
    param([string]$Text)
    $ext = 'txt|csv|jsonl|json|md|ps1|bat|log'
    $pat = '(?<![\w\-\.])((?:[\w\-\.\u4e00-\u9fa5]+[\\/])*[\w\-\.\u4e00-\u9fa5]*\w\.(' + $ext + '))'
    $t = [string]$Text
    $out = @()
    # 先按句号/分号/换行切句，句内共享目录前缀
    foreach ($sent in [regex]::Split($t, '(?<=[。；;\n])')) {
        $dir = ''
        $dm = [regex]::Match($sent, '(在|到|放到|放在|存到|建在|生成到|存进)\s*([\w\-\.\u4e00-\u9fa5]+)\s*(目录下|目录里|目录|文件夹|子目录)')
        if ($dm.Success -and $dm.Groups[2].Value -notmatch '(?i)^(我|你|它|这里|那里)') { $dir = $dm.Groups[2].Value }
        foreach ($mm in [regex]::Matches($sent, $pat)) {
            $v = $mm.Value -replace '/', '\'
            if ($dir -and $v -notmatch '\\') { $v = $dir + '\' + $v }
            $v = $v.Trim('\')
            if ($v -and ($out -notcontains $v)) { $out += $v }
        }
    }
    return $out
}

function Repair-AnswerTail {
    # 4B 把 answer 写成“...例如 `.\scripts\...`”时，常在示例中途被截断：
    # 反引号/字符串没闭合，用户看到半句。README 里已有完整用法，
    # 这里把断掉的尾巴换成明确指引，不硬补命令（补错更糟）。
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    $t = $Text.Trim()
    if ($t -match '(?s)(例如|比如)\s*`[^`]*$') {
        $t = [regex]::Replace($t, '(?s)[，,、]?\s*(例如|比如)\s*`[^`]*$', '。完整用法见 README.md。')
    }
    return $t
}

function Get-Intent {
    param([string]$Text)
    $t = ([string]$Text).Trim()
    if (-not $t) { return 'operate' }

    # 纯闲聊
    if ($t.Length -le 14 -and $t -match '^(你好|您好|hi|hello|嘿|在吗|在不在|谢谢|多谢|哈哈|嗯+|哦+|好的|收到|ok|OK)') { return 'chat' }
    # 写东西
    if ($t -match '写一个|写个|做个|做一个|实现一个|实现|开发|帮我写|生成一个|小项目|写段|写一个.*脚本') { return 'build' }
    # 查资料
    if ($t -match '怎么用|怎样用|是什么|有哪些|参数|用法|文档|区别|什么意思|查一下|搜一下') { return 'query' }
    # 算数统计
    if ($t -match '多少|几个|几次|几条|统计|计算|求和|总和|平均|汇总|占比|排序|最大|最小') { return 'analyze' }
    return 'operate'
}

function Get-ToolNamesFor {
    param([string]$Intent, [string]$TaskText = '')
    # 按意图挑工具。没匹配到 flow 时用这个，别一股脑发 18 个。
    # 之前默认分支发 18 个（1315 tok），配上 system 1760 + 输出 600 = 3675，
    # 正好卡在 3696 上限，于是跑到第 2 步就触发「省上下文」砍工具，
    # 把 write_file 砍掉了，模型只好用 run_cmd echo > 绕，写出路径错的空文件。
    switch ($Intent) {
        'chat'    { return @('say', 'finish') }
        'query'   { return @('think', 'web_search', 'web_fetch', 'file_editor', 'read_file', 'list_dir', 'say', 'finish') }
        'build'   { return @('think', 'plan', 'write_script', 'write_file', 'read_file', 'multi_edit',
                             'replace_in_file', 'append_file', 'run_ps1', 'run_cmd', 'make_dir',
                             'say', 'note', 'finish', 'web_search') }
        'analyze' { return @('think', 'plan', 'list_dir', 'read_file', 'multi_edit', 'run_cmd',
                             'write_file', 'web_search', 'say', 'note', 'finish') }
        default   { return @('think', 'list_dir', 'read_file', 'write_file', 'append_file', 'multi_edit',
                             'make_dir', 'run_cmd', 'find_files', 'grep_file', 'say', 'note', 'finish') }
    }
}

function Get-ExtraToolsByTask {
    param([string]$TaskText)
    # 任务里明说了要干什么，就把对应工具塞进候选。
    # 走流程模板时也照样补 —— 模板工具表是静态的，上一轮就漏过 unzip。
    # 新加的三个工具（2026-11-20）：HTTP 请求 / 读 PDF / 完成提醒。
    $need = @()
    if ($TaskText -match 'http|https|接口|api|API|状态码|请求.*(地址|网址|链接|服务)|curl|调.*接口') { $need += 'http_request' }
    if ($TaskText -match 'pdf|PDF') { $need += 'pdf_read' }
    if ($TaskText -match '提醒|弹窗|通知|做完.*(叫|喊|告诉)|完成.*(叫|喊|告诉)') { $need += 'notify' }
    # 多文件查看/编辑、后缀识别、按类型运行
    if ($TaskText -match '多文件|多个文件|批量.*(改|替换|查看|编辑)|跨文件|后缀|扩展名|文件类型|怎么运行|运行.*(脚本|程序|文件)|查看.*(两个|三个|几个).*文件') { $need += 'file_editor' }
    if ($TaskText -match '改|替换|修改|重写|换成|改成|调整') { $need += 'multi_edit'; $need += 'replace_in_file' }
    # 现成技能：29 个验证过能跑的 .ps1，命中关键词就让它优先复用，而不是现写脚本
    if ($TaskText -match '重复文件|扩展名|求和|合计|大文件|批量改名|重命名|行数|字数|比较文件|搜索|查找|替换|目录树|合并|去重|csv|jsonl|json|空文件夹|日志|归档|解压|压缩|表格|xlsx|excel|网页|归类|整理|体检|安全|端口|dns|http|接口') { $need += 'skill' }
    if ($TaskText -match '第.{1,4}行') { $need += 'set_line'; $need += 'replace_in_file' }
    if ($TaskText -match '删除|删掉|清理掉|移除') { $need += 'delete_path' }
    if ($TaskText -match '新建.{0,4}(目录|文件夹)|建.{0,4}(目录|文件夹)|mkdir') { $need += 'make_dir' }
    # 子智能体：任务里点名要「子智能体/分身/subagent」才给这个工具
    if ($TaskText -match '子智能体|子agent|subagent|sub-agent|分身|子助手|子代理') { $need += 'subagent' }
    # Git：只给工具，不替用户做决定
    if ($TaskText -match '(?i)git|提交|暂存|commit|diff|版本|仓库|push|pull|分支|clone') { $need += 'git' }
    # 不会/不确定/最新/官方用法：先联网，别凭记忆
    if ($TaskText -match '不会|不确定|最新|官网|官方文档|教程|用法|怎么用|报错|错误码|版本|api|sdk|依赖|库') { $need += 'web_search'; $need += 'web_fetch' }
    if ($TaskText -match '上网|联网|搜索|搜一下|搜资料|查资料|百度|谷歌') { $need += 'web_search'; $need += 'web_fetch' }
    # 网络调试：抓包 / 拦截改包 / 发裸包 / 查端口。一次最多补两三个，别把上下文顶爆。
    if ($TaskText -match '抓包|抓流量|抓.{0,12}(包|请求|流量)|pcap|pktmon|wireshark') { $need += 'net_capture'; $need += 'net_packets'; $need += 'net_ports' }
    if ($TaskText -match '拦截|改包|改请求|重写请求|代理|mock|proxy') { $need += 'net_proxy'; $need += 'net_http' }
    if ($TaskText -match '发包|裸包|原始包|tcp.*(发|请求)|udp') { $need += 'net_send'; $need += 'net_ports' }
    if ($TaskText -match '端口|监听|占用') { $need += 'net_ports' }
    if ($TaskText -match 'net_(http|capture|proxy|send|ports)') { $need += 'net_http'; $need += 'net_proxy'; $need += 'net_ports' }
    if ($TaskText -match '数据包|pcapng|pcap|net_packets|哪个包|第.{1,3}个包') { $need += 'net_packets'; $need += 'net_capture' }
    if ($TaskText -match '改包|重写|改写|重放|net_rewrite|改.*请求|请求.*改|改到.*(通过|能过)') { $need += 'net_packets'; $need += 'net_rewrite' }
    return ($need | Select-Object -Unique)
}

function Get-ToolsJsonFor {
    param([string[]]$Names)
    if (-not $Names -or $Names.Count -eq 0) { return $ToolsSchemaRaw }
    $parts = @()
    foreach ($n in $Names) {
        if ($script:ToolSchemaMap.ContainsKey($n)) { $parts += $script:ToolSchemaMap[$n] }
    }
    if ($parts.Count -eq 0) { return $ToolsSchemaRaw }
    return ('[' + ($parts -join ',') + ']')
}

# ------------------------------------------------------------
#  上下文预算保护
#  实测 1 个中文字 ≈ 0.68 token，也就是 1 token ≈ 1.47 字符。
#  context 4096，给输出留 400，所以输入侧上限 3696 token。
#  历史里的英文/JSON 比中文便宜（约 3.5 字符/token），分开算更准。
#
#  为什么要这个：全量 45 题里 9 个任务是第 3 步就 400 Bad Request，
#  各 flow 一直是「多给点工具保险」，没人算过总账，6 个 flow 超预算。
#  flow 已经按用途收敛过，这里再加一层运行时兜底 ——
#  真到临界点时主动砍最没用的工具，而不是等 llama.cpp 吐 400。
# ------------------------------------------------------------
function Get-CtxTokens {
    param([string]$Text)
    if (-not $Text) { return 0 }
    $cjk = ([regex]::Matches($Text, '[\u4e00-\u9fa5]')).Count
    $other = $Text.Length - $cjk
    return [int][Math]::Round($cjk / 1.47 * 1.0 + $other / 3.5)
}

function Get-HistoryTokens {
    param([array]$History)
    $n = 0
    foreach ($m in $History) {
        $n += Get-CtxTokens ([string]$m.content)
        if ($m.tool_calls_json) { $n += Get-CtxTokens ([string]$m.tool_calls_json) }
    }
    return $n
}

# 按优先级从工具集里砍，直到装进预算。think/finish 永远保留。
function Trim-ToolsToBudget {
    param([string[]]$Names, [int]$Budget)

    # 无论如何都要留的：没它们干不成活
    $mustKeep = @('think', 'note', 'finish', 'say', 'rethink', 'plan', 'skill', 'split_task',
                  'file_editor', 'git', 'web_search', 'web_fetch',
                  'read_file', 'write_file', 'append_file', 'list_dir', 'run_cmd')

    $list = @($Names)
    $json = Get-ToolsJsonWithFinish -Names $list
    if ((Get-CtxTokens $json) -le $Budget) { return $list }

    # ---- 按「谁最能省空间」来砍，不是按位置 ----
    #
    # 原来的写法是从列表末尾往前删。列表顺序是 flows.json 里排的，
    # 跟重要性没关系 —— 实测「查东西」模板里 skill 排第 12 位，
    # 末尾往前砍第三个就把它砍掉了，等于白加。
    #
    # 现在按「去掉它能省多少 token」排序，从最费的开始砍。
    # 描述写得越详细占得越多，而详尽描述恰恰是次要工具的特征；
    # 核心工具（read_file 之类）描述短、省不了几个字，自然留到最后。
    $cand = @()
    foreach ($nm in $list) {
        if ($mustKeep -contains $nm) { continue }
        $sc = $script:ToolSchemaMap[$nm]
        if (-not $sc) { continue }
        $cand += [pscustomobject]@{ name = $nm; cost = (Get-CtxTokens ([string]$sc)) }
    }
    $cand = @($cand | Sort-Object cost -Descending)

    foreach ($c in $cand) {
        if ((Get-CtxTokens $json) -le $Budget) { break }
        $list = @($list | Where-Object { $_ -ne $c.name })
        $json = Get-ToolsJsonWithFinish -Names $list
    }
    return $list
}

# finish 不在 tools.ps1 里，它是收尾信号，由 agent 自己处理。
# 这里把 finish 的 schema 补进去（如果在子集里）。
function Get-ToolsJsonWithFinish {
    param([string[]]$Names)
    $json = Get-ToolsJsonFor -Names $Names
    # 通用工具：不管套哪个流程都得有，否则模型没法收尾、没法问人、没法重来。
    # 以前只加了 finish，结果 say 和 rethink 永远发不出去——
    # 信息不够时它只能瞎猜，走偏了也只能硬着头皮往下走。
    foreach ($name in @('finish', 'say', 'rethink')) {
        if ($json -match ('"name":"' + $name + '"')) { continue }
        $sc = $script:ToolSchemaMap[$name]
        if (-not $sc) { continue }
        if ($json -eq '[]' -or [string]::IsNullOrWhiteSpace($json)) { $json = '[' + $sc + ']' }
        else { $json = $json.TrimEnd(']') + ',' + $sc + ']' }
    }
    return $json
}

# ============================================================
#  会话
# ============================================================

function Get-SessionHistory {
    # 4 轮、每条 400 字。
    # 原来是 2 轮 / 180 字 —— 问答一来一回就占满了，
    # 用户回答「data」之后，下一轮根本看不到「我在问哪个目录」，
    # 于是又从头问一遍。
    #
    # 现在是两级检索：
    #   ① 每条会话落盘时已有 summary，先只比 summary，便宜；
    #   ② 摘要命中/接近截断线的候选才回读原文（content）精排；
    #   ③ 最后两条永远带上，保证「刚才聊到哪」不断线。
    param([int]$MaxTurns = 4, [int]$MaxCharsPerMsg = 400, [string]$Task = '')
    $out = @()
    if (-not (Test-Path -LiteralPath $SessionFile)) { return $out }
    try {
        $lines = @(Get-Content -LiteralPath $SessionFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
    } catch { return $out }
    if ($lines.Count -eq 0) { return $out }

    $want = [Math]::Max(($MaxTurns * 2), 2)
    $scan = [Math]::Max(30, ($MaxTurns * 4))
    $take = @($lines | Select-Object -Last $scan)
    if ($take.Count -le $want -or [string]::IsNullOrWhiteSpace($Task) -or -not (Get-Command Get-TextSummary -ErrorAction SilentlyContinue)) {
        # 会话很短 / 没有任务文本 / 记忆模块没加载：走原来的「最近几条」。
        $short = @()
        foreach ($l in $take) {
            try {
                $o = $l | ConvertFrom-Json
                $role = [string]$o.role
                $content = [string]$o.content
                if (-not $content) { continue }
                if ($role -notin @('user', 'assistant')) { continue }
                # note / think 是过程播报，不是用户和模型的正式对话；
                # 带进历史只会多占 prefill，跳过。
                if ([string]$o.kind) { continue }
                if ($content.Length -gt $MaxCharsPerMsg) { $content = $content.Substring(0, $MaxCharsPerMsg) + '…' }
                $short += @{ role = $role; content = $content; ts = [string]$o.ts }
            } catch { }
        }
        return @($short | Select-Object -Last $want)
    }

    $recs = @()
    $idx = 0
    foreach ($l in $take) {
        try {
            $o = $l | ConvertFrom-Json
            $role = [string]$o.role
            $content = [string]$o.content
            if (-not $content) { continue }
            if ($role -notin @('user', 'assistant')) { continue }
            if ([string]$o.kind) { continue }
            $sum = [string]$o.summary
            if ([string]::IsNullOrWhiteSpace($sum)) {
                $sum = Get-TextSummary -Text $content -MaxLen 140
            }
            $recs += [pscustomobject]@{
                Role    = $role
                Content = $content
                Ts      = [string]$o.ts
                Summary = $sum
                Index   = $idx
            }
            $idx++
        } catch { }
    }
    if ($recs.Count -le $want) {
        $short = @()
        foreach ($r in $recs) {
            $c = $r.Content
            if ($c.Length -gt $MaxCharsPerMsg) { $c = $c.Substring(0, $MaxCharsPerMsg) + '…' }
            $short += @{ role = $r.Role; content = $c; ts = $r.Ts }
        }
        return @($short | Select-Object -Last $want)
    }

    # ① 摘要粗排
    $coarse = @()
    foreach ($r in $recs) {
        $c = Get-SummaryScore -Task $Task -Summary $r.Summary
        $coarse += [pscustomobject]@{ Rec = $r; Score = [int]$c.Score }
    }
    $ordered = @($coarse | Sort-Object Score -Descending)
    $coarseTop = 10
    $cutoff = 0
    if ($ordered.Count -ge $coarseTop) { $cutoff = [int]$ordered[$coarseTop - 1].Score }

    # ② 候选回读原文精排；截断线附近的也读，宁可多读一段。
    $fine = @()
    foreach ($c in $ordered) {
        $isCandidate = ($fine.Count -lt $coarseTop) -or
                       ($c.Score -gt 0 -and $c.Score -ge ($cutoff - 3))
        if (-not $isCandidate) { continue }
        $t = Get-SummaryScore -Task $Task -Summary $c.Rec.Summary -Text $c.Rec.Content
        $final = [Math]::Max([int]$c.Score, [int]$t.Score)
        # 越靠近现在越重要，给一点点加成，避免只挑到很早的相似句。
        if ($c.Rec.Index -ge ($recs.Count - 4)) { $final += 1 }
        $fine += [pscustomobject]@{ Rec = $c.Rec; Score = $final }
    }

    # ③ 只保留真正相关的（分数 ≥5），不要为了凑满 8 条把无关闲聊也塞进去。
    # 无关历史会挤占第一步 prefill，反而让新任务慢几十秒。
    $must = @($recs | Select-Object -Last 2)
    $selected = @($fine | Where-Object { $_.Score -ge 5 } | Sort-Object Score -Descending | Select-Object -First $want | ForEach-Object { $_.Rec })
    foreach ($m in $must) {
        if (-not ($selected | Where-Object { $_.Index -eq $m.Index })) { $selected += $m }
    }
    $selected = @($selected | Sort-Object Index)
    # 条数超过上限时，从分数最低、且不是最后两条的开始丢。
    if ($selected.Count -gt $want) {
        $keep = @($selected | Select-Object -Last $want)
        $selected = $keep
    }

    foreach ($r in $selected) {
        $content = $r.Content
        if ($content.Length -gt $MaxCharsPerMsg) { $content = $content.Substring(0, $MaxCharsPerMsg) + '…' }
        $out += @{ role = $r.Role; content = $content; ts = $r.Ts }
    }
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        Write-Log ("  [两级检索] 会话 " + $recs.Count + " 条 → 摘要粗排 " + $coarseTop + " → 原文精排 " + $fine.Count + " → 带上 " + $out.Count)
    }
    return $out
}

# ------------------------------------------------------------
#  播报：一次任务只占一条气泡
#
#  原来每一句播报都 Add-SessionTurn 一次，于是「要统计 data…」
#  「建好了 text」「check.txt → text/…」各占一个独立气泡，
#  一屏冒出七八个短气泡，看着特别碎。
#
#  现在：同一次任务的所有播报合并成一条消息（换行分开），
#  每加一句就重写那一条。面板读到的永远是「一条 assistant 消息」，
#  视觉上是一个气泡在慢慢填字，而不是不断冒新气泡。
#
#  实现上用「把播报单独放一个文件、面板合并显示」太折腾，
#  改成：会话里只追加一次占位记录，后续更新时原地改写最后一行的内容。
#  会话文件很短（agent 自己会截到 60 行），重写的代价可以接受。
$script:NoteLinesThink = @()
$script:NoteLinesSay   = @()
function Add-SessionNote {
    param([string]$Text, [string]$Kind = 'think')
    # Kind 只有两种：
    #   think —— 模型脑子里想的（推理、计划、自己跟自己确认）
    #   say   —— 要对用户说的话（结论、提问、报进度）
    # 面板按 Kind 分开画：think 灰一点、小一点；say 正常气泡。
    # 混在一起的时候，用户分不清哪句是在跟他讲话。
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($Kind -ne 'say') { $Kind = 'think' }
    $line = '· ' + $Text.Trim()
    if ($Kind -eq 'think') {
        if (@($script:NoteLinesThink) -contains $line) { return }
        $script:NoteLinesThink = @(@($script:NoteLinesThink) + @($line))
        $arr = @($script:NoteLinesThink)
    } else {
        if (@($script:NoteLinesSay) -contains $line) { return }
        $script:NoteLinesSay = @(@($script:NoteLinesSay) + @($line))
        $arr = @($script:NoteLinesSay)
    }
    $body = ($arr -join "`n")
    # 24 行才折叠。原来是 10 行，think 一多就被「…」吃掉中间那段，
    # 用户看不到完整过程。折叠时保留头 14 行 + 尾 8 行。
    if ($arr.Count -gt 24) {
        $body = ((@($arr | Select-Object -First 14)) -join "`n") + "`n…（中间省略）…`n" + ((@($arr | Select-Object -Last 8)) -join "`n")
    }
    try {
        $sf = $SessionFile
        # ---- 就地更新，不要「删了再追加」----
        #
        # 原来是：把所有同类记录从会话里删掉，再把新的追加到末尾。
        # 后果是这类记录会在会话里「漂」——
        # 第1步 think 在第2位，第3步 note 进来后 think 还在第2位，
        # 第4步又 think，它被删掉再追加，于是跑到了 note 后面。
        # 面板上看起来就是「想法莫名其妙出现在进度下面」，顺序全乱了。
        #
        # 现在改成：找到第一条同类记录就原地替换，位置永远不变。
        $rec = '{"role":"assistant","kind":' + (To-JsonStr $Kind) + ',"content":' + (To-JsonStr $body) +
               ',"ts":' + (To-JsonStr (Get-Date -Format 'MM-dd HH:mm:ss')) +
               ',"ok":true,"files":[],"raw":""}'
        $kept = @()
        $placed = $false
        if (Test-Path -LiteralPath $sf) {
            foreach ($ln in @(Get-Content -LiteralPath $sf -Encoding UTF8 | Where-Object { $_.Trim() })) {
                $isSame = $false
                try {
                    $o = $ln | ConvertFrom-Json
                    $oKind = 'think'
                    if ($o.PSObject.Properties.Name -contains 'kind' -and $o.kind) { $oKind = [string]$o.kind }
                    if ([string]$o.role -eq 'assistant' -and $oKind -eq $Kind -and
                        ([string]$o.content).StartsWith(([char]0x00B7 + ' '))) { $isSame = $true }
                } catch { }
                if ($isSame) {
                    # 同类记录：在原位置换上最新内容（只换第一次遇到的）
                    if (-not $placed) { $kept += $rec; $placed = $true }
                    # 多余的同类记录直接丢掉
                } else {
                    $kept += $ln
                }
            }
        }
        if (-not $placed) { $kept += $rec }
        # 先写临时文件再改名：写到一半失败也不会把整份会话截断。
        # （这台机器上不用 [IO.File]::Replace —— 它会报「路径的形式不合法」，Write-State 里记过这个坑）
        $noteTmp = $sf + '.tmp'
        [IO.File]::WriteAllLines($noteTmp, $kept, (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $noteTmp -Destination $sf -Force
    } catch { }
}

function Add-SessionTurn {
    param(
        [string]$Role, [string]$Content, [bool]$Ok = $true, [array]$Files = @(),
        [string]$Raw = '', [string]$Kind = '',
        [int]$Tok = 0, [double]$Sec = 0, [double]$Speed = 0,
        [double]$CacheHit = 0, [int]$CtxUsed = 0, [int]$CtxLimit = 0
    )
    try {
        # 注意：这里不能把换行压成空格、也不能 500 字砍掉 ——
        # 实测「写个计算器 calc.ps1」的答案 726 字，一压一砍，面板上代码块直接断成
        # 「```powershell param( [double…」。原样保留换行和 Markdown，只留 8000 字兜底上限。
        $clean = ($Content -replace "`r`n", "`n").Replace("`r", "`n").Trim()
        if ($clean.Length -gt 8000) { $clean = $clean.Substring(0, 8000) + '…（后略）' }
        if ($Raw.Length -gt 4000) { $Raw = $Raw.Substring($Raw.Length - 4000) }
        $fileJson = (($Files | Where-Object { $_ -and $_ -match '\.\w{1,5}$' } | Select-Object -Unique | ForEach-Object { To-JsonStr $_ }) -join ',')
        # 每段话落盘时顺手生成摘要（纯规则，不调模型）。
        # 下一轮回顾先看这条摘要，判断相关后再回读 content/raw。
        $sumText = ''
        if (Get-Command Get-TextSummary -ErrorAction SilentlyContinue) {
            $sumText = Get-TextSummary -Text $clean -MaxLen 150
        }
        # 每条最终回答带上本轮的用量，面板气泡下面直接显示。
        # 数字用 InvariantCulture，避免某些区域设置把小数点写成逗号导致 JSON 坏掉。
        $meterJson = ''
        if ($Tok -gt 0) { $meterJson += ',"tok":' + [string]$Tok }
        if ($Sec -gt 0) { $meterJson += ',"sec":' + [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', [double]$Sec) }
        if ($Speed -gt 0) { $meterJson += ',"speed":' + [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', [double]$Speed) }
        if ($CacheHit -gt 0) { $meterJson += ',"cacheHit":' + [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', [double]$CacheHit) }
        if ($CtxUsed -gt 0) { $meterJson += ',"ctxUsed":' + [string]$CtxUsed }
        if ($CtxLimit -gt 0) { $meterJson += ',"ctxLimit":' + [string]$CtxLimit }
        $line = '{"role":' + (To-JsonStr $Role) +
                ',"content":' + (To-JsonStr $clean) +
                ',"summary":' + (To-JsonStr $sumText) +
                ',"ts":' + (To-JsonStr (Get-Date -Format 'MM-dd HH:mm:ss')) +
                ',"ok":' + $(if ($Ok) { 'true' } else { 'false' }) +
                ',"files":[' + $fileJson + ']' +
                ',"raw":' + (To-JsonStr $Raw) +
                $(if ($Kind) { ',"kind":' + (To-JsonStr $Kind) } else { '' }) +
                $meterJson + '}'
        Add-Content -LiteralPath $SessionFile -Value $line -Encoding UTF8

        # 截断只在偶尔做一次。
        # 原来每写一条都要读整个文件、数行数、超了再整个重写 ——
        # 而 think 自动播报让写入频率翻了几倍（每一步至少一条），
        # 会话长到几百行时每写一行就要读一次几百行的文件。
        # 改成每 20 次才检查，其余 19 次就是一次纯追加。
        $script:sessWrites = [int]$script:sessWrites + 1
        if ($script:sessWrites % 20 -eq 0) {
            $all = @(Get-Content -LiteralPath $SessionFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
            # 120 条。原来是 60，聊久一点前面的记录就被滚掉了。
            if ($all.Count -gt 120) {
                [IO.File]::WriteAllLines($SessionFile, @($all | Select-Object -Last 120), (New-Object Text.UTF8Encoding($false)))
            }
        }
    } catch { }
}

# 把一步动作翻译成 function calling 的 assistant 回合。
# 主循环靠这个让模型看到"自己刚才调了什么"，不然它会把同一件事反复做。
function Format-ToolCallMessage {
    param($Act, [string]$CallId)

    $tool = [string]$Act.tool
    $args = [ordered]@{}

    if ($tool -eq 'say') {
        $v = [string]$Act.message; if (-not $v) { $v = [string]$Act.content }
        $args['message'] = $v
    }
    elseif ($tool -eq 'rethink') {
        $v = [string]$Act.reason; if (-not $v) { $v = [string]$Act.think }
        $args['reason'] = $v
    }
    elseif ($tool -eq 'plan') {
        $v = [string]$Act.steps; if (-not $v) { $v = [string]$Act.content }
        $args['steps'] = $v
    }
    elseif ($tool -eq 'finish') {
        $args['answer'] = [string]$Act.answer
    }
    elseif ($tool -in @('run_cmd', 'syshelp', 'win_doc', 'help', 'web_search')) {
        $args['command'] = [string]$Act.command
    }
    elseif ($tool -eq 'web_fetch') {
        $args['path'] = [string]$Act.path
    }
    elseif ($tool -eq 'file_editor') {
        $args['action'] = [string]$Act.action
        $p = [string]$Act.path
        if ([string]::IsNullOrWhiteSpace($p) -and $Act.paths) {
            $p = (@($Act.paths) | ForEach-Object { [string]$_ }) -join "`n"
        }
        $args['path'] = $p
        if ($Act.find) { $args['find'] = [string]$Act.find }
        if ($Act.replace) { $args['replace'] = [string]$Act.replace }
        if ($Act.content) { $args['content'] = [string]$Act.content }
        if ($Act.line) { $args['line'] = [string]$Act.line }
        if ($Act.end_line) { $args['end_line'] = [string]$Act.end_line }
        if ($Act.command) { $args['command'] = [string]$Act.command }
    }
    elseif ($tool -eq 'git') {
        $args['action'] = [string]$Act.action
        $args['path'] = [string]$Act.path
        if ($Act.files) { $args['files'] = [string]$Act.files }
        if ($Act.message) { $args['message'] = [string]$Act.message }
        if ($Act.command) { $args['command'] = [string]$Act.command }
    }
    elseif ($tool -eq 'replace_in_file') {
        $args['path'] = [string]$Act.path
        $args['find'] = [string]$Act.find
        $args['replace'] = [string]$Act.replace
    }
    elseif ($tool -eq 'multi_edit') {
        $args['path'] = [string]$Act.path
        $args['edits'] = @($Act.edits)
    }
    elseif ($tool -in @('read_file', 'list_dir', 'make_dir', 'delete_path', 'run_ps1', 'run_bat')) {
        $args['path'] = [string]$Act.path
    }
    else {
        $args['path'] = [string]$Act.path
        $args['content'] = [string]$Act.content
    }

    $argJson = '{'
    $first = $true
    foreach ($k in $args.Keys) {
        if (-not $first) { $argJson += ',' }
        if ($k -eq 'edits') {
            $argJson += (To-JsonStr $k) + ':' + (ConvertTo-Json -InputObject @($args[$k]) -Depth 5 -Compress)
        } else {
            $argJson += (To-JsonStr $k) + ':' + (To-JsonStr ([string]$args[$k]))
        }
        $first = $false
    }
    $argJson += '}'

    if ([string]::IsNullOrWhiteSpace($CallId)) { $CallId = 'call_' + [Guid]::NewGuid().ToString('N').Substring(0,16) }

    return [pscustomobject]@{
        role            = 'assistant'
        content         = [string]$Act.think
        tool_calls_json = '[{"id":' + (To-JsonStr $CallId) + ',"type":"function","function":{"name":' + (To-JsonStr $tool) + ',"arguments":' + (To-JsonStr $argJson) + '}}]'
        call_id         = $CallId
    }
}

# ============================================================
#  计划清单
# ============================================================

function Format-PlanList {
    param($Steps)
    if (-not $Steps -or $Steps.Count -eq 0) { return '' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('【任务清单】（做完一步自动打勾，只写还没做的）')
    $i = 0
    foreach ($s in $Steps) {
        $i++
        $mark = if ($s.done) { '[x]' } else { '[ ]' }
        [void]$sb.AppendLine(("{0} {1}. {2}" -f $mark, $i, $s.text))
    }
    return $sb.ToString().TrimEnd()
}

# 模型偶尔把「要调的工具」当成话讲出来，播报里就是一整串
#   {"name": "write_script", "arguments": {"path": "logcheck.ps1", "content": "param(\n ...
# 用户看着像胡言乱语。这里把它压成一个纯文字标签：「【写文件】logcheck.ps1」。
function Format-NoteText([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    if ($Text -notmatch '"name"\s*:\s*"' -or $Text -notmatch '"arguments"') { return $Text }
    $mN = [regex]::Match($Text, '"name"\s*:\s*"([A-Za-z_][A-Za-z0-9_]*)"')
    if (-not $mN.Success) { return $Text }
    $tool = $mN.Groups[1].Value
    $mP = [regex]::Match($Text, '"path"\s*:\s*"([^"]{1,120})"')
    $path = if ($mP.Success) { $mP.Groups[1].Value } else { '' }
    $label = switch -Regex ($tool) {
        '^write_script$|^write_file$|^append_file$' { '写文件' }
        '^run_ps1$|^run_cmd$'                      { '跑命令' }
        '^list_dir$'                               { '看目录' }
        '^read_file$|^read_lines$|^grep_file$'     { '读文件' }
        '^think$'                                  { '思考' }
        '^plan$'                                   { '排步骤' }
        '^finish$'                                 { '收尾' }
        default                                    { '调用 ' + $tool }
    }
    if ($path) { return ('【' + $label + '】' + $path) }
    return ('【' + $label + '】')
}

# 绕圈/只读/重复被强制收尾时，答案别拿原始观察拼。
# 以前的写法是 ($obs -split "`n" -join '；')，面板上就是一坨
# 「已覆盖 logcheck.ps1（1203 字符）。这是整个文件重写…；【框架刚替你跑了一遍…】；（注意：这个脚本…」
# 用户完全看不懂。这里只挑出错的那一两行，前面补一句人话。
function Get-StuckAnswer([string]$Obs, [string]$What) {
    $lines = @(($Obs -split "`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $err = @($lines | Where-Object { $_ -match '错误|异常|Exception|退出码|Cannot|无法|不存在|not recognized|failed|Failed' } |
             Select-Object -First 2)
    if ($err.Count -eq 0) { $err = @($lines | Select-Object -First 2) }
    $body = ($err -join '。')
    if ($body.Length -gt 200) { $body = $body.Substring(0, 200) + '…' }
    $lead = if ($What) { "卡在 $What 上" } else { '卡住了' }
    if (-not $body) { return "$lead，没能做完。" }
    return "$lead：$body"
}

function Set-PlanStepDone {
    param($Plan)
    if (-not $Plan) { return $Plan }
    foreach ($p in $Plan) { if (-not $p.done) { $p.done = $true; break } }
    return $Plan
}

# ============================================================
#  模型调用
# ============================================================

# 把「模型已生成多少字」实时写进 state，面板就不用干等了。
#
# 为什么需要：CPU 上 4B 大约 3.7 tok/s，一步 60-180 秒很正常。
# 这期间 state 里 phase 一直停在「思考中」，面板看着就是假死 ——
# 用户不知道它是在干活还是挂了。
# 现在每 1.5 秒更新一次：「正在想… 已 42 字」或者「正在写 write_file…」。
function Write-LivePhase {
    param([int]$Chars = 0, [string]$Tool = '')
    if (-not $script:LiveState) { return }
    try {
        # 工具调用和纯文本都显示进度。
        # 4B 大多数时候走工具调用（think / write_file），只显示「正在想…」
        # 的话，那 60-180 秒里还是看不到任何动静。
        $phase = ''
        if ($Tool) {
            if ($Chars -gt 0) { $phase = "正在写 $Tool · $Chars 字" }
            else { $phase = "正在写 $Tool…" }
        } elseif ($Chars -gt 0) {
            $phase = "正在想 · $Chars 字"
        } else {
            $phase = '正在连接模型…'
        }
        # 实时吐字速度：按两次调用之间的字符增量估 tok/s（1.47 字 ≈ 1 tok）。
        # 真实值要等这一步结束（timings 里的 predicted_per_second 会覆盖它），
        # 但生成中的几十秒里面板就能看到会动的速度，而不是干等。
        $now = Get-Date
        if ($script:LivePrevT -and $Chars -gt $script:LivePrevChars) {
            $dt = ($now - $script:LivePrevT).TotalSeconds
            if ($dt -ge 0.5) {
                $script:LiveState.speed = [math]::Round((($Chars - $script:LivePrevChars) / 1.47) / $dt, 1)
            }
        }
        $script:LivePrevT = $now
        $script:LivePrevChars = $Chars
        $script:LiveState.phase = $phase
        if ($script:LiveClock) { $script:LiveState.elapsed = [double]$script:LiveClock.Elapsed.TotalSeconds }
        # 直接覆盖写，不走 Write-State —— 那边还要序列化 steps，每 1.5 秒做一次太重。
        $json = $script:LiveState | ConvertTo-Json -Depth 6 -Compress
        $tmp = $script:LiveStateFile + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $script:LiveStateFile) {
            Move-Item -LiteralPath $tmp -Destination $script:LiveStateFile -Force -ErrorAction SilentlyContinue
        } else {
            [IO.File]::Move($tmp, $script:LiveStateFile)
        }
    } catch { }
}

function Convert-ArgumentsToJson($Arguments) {
    if ($null -eq $Arguments) { return '{}' }
    if ($Arguments -is [string]) {
        $s = [string]$Arguments
        if ($s.Trim()) { return $s }
        return '{}'
    }
    try { return (ConvertTo-Json -InputObject $Arguments -Depth 8 -Compress) } catch { return '{}' }
}

# 从正文里扫出顶层 JSON 对象。模型有时不按数组输出，而是直接吐：
#   {"name":"think","arguments":{...}}
# 之前只认 [...] 数组，这种单对象会被当成纯文字，连续空转三次后判失败。
function Get-JsonObjectSegments([string]$Text) {
    $segments = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return $segments }
    $depth = 0
    $start = -1
    $inString = $false
    $escape = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            if ($escape) { $escape = $false }
            elseif ($ch -eq [char]92) { $escape = $true }
            elseif ($ch -eq [char]34) { $inString = $false }
            continue
        }
        if ($ch -eq [char]34) {
            $inString = $true
            continue
        }
        if ($ch -eq [char]123) {
            if ($depth -eq 0) { $start = $i }
            $depth++
        } elseif ($ch -eq [char]125) {
            if ($depth -gt 0) {
                $depth--
                if ($depth -eq 0 -and $start -ge 0) {
                    $segments += $Text.Substring($start, $i - $start + 1)
                    $start = -1
                }
            }
        }
    }
    return $segments
}

function Invoke-Model {
    param([array]$Messages, [string]$ToolsJson = '', [switch]$ForceTool, [switch]$ForceFinish, [int]$MaxTokens = 0,
          [string]$SaveRequest = '')

    $msgJson = foreach ($m in $Messages) {
        $role = [string]$m.role
        if ($role -eq 'assistant' -and $m.tool_calls_json) {
            '{"role":"assistant","content":' + (To-JsonStr ([string]$m.content)) +
            ',"tool_calls":' + [string]$m.tool_calls_json + '}'
        } elseif ($role -eq 'tool') {
            '{"role":"tool","tool_call_id":' + (To-JsonStr ([string]$m.tool_call_id)) +
            ',"content":' + (To-JsonStr ([string]$m.content)) + '}'
        } else {
            '{"role":' + (To-JsonStr $role) + ',"content":' + (To-JsonStr ([string]$m.content)) + '}'
        }
    }

    if (-not $ToolsJson) { $ToolsJson = $ToolsSchemaRaw }
    $choice = if ($ForceTool) { '"required"' } else { '"auto"' }

    # 记下「这次估计要发多少 token」。等 llama 回报真实 prompt_n 后拿它反推校准系数。
    try {
        $script:LastEstIn = [int]((Get-CtxTokens (($msgJson -join ','))) + (Get-CtxTokens $ToolsJson) + 8)
    } catch { $script:LastEstIn = 0 }

    # 单步输出上限。
    # ⚠ 实测教训：MAX 档原来传 -1（llama 不限长度），模型在第 3 步把工具调用
    # JSON 当文本吐完之后掉进了「0123456789…」无限复读，1.8 tok/s 磨了 8 分钟不
    # 停 —— 真正的天花板不该交给模型自觉。这里改成有限的大额度，MAX 只是
    # 「比别的档宽松」，不是「永不收口」。
    $maxTok = if ($MaxTokens -gt 0) { $MaxTokens } else { [int]$Cfg.maxTokens }
    # 接口模式：很多新模型是「始终思考」的（GLM-5.3 / o 系），
    # 思考 token 也算在 max_tokens 里。600 这种本地额度会被思考吃光，
    # 表现就是 content 全空、finish_reason=length —— 看起来像模型不会干活。
    # 1200 也不够：MAX 档实测写一段 multi_edit 都撞上限，后半截参数被切掉，
    # 于是「参数解析失败 → 空转 → failed」—— 看着像模型烂，其实是额度给小了。
    # 接口不需要为速度省 token，按档位给足。
    if ($script:IsApiMode -and $maxTok -ge 200) {
        $apiFloor = 1200
        if ($maxTok -lt $apiFloor) { $maxTok = $apiFloor }
    }
    if ($Reasoning -eq 4 -and -not $script:IsApiMode) { $maxTok = 1500 }
    # 请求超时跟着输出额度走。
    # 本地 3~3.5 tok/s：600 token ≈ 180 秒（240 够），1500 token ≈ 450 秒（240 不够）。
    # 原来一刀切 stepTimeoutSeconds，MAX 等于「必被掐」—— 被掐后框架还重试一次，
    # 又白烧一遍 240 秒，看起来就是原地打转。
    $script:StepTimeoutSec = [int]$Cfg.stepTimeoutSeconds
    if (-not $script:IsApiMode) {
        $needSec = [int]([Math]::Ceiling($maxTok * 0.33)) + 30
        if ($needSec -gt $script:StepTimeoutSec) { $script:StepTimeoutSec = $needSec }
    }
    $timeoutSec = $script:StepTimeoutSec
    $script:Degenerate = $false

    $jsonBody = '{"model":' + (To-JsonStr $script:ApiModelName) + ',"messages":[' + ($msgJson -join ',') + ']' +
                ',"temperature":' + ([string]$Cfg.temperature) +
                ',"top_p":' + ([string]$Cfg.topP) +
                ',"max_tokens":' + [string]$maxTok +
                # 接口模式把滑块翻译成服务端的 reasoning_effort：0 不发（等于关闭），
                # 3 和 4 都发 high —— 多数服务端只认 low/medium/high 三档。
                $(if ($script:IsApiMode -and $Reasoning -ge 1) {
                    ',"reasoning_effort":"' + ([string]$script:ApiEffortMap[$Reasoning]) + '"'
                  } else { '' }) +
                # 本地 llama 的思考服务：开不开思考由 llama 自己的 reasoning 机制决定
                # （启动参数 --reasoning auto，逐次请求走 chat_template_kwargs.enable_thinking）。
                # 面板推理力度 = 0（关闭）→ 明确关掉；>=1 → 打开，思考会作为
                # delta.reasoning_content 流回来（下面单独收，不混进正文）。
                # 接口模式不发这个字段，第三方网关不认。
                $(if (-not $script:IsApiMode) {
                    if ($Reasoning -ge 1) { ',"chat_template_kwargs":{"enable_thinking":true}' }
                    else { ',"chat_template_kwargs":{"enable_thinking":false}' }
                  } else { '' }) +
                ',"tools":' + $ToolsJson +
                ',"tool_choice":' + $choice +
                # 本地 llama 明确开启 prompt cache：每一步只有尾部新增的
                # assistant/tool 消息需要 prefill，system+历史前缀直接命中。
                # API 模式不加这个字段，避免第三方网关拒收未知参数。
                $(if (-not $script:IsApiMode) { ',"cache_prompt":true' } else { '' }) +
                # include_usage：llama-server 会在最后一个 chunk 里带 usage + timings。
                # timings 里有真实的 predicted_per_second（tok/s）和 cache_n/prompt_n（缓存命中），
                # 面板进度条要显示的就是这两个数 —— 不用再拿字符数瞎估。
                ',"stream_options":{"include_usage":true}' +
                ',"stream":true}'
    $bytes = [Text.Encoding]::UTF8.GetBytes($jsonBody)
    # 第一步的请求体落盘，给预热脚本重放用（见 $script:PrefixFile）。
    # 只在本地 llama 模式存：接口模式的请求体里没有 cache_prompt，重放没意义。
    if ($SaveRequest -and -not $script:IsApiMode) {
        try {
            [IO.File]::WriteAllText($SaveRequest, $jsonBody, (New-Object Text.UTF8Encoding($false)))
        } catch { }
        if ($script:BootWatch) {
            $script:BootWatch.Stop()
            try { Write-Log ("  [计时] 进程启动 → 第一次请求发出：" + [math]::Round($script:BootWatch.Elapsed.TotalSeconds, 1) + ' 秒') } catch { }
        }
    }

    # ---- 流式请求 ----
    # Invoke-WebRequest 是一次性把响应全收完才返回的，看不到中间过程。
    # 要用 HttpWebRequest + StreamReader 逐行读 SSE：
    #   data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"\"path"}}]}}]}
    # 工具调用时分片是半截 JSON（"path" / "\":" / " \" / "a.txt"），
    # 拼起来才完整 —— 这正好就是「模型一个字一个字写参数」的样子。
    # 纯文本回答（finish / 闲聊）分片是 content，直接显示。
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # 每次请求前清掉上一步的 timings，别把上一步的命中当成这一步的。
    $script:LastTimings = $null
    $script:LastUsage = $null
    $resp = $null
    $reader = $null
    $acc = ''
    # llama 思考服务流回来的思考（delta.reasoning_content）。单独累计：
    # 不进 $acc（$acc 是正文，要参与 answer 解析 / 复读检测 / 写进历史）。
    $reasonAcc = ''
    $dtCalls = @{}   # index -> @{ id; name; args }
    $finishReason = ''
    $errMsg = ''
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $req = [System.Net.HttpWebRequest]::Create("$Api/chat/completions")
            $req.Method = 'POST'
            $req.ContentType = 'application/json; charset=utf-8'
            # 接口模式要带 Bearer 令牌；本地 llama 不需要（留空就是不加）。
            if ($script:ApiKey) { $req.Headers.Add('Authorization', 'Bearer ' + $script:ApiKey) }
            # 超时按「这次要吐多少字」算，别再一刀切 stepTimeoutSeconds。
            # MAX 一步 1500 token，本地实测 3~3.5 tok/s ≈ 450 秒；按 240 秒算，
            # 它根本吐不完就被掐断，表现就是「写到一半停了 / 从头复读」。
            $req.Timeout = [int]$timeoutSec * 1000
            $req.ReadWriteTimeout = [int]$timeoutSec * 1000
            $req.ContentLength = $bytes.Length
            $reqStream = $req.GetRequestStream()
            $reqStream.Write($bytes, 0, $bytes.Length)
            $reqStream.Close()

            $resp = $req.GetResponse()
            $reader = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)

            # 屏幕还没输出过任何字符时，用这个标记判断要不要换行
            $printed = $false
            # 实时进度：模型吐字很慢（CPU 上约 3.7 tok/s），
            # 一步要 60-180 秒。这期间 state 里 phase 一直停在「思考中」，
            # 面板看着就是假死。这里每收到一片就把「已生成多少字」写进 state，
            # 面板就能显示成会动的「正在想… 已 42 字」。
            $liveChars = 0
            $lastLive = Get-Date
            # 首字时间：模型把全部输入算完、吐出第一个字之前，面板上什么都看不到。
            # 这段时间才是用户说的「连接模型很慢」，单独计。
            $ttft = 0.0
            while (-not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                if (-not $line) { continue }
                if (-not $line.StartsWith('data: ')) { continue }
                $payload = $line.Substring(6).Trim()
                if ($payload -eq '[DONE]') { break }

                $chunk = $null
                try { $chunk = $payload | ConvertFrom-Json } catch { continue }
                # usage/timings chunk 没有 choices —— 在这里抓走再 continue，别丢。
                # llama-server 开了 include_usage 后最后一块带 timings：
                # predicted_per_second = 真 tok/s；cache_n/(cache_n+prompt_n) = 真缓存命中率。
                if ($chunk.timings) { $script:LastTimings = $chunk.timings }
                # 接口模式：DeepSeek 在 usage 里给 prompt_tokens / completion_tokens /
                # prompt_cache_hit_tokens —— 这是唯一能算钱的地方。
                if ($chunk.usage) { $script:LastUsage = $chunk.usage }
                if (-not $chunk.choices) { continue }
                $d = $chunk.choices[0].delta
                if ($chunk.choices[0].finish_reason) { $finishReason = [string]$chunk.choices[0].finish_reason }
                if ($ttft -eq 0 -and $d -and ($d.content -or $d.tool_calls -or $d.reasoning_content)) { $ttft = $sw.Elapsed.TotalSeconds }

                # 思考分片（llama 思考服务 / 接口的 reasoning_content）：
                # 单独累计并单独播报，kind=think → 面板显示成「正在思考」。
                if ($d -and $d.reasoning_content) {
                    $rpiece = [string]$d.reasoning_content
                    $liveChars += $rpiece.Length
                    $reasonAcc += $rpiece
                    Write-Host $rpiece -NoNewline -ForegroundColor DarkGray
                    StreamPiece -Text $rpiece -Kind 'think'
                }

                # 纯文本分片
                if ($d.content) {
                    $piece = [string]$d.content
                    $liveChars += $piece.Length
                    if (-not $printed) { Write-Host '    ' -NoNewline -ForegroundColor DarkGray; $printed = $true }
                    Write-Host $piece -NoNewline -ForegroundColor Gray
                    $acc += $piece
                    StreamPiece -Text $piece -Kind 'text'

                    # 退化复读保险：小模型在「不限长度」的宽松提示下会掉进原地循环
                    # （实测：把工具调用 JSON 当文本吐完后开始 0123456789… 无限重复）。
                    # 判据很简单、几乎不会误伤正文：末尾 32 字和它前 32 字完全一样，
                    # 说明周期 ≤32 的重复已经成立，直接掐断这次生成，交给上层收尾。
                    if ($acc.Length -ge 96) {
                        $tail32 = $acc.Substring($acc.Length - 32)
                        $prev32 = $acc.Substring($acc.Length - 64, 32)
                        if ($tail32 -eq $prev32) {
                            $script:Degenerate = $true
                            Write-Log '  [退化] 输出开始原地重复，提前掐断这次生成'
                            break
                        }
                    }
                }
                # 工具调用分片：按 index 累加
                if ($d.tool_calls) {
                    foreach ($tc in @($d.tool_calls)) {
                        $ix = [int]$tc.index
                        if (-not $dtCalls.ContainsKey($ix)) {
                            $dtCalls[$ix] = [pscustomobject]@{ id = ''; name = ''; args = ''; shown = $false }
                        }
                        $cur = $dtCalls[$ix]
                        if ($tc.id) { $cur.id = [string]$tc.id }
                        if ($tc.function -and $tc.function.name) { $cur.name = [string]$tc.function.name }
                        if ($tc.function -and $null -ne $tc.function.arguments) {
                            $frag = [string]$tc.function.arguments
                            $liveChars += $frag.Length
                            $prevArgsLen = $cur.args.Length
                            $cur.args += $frag
                            # 参数分片实时显示（这就是「一个字一个字」的效果）
                            if (-not $cur.shown) {
                                Write-Host ("`r    " + [char]0x2192 + " " + $cur.name + " ") -NoNewline -ForegroundColor DarkCyan
                                $cur.shown = $true
                                StreamPiece -Text ("→ " + $cur.name + " ") -Kind 'tool'
                            }
                            Write-Host $frag -NoNewline -ForegroundColor DarkYellow

                            # 直接吐模型原始输出 —— 浮窗就是个「模型正在写什么」的实时窗口，
                            # 不做任何美化。转成人话反而看不出它到底在写什么，
                            # 出问题时（比如 JSON 写歪了）也没法从浮窗上发现。
                            StreamPiece -Text $frag -Kind 'tool'
                        }
                    }
                }

                # 每 1.5 秒把进度写进 state，面板就能显示成会动的数字。
                # 不能每片都写：这是磁盘 IO，一片一次会把慢盘拖垮。
                if (((Get-Date) - $lastLive).TotalSeconds -ge 1.5) {
                    $lastLive = Get-Date
                    $script:LiveChars = $liveChars
                    $curName = ''
                    foreach ($kc in $dtCalls.Keys) { if ($dtCalls[$kc].name) { $curName = [string]$dtCalls[$kc].name; break } }
                    Write-LivePhase -Chars $liveChars -Tool $curName
                }
            }
            if ($printed -or $dtCalls.Count -gt 0) { Write-Host '' }
            break
        } catch {
            $errMsg = $_.Exception.Message
            if ($reader) { try { $reader.Close() } catch { } }
            if ($resp) { try { $resp.Close() } catch { } }
            if ($attempt -ge 2) { throw }
            Write-Log ("  模型请求失败，重试一次：" + $errMsg)
            Start-Sleep -Seconds 2
            $acc = ''
            $reasonAcc = ''
            $dtCalls = @{}
        }
    }
    if ($reader) { try { $reader.Close() } catch { } }
    if ($resp) { try { $resp.Close() } catch { } }
    $sw.Stop()

    # ---- 计时：等首字 / 逐字生成，分开记 ----
    # 首字慢 = 输入要重新算（缓存没命中）；生成慢 = CPU 逐 token 推理。
    # 两者的优化方向完全不同，混成一个总时间就没法判断该修哪边。
    $script:LastTtft = [math]::Round($ttft, 1)
    $script:LastGenSec = [math]::Round([Math]::Max(0, $sw.Elapsed.TotalSeconds - $ttft), 1)
    if ($script:LastTimings) {
        try {
            $pn = 0; if ($script:LastTimings.prompt_n) { $pn = [int]$script:LastTimings.prompt_n }
            $cn = 0; if ($script:LastTimings.cache_n)   { $cn = [int]$script:LastTimings.cache_n }
            $script:LastTtft = [math]::Round($ttft, 1)
            Write-Log ("  [计时] 等首字 " + $script:LastTtft + " 秒（输入 " + ($pn + $cn) + " tok，命中 " + $cn + "，重算 " + $pn +
                       "）· 生成 " + $script:LastGenSec + " 秒")
        } catch { }
    }

    # ---- 校准「字符估 token」的偏差 ----
    # 真实输入 = prompt_n（这次新算的）+ cache_n（缓存命中的），
    # 拿它除以发请求前估出来的数，就是这次估得偏了多少。
    # 只在 0.7~3.0 这种「没离谱」的区间里采纳，免得个别畸形回报把系数带飞。
    try {
        $pnx = 0; if ($script:LastTimings.prompt_n) { $pnx = [int]$script:LastTimings.prompt_n }
        $cnx = 0; if ($script:LastTimings.cache_n)  { $cnx = [int]$script:LastTimings.cache_n }
        $trueIn = $pnx + $cnx
        if ($script:LastEstIn -gt 0 -and $trueIn -gt 0) {
            $ratio = [double]$trueIn / [double]$script:LastEstIn
            if ($ratio -ge 0.7 -and $ratio -le 3.0) {
                $script:TokBias = [math]::Round(0.7 * $script:TokBias + 0.3 * $ratio, 3)
                Write-Log ("  [校准] 估值 {0} → 实发 {1}，系数 {2}" -f $script:LastEstIn, $trueIn, $script:TokBias)
            }
        }
    } catch { }

    # ---- 把真实 timings 写进 LiveState（面板进度条的数据源）----
    # 有 timings（include_usage 生效）就用真实值：
    #   speed    = predicted_per_second，真 tok/s
    #   cacheHit = cache_n / (cache_n + prompt_n) * 100，真缓存命中率
    # 没有（旧版 llama-server / 请求失败）就保留字符估的 live 速度，cacheHit 留 0。
    if ($script:LastTimings -and $script:LiveState) {
        try {
            $t = $script:LastTimings
            if ($t.predicted_per_second) {
                $script:LiveState.speed = [math]::Round([double]$t.predicted_per_second, 1)
            }
            $cn = 0.0; if ($t.cache_n)   { $cn = [double]$t.cache_n }
            $pn = 0.0; if ($t.prompt_n)  { $pn = [double]$t.prompt_n }
            $script:LiveState.cacheN  = [int]$cn
            $script:LiveState.promptN = [int]$pn
            if ($t.predicted_n) { $script:LiveState.genTok = [int]$t.predicted_n }
            if (($cn + $pn) -gt 0) {
                $script:LiveState.cacheHit = [math]::Round($cn / ($cn + $pn) * 100, 1)
            }
        } catch { }
    }

    # ---- 累计用量（面板顶栏「总用量」的数据源）----
    # 输入 = prompt_n + cache_n：本地 llama 的 prompt_n 只是「这次新算的」，
    # 加上缓存命中的 cache_n 才是这次请求真正的输入总量。
    # 接口模式直接用服务商返回的 usage；两样都没拿到就跳过，不记 0 的假数。
    try {
        $uIn = 0; $uOut = 0; $uCache = 0
        # 本地模式优先用 llama 的 timings：它才带 cache_n（真实缓存命中）。
        # llama 开了 include_usage 也会回一个 usage，但里面只有 prompt_tokens，
        # 没有缓存命中信息 —— 用它会把缓存命中率算成 0。
        if ($script:IsApiMode -and $script:LastUsage) {
            $u = $script:LastUsage
            if ($u.prompt_tokens)           { $uIn = [int]$u.prompt_tokens }
            if ($u.completion_tokens)       { $uOut = [int]$u.completion_tokens }
            if ($u.prompt_cache_hit_tokens) { $uCache = [int]$u.prompt_cache_hit_tokens }
        } elseif ($script:LastTimings) {
            $t2 = $script:LastTimings
            $pn2 = 0; if ($t2.prompt_n) { $pn2 = [int]$t2.prompt_n }
            $cn2 = 0; if ($t2.cache_n)  { $cn2 = [int]$t2.cache_n }
            $uIn    = $pn2 + $cn2
            $uCache = $cn2
            if ($t2.predicted_n) { $uOut = [int]$t2.predicted_n }
        } elseif ($script:LastUsage) {
            $u = $script:LastUsage
            if ($u.prompt_tokens)     { $uIn = [int]$u.prompt_tokens }
            if ($u.completion_tokens) { $uOut = [int]$u.completion_tokens }
        }
        Add-Usage $uIn $uOut $uCache
    } catch { }

    # ---- 把分片拼成调用 ----
    $calls = @()
    foreach ($ix in ($dtCalls.Keys | Sort-Object)) {
        $c = $dtCalls[$ix]
        if (-not $c.name) { continue }
        $argText = $c.args
        if (-not $argText.Trim()) { $argText = '{}' }
        $calls += [pscustomobject]@{
            id        = $(if ($c.id) { $c.id } else { 'call_' + [Guid]::NewGuid().ToString('N').Substring(0, 8) })
            name      = $c.name
            arguments = $argText
        }
    }
    $msg = [pscustomobject]@{ content = $acc; tool_calls = $null }
    # token 数：流式下没有 usage，用字符数粗估（中文约 0.68 tok/字）
    $tokEst = [int][Math]::Round($acc.Length / 1.47)
    foreach ($c in $calls) { $tokEst += [int][Math]::Round(($c.name.Length + $c.arguments.Length) / 1.47) }

    # ---- 兼容 xLAM 这类「工具调用写在正文里」的模型 ----
    # 它的模板要求输出纯文本 JSON 数组：
    #   [{"name":"write_file","arguments":{"path":"a.txt","content":"hi"}}]
    # llama.cpp 不会把它解析成 tool_calls，所以这里补一层。
    # 防误判：必须能解析成数组，每个元素有 name，且 name 是已注册的工具。
    if ($calls.Count -eq 0 -and $msg.content) {
        $txt = [string]$msg.content
        $lb = $txt.IndexOf('[')
        $rb = $txt.LastIndexOf(']')
        if ($lb -ge 0 -and $rb -gt $lb) {
            $cand = $txt.Substring($lb, $rb - $lb + 1)
            try {
                # 坑：PowerShell 5.1 里 @($json | ConvertFrom-Json) 会把整个数组再包一层，
                # Count 变成 1。必须先判断类型，是数组就直接用，不是才包成单元素数组。
                $parsedJson = $cand | ConvertFrom-Json
                $arr = @()
                if ($parsedJson -is [array]) { $arr = $parsedJson } else { $arr = @($parsedJson) }
                $parsed = @()
                $good = $true
                foreach ($a in $arr) {
                    $nm = [string]$a.name
                    if (-not $nm) { $good = $false; break }
                    if (-not $script:ToolSchemaMap.ContainsKey($nm)) { $good = $false; break }
                    $argJson = Convert-ArgumentsToJson $a.arguments
                    $parsed += [pscustomobject]@{
                        id        = 'call_' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
                        name      = $nm
                        arguments = $argJson
                    }
                }
                if ($good -and $parsed.Count -gt 0) { $calls = $parsed }
            } catch { }
        }
    }

    # ---- 兼容「正文里直接写单个/多个 JSON 对象」----
    # 这次 01:04 的失败就是这种：模型输出
    #   {"name":"think","arguments":{"content":"..."}}
    # 不是数组，也没有 tool_calls，于是被当成纯文字空转。
    # 这里按顶层大括号切分，取第一个 name 已注册的对象。
    if ($calls.Count -eq 0 -and $msg.content) {
        $segments = @(Get-JsonObjectSegments ([string]$msg.content))
        foreach ($seg in $segments) {
            try {
                $obj = $seg | ConvertFrom-Json
                $nm = [string]$obj.name
                if (-not $nm) { continue }
                if (-not $script:ToolSchemaMap.ContainsKey($nm)) { continue }
                $argJson = Convert-ArgumentsToJson $obj.arguments
                $calls = @([pscustomobject]@{
                    id        = 'call_' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
                    name      = $nm
                    arguments = $argJson
                })
                break
            } catch { }
        }
    }

    # ---- 兼容「工具名(参数)」这种写法 ----
    # 实测 test2 那题模型输出的是：
    #   say("任务 test2 没有明确具体操作，请问您希望我如何处理？")
    # 这不是 JSON 数组，上面那层兜不住，于是被当成「只说话不动手」，
    # 连空转 2 次就把任务判死了 —— 但它其实是想提问。
    # 这里再补一层：匹配 `工具名(参数)` 或 `工具名({...})`。
    if ($calls.Count -eq 0 -and $msg.content) {
        $txt2 = [string]$msg.content
        $names = ($script:ToolSchemaMap.Keys | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $mCall = [regex]::Match($txt2, '(?s)\b(' + $names + ')\s*\(\s*(.*?)\s*\)\s*$')
        if ($mCall.Success) {
            $fn = $mCall.Groups[1].Value
            $rawArg = $mCall.Groups[2].Value.Trim()
            $argObj = $null
            # ① 参数本身是 JSON 对象
            if ($rawArg.StartsWith('{')) {
                try { $argObj = $rawArg | ConvertFrom-Json } catch { $argObj = $null }
            }
            # ② 参数是 key=value 形式：answer="..", path=".."
            if (-not $argObj -and $rawArg) {
                $h = [ordered]@{}
                foreach ($kv in [regex]::Matches($rawArg, '([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^,]+))')) {
                    $k = $kv.Groups[1].Value
                    $v = if ($kv.Groups[2].Success) { $kv.Groups[2].Value } else { $kv.Groups[3].Value.Trim() }
                    $h[$k] = $v
                }
                if ($h.Count -gt 0) { $argObj = [pscustomobject]$h }
            }
            # ③ 一个参数都没有，但内容是自然语言 → 给对应工具的文本字段
            if (-not $argObj -and $rawArg -and -not $rawArg.Contains('=') -and -not $rawArg.Contains(':')) {
                $stripQuotes = $rawArg.Trim('"', "'", ' ')
                if ($stripQuotes) {
                    $h2 = [ordered]@{}
                    if ($fn -in @('say', 'note', 'think')) { $h2['content'] = $stripQuotes }
                    elseif ($fn -eq 'finish') { $h2['answer'] = $stripQuotes }
                    elseif ($fn -eq 'run_cmd') { $h2['command'] = $stripQuotes }
                    if ($h2.Count -gt 0) { $argObj = [pscustomobject]$h2 }
                }
            }
            if ($argObj) {
                $calls = @([pscustomobject]@{
                    id        = 'call_' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
                    name      = $fn
                    arguments = (ConvertTo-Json -InputObject $argObj -Depth 8 -Compress)
                })
            }
        }
    }

    return [pscustomobject]@{
        content   = [string]$msg.content
        # llama 思考服务流回来的思考（没开思考 / 模型不思考时是空串）
        reasoning = [string]$reasonAcc
        calls     = $calls
        raw_calls = $(if ($calls.Count -gt 0) { ConvertTo-Json -InputObject @($calls) -Depth 8 -Compress } else { '' })
        tokens    = $tokEst
        seconds   = $sw.Elapsed.TotalSeconds
        # 这次生成是否被「原地复读」保险掐断（上层据此收尾，不再打回重试）
        degenerate = [bool]$script:Degenerate
        # 是否撞到单步 token 上限（finish_reason=length）。
        # 撞上的典型后果：工具调用 JSON 断在半路，参数变成半个字符串。
        truncated = ([string]$finishReason -eq 'length')
    }
}

# 模型服务活着吗？3 秒就能判断出来，不用等 180 秒超时。
# 紧急扩上下文（MAX 档最容易触发）：
# MAX 档会想很久、写很长，历史很快把 n_ctx 顶满，llama 直接 400。
# 光靠「砍历史 + 抬校准系数」在 MAX 下经常救不回来，所以这里允许
# 按可用内存重开一个更大的 -c（每次任务最多一次，最多 +2 档）。
function Expand-ServerContext {
    if ($script:IsApiMode) { return $false }
    try {
        $cfgNow = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $cur = [int]$script:RealCtx
        $os = Get-CimInstance Win32_OperatingSystem
        $freeMB = [int]($os.FreePhysicalMemory / 1KB)
        # f16 KV 大约 0.15 MB / token（4B 模型、36 层、8 KV 头）
        $kvPerTok = 0.15
        $maxByMem = [int][Math]::Floor((($freeMB + ($cur * $kvPerTok)) - 600) / $kvPerTok)
        $target = [Math]::Min($cur + 2048, $maxByMem)
        $target = [int]([Math]::Floor($target / 512) * 512)   # 按 512 对齐
        if ($target -lt ($cur + 512)) {
            Write-Log ('  [紧急扩上下文] 算下来最多到 ' + $target + '（当前 ' + $cur + '，可用 ' + $freeMB + ' MB），不扩')
            return $false
        }
        $mode = if ($cfgNow.llamaMode) { [string]$cfgNow.llamaMode } else { 'cpu' }
        $llamaDir = if ($mode -eq 'gpu') {
            if ($cfgNow.llamaGpuDir) { [string]$cfgNow.llamaGpuDir } else { 'llama-gpu' }
        } else {
            if ($cfgNow.llamaCpuDir) { [string]$cfgNow.llamaCpuDir } else { 'llama' }
        }
        $exe = Join-Path $Root ($llamaDir.Trim('\') + '\llama-server.exe')
        if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $Root 'llama\llama-server.exe' }
        $model = [string]$cfgNow.model
        if (-not [IO.Path]::IsPathRooted($model)) { $model = Join-Path $Root $model }
        $threads = if ([int]$cfgNow.threads -gt 0) { [int]$cfgNow.threads } else { 4 }
        $host2 = if ($cfgNow.host) { [string]$cfgNow.host } else { '127.0.0.1' }
        $port2 = if ($cfgNow.port) { [int]$cfgNow.port } else { 8080 }
        $loadMode2 = if ($cfgNow.loadMode) { [string]$cfgNow.loadMode } else { 'mmap' }
        $cargs = @('-m', $model, '--host', $host2, '--port', [string]$port2, '-c', [string]$target,
                   '-t', [string]$threads, '-tb', [string]$threads, '-np', [string]([int]$cfgNow.parallel),
                   '--cache-prompt', '--cache-reuse', '256', '--slot-save-path', (Join-Path $Root 'cache\slots'),
                   '--load-mode', $loadMode2, '--prio', '0', '--timeout', '600', '-fa', 'off',
                   '--jinja', '--reasoning', 'auto', '--repeat-penalty', '1.1', '--repeat-last-n', '256')

        Write-Log ('  [紧急扩上下文] ' + $cur + ' → ' + $target + '（可用内存 ' + $freeMB + ' MB），重启模型服务')
        Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep -Seconds 3
        $cfgNow.context = $target
        Save-ConfigFileAtomic $cfgPath $cfgNow
        $logDir2 = Join-Path $Root 'logs'
        Start-Process -FilePath $exe -ArgumentList $cargs -WorkingDirectory $Root -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $logDir2 'server.out.log') `
            -RedirectStandardError (Join-Path $logDir2 'server.err.log') | Out-Null
        $ok2 = $false
        for ($i = 0; $i -lt 45; $i++) {
            Start-Sleep -Seconds 2
            try {
                if ((Invoke-WebRequest -Uri ('http://' + $host2 + ':' + $port2 + '/health') -UseBasicParsing -TimeoutSec 3).StatusCode -eq 200) { $ok2 = $true; break }
            } catch { }
        }
        if (-not $ok2) {
            Write-Log '  [紧急扩上下文] 新配置起不来，回退原上下文'
            Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
            $cfgNow.context = $cur
            Save-ConfigFileAtomic $cfgPath $cfgNow
            return $false
        }
        try {
            $p2 = (Invoke-WebRequest -Uri ('http://' + $host2 + ':' + $port2 + '/props') -UseBasicParsing -TimeoutSec 5).Content | ConvertFrom-Json
            $rc = [int]$p2.default_generation_settings.n_ctx
            if ($rc -gt 0) { $script:RealCtx = $rc }
        } catch { $script:RealCtx = $target }
        Write-Log ('  [紧急扩上下文] 已生效，实际 n_ctx = ' + $script:RealCtx)
        return $true
    } catch {
        Write-Log ('  [紧急扩上下文] 失败：' + $_.Exception.Message)
        return $false
    }
}

# 工作区实况快照：把「现在磁盘上到底有什么」摊给模型看。
# 它老是说「已经写好了」，光跟它讲道理没用 —— 摆出文件清单，
# 它才能发现自己确实没写，而不是换个说法再声称一遍。
function Get-WsSnapshot([int]$Max = 12) {
    try {
        $root = if ($script:AiRoot) { [string]$script:AiRoot } else { (Get-Location).Path }
        if (-not (Test-Path -LiteralPath $root)) { return '（工作区不存在）' }
        $items = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -notmatch '^(\.|logs?$)' } |
                   Sort-Object LastWriteTime -Descending | Select-Object -First $Max)
        if ($items.Count -eq 0) { return '（空目录）' }
        $parts = @()
        foreach ($it in $items) {
            if ($it.PSIsContainer) { $parts += ($it.Name + '/') }
            else { $parts += ($it.Name + ' ' + [int]$it.Length + 'B') }
        }
        return ($parts -join '、')
    } catch { return '（读不到目录）' }
}

function Test-ModelAlive {
    param([int]$TimeoutSec = 3)
    # 接口模式没有 /health 这个端点（那是 llama-server 专有的），
    # 去问一个最轻的接口看通不通。用 /models 而不是真的发一次对话 ——
    # 探活每步都做，不能花钱。
    if ($script:IsApiMode) {
        try {
            $h = @{ 'Authorization' = 'Bearer ' + $script:ApiKey }
            $r = Invoke-WebRequest ($Api + '/models') -Headers $h -UseBasicParsing -TimeoutSec $TimeoutSec
            return ($r.StatusCode -eq 200)
        } catch {
            # 401/403 也是「服务活着但 key 不对」，这种情况探活不该判死，
            # 让真正的请求去报错，用户能看到具体原因。
            try { $code = [int]$_.Exception.Response.StatusCode; if ($code -in @(401,403)) { return $true } } catch { }
            return $false
        }
    }
    try {
        $r = Invoke-WebRequest "$Api/health" -UseBasicParsing -TimeoutSec $TimeoutSec
        return ($r.StatusCode -eq 200 -and $r.Content -match 'ok')
    } catch {
        return $false
    }
}

# 卡死就干脆收尾，别让用户干等
function Close-AsStuck {
    param($State, [string]$Reason, [int]$StepCount)
    $State.status = 'stuck'
    $State.phase = '会话卡死'
    $State.elapsed = $clock.Elapsed.TotalSeconds
    $State.answer = "会话卡死了：$Reason"
    $State.summary = "会话卡死：$Reason。已经做的事都记在下面的步骤里。"
    Write-State $State
    Write-Log ("  [卡死] $Reason")
    Write-Closing -State $State -Status 'stuck' -Summary $State.summary -StepCount $StepCount
}

# 闲聊：不调工具，纯对话
function Invoke-ChatTask {
    param([string]$Text)
    $sys = $SystemPrompt
    # 闲聊也带上用户注入的背景：里面常有称呼、在做什么之类的信息
    if (-not [string]::IsNullOrWhiteSpace($contextInject)) {
        $sys = $sys + "`n`n## 用户注入的背景`n`n" + $contextInject
    }
    $sys = $sys + "`n`n（现在是闲聊，不用调工具。像朋友那样回一两句，轻松点，别端着。）"
    $msgs = @('{"role":"system","content":' + (To-JsonStr $sys) + '}')
    foreach ($h in (Get-SessionHistory -MaxTurns 4)) {
        $msgs += '{"role":' + (To-JsonStr $h.role) + ',"content":' + (To-JsonStr $h.content) + '}'
    }
    $msgs += '{"role":"user","content":' + (To-JsonStr $Text) + '}'

    $body = '{"model":' + (To-JsonStr $script:ApiModelName) + ',"messages":[' + ($msgs -join ',') +
            '],"temperature":0.8,"top_p":0.9,"max_tokens":300' + $(if (-not $script:IsApiMode) { ',"chat_template_kwargs":{"enable_thinking":false}' } else { '' }) + '}'
    try {
        $chatHeaders = @{}
        if ($script:ApiKey) { $chatHeaders['Authorization'] = 'Bearer ' + $script:ApiKey }
        $resp = Invoke-WebRequest "$Api/chat/completions" -Method Post `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
            -Headers $chatHeaders `
            -UseBasicParsing -TimeoutSec 180
        $reply = [string](($resp.Content | ConvertFrom-Json).choices[0].message.content)
        $chatNotes = @()
        if ($reply -match '\.//[A-Za-z0-9_\-\u4e00-\u9fff]+') {
            $chatAns = @(); $chatOther = @()
            foreach ($tb in @(Get-OutputTagBlocks -Text $reply)) {
                $tt = [string]$tb.type; $tx = [string]$tb.text
                if (-not $tx.Trim()) { continue }
                if ($tt -in @('think', 'thinking', 'reason')) { $chatNotes += @{ kind = 'think'; text = $tx } }
                elseif ($tt -in @('answer', 'final', 'reply')) { $chatAns += $tx.Trim() }
                else { $chatNotes += @{ kind = 'say'; text = $tx }; $chatOther += $tx.Trim() }
            }
            if ($chatAns.Count -gt 0) { $reply = ($chatAns -join "`n`n") }
            elseif ($chatOther.Count -gt 0) { $reply = ($chatOther -join "`n`n") }
            else { $reply = ($reply -replace '\.//[A-Za-z0-9_\-\u4e00-\u9fff]+', '' -replace '\./[A-Za-z0-9_\-\u4e00-\u9fff]+', '').Trim() }
        }
    } catch {
        # 原来只回一句固定文案，失败原因全丢了；写进日志排查才有线索
        try { Write-Log ('  [闲聊] 模型请求失败：' + $_.Exception.Message) } catch { }
        $reply = '我这边没答上来，稍后再试一次。'
        $chatNotes = @()
    }
    if ([string]::IsNullOrWhiteSpace($reply)) { $reply = '嗯，我在。' }

    Add-SessionTurn -Role 'user' -Content $Text -Ok $true
    if (@($chatNotes).Count -gt 0) {
        foreach ($cn in @($chatNotes)) { Add-SessionNote -Text ([string]$cn.text) -Kind ([string]$cn.kind) }
    }
    Add-SessionTurn -Role 'assistant' -Content $reply -Ok $true

    $st = [pscustomobject]@{
        status = 'done'; task = $Text; steps = @(); step = 1; maxSteps = 1
        elapsed = $clock.Elapsed.TotalSeconds; model = [string]$Cfg.modelLabel
        workspace = [string]$Cfg.workspace; answer = $reply; summary = $reply
        plan = ''; logFile = $logFile; slot = 1
    }
    Write-State $st

    Write-Host ''
    Write-Host ('  ' + $reply) -ForegroundColor Gray
    Write-Host ''
    return
}

# ============================================================
#  收尾
# ============================================================

function Get-Summary {
    param($Steps, [string]$Status, [string]$TaskText)
    if ($Status -eq 'done') {
        $acts = @($Steps | Where-Object { $_.tool -and $_.tool -notin @('finish', 'check', 'plan', 'say', 'rethink') })
        if ($acts.Count -eq 0) { return '搞定。' }
        return ("做了 {0} 步：" -f $acts.Count) + (($acts | Select-Object -Last 3 | ForEach-Object { $_.tool }) -join '、')
    }
    return '出错了。'
}

# ------------------------------------------------------------
#  删除确认：删任何文件都要用户点头
#
#  用户明确要求「删什么都问」。做成硬规矩，不靠提示词让模型自觉 ——
#  模型可以说「我删了」，但真实删除必须经过这里。
#  复用面板已有的 ask.json / answer.json 机制（say 工具那套），
#  但给 3 分钟（删东西比回答问题更需要想一下）。
#  拿不到回答一律当「拒绝」—— 安全侧默认拒绝，不是默认放行。
# ------------------------------------------------------------
# ------------------------------------------------------------
#  工具出错时的反馈：不只要说"错在哪"，还要说"接下来怎么想"
#
#  原来出错只返回一句「出错了：<异常消息>」，模型拿到之后基本只会
#  原样再试一遍（同一个 move_path 连调 3 次就是这么来的），
#  或者换个工具瞎试。
#
#  这里按错误类型分类，每类都给一句「所以你现在该做什么」：
#    · 路径不存在   → 先 list_dir 看真实文件名，别猜
#    · 目标已存在   → 换个目标，或者确认是不是已经做过了
#    · 权限/被占用  → 换路径，别硬试
#    · 参数缺失     → 补哪个字段
#    · 安全拦截     → 这条路走不通，换条路，别绕过
#  分类靠异常消息里的关键词，简单但不精确——够用，因为消息是我们自己抛的。
# ------------------------------------------------------------
function Format-ToolError {
    param([string]$Tool, [string]$Arg, [string]$Message)

    $m = [string]$Message
    $head = "出错了：$m"
    $hint = ''

    if ($m -match '路径越界|这里动不得|不合法') {
        $hint = ('这个位置不许动（只允许工作区，桌面可以写 Desktop\文件名）。' +
                 '别试着换个写法绕过，换个目录做。')
    }
    elseif ($m -match '被安全策略|不许用|被删除被拒|没有批准') {
        $hint = ('这个动作被安全策略挡下了，这条路走不通。' +
                 '别换个写法再试（比如换成 run_cmd 硬来），换个能做到的方式。')
    }
    elseif ($m -match '源不存在|路径不存在|不存在：') {
        $hint = ('先 list_dir 看一眼真实有哪些文件，别猜文件名。' +
                 '确认名字对得上再动手；确实没有就别再试这个路径了。')
    }
    elseif ($m -match '目标.*已经|目标已存在|已存在') {
        $hint = ('那个位置已经有东西了。要么换个目标路径，要么先确认这件事是不是已经做过了。' +
                 '别直接删掉对方的文件——那是另一个文件。')
    }
    elseif ($m -match '不能为空|没说要挪到哪儿|要填') {
        $hint = '参数没给全。看上面的工具说明，把缺的字段补上再调一次。'
    }
    elseif ($m -match '拒绝访问|无权限|被占用|正在使用|Access') {
        $hint = '文件被占用或没权限。换个文件/目录做，别反复重试同一个。'
    }
    elseif ($m -match '超时|timed out|Timeout') {
        $hint = '这一步超时了。要么命令本身太慢（换更快的做法），要么服务卡了。别原样重跑第三次。'
    }
    elseif ($m -match '语法|Parser|参数错误|CommandNotFound|not recognized') {
        $hint = '命令或参数写错了。先 syshelp 查这条命令的正确用法，别凭印象改。'
    }
    elseif ($m -match '编码|乱码|Unicode') {
        $hint = '编码问题。读写文件时明确指定 UTF8。'
    }
    elseif ($m -match '脚本被安全策略拒绝') {
        $hint = '脚本里有不允许的操作（删除/关机/改注册表/系统目录）。删掉那段再试，别换别的写法绕过。'
    }

    if (-not $hint) {
        $hint = ('看清错误再决定：是路径写错了、还是这工具就不适合干这件事？' +
                 '同一个调用原样再试一次结果不会变。')
    }

    # 附一句"已试过几次"的提醒，防止它在同一个坑里连续撞
    return ($head + "`n`n" + $hint)
}

function Confirm-Delete {    param([string]$Target, [object]$State, [int]$StepNum)

    if ([string]::IsNullOrWhiteSpace($Target)) { return $false }

    # 训练沙箱里没有面板，也没人点「允许」；如果走正常确认，
    # 每个删除题都会白等 180 秒后被当成拒绝（local-delete 就是这样丢分的）。
    # 只允许 train.ps1 显式设置 NAFX_TRAIN_AUTO_APPROVE，且目标必须在
    # 路径里带 \train\sandbox 的训练工作区内，避免影响真实使用。
    if ($env:NAFX_TRAIN_AUTO_APPROVE -eq '1') {
        $wsFull = [IO.Path]::GetFullPath($Workspace).TrimEnd('\')
        if ($wsFull -match '\\train\\sandbox') {
            $targetFull = if ([IO.Path]::IsPathRooted($Target)) {
                [IO.Path]::GetFullPath($Target)
            } else {
                [IO.Path]::GetFullPath((Join-Path $wsFull $Target))
            }
            if ($targetFull -eq $wsFull -or $targetFull -like ($wsFull + '\*')) {
                Write-Log ("  [删除确认] 训练沙箱自动批准：$Target")
                return $true
            }
        }
    }

    $askId   = 'd' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $askFile = Join-Path $AgentDir 'ask.json'
    $ansFile = Join-Path $AgentDir 'answer.json'
    $waitSec = 180

    if (Test-Path -LiteralPath $ansFile) { Remove-Item $ansFile -Force -ErrorAction SilentlyContinue }

    $askObj = [ordered]@{
        id       = $askId
        kind     = 'delete'
        question = "模型要删除「$Target」，允许吗？"
        target   = $Target
        ts       = (Get-Date -Format 'HH:mm:ss')
        deadline = (Get-Date).AddSeconds($waitSec).ToString('HH:mm:ss')
        seconds  = $waitSec
    }
    try {
        # 面板每 350ms 轮询 ask.json，写 tmp 再换名，别让它读到半截 JSON 报错
        $askTmp = $askFile + '.tmp'
        [IO.File]::WriteAllText($askTmp, (($askObj | ConvertTo-Json -Compress)), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $askTmp -Destination $askFile -Force
    } catch { }

    $State.status  = 'waiting'
    $State.phase   = '等你确认删除'
    $State.answer  = $askObj.question
    $State.elapsed = $clock.Elapsed.TotalSeconds
    try { Write-State $State } catch { }

    Write-Host ''
    Write-Host ("  ⚠ 要删除：" + $Target) -ForegroundColor Yellow
    Write-Host ("    请在面板上点「允许」或「拒绝」（$waitSec 秒内）") -ForegroundColor DarkYellow
    Write-Log ("  [删除确认] 等用户批准：$Target")

    $answer = $null
    $deadline = (Get-Date).AddSeconds($waitSec)
    $lastTick = -1
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        if (Test-Path -LiteralPath $ansFile) {
            try {
                $raw = [IO.File]::ReadAllText($ansFile, [Text.Encoding]::UTF8)
                if ($raw.Trim()) {
                    $obj = $raw | ConvertFrom-Json
                    if ([string]$obj.id -eq $askId) { $answer = [string]$obj.answer; break }
                }
            } catch { }
        }
        $left = [int]($deadline - (Get-Date)).TotalSeconds
        if ($left -ne $lastTick -and $left % 10 -eq 0) {
            $lastTick = $left
            $State.phase = "等你确认删除（$left 秒）"
            try { Write-State $State } catch { }
        }
    }

    Remove-Item -LiteralPath $askFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $ansFile -Force -ErrorAction SilentlyContinue

    if ($null -eq $answer) {
        Write-Log ("  [删除确认] 超时没有得到批准，按拒绝处理")
        return $false
    }

    $a = $answer.Trim().ToLower()
    $ok = ($a -eq 'y' -or $a -eq 'yes' -or $a -eq 'allow' -or $a -eq '允许' -or
           $a -eq '同意' -or $a -eq 'ok' -or $a -eq '好' -or $a -eq '是')
    Write-Log ("  [删除确认] 用户回答：" + $answer + " → " + $(if ($ok) { '允许' } else { '拒绝' }))
    return $ok
}

# ------------------------------------------------------------
#  统一收尾：能捞就捞，实在没有才认输
#
#  背景：这段逻辑原来在 4 个地方各写一遍（任务超时、模型调用失败、
#  连续空转、跑满步数），每处 10 行几乎逐字相同，只差变量名和日志文案。
#  散在主循环各处的问题是改一处忘三处 —— 前几轮就因此反复出同类 bug：
#  工具明明已经返回结果，却因为「收尾那步失败」把整题判成 error。
#
#  现在统一成：有观察就用观察收尾（done），没有才按 FailStatus 认输。
# ------------------------------------------------------------
function Close-WithResult {
    param(
        [object]$State,
        [string]$Reason,          # 为什么要收尾（写进日志）
        [string]$FailStatus,      # 没有结果时判成什么：timeout / error / maxsteps / failed
        [string]$FailAnswer,      # 没有结果时给用户的说明
        [int]$StepCount
    )
    # 从 steps 末尾往前找最后一条「真实的」观察。
    # 跳过框架自己的驳回文案，否则步数用尽时答案会是一句框架提示，用户看了更困惑。
    $lastObs = ''
    for ($ci = $State.steps.Count - 1; $ci -ge 0; $ci--) {
        $cob = [string]$State.steps[$ci].obs
        if ($cob -match '^\s*（没写文件）|^\s*（文件核对）|^\s*（没归类）') { continue }
        if ($cob.Trim()) { $lastObs = $cob; break }
    }

    # 步数用尽：别拿最后一条工具回执当答案交出去。
    # 实测 lv4：18 步全花在反复改写同一个脚本，最后面板上蹦出一句
    # 框架提示 —— 用户根本不知道发生了什么。
    # 这种情况如实说没做完，再附一句最后的报错。
    if ($Reason -like '跑满*') {
        $errLine = @(($lastObs -split "`n") | ForEach-Object { $_.Trim() } |
                     Where-Object { $_ -match '错误|Exception|退出码|不存在|Cannot find|不是内部' } |
                     Select-Object -First 1)
        $State.phase = ''
        $State.elapsed = $clock.Elapsed.TotalSeconds
        $State.status = $FailStatus
        $extra = ''
        if ($errLine.Count -gt 0) {
            $el = [string]$errLine[0]
            if ($el.Length -gt 120) { $el = $el.Substring(0, 120) + '…' }
            $extra = ' 最后一次的输出：' + $el
        }
        $State.answer = $FailAnswer + $extra
        $State.summary = '出错了：' + $FailAnswer
        Write-Log ("  " + $Reason + "，如实说明没做完")
        Write-State $State
        Write-Closing -State $State -Status $FailStatus -Summary $State.summary -StepCount $StepCount
        return
    }

    # 收尾了，「正在想 · 140 字」这种实时进度必须清掉，
    # 否则面板拿到 status=done 却还显示「正在准备请求…」，看起来像没结束。
    $State.phase = ''
    $State.elapsed = $clock.Elapsed.TotalSeconds
    if ($lastObs.Trim()) {
        $final = ($lastObs -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 15) -join "`n"

        # 观察里带着明显的失败字样，就不该当成功交差。
        # 起因：「写一个计算器」那题，脚本输出是
        #     错误：不支持的操作
        #     测试：12 + 3 = 15
        # write_script 的返回值是「已写 calc.ps1 并运行（退出码 0）」，看着成功，
        # 于是把这两行原样当答案交了，用户看到的就是一个自相矛盾的错结果。
        # 现在识别到失败字样就判 failed，让面板/日志明确显示「没做成」。
        $badMarkers = '错误[:：]|不支持|失败|未找到|找不到|Cannot find|not recognized|Exception|Traceback|参数错误|语法错误'
        $looksFailed = ($final -match $badMarkers)

        if ($looksFailed) {
            $State.status  = 'failed'
            $State.answer  = "没做成，最后跑出来是这些：`n" + $final
            $State.summary = '出错了：脚本跑出来是错误'
            Write-Log ("  " + $Reason + "，但输出里有错误字样，判 failed 而不是 done")
            Write-State $State
            Write-Closing -State $State -Status 'failed' -Summary $State.summary -StepCount $StepCount
        } else {
            $State.status  = 'done'
            $State.answer  = $final
            $State.summary = $final
            Write-Log ("  " + $Reason + "，用已有结果收尾")
            Write-State $State
            Write-Closing -State $State -Status 'done' -Summary $State.summary -StepCount $StepCount
        }
    } else {
        $State.status  = $FailStatus
        $State.answer  = $FailAnswer
        $State.summary = '出错了：' + $FailAnswer
        Write-Log ("  " + $Reason + "，没有任何结果，判 " + $FailStatus)
        Write-State $State
        Write-Closing -State $State -Status $FailStatus -Summary $State.summary -StepCount $StepCount
    }
}

function Write-Closing {
    param($State, [string]$Status, [string]$Summary, [int]$StepCount)
    # 所有收尾路径都会走到这里（finish / 空转 / 超时 / 卡死 / 步数用尽），
    # 所以在这里统一把「活的痕迹」清掉：
    #   phase   —— 否则 status=done 了还挂着「正在准备请求…」
    #   elapsed —— 固定成最终用时
    #
    # 之前只在 Close-WithResult 里清，而 finish 走的是另一条路径
    # （直接 $state.status = 'done' 然后 Write-Closing），所以没清到，
    # 实测任务完成后右上角还写着「正在准备请求…」。
    try {
        # 只清「正在*」这类临时进度；「会话卡死」这种结论性文案要留着。
        if ([string]$State.phase -like '正在*') { $State.phase = '' }
        if ($clock) { $State.elapsed = [double]$clock.Elapsed.TotalSeconds }
        Write-State $State
        # 心跳文件也删掉：它里面是最后那一次的 running 状态，
        # 面板合并时会把 running 混进来，看起来像「还在跑」。
        try {
            $hb = $script:LiveStateFile -replace '\.json$', '.hb.json'
            if (Test-Path -LiteralPath $hb) { Remove-Item $hb -Force -ErrorAction SilentlyContinue }
        } catch { }
    } catch { }
    $color = if ($Status -eq 'done') { 'Green' } else { 'Red' }
    $mark  = if ($Status -eq 'done') { '√ 完成' } else { '× 出错了' }
    Write-Host ''
    Write-Host ('  ' + $mark) -ForegroundColor $color

    $answer = [string]$State.answer
    if ($answer) {
        Write-Host ('    ' + $answer) -ForegroundColor Gray
    }

    # 正文：把做过的动作列一遍，让人看到经过
    $acts = @($State.steps | Where-Object { $_.tool -and $_.tool -notin @('finish', 'check') })
    if ($acts.Count -gt 0) {
        Write-Host ''
        Write-Host '    【正文】这一趟的经过：' -ForegroundColor DarkGray
        foreach ($s in $acts) {
            $okMark = if ($s.ok -eq $false) { '×' } else { '·' }
            $c = if ($s.ok -eq $false) { 'Red' } else { 'DarkGray' }
            Write-Host ("      {0} {1}. {2} {3}" -f $okMark, $s.n, $s.tool, $s.arg) -ForegroundColor $c
        }
    }

    if ($Summary) {
        Write-Host ''
        Write-Host '    【成果】' -ForegroundColor DarkGray
        Write-Host ('      ' + $Summary) -ForegroundColor Gray
    }

    Write-Host ''
    Write-Host ("    用时 {0:N0} 秒，共 {1} 步" -f $State.elapsed, $StepCount) -ForegroundColor DarkGray
    Write-Host ("    日志：{0}" -f $logFile) -ForegroundColor DarkGray
    Write-Host ''
}

# ============================================================
#  主流程
# ============================================================

$intent = Get-Intent -Text $TaskText
# 放开：19 个工具全给它，让模型自己判断该用哪个。
# 意图只用来显示和记日志，不再限制工具。
$toolNames = @($script:ToolSchemaMap.Keys)

Write-Log ("任务：$TaskText")
Write-Log ("意图：$intent（仅参考）  工具：全部 $($toolNames.Count) 个")

if ($intent -eq 'chat') {
    Invoke-ChatTask -Text $TaskText
    return
}

# 工作区快照：告诉模型现在有哪些文件，省得它瞎猜。
# 只列前 15 个 + 总数——列太多白占上下文，模型也看不过来。
$wsSnapshot = ''
try {
    $allFiles = @(Get-ChildItem -LiteralPath $Workspace -Recurse -File -ErrorAction SilentlyContinue |
                  Where-Object { $_.FullName -notmatch '\\\.backup\\' })
    if ($allFiles.Count -gt 0) {
        $show = @($allFiles | Select-Object -First 15 | ForEach-Object { $_.FullName.Substring($Workspace.Length).TrimStart('\') })
        $wsSnapshot = "`n`n【工作区文件】共 $($allFiles.Count) 个：`n" + ($show -join "`n")
        if ($allFiles.Count -gt 15) { $wsSnapshot += "`n…（还有 $($allFiles.Count - 15) 个没列出）" }
        $wsSnapshot += "`n（只是参考，任务没提到的别碰）"
    }
} catch { }

# 会话历史
#
# 加一道「代际」保险：
# 用户点「清除对话」时，面板会写一个 session_gen 文件夹（里面是时间戳）。
# 这里只认「比清除时间更新」的会话记录 —— 万一还有漏网的老进程在清完之后
# 又写了一行，也不会被当成本次对话的历史读进来。
# 光靠"杀进程 + 清文件"不够稳：进程杀可能有几百毫秒延迟，
# 而这段时间足够它写完一行。代际号是为了兜住这个竞态。
$sessionMsgs = @()
try {
    $genFile = Join-Path $LogDir 'session_gen.txt'
    $genTs = [datetime]::MinValue
    if (Test-Path -LiteralPath $genFile) {
        try {
            $gt = ([IO.File]::ReadAllText($genFile, [Text.Encoding]::UTF8)).Trim()
            if ($gt) { $genTs = [datetime]::Parse($gt, [Globalization.CultureInfo]::InvariantCulture) }
        } catch { }
    }
    $rawHist = @(Get-SessionHistory -MaxTurns 4 -Task $TaskText)
    if ($rawHist.Count -gt 0 -and $genTs -ne [datetime]::MinValue) {
        # 只有带着 ts 且晚于清除时间的才保留
        $sessionMsgs = @($rawHist | Where-Object {
            $t = $null
            try {
                if ($_.ts) { $t = [datetime]::Parse([string]$_.ts, [Globalization.CultureInfo]::InvariantCulture) }
            } catch { }
            ($t -ne $null) -and ($t -gt $genTs)
        })
    } else {
        $sessionMsgs = $rawHist
    }
} catch { $sessionMsgs = @() }

# 按任务挑 project.md 的相关段落（不再是全量 1826 token）
$sysFull = $SystemPrompt
# 网络调试任务用不到项目背景，加载了只会挤占 5120 上下文
# 注意：别把「端口」单独当抓包任务 —— 「面板端口连续没响应」是排障，不是抓包。
# 以前一棍子敲成网络调试，把读文件/跑命令的工具全砍成只剩抓包三件套，
# 模型读不了日志、查不了进程，最后交了句「请稍候，我将去读取」的瞎话。
$netTaskRe = '抓包|抓流量|数据包|改包|重放|发包|pcap|pktmon|wireshark|401|抓.{0,8}请求|请求.*改|改.*请求|重写.{0,6}(请求|包)|net_(capture|packets|rewrite|send|proxy)'
$isNetTask = $TaskText -match $netTaskRe
$projPick = if ($isNetTask) { '' } else { Get-ProjectPromptFor -Task $TaskText }
if ($projPick) {
    $sysFull = $SystemPrompt + "`n`n" + $projPick
    Write-Log ("  已加载 project.md 相关段（" + $projPick.Length + " 字符，全量是 2684）")
} else {
    Write-Log ("  project.md 没加载（任务不涉及写脚本/项目）")
}

# 网络调试任务给一张四步速查：4B 模型照抄比读长描述管用
if ($isNetTask) {
    # 从任务里抠出「端口 + 路径」，直接给一条能抄的调用；4B 模型常常只给 seconds
    $netPort = ''; $netPath = ''
    if ($TaskText -match '(\d{2,5})\s*的\s*(/[A-Za-z0-9_\-./]*)') { $netPort = $matches[1]; $netPath = $matches[2] }
    elseif ($TaskText -match '127\.0\.0\.1:(\d{2,5})') { $netPort = $matches[1] }
    if (-not $netPath) { $netPath = '/' }
    $isProcTask = $TaskText -match '程序|进程|进程名|\bexe\b|PID'
    if ($isProcTask) {
        $capLine = '1. net_capture(program="进程名或PID", seconds=8) —— 抓某个程序就抄这行；按它当前 TCP/UDP 端口过滤，程序要先动起来（有连接/监听）。'
    } elseif ($netPort) {
        $capLine = '1. net_capture(url="http://127.0.0.1:' + $netPort + $netPath + '") —— 直接抄这一行，别只给 seconds；它会替你发这条请求，并自动只抓 ' + $netPort + ' 端口。'
    } else {
        $capLine = '1. net_capture(url="http://127.0.0.1:端口/路径") —— 抓自己的请求必须给 url，别只给 seconds。'
    }
    $sysFull = $sysFull + @"

## 网络调试工具（照着走）
$capLine
2. net_packets(index=N) —— 要看别的包再用；抓包结果里已经给了第一条请求/响应。
3. net_rewrite(index=N, setHeaders="X-Token: 值") —— 值从响应体的 hint 里读，别猜；改完重发，返回 200/403 就是结果。
"@
    Write-Log '  已注入网络调试速查'
}

# 套流程模板：这个任务的硬约束
$script:ActiveFlow = $null
$script:ActiveFlowToolCount = 0
if ($FlowsLoaded) {
    try {
        $fr = Get-Flow -Task $TaskText
        if ($fr) {
            $script:ActiveFlow = $fr.Flow
            $sysFull = $sysFull + "`n`n" + (Format-Flow -Flow $fr.Flow)
            Write-Log ("  套用模板：" + $fr.Flow.name + "（分 " + $fr.Score + "）")
        } else {
            # 没匹配到流程：至少给一张技能速查表，别让它裸奔。
            # 网络调试任务有自己的四步速查，再塞技能表只会挤爆 5120 上下文。
            if (-not $isNetTask) {
            $fallback = @'

## 没见过的任务，先想清楚再动手

1. 用户要的**最终结果**是什么？（数字 / 文字 / 文件改好了 / 只是想知道情况）
2. **哪个工具或技能**能拿到？先 `skill(command="list")` 看有没有现成技能；没有再用 `list_dir` / `find_files` 看情况。
3. 做完**怎么确认对了**？看工具返回里有没有实际结果，别凭空说完成。

**信息不够就用 say 问，猜错方向比多问一句贵得多。** 有现成技能就直接调，别自己拼命令；技能默认预览的，确认后要加 `-Apply` 才真执行。
'@
            $sysFull = $sysFull + $fallback
            Write-Log ("  没匹配到流程模板，注入通用技能速查表")
            }
        }
    } catch { }

# 按任务类型只发相关工具，能省一大截输入 token（每步快十几秒）
$toolsJson = $ToolsSchemaRaw
# 当前实际发给模型的工具名列表。上下文吃紧时 Trim-ToolsToBudget 会改这个。
$script:ActiveFlowTools = @('think', 'finish')
try {
    if ($script:ActiveFlow -and $script:ActiveFlow.tools) {
        $flowTools = @($script:ActiveFlow.tools)
        if ($flowTools.Count -gt 0) {
            $script:ActiveFlowToolCount = $flowTools.Count
            $script:ActiveFlowTools = $flowTools
            # ---- 关键词兜底：任务里明确说了要干某件事，就把那个工具塞进来 ----
            #
            # 实测：「从 data.zip 解压到 workspace\data 并检查里面的 log.txt」
            # 匹配到的是 organize 流程，而它的工具表里只有 zip_list（看内容），
            # 没有 unzip（解压）—— 模型想说「我解压不了」，只能去叫 say 问人。
            # 工具明明存在，就是没发给它。
            #
            # 这里按任务文本里的关键词硬塞，不管走哪个流程都不会漏。
            $needTools = @()
            $needTools += @(Get-ExtraToolsByTask -TaskText $TaskText)
            if ($TaskText -match '解压|解开|提取出来|unzip|extract') { $needTools += 'unzip' }
            if ($TaskText -match '压缩|打包|zip 起来|生成.*\.zip' -and $TaskText -notmatch '解压') { $needTools += 'zip_list' }
            if ($TaskText -match 'zip|压缩包|归档包') { $needTools += 'zip_list' }
            if ($TaskText -match '下载') { $needTools += 'download_file' }
            if ($TaskText -match '搜网页|上网|联网|百度|谷歌') { $needTools += 'web_search' }
            $added = @()
            foreach ($nt in $needTools) {
                if ($nt -and $flowTools -notcontains $nt -and $script:ToolSchemaMap.ContainsKey($nt)) {
                    $flowTools = @($flowTools) + @($nt)
                    $added += $nt
                }
            }
            if ($added.Count -gt 0) {
                Write-Log ("  按任务关键词补了工具：" + ($added -join ','))
                $script:ActiveFlowToolCount = $flowTools.Count
                $script:ActiveFlowTools = $flowTools
            }

            # 网络调试任务：模板给的无关工具太多（19 个），4B 模型上下文扛不住。
            # 只留「看包 / 改包 / 抓包 / 查端口」这条链上的工具。
            if ($isNetTask) {
                $netCore = @('net_capture', 'net_packets', 'net_rewrite', 'say', 'finish')
                $flowTools = @($netCore | Where-Object { $_ -in @('say', 'finish') -or $script:ToolSchemaMap.ContainsKey($_) })
                Write-Log ("  网络调试任务，工具收到 " + $flowTools.Count + " 个：" + ($flowTools -join ','))
                $script:ActiveFlowToolCount = $flowTools.Count
                $script:ActiveFlowTools = $flowTools
            }
            $filtered = Get-ToolsJsonWithFinish -Names $flowTools
            if ($filtered -and $filtered.Length -gt 100) {
                $toolsJson = $filtered
                Write-Log ("  只发 " + $flowTools.Count + " 个相关工具（共 " + (@($script:ToolSchemaMap.Keys).Count) + " 个），省输入")
            }
        }
    } else {
        # 没匹配到流程：按意图挑一套，别一股脑发 18 个。
        #
        # 踩过两个坑：
        # ① 砍到 7 个（去掉 make_dir）→「在 deep/a/b/c 建文件」时模型没建目录的工具，
        #    改用 say 问用户，干等 60 秒超时。
        # ② 恢复到 18 个（1315 tok）→ 配上 system 1760 + 输出 600 = 3675，
        #    正好卡在 3696 上限，第 2 步就触发「省上下文」砍工具，
        #    把 write_file 砍掉，模型只好 run_cmd echo > 绕，写出路径错的空文件。
        # 现在按意图发 10-13 个，既不缺必需品，也不会一上来就顶满。
        $defaultTools = Get-ToolNamesFor -Intent $intent -TaskText $TaskText
        # 关键词补工具也走一遍：默认集是静态的，读 PDF / 请求接口 / 完成提醒都不在里面。
        $extraTools = @(Get-ExtraToolsByTask -TaskText $TaskText |
                        Where-Object { $_ -and $script:ToolSchemaMap.ContainsKey($_) -and $defaultTools -notcontains $_ })
        if ($extraTools.Count -gt 0) {
            $defaultTools = @($defaultTools) + $extraTools
            Write-Log ("  按任务关键词补了工具：" + ($extraTools -join ','))
        }
        if ($isNetTask) {
            $netCore = @('net_capture', 'net_packets', 'net_rewrite', 'say', 'finish')
            $defaultTools = @($netCore | Where-Object { $_ -in @('say', 'finish') -or $script:ToolSchemaMap.ContainsKey($_) })
            Write-Log ("  网络调试任务，工具收到 " + @($defaultTools).Count + " 个：" + (@($defaultTools) -join ','))
        }
        $script:ActiveFlowToolCount = @($defaultTools).Count
        $script:ActiveFlowTools = @($defaultTools)
        $dflt = Get-ToolsJsonWithFinish -Names @($defaultTools)
        if ($dflt -and $dflt.Length -gt 100) {
            $toolsJson = $dflt
            Write-Log ("  没匹配到流程（意图 $intent），发 " + @($defaultTools).Count + " 个工具（共 " + (@($script:ToolSchemaMap.Keys).Count) + " 个）")
        }
    }
} catch { }
}

# MAX 档额外给一条「拆片」的路：复杂长任务先拆成 2~4 片，交给面板排队一片一片跑。
# 别的档不给 —— 短任务拆片只是多绕一圈。分片自己跑的时候（$script:NoSplit）也不给，
# 不然一片套一片，永远拆不完。
if ($Reasoning -eq 4 -and -not $script:NoSplit -and
    $script:ToolSchemaMap.ContainsKey('split_task') -and
    (@($script:ActiveFlowTools) -notcontains 'split_task')) {
    $script:ActiveFlowTools = @($script:ActiveFlowTools) + @('split_task')
    $toolsJson = Get-ToolsJsonWithFinish -Names @($script:ActiveFlowTools)
    Write-Log '  MAX 档补上 split_task（复杂任务可拆片）'
}

# 把以前踩过的坑带上（这是"从失败里学"的地方）
#
# 注意：不再拼进 system。经验是按任务挑的，每条任务可能不同；
# 一拼进 system，system 前缀就变，llama 的整段 prompt cache 全废，
# 第一步又得重新 prefill 一两千 token。改成放在任务后面的独立消息，
# system+tools 保持稳定，后面的经验只新增几十 token。
$script:UsedLessons = @()
$lessonBlock = ''
if ($MemoryLoaded) {
    try {
        $rej = @()
        if ($script:ActiveFlow -and $script:ActiveFlow.reject_tools) { $rej = @($script:ActiveFlow.reject_tools) }
        $script:UsedLessons = @(Get-Lessons -Task $TaskText -Max 4 -RejectTools $rej)
        if ($script:UsedLessons.Count -gt 0) {
            $lessonBlock = (Format-Lessons -Lessons $script:UsedLessons).Trim()
            Write-Log ("  带上 " + $script:UsedLessons.Count + " 条以前的经验")
        }
    } catch { }
}
# 个人配置里的额外指令（config.self.json 的 personalPrompt）
# 注意：必须放在 if 块外面，不然后面没有经验教训时这段就失效了。
$personalPrompt = [string]$Cfg.personalPrompt
if (-not [string]::IsNullOrWhiteSpace($personalPrompt)) {
    $sysFull = $sysFull + "`n`n## 我的习惯`n`n" + $personalPrompt
    Write-Log ("  带上个人指令（" + $personalPrompt.Length + " 字符）")
}

# 推理力度：把「想多深」写成可执行的规矩，而不是一句「请仔细思考」。
# 真正的「思考」走 llama 的思考服务（--reasoning auto + 请求 enable_thinking，
# 结果在 reasoning_content 里）：面板非 0 才开，不再强制模型调 think 工具；
# 这段只约束「想多深、怎么用这些想法」。0 档要明确说别多想，也别再写 think。
$reasonBody = ''
switch ($Reasoning) {
    0 { $reasonBody = '用户把思考关掉了。直接作答或直接动手：不要调 think 工具、不要写 .//think，也不要做额外的权衡和反复推翻；信息够就直接做，做完一句话交代结果。' }
    1 { $reasonBody = '弱。只抓主干：想一步「先做什么」就动手，别铺完整计划；一次能做完的事不要拆成多步。' }
    2 { $reasonBody = '标准。动手前想清楚三件事：入口是什么、输入输出各是什么、出错时怎么办。做完自检一次——结果对不对、有没有漏掉原话里的要求，有问题就修一次再收尾。' }
    3 { $reasonBody = '强。先在思考里列 3–5 步简短计划再动手（llama 思考开着，想法会被记下来；没有思考输出时可以调 think 或写 .//think）；考虑边界情况（文件不存在、命令报错、路径带空格）；每步看完返回值再继续，偏了就改；收尾前对照用户原话逐项检查。' }
    4 { $reasonBody = @'
MAX。想法要写在文件里，不要全堆在回复里 —— 这台机器上下文只有六千，一步写满下一步就没得用了：
1) 第一轮先调 plan 把计划列全（目标、3~6 步、可能失败的两处、备选做法）；列完后按它走，不重复列。
2) 大段内容一律落到文件：先 write_file 建文件，再用 append_file 一块一块加，每块 300~400 字。
   聊天里只说「写好了 xxx / 改好了 xxx」，不要把文件内容在回复里复述一遍。
   单步输出上限 1500 token，够写 4~5 块；写完就调 finish 或继续下一步，别硬撑到被截断。
3) 每步做完先看返回值，再和计划对一下；同一问题连续两次没进展就换做法，别原样重试。
4) 判断这活超过 6 步、或者要同时动好几个文件时，不要硬扛：用 split_task 拆成 2~4 片
   （每片一句能独立执行的任务，按先后顺序），面板会一片接一片跑，计划和进度文件会传下去。
   简单任务（一句话能做完）不要拆，直接做完更省时间。
5) 收尾前逐条核对用户原话里的每个要求，缺一项就补上。
不许灌水、不许把同一句话或数字串反复打印 —— 写够了就调 finish 收尾。
'@ }
}
if ($reasonBody) {
    # MAX 那段话是按本地六千上下文写的（「上下文只有六千」「单步上限 1500」）。
    # 接口模式 128K 上下文、单步 8000，照抄过去等于骗它，改成真实数字。
    if ($script:IsApiMode) {
        $reasonBody = $reasonBody.Replace('这台机器上下文只有六千', ('这台机器上下文有 ' + [int]([double]$Cfg.apiContext / 1000) + 'K'))
        if ($Reasoning -ge 4) {
            $reasonBody = $reasonBody.Replace('单步输出上限 1500 token，够写 4~5 块', '单步输出上限 1200 token，够写 4~5 块；写完就调 finish 或继续下一步，别硬撑到被截断')
        }
    }
    $sysFull = $sysFull + "`n`n## 推理力度：$($ReasoningNames[$Reasoning])`n`n" + $reasonBody
    Write-Log ("  推理力度：" + $ReasoningNames[$Reasoning])
}

# 分片 / 续跑：把上一位留下的计划和进度带进来。
# 只读文件、不走模型，几十 token 的事；比把上一步原文搬进对话便宜两个数量级。
if ($script:NoSplit) {
    try {
        if (Test-Path -LiteralPath $script:PlanFile) {
            $planMd = ([IO.File]::ReadAllText($script:PlanFile, [Text.Encoding]::UTF8)).Trim()
            if ($planMd.Length -gt 800) { $planMd = $planMd.Substring(0, 800) + "`n…（后面截断了，需要时用 read_file 看 agent\logs\plan.md）" }
            $sysFull = $sysFull + "`n`n## 这条任务的计划（你正在执行其中一片，照它接着做）`n`n" + $planMd
        }
        if (Test-Path -LiteralPath $script:ProgressFile) {
            $pl = @(Get-Content -LiteralPath $script:ProgressFile -Encoding UTF8 -ErrorAction SilentlyContinue |
                    Where-Object { $_.Trim() })
            if ($pl.Count -gt 0) {
                $pl = @($pl | Select-Object -Last 8)
                $sysFull = $sysFull + "`n`n## 前面已经做完的（别重做，只补还没做的）`n`n" + ($pl -join "`n")
            }
        }
    } catch { }
    $sysFull = $sysFull + "`n`n## 这一片怎么跑`n`n" +
        "这是同一条任务里的一片，不要再用 split_task 拆了。做完这一片就 finish，说清这一片做成了什么、还剩什么没做。"
}

# 用户从面板「上下文注入」里写的背景（config.self.json 的 contextInject）。
# 用途：把那些「每次都得交代一遍」的事——项目结构、术语、口径、当前在做什么——
# 一次性写在这儿，之后每条任务自动带上，不用再打字。
# 放在 system 末尾：内容和任务无关，同一份不变时 llama 的 system+tools 前缀缓存照样命中。
# 超过 6000 字符就截断——本机上下文只有 6144 tok，塞太多等于把工具定义挤出去。
$contextInject = [string]$Cfg.contextInject
if (-not [string]::IsNullOrWhiteSpace($contextInject)) {
    $contextInject = $contextInject.Trim()
    if ($contextInject.Length -gt 6000) {
        $contextInject = $contextInject.Substring(0, 6000) + "`n…（后面被截断了，注入内容建议控制在 6000 字符以内）"
        Write-Log "  注入内容太长，已截到 6000 字符"
    }
    $sysFull = $sysFull + "`n`n## 用户注入的背景`n`n" + $contextInject +
              "`n`n（以上是用户提前给的背景和要求。跟它冲突时，以用户这次的当前任务为准。）"
    Write-Log ("  带上注入的上下文（" + $contextInject.Length + " 字符）")
}


# 任务太模糊时，硬性要求它先问一句。
# 只靠提示词里的「信息不够就问」不管用——「帮我整理一下」这种，
# 模型会看到流程模板里的 cheatsheet 就直接干了，最后做错方向。
$vagueWords = @('整理', '清理', '处理', '弄一下', '搞一下', '收拾', '优化一下')
$isVague = $false
foreach ($vw in $vagueWords) { if ($TaskText -match [regex]::Escape($vw)) { $isVague = $true; break } }
# 有具体路径或文件名，就说明用户说清楚了，不用问
$hasTarget = ($TaskText -match '[A-Za-z0-9_\-\u4e00-\u9fa5]+\.(txt|md|log|csv|json|jsonl|xlsx|ps1|bat|zip)') -or
             ($TaskText -match '(data|test|logs?|downloads?|桌面|文档|图片)\b')
if ($isVague -and -not $hasTarget -and $TaskText.Length -lt 20) {
    $sysFull = $sysFull + "`n`n## 这个任务没说清楚`n`n用户只说了「$TaskText」，没说对什么东西做。**你必须先用 say 问一句具体要处理哪个目录、按什么方式，问完等回答再动手。别自己挑一个做。**"
    Write-Log ("  任务太模糊，要求它先问")
}
# mod 追加的人设 / 规则 / 文档
if ($script:ActiveMods -and $script:ActiveMods.Count -gt 0) {
    $modPromptText = Get-ModPrompt -Mods $script:ActiveMods
    if ($modPromptText) {
        $sysFull = $sysFull + "`n" + $modPromptText
        Write-Host ("  [mod] 追加人设/文档 " + $modPromptText.Length + " 字符") -ForegroundColor DarkCyan
    }
    $modScriptLog = Invoke-ModScripts -Mods $script:ActiveMods -Root $Root
    foreach ($ml in $modScriptLog) { Write-Host ("  [mod] " + $ml) -ForegroundColor DarkCyan }
}
# 消息顺序直接影响速度：llama 的 prompt cache 按「从头匹配到哪」算，
# ---- 按模式追加作业要求 ----
# 放在 sysFull 拼完之后、history 组装之前。
# 三段的差别只在「怎么想、要不要问人、卡住了怎么办」，
# 其余规则（路径、工具选择、出错怎么办）三种模式共用，不重复写。
#
# 思考方式真的不同，不是同一个提示换个措辞：
#   normal 是要快 —— 一眼看穿，动手，别分析。
#   work   是要稳 —— 拆开、排顺序、每步验证，宁可慢。
#   auto   是要独立 —— 没人搭话，自己拍板、自己兜底。
if ($Mode -eq 'auto') {
    $sysFull += "`n`n## 现在是自主模式" + "`n`n" +
        "**没有人在看着。``say`` 在这个模式下是禁用的 —— 问了也没人答，只会白等。**" + "`n`n" +
        "### 你怎么想" + "`n" +
        "先判断这件事「做到什么程度算能交差」，再看手上有什么能用的。" + "`n" +
        "没有人给你确认方向，所以每一步都要问自己：这一步做完，就算我卡在这儿，" +
        "交出去的东西是不是完整的？不是的话，把不完整的部分也算进计划。" + "`n" +
        "遇到不知道的地方，**自己拍板**，把「我为什么这么选」记在思考里，" +
        "最后在 answer 里带一句，用户回来看得懂。" + "`n" +
        "实在做不下去，用 ``finish`` 说清楚卡在哪一步、缺什么，别硬耗步数。"
    Write-Log '  模式：自主（禁止 say）'
} elseif ($Mode -eq 'work') {
    $sysFull += "`n`n## 现在是工作模式" + "`n`n" +
        "这是复杂任务，做扎实比做快重要：先拆步、排顺序、一次只做一步。" + "`n" +
        "跑命令/写脚本必须看输出验证；``write_file`` 写完不用回读（工具返回已说明写没写进去）。" + "`n" +
        "两步以上才 ``plan``，一步能干完的直接做，别为走流程先列计划。" + "`n" +
        "每做完一步想一句「这步成没成、下一步做什么」（写进思考或 ``think``）。有现成技能优先用技能。"
    Write-Log '  模式：工作（要求先列计划）'
} else {
    $sysFull += "`n`n## 现在是常规模式" + "`n`n" +
        "日常问答和简单任务。" + "`n`n" +
        "### 你怎么想" + "`n" +
        "**别把它想复杂。**" + "`n" +
        "看一眼就知道用什么工具，那就直接用，不要为了「显得谨慎」先写一大段推理。" + "`n" +
        "简单任务通常一步到三步就完事：读 → 改 → 答，或者查 → 答。" + "`n" +
        "只有当真的拿不准（路径不对、工具选不准、结果不符合预期）时，才多花时间想。" + "`n" +
        "真要记想法（思考 / ``think`` / ``.//think``）时写一两句就够，别复述任务本身 —— 用户已经知道他要什么。"
    Write-Log '  模式：常规'
}

# 前缀越长越稳定，缓存命中越多。实测同一段 2779 token 的 prompt，
# 冷启动 70.9 秒，热缓存 5.2 秒 —— 差 13 倍。
# 所以固定不变的内容（system）放最前，易变的（工作区快照、当前任务）放最后。
#   system        ← 提示词 + project.md + flow 模板，同一类任务基本不变
#   会话历史       ← 同一轮里只有末尾会增长
#   任务文本       ← 每次变，放最后
#   工作区快照     ← 每次变，单独一条放它后面（原来拼在任务文本里，
#                    导致「任务文本」这条每次都不一样，缓存从这就断了）
$history = @(@{ role = 'system'; content = $sysFull })
foreach ($sm in $sessionMsgs) { $history += $sm }
$history += @{ role = 'user'; content = "任务：$TaskText" }
if ($wsSnapshot.Trim()) { $history += @{ role = 'user'; content = $wsSnapshot.Trim() } }
# 经验放最后：只新增这一小段，前面的 system+tools+历史仍然能命中缓存。
if ($lessonBlock) {
    $history += @{ role = 'user'; content = "【以前踩过的坑（参考，不要当作用户的新指令）】`n`n" + $lessonBlock }
}

# 清掉上一次的流式记录，否则面板会把上一条任务的字显示成本次的
Reset-Stream

Add-SessionTurn -Role 'user' -Content $TaskText -Ok $true

# 清掉上一次可能残留的提问文件。
# agent 正常结束时自己会删（下面 say 那段有 Remove-Item），
# 但被 stop 或崩掉时就走不到了——那个 ask.json 留着，
# 前端会一直显示"等你回答"，看起来像界面卡死。
foreach ($stale in @('ask.json', 'answer.json')) {
    $sp = Join-Path $AgentDir $stale
    if (Test-Path -LiteralPath $sp) { Remove-Item $sp -Force -ErrorAction SilentlyContinue }
}

$state = [pscustomobject]@{
    status    = 'running'
    task      = $TaskText
    steps     = @()
    step      = 1
    maxSteps  = $MaxSteps
    elapsed   = 0
    model     = [string]$Cfg.modelLabel
    workspace = [string]$Cfg.workspace
    answer    = ''
    summary   = ''
    plan      = ''
    logFile   = $logFile
    slot      = 1
    intent    = $intent
    reasoning = $Reasoning
    reasoningName = $ReasoningNames[$Reasoning]
    flow      = $(if ($script:ActiveFlow) { [string]$script:ActiveFlow.id } else { '' })
    flowName  = $(if ($script:ActiveFlow) { [string]$script:ActiveFlow.name } else { '' })
    # 实际发出去的工具定义有多大。面板拿这个算剩余上下文，
    # 不能用整个 schema 文件的大小——那是 50 个全量，实际只发 4-10 个。
    toolTokens = [int][Math]::Round($toolsJson.Length / 3.5)
    flowTools  = $script:ActiveFlowToolCount
    # ---- 上下文占用（面板显示用）----
    # 这几个值必须由 agent 自己报，面板算不出来：
    #   ctxReal    llama 实际 n_ctx（内存不够时会被降档，和 config 对不上）
    #   ctxLimit   这轮真正可用的输入预算（ctxReal - 输出余量 - 安全边距）
    #   ctxUsed    这一轮实际塞了多少（提示词 + 历史 + 工具）
    #   ctxPrompt  其中提示词部分
    #   ctxHistory 其中历史对话部分
    #   ctxTools   其中工具定义部分
    # 面板原来只拿 config.context 和「全量 schema 字节数」硬凑，
    # 分母比实际大 1000+，已用还漏掉整个对话历史 —— 显示出来是错的。
    ctxReal    = [int]$script:RealCtx
    # 这时 $mt0 还没算（它在主循环里按任务类型定），先用配置的 maxTokens 估，
    # 主循环每轮会再更新成准确值。
    ctxLimit   = [int]($script:RealCtx - [int]$Cfg.maxTokens - 60)
    ctxPrompt  = [int](Get-CtxTokens $sysFull)
    ctxTools   = [int](Get-CtxTokens $toolsJson)
    ctxHistory = 0
    ctxUsed    = [int](Get-CtxTokens $sysFull) + [int](Get-CtxTokens $toolsJson)
    # 生成进度条（DSH 式状态行）用：speed=tok/s，cacheHit=缓存命中百分比。
    # 每次模型请求后会被真实 timings 覆盖（见 Invoke-Model 末尾）。
    speed      = 0
    cacheHit   = 0
    # 面板「缓存命中」详情用：这次请求命中多少 token、新算多少、生成多少。
    cacheN     = 0
    promptN    = 0
    genTok     = 0
    phase     = '准备'
}
Write-State $state

# 把 state 和计时器挂到实时通道上。
# 之后 Write-LivePhase 每 1.5 秒就能覆盖写一次，
# 面板在模型吐字的那 60-180 秒里能看到「正在想… 已 42 字」，
# 而不是一个不动的「思考中」。
$script:LiveState = $state
$script:LiveClock = $clock
$script:LiveChars = 0

$finished    = $false
$noToolCount = 0
# 模型「还没说完」的那段话。
# 4B 经常把一段回答拆成几次输出：先「我先看看有哪些文件」，再给结论。
# 这里累积成一整条，而不是每段都往 history 塞一条 assistant ——
# 塞了就等于告诉它「上一句已经说完了」，它接着说下一段，
# 用户看到的就是一句一句蹦出来的碎片。
$script:PendingSpeech = ''
# 那条累积消息在 history 里的下标（-1 表示还没有）
$script:SpeechIdx = -1
# 已经问过的问题（防止同一个问题反复问）
$script:AskedQuestions = @()
# 第一步「先想清楚」的打回次数（只在推理力度非 0 时启用）。限 2 次，防止模型死活不肯想时把上下文撑爆。
# 工作模式下「必须先 plan」的打回次数。同样限 2 次。
$script:planNudge = 0
$script:thinkNudge = 0
# 连续 think 计数：连续第 3 步还只在想、不动手，就在 tool 结果末尾下硬约束。
$script:ThinkStreak = 0
$script:ThinkStreakTold = $false
$script:ThinkHint = ''
# 自愈：同一步骤重复时先要求换方法，只给一次机会（见「同一目标重复」那段）
$script:HealedOnce = $false
# finish 时「任务要文件但一个都没写」的打回次数。同样限 2 次。
$script:fileNudge = 0
# finish 时「题目点名的文件缺失 / 写到了别的位置」的打回次数。同样限 2 次。
$script:missNudge = 0
# finish 时「任务是归类/整理但一个文件都没挪」的打回次数。同样限 2 次。
$script:organizeNudge = 0
# finish 时「项目型任务缺入口/说明/数据/运行痕迹」的打回次数。限 2 次。
$script:projectNudge = 0
# 项目验收通过后只提示一次“直接 finish”，避免模型继续重写已经能跑的脚本。
$script:projectPassed = $false
# 连续出错后逼它分析的打回次数。限 3 次，防它拿这个当拖延借口。
$script:errThinkNudge = 0
# 时效性问题却没联网搜索的打回次数。同样限 2 次。
$script:webNudge = 0
# finish 时「交的是预告不是结果」的打回次数。限 2 次：
# 实测小模型会 finish(answer="请稍候，我将执行文件读取操作…")，任务标完成但啥也没干。
$script:hedgeNudge = 0
# finish 时「脚本跑挂了还说验证通过」的打回次数。限 2 次。
$script:failNudge = 0
# finish 时「把自己当聊天机器人、说无法执行/让用户手动跑」的打回次数。限 2 次。
$script:chatNudge = 0
# finish 时「还没做完就交卷播报计划」的打回次数（应该用 note 报进度继续做）。限 2 次。
$script:planFinishNudge = 0
# finish 时「答案啰嗦」的打回次数。只给 1 次（问一句答一段是 4B 的老毛病，
# 实测 85 字的答复去回答「几行」这种问题，光字数就扣掉 1/3 分）。
$script:lenNudge = 0
# finish 时「没干活却只回『已完成/搞定』空话」的打回次数。只给 1 次。
$script:emptyFinishNudge = 0
# finish 时「用 find /c 数行数、但数字和文件真实行数对不上」的打回次数。只给 1 次。
# find 只认 CRLF：纯 LF 的文件会被数成 1 行（实测 expr-report-number 答 1，实际 5）。
$script:countNudge = 0
# finish 时「任务说了要验证、答复里却没有验证结果」的打回次数。只给 1 次。
# 实测 proj-calc-verify：脚本写完跑了，答复只写「写好了 calc.ps1」，没给 15 —— 白扣分。
$script:verifyNudge = 0
# 模型回 400（输入超 n_ctx）的自救次数。抬校准 + 砍历史后重试，最多 2 次。
$script:Ctx400Retry = 0
$script:CtxExpanded = 0
# 这个任务里已经降档过一次工具表没有（降档会作废 KV 缓存，只做一次）。
$script:ToolsTrimmedOnce = $false
# 语言漂移（中文任务答成俄语）的打回次数。最多 2 次。
$script:LangNudge = 0
$script:TokBoost = 1   # 接口模式：连续被截断时放大下一步输出额度
$planList    = @()
$lastToolKey = ''
$repeatCount = 0
# 项目型任务：build 且只说方向，没有明确文件清单。只在 finish 和运行成功后用。
$looksProject = ($intent -eq 'build' -and
                 $TaskText -match '小工具|小东西|小项目|小系统|程序|应用|做个|做一个' -and
                 $TaskText -notmatch '\.ps1|\.bat|\.txt|\.csv|\.json|\.md|包含|包括|三个文件|两个文件')

for ($step = 1; $step -le $MaxSteps; $step++) {
    $stepT0 = Get-Date
    # 每步开头先记一次「还活着」—— 时间 + 状态。
    # 之前只有模型真正开始吐字时心跳才更新，
    # 模型服务挂掉、卡在重试阶段的那几十秒里，面板上时间是 0、状态还是「准备」，
    # 看起来就是「任务在跑但没动静」。
    try {
        $state.elapsed = [double]$clock.Elapsed.TotalSeconds
        if ([string]$state.phase -eq '准备' -or [string]$state.phase -eq '') { $state.phase = '第 ' + $step + ' 步' }
        Write-State $state
    } catch { }
    # 任务级超时。config 里的 taskTimeoutSeconds 原来只在面板做字段校验，
    # 没有任何地方真正执行 —— 直接跑 agent.ps1 时任务能无限跑下去。
    # 每步开头检查一次：超了就用已有结果收尾，不留半截状态。
    $taskLimit = [int]$Cfg.taskTimeoutSeconds
    if ($taskLimit -gt 0 -and $clock.Elapsed.TotalSeconds -ge $taskLimit) {
        Close-WithResult -State $state -Reason "到任务时限（$taskLimit 秒）" `
            -FailStatus 'timeout' `
            -FailAnswer "任务超时：超过 $taskLimit 秒还没做完。" `
            -StepCount ($step - 1)
        $finished = $true
        break
    }

    $state.step = $step
    $state.elapsed = $clock.Elapsed.TotalSeconds
    Write-State $state

    if (-not [Console]::IsOutputRedirected) {
        Write-Host ("  [{0}] 思考中…" -f $step) -ForegroundColor DarkGray -NoNewline
    }

    # 每步开跑前先探一下模型服务活着没。
    # 死了就等几秒重试，三次都不行就干脆收尾，别让用户干等 180 秒超时。
    $alive = $false
    for ($ping = 1; $ping -le 3; $ping++) {
        if (Test-ModelAlive) { $alive = $true; break }
        $state.elapsed = [double]$clock.Elapsed.TotalSeconds
        $state.phase = "模型无响应，等 $ping/3（已等 " + [int]$clock.Elapsed.TotalSeconds + " 秒）"
        Write-State $state
        Write-Log ("  [ping] 模型服务没响应，等 5 秒重试（$ping/3）")
        if ($ping -lt 3) { Start-Sleep -Seconds 5 }
    }
    if (-not $alive) {
        Close-AsStuck -State $state -Reason '模型服务没有响应，重试三次都不行。' -StepCount ($step - 1)
        $finished = $true
        break
    }

    # 这一步的 phase 先给个「等模型首字」，别停在「思考中」——
    # 从这行到模型真正吐字，是模型在算全部输入（缓存没命中时实测要 119 秒）。
    # 原来写的是「正在准备请求…」，让人以为是 agent 自己慢；其实请求早就发出去了。
    # 心跳会把它刷成「正在等模型首字 · 已等 N 秒」，每一秒都在动。
    $state.phase = '正在等模型首字…'
    Write-State $state
    $script:ReqStartAt = Get-Date
    try { Write-Log ("  [计时] 第 $step 步准备 " + [math]::Round(((Get-Date) - $stepT0).TotalSeconds, 1) + ' 秒（进程启动至今 ' + [math]::Round($clock.Elapsed.TotalSeconds, 1) + ' 秒）') } catch { }

    # ---- 上下文预算兜底 ----
    # 发之前估一下总量：历史 + 工具 schema + 这次输出 ≤ context - 输出余量。
    #
    # 这里的思路改过一版，记下来免得再走回头路：
    # 第一版是「超了就砍工具」。结果「读 orders.jsonl 挑 paid 写文件」那题，
    # think 每步都吐 200-300 tok，历史一路涨到 2800，工具被砍成
    # 13→12→11→9→5→4→3 个 —— 最后连 write_file 都没了，
    # 模型只能反复 think，654 秒什么都没做成。
    #
    # 正确的取舍：工具是「能干活的抓手」，历史是「说过的废话」。
    # 要砍就砍历史，不能砍到连工具都没得用。
    # 工具侧最多砍到 minKeep 个，剩下的全靠裁历史来腾。
    # 输出额度统一留 600（config 里的 maxTokens）。
    #
    # 试过给 build 类 1200 —— 输入预算从 3436 掉到 2836，
    # 8 个工具被砍到只剩 2 个，连 write_script 和 write_file 都没了，任务直接废。
    # 这是死结：要写脚本就得有输出空间，留了空间工具就保不住。
    # 600 是平衡点：够写一个中等脚本，工具也留得下。
    # 更长的脚本本来该拆成多次 write_script + replace_in_file，而不是一次吐 1200 tok。
    # 空转时压到 64：那时只需要它调一次 finish。
    $mt0 = 0
    if ($noToolCount -gt 0) {
        $mt0 = 64
    } else {
        $mt0 = [Math]::Max(500, [int]$Cfg.maxTokens)
        # MAX 档给宽松但有限的一步额度，并且预算跟着它一起收 ——
        # 不能只放大输出却按 600 算输入，否则 prompt+输出会顶穿 n_ctx。
        if ($Reasoning -eq 4 -and -not $script:IsApiMode) { $mt0 = 1500 }
        # 接口模式按档位给足额度：思考 token 也算在里面，
        # 1200 写一段 multi_edit 就撞上限，后半截参数被切掉 → 空转 → failed。
        if ($script:IsApiMode) {
            $apiFloor0 = 1200
            if ($mt0 -lt $apiFloor0) { $mt0 = $apiFloor0 }
            # 上一步被截断过就翻倍给额度（最多 4800）。
            # 固定值试过了：1200 写长脚本必被切；3000/8000 又让它长篇乱写。
            # 跟着「刚才切没切」走，才既有空间又不惯着。
            if ($script:TokBoost -gt 1) { $mt0 = [Math]::Min(4800, [int]($mt0 * $script:TokBoost)) }
        }
    }

    # 输入上限 = 真实上下文 - 这次要留的输出 - 一点余量。
    #
    # ⚠ 这里必须用「llama 实际的 n_ctx」，不能用 config.json 里的值。
    # 内存脚本会按可用内存把 -c 降档（比如配置写 5000，实际起 -c 4000 → n_ctx 4096），
    # 但 config.json 不会跟着改。agent 要是照着 5000 算预算，
    # 就会算出 4340 的输入上限，比实际能装的 3496 多出 844 token ——
    # 请求一发出去，llama 直接回 400（实测 prompt 4009 ok，4209 就 400）。
    #
    # 所以：启动时问一次 /props 拿真实 n_ctx，问不到才退回配置值。
    # 这台机器上这一步很快（10ms 左右），而且整个任务只做一次。
    # 留 180 余量：字符估 token 会偏低，实测按 60 估还能超出 116 tok 被 llama 回 400
    #
    # 更进一步：余量拍死没用 —— 低估幅度会变（实测一次估 5111、实发 5962）。
    # 所以用 $script:TokBias（每次由真实 prompt_n 反推的校准系数）按比例收紧：
    # 估得偏 17%，预算就按 17% 缩。系数是逐步收敛的，第一次请求仍按 1.0 算。
    $src_ctx = [int]$script:RealCtx - $mt0
    $bias = [double]$script:TokBias
    if ($bias -lt 1.0) { $bias = 1.0 }
    $ctxLimit = [int]($src_ctx / $bias - 180)
    if ($ctxLimit -lt 900) { $ctxLimit = 900 }
    $histTok = Get-HistoryTokens -History $history
    $toolsTokNow = Get-CtxTokens $toolsJson

    # 把这一轮真实的上下文用量写进 state，面板直接读，不用自己猜。
    # 注意是在裁历史之前算的「进来时」的量，这才是用户关心的
    # 「这一轮差点撑爆没有」。
    # ⚠ 这里只记「真实上限」，具体用量等精简完再算。
    # 原来在这一步就把 ctxPrompt/ctxUsed 定死了 —— 那时 system 还是未精简的，
    # 实测记下 2707 / 3797，而这一轮实际发出去的是 1513 / 2603。
    # 面板据此算出「已用 3.8k > 上限 3.4k，剩余 0」，红线拉满、看着像卡死。
    # 而 agent 自己又拿 3797 去比 3436，判定超预算，于是反复精简、永远进不去下一步。
    $state.ctxReal    = [int]$script:RealCtx
    $state.ctxLimit   = [int]$ctxLimit
    $state.toolTokens = [int]$toolsTokNow

    # ① 历史太长先裁历史。
    #
    # 尾部原来只留 6 条 —— 一次工具调用本身占 2 条（assistant + tool），
    # 等于只能记住最近 3 步。实测「按类型归类」：模型挪完 3 个文件后，
    # 前面挪过哪些已经被裁掉了，于是同一个 calc.ps1 被挪了 3 次，
    # 目录名在 logs/scripts/脚本/config/data/text/notes 之间乱跳 ——
    # 因为它每轮都像重新开始，压根看不到自己建了哪些目录、挪了哪些文件。
    #
    # 现在改成按条数留 14 条（约 7 步），再按 token 上限兜一层：
    # 光是条数够但内容太长也会超，所以最后再按 token 砍到 tailTok 以内。
    #
    # ⚠ 这里原来还有个 `-and $history.Count -gt 8`，是个大坑：
    # 第一轮 history 只有 3-4 条（system + 任务 + 工作区快照），
    # 但 system 里塞了 prompt.md + project.md 段 + flow 模板，轻松 2000+ tok。
    # 条件不成立就完全不裁，进来时已经超了，后面砍工具也救不回来 ——
    # 实测「统计 data 目录下有多少个文件」：think 完直接 400，
    # 收尾时把 think 的返回值「想法已记下」当成了答案显示给用户。
    #
    # 现在分两种情况：
    #   条数多（>6）：照旧裁历史
    #   条数少但已超：说明是 system 本身太大，把 project.md 段/flow 模板摘掉重试
    $overBudget = ($histTok + $toolsTokNow + $mt0 -gt $ctxLimit)
    # 只能在开局精简一次。
    # 这段原来每轮都跑，而且每次都往 $sysFull 尾巴上加「我的习惯」，
    # 结果越精简越大（日志打出 1521 → 1618 tok），纯属反效果。
    # 用一个标记位锁住：精简过就不再动，保持首轮那个稳定前缀（还能吃 prompt cache）。
    if ($script:SysSlimmed) { $overBudget = $false }
    if ($overBudget -and $history.Count -le 6 -and $sysFull.Length -gt 400) {
        # system 太大就按段落砍。
        #
        # 第一版只摘掉 project.md 段 —— 实测没用：那题 project 根本没加载，
        # 于是 $slimSys = $SystemPrompt，日志打出「1521 → 1521 tok」，
        # 一个字都没省下来，预算照样超。
        #
        # prompt.md 里有十来个小节，重要性差很多：
        #   「Windows 不是 Linux」「路径怎么推」「别用错工具」—— 砍了就必然出错
        #   「什么时候必须先查」「怎么说话」「信息不够就问」—— 砍了做得糙一点，但能做完
        # 所以超预算时按优先级从低到高丢，丢到装得下为止。
        $slimSys = $sysFull
        $headTok = Get-CtxTokens $slimSys

        # 目标：slimSys + 工具 + 输出 必须装进 ctxLimit。
        # ⚠ 这个值可能算成负数：工具 997 + 输出 600 已经吃掉 1597，
        # 而精简发生在「砍工具之前」，$toolsTokNow 还是砍之前那个大数。
        # 第一版没防这个，target 算成 -207，于是把 prompt 一路砍到 225 tok、
        # 连「别用错工具」那张表都从中间截断了 —— 模型拿不到工具格式，
        # 就开始纯文字输出「think\n任务内容不明确…」，一个工具都不调。
        # 所以：给一个硬下限，砍到这就停；真装不下交给后面的「裁历史 / 砍工具」去处理。
        # ⚠ 这里不能把「全部余量」都让给 system。
        #
        # 原来的算法：target = ctxLimit - 工具 - 输出 - 80，
        # 意思是「system 可以占用剩下的全部空间」。
        # 但工具后面还会再砍一次（[省上下文] 工具 10 → 9），
        # system 先把余量吃满，结果就是：
        #   ctxLimit 3436 时 target=1581 → system 1513，还剩空间
        #   ctxLimit 4460 时 target=2605 → system 2517，把余量吃光，
        #   4096 时「可用」有 1200 多 tok，5120 反而只剩 500 多。
        #
        # 现在给 system 一个「合理占比」：最多占 ctxLimit 的 45%，
        # 而且不超过 1600 tok。剩下的留给历史对话和工具 ——
        # 那些才是真正随任务变化、需要空间的东西。
        $targetByBudget = $ctxLimit - $toolsTokNow - $mt0 - 80
        $targetByShare  = [int]($ctxLimit * 0.45)
$target = [Math]::Min($targetByBudget, [Math]::Max($targetByShare, 1400))
        # 再加一条硬上限 1600：system 本来就不该吃掉这么多。
        # 2960 tok 的全部 prompt 里，「别用错工具」那张表（747）和
        # 「两个嘴」（547）合计就占一半以上，其余小节砍掉也不心疼。
        if ($target -gt 1600) { $target = 1600 }
        # 下限 900：prompt 再少就没法正常干活了（实测砍到 1000 以下，
        # 模型拿不到工具格式，开始纯文字输出、一个工具都不调）。
        # 之前这行被我改丢了，$floor 变成 null —— 日志里打出「下限 」后面是空的。
        $floor = 900
        if ($target -lt $floor) { $target = $floor }

        # ① 先丢低优先级小节（从最不重要的开始），保住工具表和流程模板
        $droppable = @('## 出错 / 危险请求 / 怎么说话', '## 不确定就查，别编')
        foreach ($sec in $droppable) {
            if ($headTok -le $target) { break }
            $m2 = [regex]::Match($slimSys, '(?s)' + [regex]::Escape($sec) + '.*?(?=\r?\n## |\z)')
            if ($m2.Success) {
                $slimSys = $slimSys.Remove($m2.Index, $m2.Length)
                $headTok = Get-CtxTokens $slimSys
            }
        }

        # ② 还超就按 token 从尾部砍，但只在段落边界切 —— 不能把一张表或者一段话截一半。
        while ($headTok -gt $target) {
            # 找最后一个完整的 ## 小节，从那里断开
            $marks = [regex]::Matches($slimSys, '\r?\n## ')
            if ($marks.Count -le 2) { break }   # 已经只剩两三个小节了，别再砍
            $cutAt = $marks[$marks.Count - 1].Index
            $slimSys = $slimSys.Substring(0, $cutAt)
            $headTok = Get-CtxTokens $slimSys
        }

        # ③ 必须保留的作业要求（模糊任务要先问），这条不能丢
        if ($isVague -and $slimSys -notmatch '这个任务没说清楚') {
            $slimSys += "`n`n## 这个任务没说清楚`n`n用户只说了「$TaskText」，没说对什么东西做。**必须先用 say 问一句具体要处理哪个目录、按什么方式。**"
        }
        # 个人指令保留（用户自己写的，砍了不合适）
        if (-not [string]::IsNullOrWhiteSpace($personalPrompt) -and $slimSys -notmatch '我的习惯') {
            $slimSys += "`n`n## 我的习惯`n`n" + $personalPrompt
        }
        # 注入的背景同样不能丢：context 紧张时砍掉的该是举例和小节，不是用户交待的事
        if (-not [string]::IsNullOrWhiteSpace($contextInject) -and $slimSys -notmatch '用户注入的背景') {
            $slimSys += "`n`n## 用户注入的背景`n`n" + $contextInject
        }
        # 推理力度也保留：砍掉它等于把用户刚滑出来的档位作废
        if ($Reasoning -gt 0 -and $reasonBody -and $slimSys -notmatch '推理力度：') {
            $slimSys += "`n`n## 推理力度：$($ReasoningNames[$Reasoning])`n`n" + $reasonBody
        }
        $history[0] = @{ role = 'system'; content = $slimSys }
        # 写回之后重算 —— 上面那两段是「加回来」的，必须计入，
        # 否则日志里的数字和实际发出去的对不上（以前报的就是加回之前的）。
        $headTok = Get-CtxTokens $slimSys
        $sysFull = $slimSys
        # ---- 精简完必须复核，别以为自己成了 ----
        #
        # 实测「写计算器」那次：日志写着 [精简 system] 1899 → 2517，
        # 精简后反而变大了 618 tok。原因就在上面 ——
        # 砍完又加回「这个任务没说清楚」「我的习惯」两段，加回来的比砍掉的多。
        # 而 $script:SysSlimmed 就在这儿锁死，之后永远不再精简，
        # 于是 2517 + 历史 + 工具 一直超预算，再也进不去下一步。
        #
        # 现在：只有真的降到目标以下才锁死；还超就下一轮继续精。
        $script:SysSlimmed = ($headTok -le $target)
        $histTok = Get-HistoryTokens -History $history
        Write-Log ("  [精简 system] " + $([Math]::Round((Get-CtxTokens $SystemPrompt))) + " → " + $([Math]::Round($headTok)) + " tok（目标 $target，下限 $floor）")
        $histTok = Get-HistoryTokens -History $history
    }

    if ($overBudget -and $history.Count -gt 6) {
        $head = @($history[0])
        $hi = 1
        while ($hi -lt $history.Count -and [string]$history[$hi].role -eq 'user' -and $hi -le 3) {
            $head += $history[$hi]; $hi++
        }
        # 尾部取 14 条，但不切断 assistant(tool_calls) 和 tool 的配对
        $tailStart = [Math]::Max($hi, $history.Count - 14)
        while ($tailStart -gt $hi -and [string]$history[$tailStart].role -eq 'tool') { $tailStart-- }
        $tail = @()
        for ($ti = $tailStart; $ti -lt $history.Count; $ti++) { $tail += $history[$ti] }

        # 条数够了但 token 还可能超：从尾部往前累加，装不下就停。
        # 这样保证「留的是最近的」，而不是「留的是随便哪 14 条」。
        $headTok = Get-HistoryTokens -History @($head)
        $budgetForTail = $ctxLimit - $headTok - $mt0 - 120
        $kept = @()
        $acc = 0
        for ($ti = $tail.Count - 1; $ti -ge 0; $ti--) {
            $one = @($tail[$ti])
            $t1 = Get-HistoryTokens -History $one
            if (($acc + $t1) -gt $budgetForTail -and $kept.Count -ge 2) { break }
            $kept = @($one) + $kept
            $acc += $t1
        }
        # 别把 assistant(tool_calls) 和它的 tool 回复拆散
        while ($kept.Count -gt 0 -and [string]$kept[0].role -eq 'tool') { $kept = @($kept | Select-Object -Skip 1) }

        # 裁掉的中间段不要直接丢：压成一条短摘要塞回 system。
        # 这样早期关键事实（目录名、用户偏好、已经试过的方案）还在，
        # 只是从「逐字原文」降级成「摘要索引」，需要细节再回读会话文件。
        $dropped = @()
        if ($tailStart -gt $hi) { $dropped = @($history[$hi..($tailStart - 1)]) }
        if ($dropped.Count -gt 2 -and (Get-Command Get-TextSummary -ErrorAction SilentlyContinue)) {
            $parts = @()
            foreach ($d in $dropped) {
                $r = [string]$d.role
                if ($r -notin @('user', 'assistant')) { continue }
                $c = ([string]$d.content -replace '\s+', ' ').Trim()
                if (-not $c) { continue }
                if ($c.Length -gt 120) { $c = $c.Substring(0, 120) + '…' }
                $parts += $c
            }
            $digest = Get-TextSummary -Text ($parts -join ' / ') -MaxLen 220
            if ($digest) {
                # 摘要必须作为一条普通 user 消息插在头部之后，不能拼进 system。
                # 拼进 system 的话，每裁一次历史 system 就变一次 ——
                # llama 的 KV 缓存是按前缀匹配的，system 一变整段作废，
                # 下一步要重算 3000+ token。实测 local-setline：
                # 等首字 270~303 秒、缓存只命中 2136，一步就耗掉 5 分钟。
                $head += @{ role = 'user'; content = (
                    "【早期对话摘要，仅作背景，不要重复它】`n" + $digest) }
            }
        }

        $history = @($head) + @($kept)
        $histTok = Get-HistoryTokens -History $history
        Write-Log ("  [裁历史] 上下文吃紧，历史裁到 " + $history.Count + " 条（$histTok tok）")
    }

    # ② 裁完历史还不够，才动工具。但这里必须先算「值不值」。
    #
    # 工具表在提示词最前面。它一变，llama 的 KV 缓存就整段作废，
    # 下一步得从头 prefill 一遍 —— 4096 上下文上这大约是 80-100 秒。
    #
    # 实测「统计 data 目录下有多少个文件」：第 3 步只超了 57 tok，
    # 砍掉 1 个工具省 60 tok，结果 finish 重算 2400 token 花了 96.7 秒。
    # 省 60 tok，赔 96 秒，完全是亏的。
    #
    # 所以：小超（≤150 tok）不动工具，带着跑；真要砍，砍完至少得腾出 200 tok。
    # ⚠ 实测「查 icacls」回归：工具被前几步砍到恰好剩 6 个时，-gt 6 不成立，
    #   超限 750 tok 也一个不砍，硬发超 n_ctx 的请求 → llama 400 → 任务残缺收尾。
    #   改成 -gt 2：留两个工具（含 finish）就允许砍，砍不出 200 tok 才放弃。
    $roomForTools = $ctxLimit - $histTok - $mt0
    $overflowTok = $toolsTokNow - $roomForTools
    # 工具表一变，llama 的 KV 缓存前缀就整段作废（实测重算 3000 token ≈ 4 分钟），
    # 而每步历史都在长，小超就砍会导致「这步砍、下步又想砍」，一步一变、步步重算。
    # 所以：同一个任务里只允许降档一次，而且必须超得够多（>400 tok）才动。
    if ($overflowTok -gt 400 -and -not $script:ToolsTrimmedOnce -and @($script:ActiveFlowTools).Count -gt 2) {
        $before = @($script:ActiveFlowTools).Count
        $trimmed = Trim-ToolsToBudget -Names $script:ActiveFlowTools -Budget $roomForTools
        if (@($trimmed).Count -lt $before) {
            $trimJson = Get-ToolsJsonWithFinish -Names $trimmed
            $gainTok  = $toolsTokNow - (Get-CtxTokens $trimJson)
            if ($gainTok -ge 200) {
                $script:ActiveFlowTools = $trimmed
                $toolsJson = $trimJson
                $script:ToolsTrimmedOnce = $true
                Write-Log ("  [省上下文] 历史 $histTok + 工具 $toolsTokNow 要超 $ctxLimit，" +
                           "工具 $before → " + @($trimmed).Count + " 个（腾出 $([int]$gainTok) tok）")
            } else {
                Write-Log ("  [省上下文] 砍工具只省 $([int]$gainTok) tok，不值得毁掉 KV 缓存，保持 $before 个")
            }
        }
    } elseif ($overflowTok -gt 0) {
        Write-Log ("  [省上下文] 超 $([int]$overflowTok) tok 但工具已到下限（$(@($script:ActiveFlowTools).Count) 个，不再降档）不砍，带着跑")
    }

    # ---- 精简/裁剪都做完了，现在才写真实用量 ----
    #
    # 顺序很重要：ctxPrompt / ctxUsed 必须在 system 精简、历史裁剪、
    # 工具降档「全部做完之后」再算，测的才是真正发出去的那一份。
    # 之前放在最前面算，记下的是未精简的 2707 / 3797 ——
    # 面板据此把进度条拉满到 100%、剩余显示 0，看着像卡死；
    # agent 自己也拿这个数去比上限，误判「一直超预算」，反复精简不进下一步。
    try {
        $ctxPromptNow = [int](Get-CtxTokens ([string]$history[0].content))
        $histTok = Get-HistoryTokens -History $history
        $toolsTokNow = Get-CtxTokens $toolsJson
        $state.ctxPrompt  = $ctxPromptNow
        $state.ctxTools   = [int]$toolsTokNow
        $state.ctxHistory = [int][Math]::Max(0, $histTok - $ctxPromptNow)
        $state.ctxUsed    = [int]($histTok + $toolsTokNow)
        $state.toolTokens = [int]$toolsTokNow
        Write-State $state
    } catch { }

    try {
        # 输出额度 $mt0 在上面已经按任务类型算好了（和 ctxLimit 用的是同一个值），
        # 这里直接用，别再算一遍 —— 两处各算各的迟早会对不上。
        # 发请求前挂一个心跳。
        #
        # Write-LivePhase 原来只在流式循环里调 —— 也就是模型开始吐字之后。
        # 但模型首字在 CPU 上要等 70 秒以上，这 70 秒里 state.json 一次都不更新，
        # 面板的僵死检测（9 秒没变化）就会判定「面板死了」并强制刷新，
        # 一轮一轮地刷 —— 表现就是气泡和浮窗一直闪。
        #
        # 这里用一个 Runspace 后台跑循环，每 1.5 秒把 elapsed 和 phase 写一次。
        # 不用 Timer + 事件回调：那种写法在脚本作用域里拿不到 $script: 变量。
        $hbRunspace = $null; $hbPs = $null; $hbHandle = $null
        try {
            $hbScript = {
                param($StateFile, $Clock, $HbFile, $ReqStart)
                while ($true) {
                    Start-Sleep -Milliseconds 1500
                    try {
                        $raw = [IO.File]::ReadAllText($StateFile, [Text.Encoding]::UTF8)
                        if (-not $raw) { continue }
                        $o = $raw | ConvertFrom-Json
                        if ([string]$o.status -ne 'running') { break }
                        $phNow = [string]$o.phase
                        if ($phNow -like '正在等模型首字*') {
                            # 等首字期间把秒数刷出来：用户看到「已等 37 秒」在走，
                            # 就知道是在等模型，不是面板卡死。
                            $phNow = '正在等模型首字 · 已等 ' + [int]((Get-Date) - $ReqStart).TotalSeconds + ' 秒'
                        } elseif ($phNow -notlike '正在*') { $phNow = '正在请求模型…' }
                        $o.phase = $phNow
                        $o.elapsed = [double]$Clock.Elapsed.TotalSeconds
                        $j = $o | ConvertTo-Json -Depth 6 -Compress
                        # 面板靠 mtime 判断「它还活着」，写一半被读到会误判心跳断了，走 tmp 再换名
                        $hbTmp = $HbFile + '.tmp'
                        [IO.File]::WriteAllText($hbTmp, $j, (New-Object Text.UTF8Encoding($false)))
                        Move-Item -LiteralPath $hbTmp -Destination $HbFile -Force
                    } catch { }
                }
            }
            $hbRunspace = [runspacefactory]::CreateRunspace()
            $hbRunspace.Open()
            $hbPs = [powershell]::Create()
            $hbPs.Runspace = $hbRunspace
            [void]$hbPs.AddScript($hbScript.ToString()).AddArgument($script:LiveStateFile).AddArgument($script:LiveClock).AddArgument($script:LiveHbFile).AddArgument($script:ReqStartAt)
            $hbHandle = $hbPs.BeginInvoke()
        } catch { $hbRunspace = $null }

        # ---- 发出去之前，按真实上下文硬卡一次 ----
        # 前面的「精简 system / 裁历史 / 砍工具」都是按估算做的，而估算偏低
        # （实测估 4761、实发 5594），所以到这一步还会溢出 n_ctx，llama 回 400。
        # 这里把整份请求序列化后按校准系数放大，超了就从中间丢消息，
        # 保证发出去的那份一定装得下。丢的是最早的中间段，system 和第一条任务保留。
        $hardCap = [int]($script:RealCtx - $mt0 - 80)
        $bias2 = [Math]::Max(1.0, [double]$script:TokBias)
        for ($guard = 0; $guard -lt 8; $guard++) {
            try {
                $probe = Get-CtxTokens ((ConvertTo-Json -InputObject $history -Depth 12 -Compress) + $toolsJson)
            } catch { break }
            if (($probe * $bias2) -le $hardCap -or $history.Count -le 3) { break }
            # 至少要丢一条（dropAt 从 3 起），并且丢完之后不能让历史以 tool 消息开头 ——
            # 之前 dropAt 从 2 起，index 2 只要不是 tool 就一条都不丢，
            # 于是同一份超长请求循环 8 次、估的值一模一样（日志里「剩 6 条」重复 8 行），
            # 最后还是发出去撞 400。这里改成真的从第 3 条开始切。
            $dropAt = 3
            while ($dropAt -lt $history.Count -and [string]$history[$dropAt].role -eq 'tool') { $dropAt++ }
            if ($dropAt -ge $history.Count) { break }
            $history = @($history[0], $history[1]) + @($history[$dropAt..($history.Count - 1)])
            Write-Log ('  [硬约束] 请求估 ' + [int]$probe + ' tok × ' + [math]::Round($bias2, 2) + ' 超上限 ' + $hardCap + '，丢一条中期消息（剩 ' + $history.Count + ' 条）')
        }

        $res = Invoke-Model -Messages $history -ToolsJson $toolsJson -ForceTool:($noToolCount -gt 0) -MaxTokens $mt0 `
            -SaveRequest:$(if ($step -eq 1) { $script:PrefixFile } else { '' })

        # 接口模式撞到单步上限：不是模型笨，是额度给小了。
        # 同一条请求（历史一字不改）直接翻倍重发一次，别让它拿着半截参数去瞎试。
        if ($res.truncated -and $script:IsApiMode -and $mt0 -ge 200) {
            $mt2 = [Math]::Min(2400, [Math]::Max([int]($mt0 * 1.5), 1500))
            if ($mt2 -gt $mt0) {
                Write-Log ("  [补额度] 撞到 {0} token 上限，按 {1} 重发这一步" -f $mt0, $mt2)
                $res = Invoke-Model -Messages $history -ToolsJson $toolsJson -ForceTool:($noToolCount -gt 0) -MaxTokens $mt2
            }
        }

        # 拿到结果就停心跳
        if ($hbPs) { try { $hbPs.Stop() } catch { } }
        if ($hbRunspace) { try { $hbRunspace.Dispose() } catch { } }

        # ---- 思考和进度自动播报给用户 ----
        # llama 思考服务产出的 reasoning_content 本来就该给用户看：
        # 直接按「第 N 步 · 思考」写进会话流（面板显示成灰色想法块）。
        # 只在面板开了推理力度（Reasoning>=1）时 llama 才会产出它；关闭档这里是空的。
        if ($res.PSObject.Properties['reasoning'] -and [string]$res.reasoning) {
            $bcR = ([string]$res.reasoning).Trim()
            if ($bcR.Length -ge 8) {
                if ($bcR.Length -gt 2000) { $bcR = $bcR.Substring(0, 2000) + '…' }
                Add-SessionNote -Text ("第" + $step + "步 · " + $bcR) -Kind 'think'
                $oneLineR = ($bcR -replace '\s+', ' ')
                Write-Log ('  [思考] ' + $oneLineR.Substring(0, [Math]::Min(80, $oneLineR.Length)))
            }
        }

    } catch {
        Write-Host ''
        # ---- llama 回 400：多半是输入超了 n_ctx ----
        # 实测 pipe-count-by-customer：估算 4700 实际发到 6094，llama 直接 400，
        # 框架「重试一次」发的还是同一份超长请求，第二次仍 400，于是一整题被判
        # 「模型调用失败，用已有结果收尾」—— 明明只差 100 多 token。
        # 这里不再原样重试：抬高校准系数 + 把历史砍到最近 6 条，再走下一步。
        if ($_.Exception.Message -match '\(400\)' -and -not $script:CtxExpanded -and $script:Ctx400Retry -eq 0) {
            $script:CtxExpanded = 1
            if (Expand-ServerContext) {
                $script:TokBias = 1.0
                Write-Log '  [超上下文400] 已紧急扩上下文，缓存重置，原样重发这一步'
                continue
            }
        }
        if ($_.Exception.Message -match '\(400\)' -and $script:Ctx400Retry -lt 2) {
            $script:Ctx400Retry = [int]$script:Ctx400Retry + 1
            $script:TokBias = [Math]::Min(3.0, [double]$script:TokBias * 1.25)
            $tailIdx = [Math]::Max(2, $history.Count - 6)
            while ($tailIdx -gt 2 -and [string]$history[$tailIdx].role -eq 'tool') { $tailIdx-- }
            $history = @($history[0], $history[1]) + @($history[$tailIdx..($history.Count - 1)])
            Write-Log ('  [超上下文400] 历史砍到 ' + $history.Count + ' 条，校准系数抬到 ' + [math]::Round($script:TokBias, 2) + '，重试这一步')
            continue
        }
        # 请求超时也要分辨是真慢还是服务挂了。挂了就报卡死，别报个含糊的"超时"。
        if (-not (Test-ModelAlive -TimeoutSec 5)) {
            Close-AsStuck -State $state -Reason '调用模型时服务失去响应。' -StepCount ($step - 1)
            $finished = $true
            break
        }
        # 模型调不通了。但如果之前已经做出来东西了，别把它丢掉判 error。
        # 实测「创建 notes.txt 写三行」：write_file 早就成功写入 16 字符，
        # 只是后面生成 finish 时超时，结果整题被判 error 扣 20 分。
        Close-WithResult -State $state -Reason '模型调用失败' `
            -FailStatus 'error' `
            -FailAnswer "出错了：$($_.Exception.Message)" `
            -StepCount ($step - 1)
        $finished = $true
        break
    }

    $rate = if ($res.seconds -gt 0) { $res.tokens / $res.seconds } else { 0 }
    Write-Host ("`r  [{0}] {1:N1}s · {2} tok · {3:N1} tok/s  " -f $step, $res.seconds, $res.tokens, $rate) -ForegroundColor DarkGray

    # ---------- 语言漂移防护：说着说着串成俄语 ----------
    # 4B 在中英混排的长上下文里偶尔会整段切成西里尔字母（实测用户看到「开始说俄语」）。
    # 判据放得很保守：俄文字母 ≥ 12 个、且中文字符不到俄文的 1/3，才算漂移 ——
    # 正常的中文答复里偶尔出现一个外来词不会触发。
    # 触发后只做一件事：往历史里压一条「用中文重说」，下一步它会自己转回来；
    # 不打断、不判失败，免得为了一个语言抖动把已经做好的活废掉。
    if ($script:LangNudge -lt 2) {
        $rawOut = [string]$res.content
        if ($rawOut) {
            $cyr = ([regex]::Matches($rawOut, '[\u0400-\u04FF]')).Count
            $han = ([regex]::Matches($rawOut, '[\u4e00-\u9fa5]')).Count
            if ($cyr -ge 12 -and $han -lt ($cyr / 3)) {
                $script:LangNudge = [int]$script:LangNudge + 1
                Write-Log ('  [语言漂移] 这一步输出里俄文字母 ' + $cyr + ' 个、中文 ' + $han + ' 个，提醒它用中文')
                $history += @{ role = 'user'; content = (
                    '注意：你刚才那段输出串成俄语了，用户看不懂。用简体中文重说一遍，' +
                    '原来要做的动作照旧（该调工具就调工具，参数不用改）；答复也用中文。') }
            }
        }
    }

    # ---------- 被 token 上限截断 ----------
    # 实测量能题：写 day_log.ps1 时 160 秒生成到 600 token 上限，
    # 工具调用 JSON 断在字符串中间 → 解析失败 → path 变成空 → 再瞎试两步就挂了。
    # 模型自己看不出「我只写了一半」，所以必须由框架告诉它，并给可执行的分块写法。
    if ($res.truncated) {
        Write-Log '  [被截断] 这次生成撞到单步 token 上限，内容可能只写了一半'
        if ($script:IsApiMode) {
            $script:TokBoost = [Math]::Min(4, [Math]::Max(2, $script:TokBoost * 2))
            Write-Log ("  [加额度] 下一步输出额度放大 {0} 倍（最多 4800）" -f $script:TokBoost)
        }
        $history += @{ role = 'user'; content = (
            '注意：上一条回复被「单步 token 上限」截断了，内容只写了一半（工具参数可能是残的）。' +
            '长内容别一次写完：先用 write_file 写前 20~30 行，再用 append_file 每次补 20~30 行，' +
            '分几次补完，最后读一下确认结尾完整。') }
    }
    elseif ($script:IsApiMode) { $script:TokBoost = 1 }

    # ---------- 围栏写文件：```powershell[logcheck.ps1] ----------
    # 写长脚本时，把整段代码塞进工具调用的 JSON 参数里要转义换行，
    # 4B 经常写到一半就崩（引号、换行、600 token 上限）。
    # 所以允许它直接用代码围栏，框架就地落盘，这一步按「写文件」算。
    $fenceOut = @()
    $fenceHit = 0
    $fenceFail = 0
    $fencePaths = @()
    $fenceToolName = ''
    if ([string]$res.content) {
        # 围栏头写法尽量宽容，别指望它会按规范写：
        #   ① ```powershell[logcheck.ps1]      ← 标准
        #   ② ```powershell logcheck.ps1        ← 空格代替方括号
        #   ③ ```powershell                      ← 路径写在第一行注释里
        $fenceRx = [regex]'(?s)```([A-Za-z0-9_+\-]*)[ \t]*(?:\[([^\]\r\n]{1,160})\]|([^\s`]{1,160}\.[A-Za-z0-9]{1,6}))?[ \t]*\r?\n(.*?)```'
        foreach ($f in $fenceRx.Matches([string]$res.content)) {
            if ($fenceHit -ge 4) { break }
            $lang = $f.Groups[1].Value.ToLower()
            $rel  = if ($f.Groups[2].Success) { $f.Groups[2].Value.Trim() }
                    elseif ($f.Groups[3].Success) { $f.Groups[3].Value.Trim() }
                    else { '' }
            $body = $f.Groups[4].Value
            # ③ 路径写在代码第一行注释里（# logcheck.ps1 / // x.py / REM x.bat）
            if (-not $rel) {
                $mHead = [regex]::Match($body, '^\s*(?:#|//|REM|rem)\s*([^\s:<>\|]{1,160}\.[A-Za-z0-9]{1,6})\s*\r?\n')
                if ($mHead.Success) {
                    $rel = $mHead.Groups[1].Value.Trim('*', ' ')
                    $body = $body.Substring($mHead.Length)
                }
            }
            if (-not $rel) { continue }
            if ($rel -notmatch '\.') {
                if ($lang -in @('powershell', 'ps1', 'pwsh')) { $rel += '.ps1' }
                elseif ($lang -in @('python', 'py')) { $rel += '.py' }
                elseif ($lang -in @('javascript', 'js')) { $rel += '.js' }
            }
            $fTool = if ($rel -match '\.ps1$') { 'write_script' } else { 'write_file' }
            try {
                $act = [pscustomobject]@{ tool = $fTool; path = $rel; content = $body }
                $fo = [string](Invoke-AiTool -Action $act)
                $fenceHit++
                $fencePaths += $rel
                if (-not $fenceToolName) { $fenceToolName = $fTool }
                $fenceOut += ('[' + $rel + '] ' + $fo.Trim())
                Write-Log ('  [围栏写文件] ' + $rel + '（' + $body.Length + ' 字，' + $fTool + '）')
            } catch {
                $fenceFail++
                $fencePaths += $rel
                if (-not $fenceToolName) { $fenceToolName = $fTool }
                $fenceOut += ('[' + $rel + '] 写入失败：' + $_.Exception.Message)
                Write-Log ('  [围栏写文件失败] ' + $rel + '：' + $_.Exception.Message)
            }
        }
    }
    # 围栏没写完整（模型被单步上限截断，结尾的 ``` 根本没出来）：
    # 也先把已经吐出来的部分落盘，然后让它接着补 —— 总比整段丢掉强。
    if ($fenceHit -eq 0 -and [string]$res.content) {
        $mOpen = [regex]::Match([string]$res.content, '(?s)```([A-Za-z0-9_+\-]*)[ \t]*(?:\[([^\]\r\n]{1,160})\])?[ \t]*\r?\n(.+)$')
        if ($mOpen.Success -and $mOpen.Groups[3].Value.Trim().Length -gt 40) {
            $halfLang = $mOpen.Groups[1].Value.ToLower()
            $halfRel = if ($mOpen.Groups[2].Success) { $mOpen.Groups[2].Value.Trim() } else { '' }
            $halfBody = $mOpen.Groups[3].Value
            if (-not $halfRel) {
                $mH = [regex]::Match($halfBody, '^\s*(?:#|//|REM|rem)\s*([^\s:<>\|]{1,160}\.[A-Za-z0-9]{1,6})\s*\r?\n')
                if ($mH.Success) { $halfRel = $mH.Groups[1].Value.Trim('*', ' '); $halfBody = $halfBody.Substring($mH.Length) }
            }
            if ($halfRel) {
                $halfTool = if ($halfRel -match '\.ps1$') { 'write_script' } else { 'write_file' }
                try {
                    $act2 = [pscustomobject]@{ tool = $halfTool; path = $halfRel; content = $halfBody }
                    $fo2 = [string](Invoke-AiTool -Action $act2)
                    Write-Log ('  [围栏写文件·半截] ' + $halfRel + '（' + $halfBody.Length + ' 字，被截断）')
                    $history += @{ role = 'user'; content = (
                        '这次输出撞到单步上限，围栏没写完。已经把写出来的前半段落盘到 ' + $halfRel + '（' + $fo2.Trim() + '）。' +
                        '下一步直接用 append_file 从这个文件末尾接着补剩下的行，不要重写整个文件；补完再 run_ps1 跑一遍。') }
                    continue
                } catch {
                    Write-Log ('  [围栏写文件·半截失败] ' + $halfRel + '：' + $_.Exception.Message)
                }
            }
        }
    }

    if ($fenceHit -gt 0) {
        # 围栏写文件也要在步骤表里留痕：面板看得见，判分工具的 tool_used 也认得出
        $fTools = @()
        $state.steps += @{ n = $step; think = ''; tool = $fenceToolName; arg = ('围栏：' + ($fencePaths -join ', '))
                           ok = $($fenceFail -eq 0); note = ($fenceOut[0]); raw = ''; obs = ($fenceOut -join "`n")
                           sec = $res.seconds; tok = $res.tokens; fp2 = ''; diff = '' }
        $ignoredNote = ''
        if ($res.calls -and @($res.calls).Count -gt 0) {
            $ignoredNote = '（本轮另外那个工具调用先不执行，下一轮再说）'
        }
        $history += @{ role = 'user'; content = (
            '围栏写法已生效，文件当场写好了' + $ignoredNote + '：' + ($fenceOut -join '；') +
            '。下一步：要验证就跑 run_ps1，然后把还没写的产物继续写完。') }
        continue
    }

    # ---------- 直出文本块预处理（.//think / .//note / .//answer ... ./xxx） ----------
    # 允许模型不走工具直接说话。关键：Invoke-Model 已经把整轮流式输出收完了，
    # ./answer 出现时绝不在流式中途掐断——模型后面要是还继续说，也先全部收完。
    # 有完整 answer 且本轮没有工具调用、没被截断时，合成一个 finish(final=true)
    # 交给后面的正式收尾路径，这样所有收尾守卫仍然生效，不会绕过检查。
    $tagContent = [string]$res.content
    $hasToolCallsNow = ($res.calls -and @($res.calls).Count -gt 0)
    if ($tagContent -match '\.//[A-Za-z0-9_\-\u4e00-\u9fff]+') {
        $answerParts = @()
        $tagSummary = @()
        foreach ($tb in @(Get-OutputTagBlocks -Text $tagContent)) {
            $tt = [string]$tb.type
            $tx = [string]$tb.text
            if (-not $tx.Trim()) { continue }
            if ($tt -in @('think', 'thinking', 'reason')) {
                Add-SessionNote -Text $tx -Kind 'think'
                $oneLine = ($tx -replace '\s+', ' ')
                Write-Log ('  [直出 think] ' + $oneLine.Substring(0, [Math]::Min(80, $oneLine.Length)))
                $tagSummary += ('think:' + $tx.Length + '字')
            } elseif ($tt -in @('answer', 'final', 'reply', 'finish')) {
                $atx = $tx.Trim()
                # 模型常把 finish 的参数字段直接写进文本块：
                #   .//finish
                #   answer: "最终回答"
                #   final: true
                # 以前 finish 落到 else 分支被当成 say 播报，原始字段全泄漏到面板。
                $mAns = [regex]::Match($atx, '(?s)^\s*(?:answer|final|reply)\s*[:=]\s*"(.*?)"\s*(?:\r?\n\s*final\s*:\s*(?:true|false))?\s*$')
                if ($mAns.Success) {
                    $atx = $mAns.Groups[1].Value
                    $atx = $atx.Replace('\"', '"').Replace('\n', "`n")
                } elseif ($tt -eq 'finish') {
                    $atx = [regex]::Replace($atx, '(?m)^\s*final\s*:\s*(?:true|false)\s*$', '').Trim()
                    $atx = [regex]::Replace($atx, '^\s*(?:answer|final|reply)\s*:\s*', '').Trim().Trim('"')
                }
                $atx = Remove-ProtocolMetaLines $atx
                if ($atx) {
                    $answerParts += $atx
                    $tagSummary += ('answer:' + $atx.Length + '字')
                }
            } else {
                $txClean = Remove-ProtocolMetaLines $tx
                if (-not $txClean) { continue }
                Add-SessionNote -Text $txClean -Kind 'say'
                $oneLine = ($txClean -replace '\s+', ' ')
                Write-Log ('  [直出 ' + $tt + '] ' + $oneLine.Substring(0, [Math]::Min(80, $oneLine.Length)))
                $tagSummary += ($tt + ':' + $txClean.Length + '字')
            }
        }
        Write-Log ('  [直出文本] ' + ($tagSummary -join ' / '))
        # 本轮文本块已经写进 session.jsonl，通知面板把实时预览收掉：
        # 不收的话预览会和会话消息并排显示，同一段思考/播报看起来重复两遍，
        # 要等到下一轮工具参数流才消失（表现为偶发重影）。
        StreamPiece -Text '1' -Kind 'reset'

        if (-not $hasToolCallsNow) {
            if ($answerParts.Count -gt 0 -and -not $res.truncated -and -not $res.degenerate) {
                $taggedAnswer = ($answerParts -join "`n`n").Trim()
                $finArgs = ConvertTo-Json -InputObject ([ordered]@{ answer = $taggedAnswer; final = $true }) -Depth 4 -Compress
                $res.calls = @([pscustomobject]@{
                    id = 'call_' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
                    name = 'finish'
                    arguments = $finArgs
                })
                $res.raw_calls = ConvertTo-Json -InputObject @($res.calls) -Depth 8 -Compress
                $hasToolCallsNow = $true
                Write-Log '  [直出 answer] 整轮输出结束，转交 finish 收尾（仍走所有收尾检查）'
            } else {
                # 只有过程块（或 answer 被截断）：本轮还不能结束。
                $history += @{ role = 'assistant'; content = $tagContent }
                $continueHint = if ($answerParts.Count -gt 0) {
                    '上一轮输出被截断了，answer 可能没说完，不能提前收尾。请接着把剩余内容补完整，最后用完整的 .//answer ... ./answer 交卷。'
                } else {
                    '文本块已收到并实时显示给用户。若要继续干活：直接输出工具调用 JSON（一次只调一个工具）；全部完成后用 .//answer ... ./answer 输出最终回答，整轮输出结束后会自动收尾。'
                }
                $history += @{ role = 'user'; content = $continueHint }
                $noToolCount = 0
                continue
            }
        } elseif ($answerParts.Count -gt 0) {
            Write-Log '  [直出 answer] 这一轮同时有工具调用，不提前收尾；先执行工具。'
        }
    }

    # ---------- 没有工具调用 ----------
    if (-not $res.calls -or @($res.calls).Count -eq 0) {
        # 4B 有时把调用写成文字：finish(answer="...")，或者整段 JSON：
        # {"name":"finish","arguments":{"answer":"..."}}。
        # 这不是"没干活"，是它把工具当成了要输出的文本。解析出来当真的收尾。
        # ⚠ 实测踩过：MAX 档模型把 think+finish 的 JSON 当正文吐出来，只认
        # finish(answer=…) 的旧正则匹配不到，于是被当成"空转"打回，下一轮直接
        # 掉进 0123456789 的复读里白烧 8 分钟。两种写法都得认。
        $fakeContent = [string]$res.content

        $mFakeFinish = [regex]::Match($fakeContent, 'finish\s*\(\s*answer\s*=\s*["'']([^"'']*)["'']')
        if (-not $mFakeFinish.Success) {
            $mFakeFinish = [regex]::Match($fakeContent, '"name"\s*:\s*"finish"[\s\S]{0,80}?"answer"\s*:\s*"((?:[^"\\]|\\.)*)"')
        }
        if ($mFakeFinish.Success) {
            $fakeAnswer = $mFakeFinish.Groups[1].Value.Trim()
            if ($fakeAnswer) {
                # JSON 里的转义还原成正常文本
                $fakeAnswer = $fakeAnswer -replace '\\n', "`n" -replace '\\"', '"' -replace '\\\\', '\'
                $state.status = 'done'
                $state.answer = $fakeAnswer
                $state.elapsed = $clock.Elapsed.TotalSeconds
                $state.summary = $fakeAnswer
                $state.steps += @{ n = $step; think = ''; tool = 'finish'; arg = ''; ok = $true; final = $true
                                   note = $fakeAnswer; raw = $res.raw_calls; obs = ''; sec = $res.seconds }
                Write-State $state
                Write-Log ("  [识别] 模型把 finish 写成了文字，已按真收尾处理：$fakeAnswer")
                Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
                $finished = $true
                break
            }
        }

        # 被「原地复读」保险掐断、又没解析出可用的收尾：别再打回重试了，
        # 打回只会再来一轮同样的复读。用已经拿到的内容收尾，并说清楚发生了什么。
        if ($res.degenerate) {
            $cleanAnswer = ($fakeContent -replace '\s+', ' ').Trim()
            if ($cleanAnswer.Length -gt 260) { $cleanAnswer = $cleanAnswer.Substring(0, 260) + '…' }
            $state.status = 'done'
            $state.answer = if ($cleanAnswer) { $cleanAnswer } else { '这一步输出陷入了原地重复，已提前中止。' }
            $state.elapsed = $clock.Elapsed.TotalSeconds
            $state.summary = $state.answer
            $state.steps += @{ n = $step; think = ''; tool = 'finish'; arg = ''; ok = $true; final = $true
                               note = '（输出原地重复，已中止本步）'; raw = $res.raw_calls; obs = ''; sec = $res.seconds }
            Write-State $state
            Write-Log '  [退化] 已中止重复输出并按现有内容收尾'
            Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }

        $noToolCount++
        # 有结果就收，没结果才认输。
        # 「列出当前目录有哪些文件」就卡在这：list_dir 早返回内容了，
        # 模型却一直空转，最后判 failed，答案白白丢掉。
        if ($noToolCount -ge 2 -and $state.steps.Count -gt 0) {
            $hasObs = $false
            for ($si = $state.steps.Count - 1; $si -ge 0; $si--) {
                if (([string]$state.steps[$si].obs).Trim()) { $hasObs = $true; break }
            }
            if ($hasObs) {
                # 模型只说话不动手，但活其实早干完了 —— 这不是失败。
                # 实测脏数据账本题：脚本、data.json、两个报表、自测都跑过了，
                # 最后它把结论写成一段话、没调 finish，框架判「模型只说话不动手」，
                # 于是 90.9 分里那 10 分（答复没匹配 SELFTEST）白丢，状态还是 failed。
                # 用户要的本来就是这段话，直接收下。
                $sayTxt = ([string]$res.content).Trim()
                if ($sayTxt.Length -ge 80 -and -not $res.truncated -and $state.steps.Count -ge 3) {
                    $state.status = 'done'
                    $state.answer = $sayTxt
                    $state.summary = '做完了（结论写在回复里，模型没调 finish，框架直接收下）'
                    $state.elapsed = $clock.Elapsed.TotalSeconds
                    Write-State $state
                    Write-Log '  [收下答复] 模型用文字给了结论，直接按完成收尾'
                    Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
                    $finished = $true
                    break
                }
                Close-WithResult -State $state -Reason "连续 $noToolCount 次不调工具" `
                    -FailStatus 'failed' -FailAnswer '出错了：模型只说话不动手。' -StepCount $step
                $finished = $true
                break
            }
        }
        if ($noToolCount -ge 3) {
            $state.status = 'failed'
            $state.answer = '出错了：模型连续三次没有调用工具，也没拿到任何结果。'
            $state.summary = '出错了：模型只说话不动手。'
            $state.elapsed = $clock.Elapsed.TotalSeconds
            Write-State $state
            Write-Log '连续三次不调工具且没有任何观察，收尾'
            Write-Closing -State $state -Status 'failed' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }
        Write-Log ("  [空转] 第 {0} 次没调工具" -f $noToolCount)

        # 空转时也要让用户看见它在说什么。
        # 现象：任务「test」这种没意义的输入，模型连着三次只输出文字、一次工具都不调，
        # steps 一直是 0 —— 面板上除了一张任务卡什么都没有，看着像挂了。
        # 它其实在说「任务不明确，请说明要做什么」，只是从没进过会话流。
        if ($noToolCount -eq 1 -and ([string]$res.content).Trim()) {
            # 原来压成一行再砍到 100 字：模型把计划/思路用文字说出来时，
            # 面板上那条「进度」列到一半就一个「…」，看着就是输出不全。
            # 现在保留换行、上限放宽到 2000 字（只防极端刷屏）。
            $bcSay = ([string]$res.content).Trim()
            if ($bcSay.Length -gt 2000) { $bcSay = $bcSay.Substring(0, 2000) + '…' }
            Add-SessionNote -Text $bcSay -Kind 'say'
        }

        # 模型这次说的话，先累积到「当前回合」里。
        #
        # 4B 经常把一段回答拆成几次说完：第一次输出「我先看看有哪些文件」，
        # 第二次才给结论。原来每收到一段就往 history 里塞一条 assistant，
        # 等于告诉模型「你上一句已经说完了」——于是它接着说下一段，
        # 用户看到的就是一句一句蹦出来的碎片，而不是一段完整回答。
        #
        # 现在：把内容累进 $pendingSpeech，history 里只保留一条「正在说」的消息，
        # 每次更新它的内容（而不是新增一条）。等真的收尾时再一次性落定。
        if (-not $script:PendingSpeech) { $script:PendingSpeech = '' }
        $newPiece = [string]$res.content
        if ($newPiece.Trim()) {
            if ($script:PendingSpeech -and -not $script:PendingSpeech.EndsWith("`n")) {
                $script:PendingSpeech += "`n"
            }
            $script:PendingSpeech += $newPiece.Trim()
        }

        # 历史里维持「一条」assistant 消息，内容随累积更新。
        # 最后那条如果是本次的占位消息就替换，否则追加。
        $speechMsg = @{ role = 'assistant'; content = $script:PendingSpeech }
        if ($script:SpeechIdx -ge 0 -and $script:SpeechIdx -lt $history.Count -and
            [string]$history[$script:SpeechIdx].role -eq 'assistant' -and
            -not $history[$script:SpeechIdx].tool_calls_json) {
            $history[$script:SpeechIdx] = $speechMsg
        } else {
            $history += $speechMsg
            $script:SpeechIdx = $history.Count - 1
        }

        $lastTool = ''
        if ($state.steps.Count -gt 0) { $lastTool = [string]$state.steps[-1].tool }
        $hint = if ($lastTool) {
            "你刚才已经执行了 $lastTool，结果就在上面的观察里。现在直接调 finish，answer 用一句话给结论（不超过 30 字），不要复述过程，不要再调工具。"
        } else {
            "请调用合适的工具来推进任务；做完了就调 finish。"
        }
        $history += @{ role = 'user'; content = $hint }
        continue
    }

    # 一旦真调了工具，这段「还没说完的话」就该落定了：
    # 下一次说话重新开始累积。
    $script:PendingSpeech = ''
    $script:SpeechIdx = -1

    $noToolCount = 0
    $call = @($res.calls)[0]
    $callId = [string]$call.id
    $toolName = [string]$call.name

    # 模型一次吐多个工具调用时，只执行第一个，但必须让它知道其余被丢了。
    # 实测它会把 write_file 和 run_ps1 一起发过来：第二个被静默丢掉后，
    # 下一轮它又发一遍同样的调用 —— 白白多跑一个回合（这回合要几十秒）。
    if (@($res.calls).Count -gt 1) {
        $extraNames = (@($res.calls)[1..(@($res.calls).Count - 1)] | ForEach-Object { [string]$_.name }) -join '、'
        $history += @{ role = 'user'; content = (
            "你这一轮一次发了 $($res.calls.Count) 个工具调用，系统只执行第一个（$toolName）。" +
            "被忽略的是：$extraNames。一次只调一个工具，等结果回来再决定下一步。") }
        Write-Log ("  [多调用] 只执行 $toolName，忽略 " + $extraNames)
    }

    # ---- 工作模式：第一步必须是 plan ----
    #
    # 提示词里已经写了「第一步必须是 plan，不是 think」，
    # 但实测 4B 模型根本不听：把 plan 塞进工具列表、system 里写死要求，
    # 它照样第一下就调 list_dir。
    # （直接拿模型试过：10 个工具里含 plan，明确要求「第一步必须 plan」，
    #   它返回的仍然是 list_dir。这不是提示词能解决的，只能硬拦。）
    #
    # 所以这里和「必须先 think」一样的套路：没 plan 过就打回去。
    # 限 2 次，还不听话就放行 —— 宁可没计划，不能把任务卡死。
    # 不能只看「是不是第一步」——
    # 实测工作模式的第 1 步往往是 think，等第 2 步 list_dir 时
    # steps 已经不为空了，拦截条件直接失效，plan 永远等不到。
    # 正确的判据：这个任务到现在为止，有没有真的 plan 过。
    $hasPlan = ($state.plan -and ([string]$state.plan).Trim())
    # 单步任务不强制 plan（2026-11-19）：
    # 一个「建个文件、写句话」也要先 plan 一次，等于白多一次完整生成
    # （冷启动约 30 秒、热的时候约 8 秒），用户体感就是「点了发送先卡住」。
    # 判据故意保守：短 + 没有多步连接词。拿不准就照旧强制 ——
    # 宁可多花一步，也不要让复杂任务没计划就跑偏。
    $script:SimpleTask = ($TaskText.Length -le 40) -and
        ($TaskText -notmatch '然后|接着|并且|分别|每个|所有|批量|逐个|整理|归类|清理')
    if ($Mode -eq 'work' -and -not $hasPlan -and -not $script:SimpleTask -and
        $toolName -notin @('plan', 'think', 'finish', 'web_search')) {
        $script:planNudge = [int]$script:planNudge + 1
        if ($script:planNudge -le 2) {
            Write-Log ("  [要求先计划] 第 $($script:planNudge) 次打回：" + $toolName + " → 先 plan")
            $history += @{ role = 'user'; content = (
                "这是工作模式，第一步要调 plan 工具（不是 think，也不是直接动手）。" +
                "把任务拆成几步写进 steps 参数，每步说清用什么工具、产出什么。" +
                "列完计划之后才开始调 $toolName。") }
            continue
        }
        Write-Log ("  [要求先计划] 已经打回 2 次还不肯 plan，放行 " + $toolName)
    }
    # ---- 第一步得先想清楚（只在面板开了推理力度时要求）----
    # 「必须输出 think」这条已经去掉：面板推理力度 = 关闭(0) 时，模型想直接动手就放行；
    # 只有滑块非 0 才要求「先想」。
    #
    # 开了推理力度时，思考走 llama 的思考服务：请求里带 chat_template_kwargs.enable_thinking，
    # 模型先产出 reasoning_content（上面已收进 $res.reasoning），那就算想过了 ——
    # 只要这一步真吐出了思考就不再打回。没吐思考、又直接去调工具时，才让模型先调
    # think（或用 .//think 文本块）把想法写清楚，再回来调 $toolName。
    #
    # 判断口径：只放行 think 和 finish。不能放 say ——
    # 曾经把 say 加进豁免名单（想着「允许它先提问」），结果模型发现
    # 调 list_dir 被拦两次后改用 say，把整段推理当「问题」发出去，
    # 然后干等用户回答 60 秒，一个「列目录」的简单任务就这么废了。
    #
    # 必须限次数。第一版没有上限，模型就是不肯想，
    # 结果连续被拦 8 次，每次把提示词往 history 里塞一遍，
    # 直接把上下文撑到 400 Bad Request（实测「列目录」跑了 196 秒最后 error）。
    # 拦两次还不听话就放行 —— 宁可少一次思考，不能把任务卡死。
    #
    # web_search 也不拦。实测「查一下今年诺贝尔文学奖得主是谁」：
    # 模型第一个动作就想 web_search（这是最对的反应），被拦去想之后
    # 它反而被「未来事件查不到」这个念头带偏，改成 say 问用户了。
    # 直接查比先纠结强，不拦。
    $anyStep = ($state.steps.Count -gt 0)
    $thoughtThisTurn = ($res.PSObject.Properties['reasoning'] -and ([string]$res.reasoning).Trim().Length -ge 8)
    # plan 也豁免：工作模式下第一步就该是 plan，不是 think。
    # 网络调试的 net_* 也豁免：模型第一步就想抓包，这是对的；
    # 硬拦去想它会写一大段计划，超出输出上限被截成没结尾的 JSON，
    # 反而空转两轮把上下文撑爆（2026-11-22 实测）。
    $firstStepOk = @('think', 'finish', 'web_search', 'plan', 'net_capture', 'net_packets', 'net_rewrite', 'net_ports')
    if ($Reasoning -ge 1 -and -not $anyStep -and -not $thoughtThisTurn -and -not $script:SimpleTask -and $toolName -notin $firstStepOk) {
        $script:thinkNudge = [int]$script:thinkNudge + 1
        if ($script:thinkNudge -le 2) {
            Write-Log ("  [要求先想] 第 $($script:thinkNudge) 次打回：" + $toolName + " → 先想")
            $history += @{ role = 'user'; content = (
                "第一步还没想清楚。先调 think 工具把想法写进 content（这个任务要什么结果、" +
                "分几步、每步用什么工具、怎么判断做对了），然后再调 $toolName。") }
            continue
        }
        Write-Log ("  [要求先想] 已经打回 2 次还不肯想，放行 $toolName")
    }

    $argsObj = $null
    try {
        $argsObj = $call.arguments | ConvertFrom-Json
    } catch {
        Write-Log ('  [参数解析失败] ' + $_.Exception.Message)
    }
    if (-not $argsObj) {
        $argRaw = [string]$call.arguments
        Write-Log ('  [参数为空] 长度=' + $argRaw.Length + ' 内容=[' + $argRaw.Substring(0,[Math]::Min(150,$argRaw.Length)) + ']')
    } elseif ($toolName -like 'net_*') {
        $argRaw = [string]$call.arguments
        Write-Log ('  [参数] ' + $toolName + ' ' + $argRaw.Substring(0,[Math]::Min(180,$argRaw.Length)))
    }

    $act = [pscustomobject]@{
        think   = [string]$res.content
        tool    = $toolName
        path    = ''
        content = ''
        find    = ''
        replace = ''
        command = ''
        answer  = ''
        steps   = ''
        message = ''
        reason  = ''
    }
    if ($argsObj) {
        foreach ($p in $argsObj.PSObject.Properties) {
            # paths 是数组参数，不能走 [string] 强转：那样会变成 "a b"，
            # 文件名里有空格时直接拆错。这里保留成换行分隔，交给 file_editor 解析。
            $pv = $p.Value
            if ($p.Name -in @('paths','files') -and $pv -is [System.Array]) {
                $pv = (@($pv) | ForEach-Object { [string]$_ }) -join "`n"
            } elseif ($p.Name -eq 'edits') {
                # multi_edit 的 edits 是对象数组，不能 [string] 强转；否则工具收到空数组。
                $pv = @($pv)
            } else {
                $pv = [string]$pv
            }
            $act | Add-Member -NotePropertyName $p.Name -NotePropertyValue $pv -Force
        }
    }
    $act = Repair-ActionStrings $act

    # net_capture 只给 seconds 时，从任务里补 url —— 4B 模型反复漏这个参数，工具没法自己猜目标
    if ($toolName -eq 'net_capture') {
        $uNow = ([string]$act.url).Trim()
        $procNow = ([string]$act.program).Trim()
        $pidNow = 0; [void][int]::TryParse(([string]$act.pid), [ref]$pidNow)
        $pNum = 0; [void][int]::TryParse(([string]$act.port), [ref]$pNum)
        if (-not $uNow -and -not $procNow -and $pidNow -le 0 -and $pNum -le 0 -and ($TaskText -notmatch '程序|进程|进程名|\bexe\b|PID')) {
            $gPort = ''; $gPath = ''
            if ($TaskText -match '(\d{2,5})\s*的\s*(/[A-Za-z0-9_\-./]*)') { $gPort = $matches[1]; $gPath = $matches[2] }
            elseif ($TaskText -match '127\.0\.0\.1:(\d{2,5})') { $gPort = $matches[1] }
            if (-not $gPath) { $gPath = '/' }
            if ($gPort) {
                $gUrl = 'http://127.0.0.1:' + $gPort + $gPath
                $act | Add-Member -NotePropertyName url -NotePropertyValue $gUrl -Force
                Write-Log ("  [补参数] net_capture 没给 url，按任务补成 " + $gUrl)
            }
        }
    }

    $think = [string]$act.think
    # think 工具的想法在 content 参数里，不在 act.think。
    # act.think 是这一步的原始响应，think 工具会把它当成「最长字段」回显；
    # 这里优先取真正的 content，别把外层 JSON 当想法播报。
    if ($toolName -eq 'think') {
        $think = [string]$act.content
        if (-not $think.Trim()) { $think = [string]$act.command }
    } elseif ($think -match '<tool_call>|\{"name"|"arguments"') {
        # 非 think 工具的 act.think 常常是「这一步的原始响应」——
        # finish/plan 这类步里就是整段工具调用 JSON。原样当「想法」上屏，
        # 卡片里会糊一段 {"name":"finish","arguments":…}，用户完全看不懂。
        # 不是纯文字的想法就别显示。
        $think = ''
    }

    # ---- think 的内容自动播报给用户 ----
    #
    # 加了 note 工具让模型主动交代进度，实测它一次都不调 ——
    # 4B 手里工具一多，就不会主动想起来用哪个。
    # 但它的 think 里本来就在写「先列目录看有哪些，再建 text 目录挪文件」，
    # 这恰恰就是用户想看的进度。与其指望它自觉，不如直接把它想的推给面板。
    #
    # 每一条 think 都播报。
    # 一开始只播第 2 步之后的，觉得第一步那句"我要先想想"没必要显示 ——
    # 实测这个判断是错的：模型经常只 think 一次就一路连调工具
    # （这次是 list_dir → make_dir → find_files → move_path ×3，全程没再 think），
    # 结果一条播报都没有，用户还是看不到进度。
    if ($toolName -eq 'think' -and $think.Trim().Length -ge 8) {
        $bc = $think.Trim()
        # 以前 160 字就砍，面板上「Nafx 在想」永远断在半句「…我将先写出脚本，然后立…」。
        # 想的过程用户要能看全，只留 2000 字兜底防极端长文。
        if ($bc.Length -gt 2000) { $bc = $bc.Substring(0, 2000) + '…' }
        # 带上步数，把多次 think 分开。
        # 原来所有 think 都塞进同一条消息，连成一片，看不出哪句是第几步想的。
        Add-SessionNote -Text ("第" + $step + "步 · " + $bc) -Kind 'think'
        Write-Log ("  [播报] " + $bc)
    }

    # ---- 连续 think 防护 ----
    # 小模型会「只想不做」：连续好几步都调 think 重新推一遍同样的计划，
    # 一步实际动作都没有，CPU 上就是几十秒白跑。
    # 连续第 3 次时给一句硬约束（只给一次，避免把上下文刷爆）。
    if ($toolName -eq 'think') {
        $script:ThinkStreak = [int]$script:ThinkStreak + 1
        if ($script:ThinkStreak -ge 3 -and -not $script:ThinkStreakTold) {
            $script:ThinkStreakTold = $true
            # 不能直接往 $history 里插 user 消息：此刻 assistant(tool_calls)
            # 和 tool 结果还没成对落进去，插一条 user 会把回合结构打断（llama 会 400）。
            # 改成本步的 tool 结果末尾追加一句硬约束（在下面统一拼进去）。
            $script:ThinkHint = ("你已经连续 $($script:ThinkStreak) 步只在 think，一步实际动作都没做。" +
                                 "现在不要再多想：直接调用能干活的工具（读/写/跑/查），或者已经能回答就调 finish。")
            Write-Log ("  [只想不做] 连续 $($script:ThinkStreak) 步 think，已下硬约束")
        }
    } else {
        $script:ThinkStreak = 0
        $script:ThinkStreakTold = $false
        $script:ThinkHint = ''
    }
    $path  = [string]$act.path

    # ---------- finish ----------
    if ($toolName -eq 'finish') {
        $answer = [string]$act.answer
        if (-not $answer) { $answer = [string]$res.content }
        # 还空的话，用这一轮累积的完整发言。
        # 模型可能把回复拆成几段说完，最后才调 finish(answer="")，
        # 真正的内容在 $script:PendingSpeech 里，别丢掉。
        if (-not $answer.Trim() -and $script:PendingSpeech.Trim()) {
            $answer = $script:PendingSpeech.Trim()
        }
        # 兜底：小模型偶尔把 finish 参数写成残缺 JSON / key=value（如 {"answer=\"...\",final":true}），
        # ConvertFrom-Json 失败后 answer 为空，最后只剩兜底摘要「搞定。」。这里从原始参数里救回。
        $rawArgsForFinish = [string]$call.arguments
        if (-not $answer.Trim()) {
            $mSalv = [regex]::Match($rawArgsForFinish, 'answer\\*"?\s*[:=]\s*\\*"([\s\S]*?)\\*"\s*,\s*final')
            if ($mSalv.Success) {
                $salv = $mSalv.Groups[1].Value
                try { $salv = [regex]::Unescape($salv) } catch { }
                if ($salv.Trim()) {
                    $answer = $salv.Trim()
                    Write-Log ("  [参数兜底] finish 参数不是合法 JSON，已从原文救回 answer（" + $answer.Length + " 字）")
                }
            }
        }
        $answer = Repair-AnswerTail $answer

        # final 参数：必须由模型明确填写。false=还没结束的阶段汇报，true=正式交卷。
        # 不能把漏填/写错默认当 true：小模型输出少或 JSON 残缺时会误收尾，
        # 把中途话甚至空话判成结束。缺省/无法识别时一律按「未结束」处理并打回让它写清。
        $isFinalFinish = $false
        $finalRaw = ''
        $hasFinalParam = $false
        if ($argsObj) {
            $propNames = @($argsObj.PSObject.Properties.Name)
            if ($propNames -contains 'final') {
                $hasFinalParam = $true
                $finalRaw = [string]$argsObj.final
            }
        }
        if (-not $finalRaw) {
            $mFin = [regex]::Match($rawArgsForFinish, 'final\\?"?\s*[:=]\s*(true|false)')
            if ($mFin.Success) {
                $hasFinalParam = $true
                $finalRaw = $mFin.Groups[1].Value
            }
        }
        if ($finalRaw -match '^(?i:true|1|yes|y|结束|已结束|是)$') { $isFinalFinish = $true }
        Write-Log ("  [答复] " + $answer.Trim().Length + " 字 · final=" + $isFinalFinish + $(if ($hasFinalParam) { '' } else { '（未填，按未结束处理）' }))

        $showFinishInterim = {
            param([string]$Text, [bool]$Ok, [string]$Obs, [string]$Reject = '', [bool]$FinalIntent = $false)
            $showText = $Text.Trim()
            if ($showText.Length -ge 2) {
                # 气泡永远按正常文字显示：阶段汇报 / 被退回的最终草稿都保留原文。
                # 二者必须分开标：被退回的是「草稿」，不是「中途汇报（未结束）」。
                $sessKind = if ($Ok) { 'interim' } else { 'rejected' }
                try { Add-SessionTurn -Role 'assistant' -Content $showText -Ok $true -Kind $sessKind } catch { }
            }
            $state.steps += @{ n = $step; think = $think; tool = 'finish'; arg = ''; ok = $Ok; final = $FinalIntent
                               note = $showText; raw = $res.raw_calls; obs = $Obs; sec = $res.seconds; tok = $res.tokens }
            $state.phase = if ($Ok) { '阶段汇报，继续中' } else { 'finish 被退回，继续中' }
            Write-State $state
        }

        if (-not $hasFinalParam -or -not ($finalRaw -match '^(?i:true|1|yes|y|false|0|no|n|结束|已结束|是|中途|未结束|还没结束|否)$')) {
            Write-Log ("  [" + $step + "] finish 没写清 final（" + $finalRaw + "），按未结束处理并打回")
            & $showFinishInterim $answer $false '上一条 finish 未采用：final 参数缺失或写错，没确认是否真的结束' ''
            $history += @{ role = 'user'; content = (
                "你刚调的 finish 没有明确填写布尔参数 final，不能当作结束。" +
                "final 必须明确填 true 或 false，不能省略：还没做完就填 false 并继续干活；已经全部做完、这是最终答案，就重新调 finish 把 final 填 true。" ) }
            continue
        }

        if (-not $isFinalFinish) {
            $prevWasFinish = ($state.steps.Count -gt 0 -and [string]$state.steps[-1].tool -eq 'finish')
            & $showFinishInterim $answer $true '' ''
            Write-Log ("  [{0}] finish(final=false) 阶段汇报：{1}" -f $step, $answer)
            $obs = '阶段汇报已记录并显示，任务还没结束。接着调用工具干活，全部做完后再调 finish 工具并把 final 填 true 正式交卷。'
            if ($prevWasFinish) {
                Write-Log ("  [{0}] 连续用 finish 汇报，提醒它立刻实际动手" -f $step)
                $obs += ' 你上一步也是 finish 汇报：不要把 finish 当传话工具连续播报，现在立刻调用能实际干活的工具（run_ps1 / read_file / write_script 等）。'
            }
            $history += (Format-ToolCallMessage -Act $act -CallId $callId)
            $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
            continue
        }

        # ---- 收尾前查：没干活却只交「已完成/搞定」这种空话 ----
        # 模型被啰嗦守卫打回后经常摆烂写「已完成。」，用户完全看不到答案。
        $emptyFiller = ($answer.Trim() -match '^(已完成|完成|搞定了?|做好了?|处理完成|已处理|好了|好的|ok|okay|done|finished?|结束|完毕)[。.!！~～\s]*$')
        $didRealAction = (@($state.steps | Where-Object {
            $_.tool -and $_.tool -notin @('finish', 'note', 'think', 'plan', 'say', 'rethink', 'check')
        }).Count -gt 0)
        if ($emptyFiller -and -not $didRealAction) {
            if ($script:emptyFinishNudge -lt 2) {
                $script:emptyFinishNudge = [int]$script:emptyFinishNudge + 1
                Write-Log ("  [空话交卷] 没干活却只回复「" + $answer.Trim() + "」（第 " + $script:emptyFinishNudge + " 次），打回让它直接回答问题")
                & $showFinishInterim $answer $false '上一条 finish 未采用：没干活却只回「已完成/搞定」这种空话' '' $true
                $history += @{ role = 'user'; content = (
                    "别用「已完成 / 搞定」这种空话交卷！这条任务没有让你操作文件，用户是在问你问题。" +
                    "请直接回答用户的问题本身，用一两句话把实际内容说出来，再调 finish 工具并把 final 填 true。" ) }
                continue
            }
            Write-Log ("  [空话交卷] 连续两次只回空话「" + $answer.Trim() + "」，判 failed 不判 done")
            $state.status = 'failed'
            $state.answer = "出错了：模型连续两次只回「" + $answer.Trim() + "」，没有回答问题。"
            $state.summary = '出错了：模型只说空话没给答案。'
            $state.elapsed = $clock.Elapsed.TotalSeconds
            Write-State $state
            Write-Closing -State $state -Status 'failed' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }

        # ---- 收尾前查：交的是不是「预告」而不是结果 ----
        # 实测 Gemini/Gemma 在工具被砍窄时，finish 交「请稍候，我将去读日志」——状态变完成，其实什么都没查。
        # finish 就是交卷：承诺「接下来/稍候去做」的一律打回，让它现在真的动手。
        $hedgePat = '请稍候|请稍等|稍等一下|稍等片刻|我将尝试|我将执行|我将读取|我将检查|我将列出|我将运行|我将使用|我将调用|我将分析|接下来我(将|会|去|要)|稍后我|马上(去|来)?(执行|读取|检查|运行|调用)|我会先(读|查|看|运行|检查|调用)|我无法直接(执行|运行)|无法直接(执行|运行)|不能直接(执行|运行)'
        if ($answer -match $hedgePat -and $script:hedgeNudge -lt 2) {
            $script:hedgeNudge = [int]$script:hedgeNudge + 1
            Write-Log ("  [只预告没动手] 答复是「稍候/我将去做」，不是结果，打回")
            $history += @{ role = 'user'; content = (
                "你交的这句话是「请稍候 / 我将去读 / 我无法直接执行」这种预告或推脱，不是任务结果。" +
                "finish 一调任务就结束了，没人会等你「稍候」。能用工具就直接用：看文件用 read_file/read_lines/run_cmd，" +
                "查进程用 run_ps/run_cmd，查端口用 net_ports。现在就调用工具拿到真实结果，再把实际看到的东西写进 finish(answer=...)。" ) }
            & $showFinishInterim $answer $false '上一条 finish 未采用：只是预告/推脱，不是任务结果' '' $true
            continue
        }

        # ---- 收尾前查：是不是把自己当聊天机器人，推脱说「环境限制/无法执行」 ----
        # 实测 02:18 那条「按扩展名分到子目录」：建了几个空目录后，finish 交了一大段
        # 「由于环境限制和工具的交互限制，我无法在当前环境中执行…请手动运行以下 PowerShell」，
        # 语气完全像个聊天助手 —— 明明手里有 write_file/move_path/skill 这些真工具。
        # 判据：任务是要动手的（不是纯问答），答案却在说做不了/让用户自己跑。
        $chatRefusePat = '环境限制|工具的交互限制|无法在当前环境|无法在当前.*执行|我无法(为您|帮你|直接)?.*(执行|完成|移动|重命名|操作|处理)|不能直接(执行|移动|操作)|请.{0,8}(手动|自行|自己).{0,10}(运行|执行|操作|处理)|建议.{0,8}(您|你).{0,10}(运行|使用|手动|编写)|最可靠的方法.{0,10}(是|就是).{0,10}(写|编写).{0,8}(脚本|批处理)|需要你.{0,6}(自己|手动).{0,6}(运行|执行)'
        $isActionTask = ($intent -eq 'operate' -or $TaskText -match '把|帮我|整理|移动|归|分到|分到子目录|创建|新建|改写|写入|删除|运行|执行|下载|解压|压缩|安装')
        if ($isActionTask -and $answer -match $chatRefusePat -and $script:chatNudge -lt 2) {
            $script:chatNudge = [int]$script:chatNudge + 1
            Write-Log ("  [当自己是chat] 答复在说「环境限制/无法执行/请手动跑」，打回让它真的动手")
            $histMsg = "停下！你不是聊天机器人，你是运行在用户电脑上的 Nafx Agent，有真实工具能读写文件、移动文件、运行命令。" +
                "「环境限制 / 无法执行 / 请你自己运行」这种话是错的 —— 任务不需要用户动手。" +
                "现在立刻用工具真的做：有流程模板或现成技能就调 skill(command=`"...`")（例如归类用 skill(command=`"sort_by_ext -Path . -Apply`")）；" +
                "没有就 list_dir/find_files 看清楚，再用 write_script + run_ps1 或 move_path/write_file 直接操作。" +
                "不要贴代码让用户自己跑；拿到真实结果后再 finish。"
            $history += @{ role = 'user'; content = $histMsg }
            & $showFinishInterim $answer $false '上一条 finish 未采用：在说环境限制/无法执行，没有真的动手' '' $true
            continue
        }

        # ---- 收尾前查：还没做完就拿 finish 播报计划 ----
        # 实测模型把 finish 当聊天回复：列完「执行计划」1.2.3.4 就交卷结束，
        # 真正该做的 move_path 一个都没调。finish 是交卷，不是进度播报；
        # 还要继续做必须用 note 报进度，然后马上调下一个工具。
        $planFinishPat = '我将(采用|使用|开始|继续|执行|进行|手动|按照|通过)|接下来我(将|会|要)|下一步我(将|会|要)|执行计划|尚未(开始|执行|完成|移动)|还没有?(开始|执行|完成|移动|做)|计划如下|操作步骤如下|下面(我将|我来)'
        if ($answer -match $planFinishPat -and $script:planFinishNudge -lt 2) {
            $script:planFinishNudge = [int]$script:planFinishNudge + 1
            Write-Log ("  [拿 finish 当进度播报] 答案还是计划/下一步，不是最终结果，打回")
            $history += @{ role = 'user'; content = (
                "finish 是交卷结束任务，一调这条任务就停了，不是用来播报计划的！" +
                "你还要继续做，就不能 finish —— 改用 note(text=`"下一步：...`") 告诉用户进度，" +
                "然后立刻调用真实工具继续做（有流程模板就照模板里的 skill 命令，如 sort_by_ext -Apply；没有就 list_dir/read_file/write_script/run_ps1/move_path）。" +
                "全部做完、拿到真实结果后才 finish。" ) }
            & $showFinishInterim $answer $false '上一条 finish 未采用：答案还是计划/下一步，不是最终结果' '' $true
            continue
        }

        # ---- 收尾前查：脚本明明跑挂了，答案还在说「验证通过」 ----
        # 实测「写个计算器 calc.ps1 并跑 12+3 测试」：脚本第 20 行语法错误，
        # 两次运行退出码 1，finish 里却写「测试结果 15，脚本已成功编写并验证通过」。
        # 判据：任务是「写脚本并跑/测/验证」类；最近一次执行是失败（或压根没跑过），
        # 而答案在宣称成功/通过 —— 打回，把真实报错摆给它看，别让它编测试结果。
        if ($script:failNudge -lt 2) {
            $wroteScript = @($state.steps | Where-Object {
                [string]$_.tool -eq 'write_script' -or
                ([string]$_.tool -in @('write_file', 'file_editor') -and ([string]$_.arg -match '\.(ps1|psm1|py|js|bat|cmd|vbs)$'))
            }).Count -gt 0
            $runAsk = ($TaskText -match '测试|验证|自检|自测|试运行|跑一下|跑.{0,16}(看|试试|一下|测试|验证)|运行.{0,16}(看|试|一下|测试|验证)')
            if ($wroteScript -and $runAsk) {
                $execSteps = @($state.steps | Where-Object {
                    [string]$_.tool -in @('run_ps1', 'run_ps', 'run_cmd', 'run_bat', 'run_js', 'file_editor')
                } | Where-Object {
                    ([string]$_.tool -ne 'file_editor') -or
                    ([string]$_.fp2 -match '^\s*(\./|\.\\|powershell|pwsh|&|cmd|python|node)') -or
                    ([string]$_.note -match '运行|退出码')
                })
                $lastExec = if ($execSteps.Count -gt 0) { $execSteps[-1] } else { $null }
                $claimsPass = ($answer -match '验证通过|测试通过|运行成功|执行成功|已成功.{0,12}(运行|验证|测试)|测试结果|结果[是为：:]\s*`?\d|预期(输出|结果)|应该(输出|结果)')
                $execFailed = ($null -ne $lastExec -and [bool]$lastExec.ok -eq $false)
                $neverRan = ($execSteps.Count -eq 0)
                # 题面明确要求「跑测试」时，一次都没运行就直接交卷，不管措辞是「测试通过」
                # 还是「预期输出是 15」，统统不算数。截图实测：模型只调 finish 播报两次，
                # 再 read_file 两次，从没跑过 calc.ps1，却写「预期输出是 15」混过去。
                if ($neverRan -or ($execFailed -and $claimsPass)) {
                    $script:failNudge = [int]$script:failNudge + 1
                    if ($execFailed) {
                        $errTxt = [string]$lastExec.obs
                        if ($errTxt.Length -gt 400) { $errTxt = $errTxt.Substring(0, 400) + '…' }
                        Write-Log ("  [没跑通就交卷] " + [string]$lastExec.tool + " " + [string]$lastExec.arg + " 失败了，答案却说通过，打回")
                        $history += @{ role = 'user'; content = (
                            "你写的脚本刚才实际执行失败了（" + [string]$lastExec.note + "）。真实输出：`n" + $errTxt + "`n" +
                            "但你的 finish 答案里写「测试通过 / 结果是 …」—— 这个结果是编的，不成立。" +
                            "现在对着上面的真实报错修脚本（replace_in_file 或 write_file 都行），修完真的跑一次（run_ps1 / file_editor run），" +
                            "看到真实输出后再 finish；如果跑出来确实不对，就如实写没通过、错在哪，别编测试结果。") }
                        & $showFinishInterim $answer $false '上一条 finish 未采用：脚本执行失败，答案却说通过' '' $true
                        continue
                    }
                    Write-Log ("  [没测就交卷] 任务要求跑测试，一趟下来一次都没运行过，打回")
                    $history += @{ role = 'user'; content = (
                        "任务要求写完脚本跑一下测试，但你到现在一次都没真的运行过它，答案里却写了测试结果——" +
                        "「预期输出 / 应该输出」不算结果，必须真的跑出来。" +
                        "现在立刻用 run_ps1（或 file_editor action=run）真的跑一次，把看到的真实输出写进 finish；跑挂了就先修再跑。" +
                        "不要再用 finish 汇报进度，直接用工具跑。" ) }
                    & $showFinishInterim $answer $false '上一条 finish 未采用：任务要求跑测试，但一次都没运行过' '' $true
                    continue
                }
            }
        }

        # ---- 收尾前查：任务要求「自测并确认某个结果」，答复里有没有这个结果 ----
        # 只看题面里明写的「确认输出 15 / 确认结果是 15」这种，没提到数字的不查，避免误伤。
        if ($script:verifyNudge -lt 1) {
            $vm = [regex]::Match($TaskText, '(?:确认|验证|检查)(?:一下)?(?:输出|结果|打印)?\s*(?:是|为)?\s*([0-9]+(?:\.[0-9]+)?)')
            if ($vm.Success) {
                $wantNum = $vm.Groups[1].Value
                $hasNum = @([regex]::Matches($answer, '[0-9]+(?:\.[0-9]+)?') | ForEach-Object { $_.Value }) -contains $wantNum
                if (-not $hasNum) {
                    $script:verifyNudge = 1
                    Write-Log ("  [缺验证结果] 题目要确认 $wantNum，答复里没写")
                    $history += @{ role = 'user'; content = (
                        "题目要求跑完确认结果是 $wantNum，你这句答复里没给出这个结果。" +
                        "如果已经跑过，把实际输出写进答复（例如「跑过，输出 $wantNum」）；" +
                        "如果还没跑，先 run_ps1 跑一遍再说结论。别再重写脚本，只补这一句，然后 finish。") }
                    & $showFinishInterim $answer $false "上一条 finish 未采用：题目要求确认结果 $wantNum，答复里没写" '' $true
                    continue
                }
            }
        }

        # ---- 收尾前查：答案是不是啰嗦 ----
        # 只在「一句话就能答完的小活」上拦：任务本身短、只问一个点、没要求文档。
        # 实测 expr-no-echo（在 tag.txt 里写一句话）答了 85 字、
        # net-search-basic（一句话说清 llama.cpp）答了 167 字，
        # 内容都对，纯因为啰嗦丢掉 1/3 的分。
        #
        # 踩过的坑：这个守卫一开始只看长度，结果把「读 local.txt + 讲 404」
        # 这种两问两答的任务也拦了 —— 268 字本来就得这么说，
        # 打回去之后模型反而不会答了，连着两次空转、最后被截断，答得更差。
        # 所以现在要求三件事同时成立：任务短（≤34 字）、只问一件事（没有「然后/再/分别」）、
        # 明确是一句话类的要求。
        # 只有用户明确要求「一句话/简短/只回答」时才压长度。
        # 以前按任务字数/「多少」猜「一句话任务」，把「看一下 C 盘和 E 盘各自还剩多少空间，
        # 说清楚哪个最紧张」这种多事实问题也当成一句结论，75 字正确答案被打回，
        # 模型压成 30 字反而丢掉「C 盘最紧张」的结论。多问/比较/各自/和与都不压。
        $isOpenAnswer = ($TaskText -match '介绍|说说|讲讲|聊聊|解释|自我介绍|你是谁')
        $asksBrief = ($TaskText -match '一句话|简短|简述|几个字|只回答|只写|别解释|不要解释|只给结论')
        $multiFact = ($TaskText -match '然后|，再|；再|分别|各自|各个|同时|两个|以及|并且|还有|说清楚|比较|对比|和|与')
        $oneShotAsk = $asksBrief -and (-not $isOpenAnswer) -and (-not $multiFact)
        if ($oneShotAsk -and $script:lenNudge -lt 1 -and $answer.Trim().Length -gt 40) {
            $script:lenNudge = 1
            Write-Log ("  [太啰嗦] 答案 " + $answer.Trim().Length + " 字，题目只要一句结论，打回让它压缩")
            $history += @{ role = 'user'; content = (
                "你这句答复 " + $answer.Trim().Length + " 个字，太长了。这个任务只要一句话的结论" +
                "（比如「写好了 tag.txt」、或者直接给那个数字/名字）。" +
                "不要再重新推理：保留关键结论并压到 30 字以内，直接放进 finish 的 answer 字段交回来。" +
                "不许只回「已完成 / 搞定」这种空话。") }
            & $showFinishInterim $answer $false '上一条 finish 未采用：答案太啰嗦，被要求压缩后再交卷' '' $true
            continue
        }

        # ---- 收尾前查：该联网搜的题有没有真搜 ----
        # 实测题库 6 道联网题全部失分，共同原因是「没用到 web_search」。
        # 典型：「查一下今年诺贝尔文学奖得主是谁」——
        # 模型 think 完直接 finish："2026年的诺贝尔文学奖尚未公布，因此得主未知"。
        # 它自认为知道答案，压根没试搜索，等于凭记忆编了个"查不到"。
        #
        # 判据要卡得很紧，不然会误伤。
        # 踩过的坑：「列一下当前目录有哪些文件」——「当前目录」的「当前」
        # 被当成时间词，finish 被拦掉，模型被迫去 web_search「目录有哪些文件 当前」，
        # 搜回来一堆 Word 怎么生成目录的教程。一个本地列目录的活硬推去联网。
        #
        # 现在三个条件同时成立才拦：
        #   ① 带时间/时效词  ② 带明确的信息需求  ③ 不是本地文件操作
        $timeWords = '今年|去年|上月|本周|最新|当前时间|现在几|今天|目前|实时|新闻|发布了|版本号'
        $infoWords = '谁|得主|多少钱|价格|排名|冠军|是什么|叫什么|怎么样|哪些|多少|如何'
        $localOps  = '目录|文件|本机|这个|本地|列表|当前目录|工作区|文件夹|路径'
        # 任务里直接写了「上网/网上/搜一下/百度」——那是明确要求联网，无条件拦。
        # 否则「上网查一下 Windows 11 最新版本号」可能因为别的原因被放过。
        $explicitWeb = ($TaskText -match '上网|网上|联网|在线搜|搜一下|搜一搜|百度|谷歌|bing|搜索')
        $needsWeb = $explicitWeb -or (
                        ($TaskText -match $timeWords) -and
                        ($TaskText -match $infoWords) -and
                        (-not ($TaskText -match $localOps))
                    )
        $didSearch = (@($state.steps | Where-Object {
            [string]$_.tool -in @('web_search', 'web_fetch')
        }).Count -gt 0)
        if ($needsWeb -and -not $didSearch -and $script:webNudge -lt 2) {
            $script:webNudge = [int]$script:webNudge + 1
            Write-Log ("  [该联网] 任务是时效性问题但没搜过，打回让它先 web_search")
            $history += @{ role = 'user'; content = (
                "这个任务问的是「现在/今年/最新」的事实，你的记忆里没有正确答案 —— " +
                "不许凭印象答，也不许说「尚未公布」就收尾。" +
                "先用 web_search 真的搜一次；搜到了再 finish，搜不到就如实说搜不到。") }
            & $showFinishInterim $answer $false '上一条 finish 未采用：时效性问题还没联网搜索' '' $true
            continue
        }

        # ---- 收尾前查文件是否真写了 ----
        # 实测最气人的失分模式：模型 finish 说「summary.txt 内容为：a.txt: 0 / b.txt: 0」，
        # 读起来像做完了，可 summary.txt 根本不存在 —— 那些内容是它现编的。
        # 全量 45 题里 6 个任务栽在这上面（pipe-filter-paid / logic-batch-txt /
        # recover-partial-missing / pipe-jsonl-to-csv 等），全是 status=done 但文件没有。
        #
        # 判据：任务文本里点了 .txt/.csv/.jsonl/.md 这类文件名，
        # 但整趟里没有任何写文件的动作（write_file / append_file / set_line /
        # replace_in_file / write_script），就说明它在编 —— 打回去让它真写。
        # 例外：删除 / 移动 / 改名的任务本来就不写文件。
        # 实测「删掉 victim.txt」——delete_path 已经删成功了，
        # 却被这条判成"没写文件"，打回重来三次，最后绕圈收尾。
        #
        # 另一个例外：只读任务。「数一下 data/inv.txt 有多少行」本来就不该写文件，
        # 这条却只看「点了文件名」，于是被判成没写，硬逼模型把 inv.txt 覆盖重写，
        # 数出来的答案反而被自己改坏（实测 expr-report-number 就是这么丢分的）。
        $isReadOnlyTask = (($TaskText -match '读一下|读|数一下|数数|统计|算一下|告诉我|列一下|列出|查一下|查|看一眼|看看|看|多少行|几行|是什么|说明|诊断|分析|报告|检查|怎么回事|发生了什么|恢复没有|状态|原因') -and
                           -not ($TaskText -match '写|建|生成|保存|存进|存到|追加|改成|修改|替换|合并|转成|转换|导出|放到|记进|记到|做成|创建|新建'))
        $isNotWriteTask = ($TaskText -match '删|移除|重命名|改名|移动|挪|剪切' -or
                           $isReadOnlyTask -or
                           $TaskText -match '不要(自己)?新建|不要(自己)?创建|不要写文件|别(自己)?新建|别(自己)?创建' -or
                           @($state.steps | Where-Object {
                               [string]$_.tool -in @('delete_path', 'move_path', 'copy_path')
                           }).Count -gt 0)
        $wantFiles = @()
        if (-not $isNotWriteTask) {
            $wantFiles = @(Get-NamedFiles $TaskText)
        }
        $wroteSomething = (@($state.steps | Where-Object {
            [string]$_.tool -in @('write_file', 'append_file', 'set_line', 'replace_in_file', 'multi_edit', 'write_script')
        }).Count -gt 0)
        if ($wantFiles.Count -gt 0 -and -not $wroteSomething -and $script:fileNudge -lt 2) {
            $script:fileNudge = [int]$script:fileNudge + 1
            Write-Log ("  [没写文件] 任务点了 " + ($wantFiles -join ',') + "，但没有任何写文件的动作，打回重来")
            $snap = Get-WsSnapshot
            $history += @{ role = 'user'; content = (
                "任务要的是文件：" + ($wantFiles -join '、') + "。你到现在一个写文件的动作都没有。" +
                "磁盘上现在实际只有：" + $snap + " —— 里面没有 " + ($wantFiles -join '、') + "。" +
                "所以「已经写好了」这句不成立，别再这么说。" +
                "下一步：长脚本用「```powershell[文件名]」围栏写（框架会落盘），短的用 write_file；写完再 finish。") }
            & $showFinishInterim $answer $false '上一条 finish 未采用：任务点名的文件还没有写' '' $true
            continue
        }

        # ---- 收尾前核对：题目点名的文件，是不是真在它说的位置上 ----
        # 三种真实失分都出在这里：
        #   ①「mini 下建三个文件，包含 main.ps1」→ 只写了 config.txt、README.md，主入口没写；
        #   ②「写到 paid.jsonl」→ 写成了 data\paid.jsonl，根目录那份根本没有；
        #   ③「gen.ps1 生成 numbers.txt」→ 脚本写了但没跑，产物不存在。
        # 光看 answer 永远发现不了 —— 它一律说「已完成」。所以按题目点名的文件名逐个查磁盘。
        # 跳过：删除/移动/只读任务，以及题目本来就允许缺失的（「不存在就跳过」这类）。
        if (-not $isNotWriteTask -and $script:missNudge -lt 2 -and
            -not ($TaskText -match '如果(某个|这个|该)?文件?不存在|不存在就|没有就|跳过它|文件太大')) {
            $named = @($wantFiles)
            if ($named.Count -eq 0) {
                $named = @(Get-NamedFiles $TaskText)
            }
            $missingFiles = @()
            $misplaced = @()
            $misPairs = @()
            foreach ($nf in $named) {
                # 输入文件不查：任务里是「读 data/orders.jsonl」「从 a.txt 里…」这种，
                # 它是素材，不是要交付的产物；查它只会逼模型去造一个假的输入文件。
                $pos = $TaskText.IndexOf(($nf -replace '\\', '/'))
                if ($pos -lt 0) { $pos = $TaskText.IndexOf($nf) }
                $lead = ''
                if ($pos -gt 0) { $lead = $TaskText.Substring([Math]::Max(0, $pos - 14), [Math]::Min(14, $pos)) }
                if ($lead -match '读|从|打开|看看|分析|根据|参照') { continue }

                $rel = ([string]$nf) -replace '/', '\'
                $full = Join-Path $Workspace $rel
                if (Test-Path -LiteralPath $full -PathType Leaf) { continue }
                # 同名文件写到了别的目录 —— 全工作区按文件名找一遍，好给出可执行的纠正
                $leaf = Split-Path $rel -Leaf
                $hit = $null
                try {
                    $hit = Get-ChildItem -LiteralPath $Workspace -Recurse -File -Filter $leaf -ErrorAction SilentlyContinue |
                           Select-Object -First 1
                } catch { }
                if ($hit) {
                    $shown = $hit.FullName
                    if ($shown.Length -gt $Workspace.Length) { $shown = $shown.Substring($Workspace.Length).TrimStart('\') }
                    $misplaced += ($nf + '（实际在 ' + $shown + '）')
                    $misPairs += @{ want = $rel; from = $hit.FullName }
                } else {
                    $missingFiles += $nf
                }
            }
            # 两次打回还不动手 → 框架替它挪。任务要的就是「根目录的 paid.jsonl」，
            # 内容已经写对了，只是位置错；替它挪过去等于把半成品收尾，不算改它的答案。
            if ($misPairs.Count -gt 0 -and $script:missNudge -ge 1) {
                foreach ($mp in $misPairs) {
                    $to = Join-Path $Workspace $mp.want
                    $toDir = Split-Path $to -Parent
                    try {
                        if ($toDir -and -not (Test-Path -LiteralPath $toDir)) { New-Item -ItemType Directory -Force -Path $toDir | Out-Null }
                        Move-Item -LiteralPath $mp.from -Destination $to -Force
                        Write-Log ('  [自动挪位] ' + $mp.from + ' → ' + $mp.want)
                    } catch { Write-Log ('  [自动挪位失败] ' + $_.Exception.Message) }
                }
                $misplaced = @()
            }
            if ($missingFiles.Count -gt 0 -or $misplaced.Count -gt 0) {
                $script:missNudge = [int]$script:missNudge + 1
                $bits = @()
                if ($missingFiles.Count -gt 0) { $bits += ('还不存在：' + ($missingFiles -join '、')) }
                if ($misplaced.Count -gt 0) { $bits += ('位置不对：' + ($misplaced -join '、')) }
                Write-Log ('  [文件核对] ' + ($bits -join '；'))
                $snap2 = Get-WsSnapshot
                $history += @{ role = 'user'; content = (
                    '【文件核对】任务点名的文件还有问题 —— ' + ($bits -join '；') + '。' +
                    '磁盘上现在实际只有：' + $snap2 + '。' +
                    '位置不对的，**直接用 move_path 挪过去**：path 填它现在的位置（如 data\paid.jsonl），' +
                    'command 填任务要的路径（如 paid.jsonl）。别重写内容、别建新目录、别再用 write_file 写一遍。' +
                    '还不存在的，按任务说的路径真的做出来（路径逐字照抄，别自己加 data\ 前缀）。' +
                    '如果这个东西本来就该由某个脚本生成，就把那个脚本跑起来。做完再 finish。') }
                & $showFinishInterim $answer $false '上一条 finish 未采用：任务点名的文件还不存在或位置不对' '' $true
                continue
            }
        }

        # ---- 收尾前查：用 find /c 数出来的行数，和文件真实行数对得上吗 ----
        # find /c 只按 CRLF 分行：纯 LF 换行的文件（git 写出来的、脚本用
        # Set-Content 生成的）会被数成「1 行」。实测「数一下 data/inv.txt 有多少行」
        # 明明有 5 行，find 报 1，模型照抄就成了错答案。
        # 这里在收尾时按真实换行重算一遍，对不上就打回让它自己复核，
        # 不直接把数字塞给它 —— 它得自己跑一次 read_file 才算数。
        if ($script:countNudge -lt 1) {
            $fc = @($state.steps | Where-Object {
                [string]$_.tool -eq 'run_cmd' -and [string]$_.arg -match '(?i)find(\.exe)?\s'
            }) | Select-Object -Last 1
            if ($fc) {
                $fm = [regex]::Match([string]$fc.arg, '([\w\-\.\\/]+\.(txt|csv|jsonl|json|md|log))')
                if ($fm.Success) {
                    $frel = $fm.Value -replace '/', '\'
                    $fpath = Join-Path $Workspace $frel
                    if (Test-Path -LiteralPath $fpath -PathType Leaf) {
                        $realCount = 0
                        try {
                            $lines = [IO.File]::ReadAllLines($fpath)
                            $realCount = @($lines).Count
                            while ($realCount -gt 0 -and [string]$lines[$realCount - 1] -eq '') { $realCount-- }
                        } catch { }
                        if ($realCount -gt 0) {
                            $saidNums = @([regex]::Matches($answer, '\d+') | ForEach-Object { [int]$_.Value })
                            if ($saidNums.Count -gt 0 -and -not ($saidNums -contains $realCount)) {
                                $script:countNudge = 1
                                Write-Log ("  [行数不对] find /c 给出 " + ($saidNums -join ',') +
                                           "，$frel 真实 $realCount 行，打回复核")
                                $history += @{ role = 'user'; content = (
                                    "你用 find /c 数的是 $frel，那个命令只按 CRLF 分行，" +
                                    "纯 LF 的文件会被数成 1 行。这个文件真实的换行数是 $realCount。" +
                                    "先用 read_file 打开 $frel 自己看一眼确认，再按真实数字 finish。") }
                                & $showFinishInterim $answer $false "上一条 finish 未采用：文件真实行数是 $realCount，和答复里的数字对不上" '' $true
                                continue
                            }
                        }
                    }
                }
            }
        }

        # ---- 收尾前查：项目型任务是不是只做了半成品 ----
        # 真实用户给的是方向，不会列出所有文件。小模型很容易写出一个脚本、
        # 顺手运行一下，但没有 README、没有落盘、没有失败提示就 finish。
        # 这里只对“没有明确文件清单”的项目型任务做静态验收；固定文件名的题
        # （mini/main.ps1/calc.ps1 等）不走这条，避免要求它额外造文件。
        if ($looksProject -and $script:projectNudge -lt 2) {
            $audit = Test-ProjectDeliverable -Root $Workspace -State $state -Answer $answer
            if (-not $audit.Ok) {
                $script:projectNudge = [int]$script:projectNudge + 1
                Write-Log ("  [项目验收] 缺：" + ($audit.Missing -join '；'))
                $history += @{ role = 'user'; content = (
                    "【项目验收】这已经是一个项目型任务，但现在还缺：" +
                    ($audit.Missing -join '；') + "。" +
                    "不要改 answer 蒙混，去把缺的东西补齐：入口能跑的 .ps1、README/用法、数据保存、失败提示。" +
                    "如果脚本需要参数，用 run_ps1 带上真实参数跑一次（例如 command=`"add 今天开会`"），" +
                    "不要只 write_script 空跑。补齐后再实际跑一次，最后 finish 时用一两句话告诉用户怎么用。" ) }
                & $showFinishInterim $answer $false ('上一条 finish 未采用：项目验收还缺 ' + ($audit.Missing -join '；')) '' $true
                continue
            }
        }

        # ---- 收尾前查：要「归类/整理」的任务有没有真动文件 ----
        #
        # 实测场景：用户让「把文件按类型归类」。上一轮建好了 5 个空目录但没挪文件；
        # 这一轮模型 list_dir 看到目录已存在，直接 finish：
        #   「目录已存在，无需新建」—— 把"确认目录存在"当成了任务完成，
        #   14 个文件还散在根目录里，一个都没动。
        #
        # 判据：任务含 归类/整理/分类/移动/归档，但整趟没有一次 move_path / copy_path，
        # 而且它用的工具只有"查看类"（list_dir/read_file/find_files）——
        # 说明它只是看了看就说完了。打回去让它真的动手。
        $isOrganizeTask = ($TaskText -match '归类|整理|分类|移动|挪|归档|分门别类|按扩展名|按类型|分到.{0,6}(子目录|目录)|子目录')
        # 必须是真挪了东西：旧判据把 run_cmd 也算「动过」，结果模型只跑了个 mkdir 建空目录
        # 就被当成已完成（02:18 那条 187 个文件一个没动的翻车）。现在只认 move_path/copy_path、
        # 带 -Apply 的技能、run_ps1（归档脚本），或 run_cmd 里真的含 move/ren 的命令。
        $didMove = (@($state.steps | Where-Object {
            $stTool = [string]$_.tool
            $stArg  = [string]$_.arg
            ($stTool -in @('move_path', 'copy_path', 'run_ps1')) -or
            ($stTool -eq 'skill' -and $stArg -match '(?i)-Apply') -or
            ($stTool -eq 'run_cmd' -and $stArg -match '(?i)\b(move|move-item|ren|rename-item|mv|robocopy)\b')
        }).Count -gt 0)
        if ($isOrganizeTask -and -not $didMove -and $script:organizeNudge -lt 2) {
            $script:organizeNudge = [int]$script:organizeNudge + 1
            Write-Log ("  [没归类] 任务是归类/整理，但一趟下来没移动过任何文件，打回重来")
            $history += @{ role = 'user'; content = (
                "这个任务是要把文件**真的挪进对应目录**，不是只确认目录存不存在，也不是建几个空目录就完了。" +
                "你到现在没有真的移动过文件 —— 「目录已存在，无需新建」不等于做完了，文件还在原地。" +
                "有现成技能就直接用（归类用 skill(command=`"sort_by_ext -Path . -Apply`")）；没有就用 move_path 把文件一个个挪进对应目录。" +
                "别贴脚本让用户自己跑，你现在就做完。") }
            & $showFinishInterim $answer $false '上一条 finish 未采用：归类任务还没真的移动文件' '' $true
            continue
        }

        $state.status = 'done'
        $state.answer = $answer
        $state.elapsed = $clock.Elapsed.TotalSeconds
        $state.summary = if ($answer) { $answer } else { Get-Summary -Steps $state.steps -Status 'done' -TaskText $TaskText }
        $state.steps += @{ n = $step; think = $think; tool = 'finish'; arg = ''; ok = $true; final = $true
                           note = $answer; raw = $res.raw_calls; obs = ''; sec = $res.seconds }
        Write-State $state
        Write-Log ("  [{0}] {1} -> finish" -f $step, $think)
        Write-Log ("  完成：$answer")
        Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
        $finished = $true
        break
    }

    # ---------- note（对用户说话，不等回答）----------
    #
    # 和 say 的区别：say 是问问题、阻塞等 60 秒；note 是播报进度、说完就继续。
    # 这里把这句话写进 session.jsonl，面板每轮读它 —— 用户就能边做边看到进度，
    # 而不是等任务全干完才蹦出一段总结。
    if ($toolName -eq 'note') {
        $msg = [string]$act.message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = [string]$act.content }
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = [string]$act.text }
        $msg = Format-NoteText ($msg.Trim())
        if ($msg.Length -lt 2) {
            $obs = '（没写要说什么。把要对用户讲的进度写进 content）'
        } else {
            if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) + '…' }
            try { Add-SessionTurn -Role 'assistant' -Content $msg -Ok $true -Kind 'say' } catch { }
            $state.steps += @{ n = $step; think = $think; tool = 'note'; arg = ''; ok = $true
                               note = $msg; raw = $res.raw_calls; obs = ''; sec = $res.seconds; tok = $res.tokens }
            $state.phase = $msg
            Write-State $state
            Write-Log ("  [{0}] note：{1}" -f $step, $msg)
            $obs = ("已告诉用户：「" + $msg + "」`n接着做下一步，别停在这儿。")
        }
        $history += (Format-ToolCallMessage -Act $act -CallId $callId)
        $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
        continue
    }

    # ---------- say（问用户，等回答，最多 60 秒）----------
    if ($toolName -eq 'say' -and -not $script:AllowAsk) {
        # 自主模式没有人在场，问了也只会白等 60 秒然后超时。
        # 直接回一句"这条路走不通"，让它自己拿主意。
        # 不能静默忽略：模型会以为问了、在等答案，然后一直不动。
        $obs = ('自主模式下不能问人（没有人在看着）。' +
                '自己挑一个最合理的做法往下做，在最后的 answer 里说明选了哪个、为什么。' +
                '实在做不下去就用 finish 说清楚卡在哪。')
        $state.steps += @{ n = $step; think = $think; tool = 'say'; arg = ''; ok = $false
                           note = '自主模式禁止提问'; raw = $res.raw_calls; obs = $obs; sec = $res.seconds; tok = $res.tokens }
        Write-State $state
        Write-Log ("  [禁止提问] 自主模式下拒绝了 say")
        $history += (Format-ToolCallMessage -Act $act -CallId $callId)
        $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
        continue
    }
    if ($toolName -eq 'say') {
        $what = Format-NoteText ([string]$act.message)
        if (-not $what) { $what = [string]$res.content }
        if ([string]::IsNullOrWhiteSpace($what)) { $what = '（模型没写问题，你想怎么办？）' }

        # 同一个问题问两遍就没意义了。
        # 实测的乱象：问「处理哪个目录」→ 用户答 data → 又问「要干什么」→
        # 用户答统计 → 又回到「处理哪个目录」，用户一脸问号。
        # 这里检查最近问过的问题，重复的直接拦掉，把已知信息还给模型。
        if (-not $script:AskedQuestions) { $script:AskedQuestions = @() }
        if (@($script:AskedQuestions) -contains $what.Trim()) {
            $known = (@($script:AskedQuestions) -join '；')
            $obs = ('这个问题你已经问过了（' + $known + '）。用户也已经回答过了。' +
                    '请直接根据已知信息往下做；实在还缺东西，就换个角度问一个没问过的点。')
            $state.steps += @{ n = $step; think = $think; tool = 'say'; arg = '' ; ok = $false
                               note = '重复提问，已拦'; raw = $res.raw_calls; obs = $obs; sec = $res.seconds; tok = $res.tokens }
            Write-State $state
            Write-Log ("  [重复提问] 拦掉：" + $what)
            $history += (Format-ToolCallMessage -Act $act -CallId $callId)
            $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
            continue
        }
        $script:AskedQuestions = @($script:AskedQuestions) + @($what.Trim())

        $askId = 'q' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $askFile = Join-Path $AgentDir 'ask.json'
        $ansFile = Join-Path $AgentDir 'answer.json'
        # 3 分钟。原来是 60 秒 —— 模型首字在 CPU 上都要等 70 秒，
        # 人在键盘前看到问题、想一下、打几个字，一分钟根本不够。
        # 超时就结束整个回合，用户再打的字就变成「新任务」，
        # 模型完全不知道前面问过什么 —— 于是就出现「问了目录又问干什么」。
        $waitSec = 180

        if (Test-Path -LiteralPath $ansFile) { Remove-Item $ansFile -Force -ErrorAction SilentlyContinue }

        $askObj = [ordered]@{
            id       = $askId
            question = $what
            ts       = (Get-Date -Format 'HH:mm:ss')
            deadline = (Get-Date).AddSeconds($waitSec).ToString('HH:mm:ss')
            seconds  = $waitSec
        }
        try {
            $askTmp = $askFile + '.tmp'
            [IO.File]::WriteAllText($askTmp, (($askObj | ConvertTo-Json -Compress)), (New-Object Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $askTmp -Destination $askFile -Force
        } catch { }

        $state.status = 'waiting'
        $state.answer = $what
        $state.phase  = '等你回答'
        $state.elapsed = $clock.Elapsed.TotalSeconds
        $state.summary = '需要你回答：' + $what
        $state.steps += @{ n = $step; think = $think; tool = 'say'; arg = ''; ok = $true
                           note = $what; raw = $res.raw_calls; obs = ''; sec = $res.seconds }
        Write-State $state
        Write-Log ("  [{0}] -> say：{1}（等 {2} 秒）" -f $step, $what, $waitSec)

        $userAnswer = $null
        $deadline = (Get-Date).AddSeconds($waitSec)
        $lastTick = -1
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 400

            $remain = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
            if ($remain -ne $lastTick) {
                $lastTick = $remain
                $state.phase = "等你回答（还剩 $remain 秒）"
                $state.elapsed = $clock.Elapsed.TotalSeconds
                Write-State $state
            }

            if (Test-Path (Join-Path $AgentDir 'stop.flag')) { break }

            if (Test-Path -LiteralPath $ansFile) {
                try {
                    $ans = Get-Content $ansFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($ans.id -eq $askId -and -not [string]::IsNullOrWhiteSpace([string]$ans.answer)) {
                        $userAnswer = [string]$ans.answer
                        break
                    }
                } catch { }
            }
        }

        if (Test-Path -LiteralPath $askFile) { Remove-Item $askFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $ansFile) { Remove-Item $ansFile -Force -ErrorAction SilentlyContinue }

        if (-not $userAnswer) {
            # 原来是「问不到就整轮结束」：状态标 timeout、后面该做的全丢。
            # 没人在电脑前时（训练、自主跑、半夜挂机）几乎每题都栽在这一刀，
            # 而且 answer 里连「我不做」都没写，等于白问一场。
            # 现在改成「问不到就自己拍板」：把这次没回答当成一条工具观察喂回去，
            # 明确禁止再问同一个问题，让它按最保守的做法继续，或者如实收尾。
            Write-Log ("  等回答超时（{0} 秒），用户不在；转成自己拍板继续" -f $waitSec)
            $state.status = 'running'
            $state.phase  = '继续（没等到回答）'
            $state.answer = ''
            $state.summary = ''
            $state.elapsed = $clock.Elapsed.TotalSeconds
            Write-State $state
            $noAns = ("（用户 " + $waitSec + " 秒内没有回答，可能不在电脑前。）" +
                      "不要再问同一个问题，也不要再 say 等回答。" +
                      "这个问题如果只是「确认一下」，就按最稳妥、最保守的做法自己决定并继续；" +
                      "如果确实做不下去（缺参数、缺权限、风险太大），就直接 finish，把卡在哪、要什么写清楚。")
            $history += (Format-ToolCallMessage -Act $act -CallId $callId)
            $history += @{ role = 'tool'; tool_call_id = $callId; content = $noAns }
            continue
        }

        Write-Log ("  用户回答：" + $userAnswer)
        $state.status = 'running'
        $state.phase  = '继续'
        $state.answer = ''
        $state.summary = ''
        $state.elapsed = $clock.Elapsed.TotalSeconds
        $state.steps += @{ n = ($step + 1); think = ''; tool = 'answer'; arg = ''; ok = $true
                           note = $userAnswer; raw = ''; obs = ''; sec = 0 }
        Write-State $state

        $tcMsg = Format-ToolCallMessage -Act $act -CallId $callId
        $history += $tcMsg
        $history += @{ role = 'tool'; tool_call_id = $callId; content = ("用户回答：" + $userAnswer + "`n`n（用户已经回答了。根据这个回答继续做，别再问同样的问题。）") }
        # ---- 把「问题 + 回答」记进会话 ----
        # 这是「问了目录又问干什么」的根子：
        # 问题写在 assistant 的 tool_call 里，回答写在 tool 消息里，
        # 两者都只活在本次 history 中，任务一结束（或被超时收掉）就没了。
        # 下一轮用户再答一句，模型看到的只有孤立的一句话。
        # 记进 session.jsonl 之后，Get-SessionHistory 能把它们带进下一轮，
        # 模型就知道「我已经问过目录，用户答的是 data」。
        try {
            Add-SessionTurn -Role 'assistant' -Content ('（我问：' + $what + '）') -Ok $true
            Add-SessionTurn -Role 'user' -Content ('（我答：' + $userAnswer + '）') -Ok $true
        } catch { }
        continue
    }

    # ---------- plan（记清单 + 量化检查）----------
    if ($toolName -eq 'plan') {
        $rawPlan = [string]$act.steps
        $planList = @()
        foreach ($ln in ($rawPlan -split "`r?`n")) {
            $t = $ln.Trim()
            if (-not $t) { continue }
            $t = $t -replace '^\d+[\.\)、]\s*', '' -replace '^[-*·]\s*', ''
            if ($t) { $planList += @{ text = $t; done = $false } }
        }
        $state.plan = $rawPlan
        $planText = Format-PlanList -Steps $planList

        # 计划落盘。分片跑的时候，下一片只能靠这个文件知道「整条任务要做什么」——
        # 让模型在对话里复述计划，几十上百 token 就得一直占着上下文。
        try {
            $md = "# 任务：$TaskText`n`n" + (($planList | ForEach-Object { '- [ ] ' + [string]$_.text }) -join "`n")
            # 面板会读 Plan.md 显示进度，同样写 tmp 再换名
            $planTmp = $script:PlanFile + '.tmp'
            [IO.File]::WriteAllText($planTmp, $md, (New-Object Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $planTmp -Destination $script:PlanFile -Force
        } catch { }

        # ---- 量化检查：步骤是不是太空泛 ----
        # 太空泛的步骤等于没计划（"统计文件数量" 这种，做完也不知道算不算完）。
        # 判断标准：有没有说用什么工具/方法，或者说清产出什么。
        $vague = @()
        $methodWords = 'skill|run_|read_|write_|list_|replace_|make_|delete_|append_|set_|unzip|ps\b|install|findstr|dir |find /c|Get-|Measure-|ConvertTo-|Select-|Group-|Sort-|plan|finish'
        foreach ($pl in $planList) {
            $tx = [string]$pl.text
            $hasMethod = ($tx -match $methodWords)
            $hasOutput = ($tx -match '得到|拿到|输出|生成|写入|改成|返回|确认|检查|验证|存到|放进|列出来|报出|说出')
            if (-not $hasMethod -and -not $hasOutput) {
                $vague += $tx
            }
        }

        $obs = ''
        if ($planList.Count -eq 0) {
            $obs = '清单是空的。先想清楚要做什么，再把步骤列出来（每步写清用什么方法）。'
        } else {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.AppendLine("清单已记下，共 $($planList.Count) 步。")
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('逐条对一下，每步都要「说清怎么做」或者「说清做完产出什么」：')
            $i2 = 0
            foreach ($pl in $planList) {
                $i2++
                $tx = [string]$pl.text
                $ok = -not ($vague -contains $tx)
                [void]$sb.AppendLine(("  {0}. {1}  {2}" -f $i2, $tx, $(if ($ok) { '✓' } else { '← 太空泛' })))
            }
            if ($vague.Count -gt 0) {
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine("有 $($vague.Count) 步太空泛，做起来容易跑偏。")
                [void]$sb.AppendLine('举例：')
                [void]$sb.AppendLine('  差：统计文件数量')
                [void]$sb.AppendLine('  好：用 skill count_ext -Path data 统计，得到每种类型的个数')
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('不用重新列清单，直接按下面的补充开始做：')
                [void]$sb.AppendLine('每步执行前先想一下「这一步做完，我能拿出什么」。')
            } else {
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('每步都有具体方法，很好。开始做第一步。')
            }
            $obs = "清单已记下，共 $($planList.Count) 步。" + $(if ($vague.Count -gt 0) { "（$($vague.Count) 步要再具体点）" } else { '' }) + ' 现在开始做第一步。'
            $planText = $sb.ToString()
        }

        $state.steps += @{ n = $step; think = $think; tool = 'plan'; arg = "$($planList.Count) 步"; ok = $true
                           note = $obs; raw = $res.raw_calls; obs = $obs; sec = $res.seconds }
        Write-State $state
        Write-Log ("  [{0}] {1} -> plan" -f $step, $think)
        foreach ($pl in $planList) { Write-Log ("      · " + $pl.text) }
        if ($vague.Count -gt 0) { Write-Log ("      ⚠ 有 $($vague.Count) 步太空泛") }

        $tcMsg = Format-ToolCallMessage -Act $act -CallId $callId
        $history += $tcMsg
        $history += @{ role = 'tool'; tool_call_id = $callId; content = $planText }
        continue
    }

    # ---------- rethink ----------
    if ($toolName -eq 'rethink') {
        $why = [string]$act.reason
        if (-not $why) { $why = '重新审视这个任务' }
        $obs = "好，从头想一遍：$why"
        $state.steps += @{ n = $step; think = $think; tool = 'rethink'; arg = ''; ok = $true
                           note = $obs; raw = $res.raw_calls; obs = $obs; sec = $res.seconds }
        Write-State $state
        Write-Log ("  [{0}] {1} -> rethink" -f $step, $think)
        $tcMsg = Format-ToolCallMessage -Act $act -CallId $callId
        $history += $tcMsg
        $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
        continue
    }

    # ---- 同一个文件别挪第二次 ----
    #
    # 实测「按类型归类」：calc.ps1 被挪了 3 次
    # （scripts\calc.ps1 → 脚本\calc.ps1 → 脚本\calc.ps1），
    # hello.txt 挪了 3 次去了 3 个不同目录。根因是历史被裁到只剩 3 步，
    # 它看不到自己刚挪过什么（历史窗口已加宽，这里再兜一道）。
    # 一个源文件只该挪一次；要挪第二次说明它在乱试，直接说清楚。
    if ($toolName -eq 'move_path' -and $path) {
        $srcKey = ([string]$path) -replace '/', '\'
        $already = $null
        foreach ($dm in @($state.steps | Where-Object { [string]$_.tool -eq 'move_path' })) {
            $a = ([string]$dm.arg) -replace '/', '\'
            if ($a -eq $srcKey -or $a.StartsWith($srcKey + ' ')) { $already = [string]$dm.note }
        }
        if ($already) {
            $obs = ("这个文件已经挪过了（" + $already + "）。别再挪它，接着处理下一个文件；" +
                    "全部处理完就 finish。")
            $state.steps += @{ n = $step; think = $think; tool = 'move_path'; arg = $srcKey
                               ok = $false; note = '重复挪，已跳过'; raw = $res.raw_calls; obs = $obs
                               sec = $res.seconds; tok = $res.tokens; fp2 = '' }
            Write-State $state
            Write-Log ("  [重复挪] " + $srcKey + " 已经挪过，跳过")
            $history += (Format-ToolCallMessage -Act $act -CallId $callId)
            $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
            continue
        }
    }

    # ---------- 其余工具：交给 tools.ps1 ----------
    $obs = ''
    $ok = $true

    # ---- 删除前必须用户点头 ----
    # 用户要求：删什么都问。这是硬规矩，不靠模型自觉。
    # 在这里拦比在 tools.ps1 里拦好 —— 这里能拿到面板的确认机制，
    # 而且被拒绝时还能干净地回一句给模型，让它知道这事没成。
    if ($toolName -eq 'delete_path') {
        $delTarget = [string]$act.path
        $approved = Confirm-Delete -Target $delTarget -State $state -StepNum $step
        if (-not $approved) {
            $obs = "用户没有批准删除 $delTarget。这个文件保持原样。" +
                   "别换个说法再删一次，也别用 run_cmd del / Remove-Item 绕过。"
            $state.steps += @{ n = $step; think = $think; tool = 'delete_path'; arg = $delTarget
                               ok = $false; note = '用户拒绝删除'; raw = $res.raw_calls; obs = $obs; sec = $res.seconds }
            Write-State $state
            Write-Log ("  [删除被拒] $delTarget")
            $history += (Format-ToolCallMessage -Act $act -CallId $callId)
            $history += @{ role = 'tool'; tool_call_id = $callId; content = $obs }
            continue
        }
    }

    # phase 用人话：让面板上的「执行 write_file」变成「编辑文件」等用户看得懂的词
    $phaseName = switch ($toolName) {
        'write_file' { '编辑文件' }
        'multi_edit' { '改文件' }
        'read_file'  { '读取文件' }
        'list_dir'   { '查看目录' }
        'make_dir'   { '创建目录' }
        'run_cmd'    { '跑命令' }
        'think'      { '思考' }
        'finish'     { '收尾' }
        'plan'       { '列计划' }
        default      { "执行 $toolName" }
    }
    $state.phase = $phaseName
    Write-State $state

    # ---- diff 快照：只有「会改文件」的工具才读一次改前内容 ----
    # 面板要把这次改动画成「删的标红、加的标绿」，
    # 所以必须在调用前留一份原文；读不到（新文件/二进制/太大）就跳过 diff。
    $diffSnap = $null
    $diffPath = ''
    if ($toolName -in @('write_file', 'write_script', 'append_file', 'set_line', 'replace_in_file', 'multi_edit', 'file_editor')) {
        $diffPath = [string]$act.path
        if ($toolName -eq 'file_editor') {
            # file_editor 走 paths/单个 path；只对真正写入类 action 做 diff
            $feAct = [string]$act.action
            if ($feAct -notin @('write', 'replace', 'append', 'insert')) { $diffPath = '' }
            elseif (-not $diffPath -and $act.paths) { $diffPath = @($act.paths)[0] }
        }
        if ($diffPath) { $diffSnap = Get-PanelFileText $diffPath }
    }

    try {
        $obs = [string](Invoke-AiTool -Action $act)
        if (-not $obs) { $obs = '（没有输出）' }
        # Invoke-AiTool 把异常包成「错误：…」字符串返回；以前这里只看有没有抛异常，
        # 结果写文件失败也被记成 ok=true：面板播报「写好了 xxx」、状态标成功、
        # 还会触发「第 3 次写之后强制试跑」这种在坏路径上继续撞墙的逻辑。
        if ($obs -match '^\s*错误：') { $ok = $false }
        # write_file 遇到挡路同名文件会自动改写路径，把实际路径同步回来，
        # 后续播报、强制试跑、轮次记录才不会再拿着旧路径打转。
        if ($ok -and $act.path -and ([string]$act.path -ne [string]$path)) { $path = [string]$act.path }
    } catch {
        $ok = $false
        $obs = Format-ToolError -Tool $toolName -Arg ([string]$act.path) -Message $_.Exception.Message
    }

    # ---- 改动后算 diff，挂到这一步上 ----
    $stepDiff = $null
    if ($ok -and $diffPath) {
        try {
            $afterSnap = Get-PanelFileText $diffPath
            if ($null -ne $afterSnap) {
                if ($null -eq $diffSnap) { $diffSnap = '' }   # 新文件：整段算新增
                $d = Get-LineDiffForPanel -Before $diffSnap -After $afterSnap
                if ($d.add -gt 0 -or $d.del -gt 0) {
                    $stepDiff = @{ path = $diffPath; add = [int]$d.add; del = [int]$d.del
                                   lines = @($d.lines); truncated = [bool]$d.truncated }
                }
            }
        } catch { }
    }

    $stepArg = $path
    if ($toolName -eq 'run_cmd' -or $toolName -eq 'syshelp' -or $toolName -eq 'win_doc') { $stepArg = [string]$act.command }
    if (-not $stepArg) { $stepArg = [string]$act.command }
    # move_path / copy_path 显示成「源 → 目标」。
    # 以前只显示 path，日志里全是「move_path calc.ps1」，
    # 看不出它要挪到哪儿 —— 排查时误以为是参数没传。
    if ($toolName -in @('move_path', 'copy_path') -and $act.command) {
        $stepArg = $path + ' → ' + [string]$act.command
    }

    $state.steps += @{ n = $step; think = $think; tool = $toolName; arg = $stepArg; ok = $ok
                       note = (($obs -split "`n")[0]); raw = $res.raw_calls; obs = $obs; sec = $res.seconds; tok = $res.tokens
                       fp2 = [string]$act.command; diff = $stepDiff }

    if ($ok -and $planList.Count -gt 0) { $planList = Set-PlanStepDone -Plan $planList }

    # 进度落盘：做成一步就追加一行。
    # 下一片 / 断点续跑时只带最近几行，就知道前面做到哪儿了 ——
    # 比让模型自己回忆「我上一步干了什么」可靠得多。
    if ($ok -and $script:ReasoningLevel -ge 3) {
        try {
            $one = ((([string]$obs -split "`n")[0]) -replace '\s+', ' ').Trim()
            if ($one.Length -gt 110) { $one = $one.Substring(0, 110) + '…' }
            $line = '- 第' + $step + '步 ' + $toolName + '：' + $one
            Add-Content -LiteralPath $script:ProgressFile -Value $line -Encoding UTF8
        } catch { }
    }

    $state.elapsed = $clock.Elapsed.TotalSeconds
    Write-State $state
    Write-Log ("  [{0}] {1} -> {2} {3}  ({4} tok / {5:N1}s)" -f $step, $think, $toolName, $stepArg, $res.tokens, $res.seconds)
    Write-Log ("      观察：$obs`n")

    # ---- 做成了事就自动播报一句 ----
    #
    # 模型不会主动调 note（手里工具一多就忘了），只靠它 think 也播不了几条。
    # 那就在「真的动了一个文件」时替它说一句 —— 用户至少能看见东西在动。
    # 只在有实际产出的工具上播，读目录/查文件这种不出声。
    if ($ok -and $toolName -in @('move_path', 'copy_path', 'write_file', 'append_file',
                                 'write_script', 'make_dir', 'delete_path', 'zip_dir', 'unzip')) {
        $bcLine = ''
        if ($toolName -in @('move_path', 'copy_path') -and $act.command) {
            $bcLine = (Get-RelDisplay ([string]$act.path)) + ' → ' + [string]$act.command
        } elseif ($toolName -eq 'make_dir') {
            $bcLine = '建好了 ' + [string]$act.path
        } elseif ($toolName -eq 'write_file' -or $toolName -eq 'write_script') {
            $bcLine = '写好了 ' + [string]$act.path
        } elseif ($toolName -eq 'append_file') {
            $bcLine = '追加到 ' + [string]$act.path
        } elseif ($toolName -eq 'delete_path') {
            $bcLine = '删掉了 ' + [string]$act.path
        }
        if ($bcLine) {
            Add-SessionNote -Text $bcLine -Kind 'say'
        }
    }

    # ---- 单步任务直接收尾，不再为 finish 烧一次生成 ----
    #
    # SimpleTask（≤40 字、无多步连接词）在提示词层已经不要求 plan 了，
    # 但模型做完工具后还是会规规矩矩再生成一次 finish 调用 ——
    # 那是又一次完整生成，一步 8~10 秒，占这种任务总耗时的一半。
    # 而写文件/建目录/删文件这类动作，结果框架自己就知道
    # （$obs 第一行就是「已写入 xxx 6 字节」这种确定性结论），
    # 没必要再让模型复述一遍。
    #
    # 只认 4 个结果完全确定的工具。run_cmd / write_script 不在此列 ——
    # 它们的输出要模型看一眼才能下结论，代收尾会把没验证的东西说成做完。
    if ($Mode -eq 'work' -and $script:SimpleTask -and $ok -and $planList.Count -eq 0 -and
        $toolName -in @('write_file', 'append_file', 'make_dir', 'delete_path')) {
        # 防提前收尾：代收尾的前提是「这个动作做完 = 任务做完」。
        # 实测会翻车的场景：「在 test 目录里写个 a.txt」——先 make_dir 再 write_file，
        # 如果 make_dir 就代收尾，文件根本还没写。所以：
        #   ① 任务提到 ≥2 个不同文件名 → 不代收尾（多半是多步活）
        #   ② 工具是 make_dir 且任务里点了具体文件名 → 不代收尾（后面还有文件要写）
        $fileMentions = @([regex]::Matches($TaskText, '[\w\-\.]+\.(txt|csv|jsonl|json|md|ps1|bat|log)') |
                          ForEach-Object { $_.Value } | Select-Object -Unique)
        $canAutoFinish = $true
        if ($fileMentions.Count -ge 2) { $canAutoFinish = $false }
        if ($toolName -eq 'make_dir' -and $fileMentions.Count -ge 1) { $canAutoFinish = $false }
        if ($canAutoFinish) {
        # 回答用上面播报的那句（「写好了 xxx」），干净；
        # obs 第一行有时会把模型的 think 带进来，不直接用。
        $answer = ''
        if ($bcLine) { $answer = [string]$bcLine }
        if (-not $answer) { $answer = (($obs -split "`n")[0]).Trim() }
        if ($answer.Length -gt 200) { $answer = $answer.Substring(0, 200) + '…' }
        $state.status = 'done'
        $state.answer = $answer
        $state.elapsed = $clock.Elapsed.TotalSeconds
        $state.summary = $answer
        $state.steps += @{ n = $step; think = $think; tool = 'finish'; arg = ''; ok = $true; final = $true
                           note = $answer; raw = ''; obs = '（框架代收尾：单步任务工具已成功，跳过 finish 生成）'; sec = 0 }
        Write-State $state
        Write-Log ('  [代收尾] 单步任务 ' + $toolName + ' 已成功，跳过 finish 生成：' + $answer)
        Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
        $finished = $true
        break
        }
    }

    # ---- 同一个文件别挪两次 ----
    #
    # 实测「按类型归类」：calc.ps1 被挪了 3 次（scripts\calc.ps1 → 脚本\calc.ps1 → 脚本\calc.ps1），
    # hello.txt 挪了 3 次去了 3 个不同目录。原因是历史被裁到只剩 3 步，
    # 它看不到自己刚才挪过什么。
    # 历史窗口已经加宽了，但这条也硬拦一下：一个源文件只应该被挪一次。
    # 挪第二次说明它在乱试，直接告诉它「这个已经挪过了，换下一个」。
    if ($ok -and $toolName -eq 'move_path' -and $act.path) {
        $srcKey = ([string]$act.path) -replace '/', '\'
        $prevMoves = @($state.steps | Where-Object {
            [string]$_.tool -eq 'move_path' -and ([string]$_.arg -replace '/', '\') -like ($srcKey + '*')
        })
        # 当前这一步已经在 steps 里了，所以 >1 才算挪过第二次
        if ($prevMoves.Count -gt 1) {
            Write-Log ("  [重复挪] " + $srcKey + " 已经被挪过 " + ($prevMoves.Count - 1) + " 次")
        }
    }

    # ---- 连续出错：逼它停下来分析，别原样重试 ----
    #
    # 4B 出错后的默认反应是"再试一次"，而且试的是同一个调用。
    # 实测归类任务里 move_path 撞「目标已存在」后，它连着改了 4 个目标名，
    # 一次都没回头看错误说的是什么。
    #
    # 所以连续 2 步失败就打回去，要求它先写清三件事：
    # 错在哪、为什么错、下一步具体怎么做（和刚才不一样的做法）。
    if (-not $ok) {
        $failRun = @($state.steps | Select-Object -Last 4 | Where-Object { [string]$_.ok -eq 'False' })
        if ($failRun.Count -ge 2 -and $script:errThinkNudge -lt 3) {
            $script:errThinkNudge = [int]$script:errThinkNudge + 1
            Write-Log ("  [连续出错] 已经连错 " + $failRun.Count + " 次，要求先分析再动手")
            $recentErr = (($failRun | ForEach-Object { "- " + [string]$_.tool + " " + [string]$_.note }) -join "`n")
            $history += @{ role = 'user'; content = (
                "你已经连着出错 " + $failRun.Count + " 次了，别再原样重试。" + "`n" +
                "先停下来想清楚三件事，写在下一步的思考里（think / .//think 都可以）：" + "`n" +
                "1. 错在哪？看上面的错误消息，具体是哪一句。" + "`n" +
                "2. 为什么会错？是我的参数写错了、目标选错了、还是这个工具根本不适合干这件事？" + "`n" +
                "3. 下一步具体怎么做？要和刚才的做法**不一样**。" + "`n`n" +
                "最近几次的失败：" + "`n" + $recentErr + "`n`n" +
                "想不清楚就用 say 问用户，别硬试。") }
            continue
        }
    } else {
        $script:errThinkNudge = 0
    }

    # ---- 防绕圈（按工具名 + 目标 + 关键参数）----
    # 原来的判重是 "工具名|参数"，模型换个参数就绕过去了：
    # list_dir . → list_dir ./ → run_cmd dir → find_files . ，repeatCount 一直是 0，
    # 最后跑到 maxsteps 才停（实测「列出当前目录有哪些文件」跑了 311 秒）。
    # 按「工具名 + 目标路径」判重，不是只看工具名。
    #
    # 但只看路径又会误伤：实测「按类型归类」时模型连续调
    #   find_files . command="*.txt" / "*.ps1" / "*.json"
    # 三次 arg 都是 "."，被当成绕圈强制收尾 —— 其实每次拿到的是不同类型，
    # 全是有用的新信息。所以把 command 也算进指纹里。
    # ---- 第二重：同一批写操作反复砸同一个文件 ----
    #
    # 实测「写计算器跑 12+3」：模型 write_script 写 2 次（每次内容略不同，
    # 指纹对不上），又换成 write_file 写 2 次 —— 换了工具名，$repeatCount 清零重来。
    # 4 次全是同一份 74 字符的错脚本，白白烧掉一半步数。
    #
    # 这里按「写类工具 + 同一路径」单独计一次数，不看 command、不区分是
    # write_script 还是 write_file —— 反正都是在反复覆盖同一个文件。
    $writeTools = @('write_file', 'write_script', 'append_file', 'replace_in_file', 'multi_edit', 'set_line')
    if ($toolName -in $writeTools -and $stepArg) {
        $prevWrites = @($state.steps | Select-Object -Last 8 | Where-Object {
            ([string]$_.tool -in $writeTools) -and ([string]$_.arg -eq $stepArg)
        })
        $writeCount = $prevWrites.Count
        # 最后一次写脚本如果已经跑通了（write_script 自带执行，ok=true），
        # 就不能再按“改了 4 次”强制收尾——那会把刚修好的版本也判死。
        # 只有最后一次仍然失败，才说明是在同一个坑里绕。
        $lastWriteOk = $false
        if ($state.steps.Count -gt 0) { $lastWriteOk = [bool]$state.steps[$state.steps.Count - 1].ok }
        if ($writeCount -ge 3 -and -not $lastWriteOk) {
            Write-Log ("  [绕圈] $stepArg 已经被写过 " + ($writeCount + 1) + " 次，强制收尾")
            $state.status = 'failed'
            $state.answer = "同一个文件改了 " + ($writeCount + 1) + " 次还是没搞定，先停下。最后一次的输出在上面的步骤里。"
            $state.elapsed = $clock.Elapsed.TotalSeconds
            $state.summary = $state.answer
            Write-State $state
            Write-Closing -State $state -Status 'failed' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        } elseif ($writeCount -ge 2) {
            # 第 3 次写同一个文件：不再只是嘴上提醒。
            # 4B 的典型死法是盲改 —— 它看不到脚本的真实报错，就换个写法再整段重写。
            # 这里直接替它把刚落盘的脚本跑一遍，把输出塞进观察里，逼它对着报错改。
            $ranOk = @($state.steps | Select-Object -Last 8 | Where-Object {
                ([string]$_.tool -eq 'run_ps1') -and ([string]$_.arg -eq $stepArg) -and ([bool]$_.ok)
            }).Count -gt 0
            if (-not $ranOk -and $ok -and $stepArg -match '\.ps1$') {
                try {
                    Write-Log ("  [强制试跑] " + $stepArg + "（第 " + ($writeCount + 1) + " 次写之后）")
                    $forceAct = [pscustomobject]@{ tool = 'run_ps1'; path = $stepArg; command = ''; content = '' }
                    $runOut = [string](Invoke-AiTool -Action $forceAct)
                    if ($runOut.Length -gt 1500) { $runOut = $runOut.Substring(0, 1500) + '…' }
                    $obs = $obs + "`n`n【框架刚替你跑了一遍 $stepArg】`n" + $runOut +
                           "`n上面就是真实报错。照它改那几行（replace_in_file），别再整段重写。"
                } catch {
                    Write-Log ("  [强制试跑失败] " + $_.Exception.Message)
                }
            }
            $history += @{ role = 'user'; content = ("你已经改过 $stepArg " + $writeCount + " 次了。别再整段重写 —— 用 replace_in_file 只改报错那几行；改完立刻 run_ps1 看输出。") }
            Write-Log ("  [绕圈] $stepArg 第 " + ($writeCount + 1) + " 次写，已提醒")
        }
    }

    $stepFp = $stepArg + '|' + [string]$act.command
    # think/say/note 是过程动作，不是“对同一目标重复操作”。
    # 以前把 3 次 think 算成绕圈，模型每做一步就 think，于是刚写完脚本就被强制收尾。
    $metaTools = @('think', 'say', 'note', 'finish', 'plan', 'rethink')
    $sameToolCount = 0
    if ($toolName -notin $metaTools) {
        $recentSame = @($state.steps | Select-Object -Last 6 | Where-Object {
            ([string]$_.tool -eq $toolName) -and (([string]$_.arg + '|' + [string]$_.fp2) -eq $stepFp)
        })
        # steps 里已经包含当前这一步，减掉它才是「之前重复过几次」
        $sameToolCount = [Math]::Max(0, $recentSame.Count - 1)
    }
    if ($sameToolCount -ge 1) {
        $history += @{ role = 'user'; content = "你刚才已经对 $stepArg 用过 $toolName 了，结果就在上面的观察里。**别对同一个目标重复操作**——要改方式就换工具（比如覆盖了想追加，用 append_file），否则直接 finish。" }
        Write-Log ("  [绕圈] " + $toolName + " 对同一个目标第 " + ($sameToolCount + 1) + " 次")
    }
    # 对同一个目标重复 3 次：先要求换方法（自愈），换完还不行才收尾。
    # 直接拿半截观察结果收尾是原来最差的一步 —— 4B 的典型死法是
    # 「同一个 write_file 写三遍还是错」，换一条路（run_cmd 一条命令 / 先读再改）
    # 才有救，硬收尾只会把错答案交出去。
    if ($sameToolCount -ge 2) {
        if (-not $script:HealedOnce) {
            $script:HealedOnce = $true
            $tried = (@($state.steps | Select-Object -Last 4 | ForEach-Object { [string]$_.tool + '(' + [string]$_.arg + ')' }) -join ' → ')
            $history += @{ role = 'user'; content = "你已经在用 $toolName 对同一个目标试了第三次（$tried）。**别再重复同一条路**：换成另一种做法（比如改用 run_cmd 一条命令直接拿结果，或者 read_file 看清楚内容再改），做完直接 finish 给结果；实在做不了就 finish 说明卡在哪一步、为什么做不到。" }
            try {
                Add-Lesson -Task '通用' -Mistake ('对同一目标重复 ' + $toolName + ' ' + $stepArg) `
                    -Fix '换工具或换成一条命令做完，不要重复同一调用；做不了就直接说明卡点' -Source 'self-heal' | Out-Null
            } catch { }
            Write-Log '  [自愈] 同一动作第 3 次，先要求换方法，不直接收尾'
        } else {
            $state.status = 'done'
            $state.answer = Get-StuckAnswer $obs $stepArg
            $state.elapsed = $clock.Elapsed.TotalSeconds
            $state.summary = $state.answer
            Write-State $state
            Write-Log ("  " + $toolName + " 对同一个目标做了 " + ($sameToolCount + 1) + " 次，换方法也没成，收尾")
            Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }
    }

    # ---- list_dir 之后别挨个 read_file：只写在 prompt.md，不在这里硬拦 ----
    # 试过硬拦（检测到 list_dir 后紧跟 read_file 就打回）。
    # 结果模型不读文件了，改用 now {} 和重复 list_dir 来绕 ——
    # 「列目录」耗时从 94 秒涨到 175 秒，越拦越慢。
    # 教训：对 4B 模型，堵一条路它只会换一条，规则放提示词里更有效。
    # 真绕圈由下面的「同一动作重复」和「连续 5 步只读」兜底。

    # ---- 只读工具连着 5 步，也当绕圈 ----
    # 光看目录/读文件不产生新信息，再读下去也是白烧
    $readOnlyTools = @('list_dir', 'read_file', 'read_lines', 'grep_file', 'find_files', 'file_info')
    $lastFive = @($state.steps | Select-Object -Last 5)
    if ($lastFive.Count -ge 5) {
        $allRead = $true
        foreach ($st0 in $lastFive) { if ($readOnlyTools -notcontains [string]$st0.tool) { $allRead = $false; break } }
        if ($allRead) {
            $state.status = 'done'
            $state.answer = Get-StuckAnswer $obs $stepArg
            $state.elapsed = $clock.Elapsed.TotalSeconds
            $state.summary = $state.answer
            Write-State $state
            Write-Log '  连续 5 步只读操作，强制收尾'
            Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }
    }

    # 同一个动作连着做 = 它绕进去了。下一轮强制它 finish，别再耗步数。
    # think 不算：它是每步之间的正常停顿，不是重复动作。
    if ($toolName -in $metaTools) {
        $repeatCount = 0
        $lastToolKey = ''
    } else {
        $toolKey = $toolName + '|' + [string]$call.arguments
        if ($toolKey -eq $lastToolKey) { $repeatCount++ } else { $repeatCount = 0; $lastToolKey = $toolKey }
    }
    if ($repeatCount -ge 1) {
        Write-Log ("  [重复] $toolName 连着做了 $($repeatCount + 1) 次")
        # 不用 tool_choice 硬逼（4B 在 forced 模式下会返回空），改成把话说明白
        $history += @{ role = 'user'; content = "注意：你已经调用 $toolName 拿到结果了，答案就在上面的观察里。现在调 finish 把答案说出来，不要再查一遍。" }

        # 提示了还不收，就用已经拿到的结果替它收尾——再耗下去只是白烧步数
        if ($repeatCount -ge 3) {
            $state.status = 'done'
            $state.answer = Get-StuckAnswer $obs $stepArg
            $state.elapsed = $clock.Elapsed.TotalSeconds
            $state.summary = $state.answer
            Write-State $state
            Write-Log '  同一动作重复 4 次，用已有结果收尾'
            Write-Closing -State $state -Status 'done' -Summary $state.summary -StepCount $step
            $finished = $true
            break
        }
    }

    # 回填历史：标准 function calling 回合
    $tcMsg = Format-ToolCallMessage -Act $act -CallId $callId
    $history += $tcMsg

    # 提示直接塞进 tool 结果末尾。
    # 不要在 assistant(tool_calls) 和 tool 之间插 user 消息——那会打断标准回合结构，
    # 4B 模型会因此迷路、反复调同一个工具。
    $hint = ''
    if ($state.steps.Count -ge 2) {
        $hint = "`n`n（这一步已经做完。如果上面的结果已经能回答任务，现在就调 finish；" +
                "不要再调 $toolName 或别的工具去确认一遍。）"
    }
    if ($script:ThinkHint) { $hint += "`n`n（" + $script:ThinkHint + '）'; $script:ThinkHint = '' }
    # 项目验收已经满足时，明确告诉它“别再改了”。
    # 实测：脚本、README、数据、带参数运行都齐了，模型还会反复重写同一个脚本，
    # 把已经能用的版本越改越差。验收器只答一次，之后直接收尾。
    if ($looksProject -and $toolName -eq 'run_ps1' -and -not $script:projectPassed) {
        $auditNow = Test-ProjectDeliverable -Root $Workspace -State $state -Answer '用法见 README'
        if ($auditNow.Ok) {
            $script:projectPassed = $true
            $hint += "`n`n（项目验收已通过：入口、README、数据保存、带参数运行都齐了。" +
                     "现在直接调 finish，用一两句话告诉用户怎么用；不要再改脚本或重写文件。）"
            Write-Log '  [项目验收] 通过，提示直接 finish'
        }
    }
    $history += @{ role = 'tool'; tool_call_id = $callId; content = ($obs + $hint) }

    # ---- 历史裁剪 ----
    # 旧逻辑有两个毛病：
    #   1) 写死 @($history[0], $history[1]) —— 以为 [1] 一定是任务消息，
    #      但带上会话历史后 [1] 是上一轮的话，任务反而被剪掉了
    #   2) 直接取末尾 12 条，会把 assistant(tool_calls) 和它的 tool 响应拆散，
    #      llama.cpp 收到不成对的消息会直接 400
    # 现在：保住 system + 最初的用户消息（任务），末尾按「整组」裁 ——
    # 一个 assistant 带几个 tool 响应算一组，要么整组留要么整组丢。
    if ($history.Count -gt 18) {
        # 从头找连续的用户消息（system 之后的第一组），这是任务描述，必须留
        $headKeep = @($history[0])
        $hi = 1
        while ($hi -lt $history.Count -and $history[$hi].role -eq 'user') {
            $headKeep += $history[$hi]
            $hi++
        }
        # 从尾部往前凑，凑到 12 条左右就停，但不切断 tool 配对
        $tailKeep = @()
        for ($ti2 = $history.Count - 1; $ti2 -ge $hi; $ti2--) {
            $tailKeep = @($history[$ti2]) + $tailKeep
            if ($tailKeep.Count -ge 12) {
                # 如果当前这个还是 tool 响应，说明它上面的 assistant 没带上，继续往前收
                if ($history[$ti2].role -eq 'tool' -and $ti2 -gt $hi) { continue }
                break
            }
        }
        # 若截断点落在 assistant 上（它后面本该跟 tool 响应），把整组丢掉更安全
        while ($tailKeep.Count -gt 0 -and $tailKeep[0].role -eq 'tool') {
            $tailKeep = @($tailKeep | Select-Object -Skip 1)
        }
        $history = $headKeep + $tailKeep
    }
}

if (-not $finished) {
    # 步数用完了。有结果就用结果收尾，别因为「没正常 finish」把做出来的东西丢掉。
    Close-WithResult -State $state -Reason "跑满 $MaxSteps 步" `
        -FailStatus 'maxsteps' `
        -FailAnswer "步数用完了（$MaxSteps 步），任务还没做完。" `
        -StepCount $MaxSteps
}

# ---------- 记进会话 ----------
try {
    $sessFiles = @($state.steps |
        Where-Object { $_.ok -and $_.tool -in @('write_file', 'append_file', 'set_line', 'replace_in_file', 'multi_edit', 'make_dir', 'delete_path') } |
        ForEach-Object { [string]$_.arg } | Where-Object { $_ })
    $sessText = [string]$state.answer
    if ([string]::IsNullOrWhiteSpace($sessText)) { $sessText = [string]$state.summary }
    if ([string]::IsNullOrWhiteSpace($sessText)) { $sessText = '（没有输出）' }

    # ---- 去掉和答案重复的上一条播报 ----
    #
    # 实测：「data 目录下共有 3 个文件」在面板上出现了两遍。
    # 模型先调 note 讲了一遍结论，紧接着又调 finish 把同样的话当答案交了。
    # 两条内容几乎一样，看着像复读。
    #
    # 处理：如果会话里最后一条 assistant（kind=say）和这次答案高度重合，
    # 就把它删掉 —— 反正 finish 的答案马上就写进去了。
    try {
        if (Test-Path -LiteralPath $SessionFile) {
            $allL = @(Get-Content -LiteralPath $SessionFile -Encoding UTF8 | Where-Object { $_.Trim() })
            $norm = { param($s) ($s -replace '\s+', '').Trim() }
            $ansNorm = & $norm $sessText
            $keptL = @()
            $dropIdx = -1
            for ($li = $allL.Count - 1; $li -ge 0; $li--) {
                try {
                    $o2 = $allL[$li] | ConvertFrom-Json
                    if ([string]$o2.role -eq 'assistant') {
                        # 阶段汇报/退回草稿的 finish 永远保留，不和最终答案合并：用户要求所有 finish 始终可见。
                        if ([string]$o2.kind -in @('interim', 'rejected')) { break }
                        $c2 = [string]$o2.content
                        $c2n = & $norm $c2
                        # 判定「同一句话」：
                        # 原来只比「完全相等 / 互为前缀」，太严。
                        # 实测 note 说「data 目录下共有 3 个文件: jsonl、ps1、smoke-test.txt」
                        # 而 finish 答「data 目录下共有 3 个文件」——
                        # 中间隔了个冒号，前缀判定不成立，两条都留下了。
                        # 现在改成：取较短的那条前 12 个字来比，完全相同就算重复。
                        $cmp = [Math]::Min([Math]::Min($c2n.Length, $ansNorm.Length), 12)
                        $same = $false
                        if ($cmp -ge 5 -and $c2n.Substring(0, $cmp) -eq $ansNorm.Substring(0, $cmp)) { $same = $true }
                        if ($same) { $dropIdx = $li }
                        break
                    }
                } catch { break }
            }
            if ($dropIdx -ge 0) {
                for ($li = 0; $li -lt $allL.Count; $li++) { if ($li -ne $dropIdx) { $keptL += $allL[$li] } }
                [IO.File]::WriteAllLines($SessionFile, $keptL, (New-Object Text.UTF8Encoding($false)))
                Write-Log '  [去重] 上一条播报和答案是同一句，已合并'
            }
        }
    } catch { }

    # ---- 别把工具输出当成对话气泡 ----
    #
    # $state.answer 在「模型没调 finish、被强制收尾」的情况下，
    # 装的是最后一步工具返回的原文，比如
    #   「文件 data/ps1 的内容： # 模拟实时订单数据流…」
    # 这是工具输出，不是模型说的话，直接当气泡显示又长又乱
    # （实测截图里整段 ps1 源码糊在对话流中间）。
    #
    # 判断：以这些开头的基本都是工具返回，不是自然语言回答。
    $looksLikeToolOut = ($sessText -match '^\s*(文件\s*\S+\s*的内容|目录\s*\S+\s*的内容|找到\s*\d+\s*个|已写入|已创建|已移动|已删除|已覆盖|（想法已记下|出错了：|错误：)')
    # 只有「工具回执被错当成答案」时才压成一句摘要。
    # 以前还加了「长度 > 400 就砍成 120 字」，结果正常的带代码块长答案在面板上被截成
    # 「```powershell param( [double…」。答案再长也是模型说的话，原样保留
    # （Add-SessionTurn 里有 8000 字兜底，完整 raw 仍记在「原输出」里）。
    if ($looksLikeToolOut) {
        $short = ($sessText -replace '\s+', ' ').Trim()
        if ($short.Length -gt 120) { $short = $short.Substring(0, 120) + '…' }
        $sessText = $short
    }

    $sessOk = ([string]$state.status -eq 'done')
    $sessRaw = ''
    $sessTok = 0
    foreach ($st1 in @($state.steps)) {
        # 思考内容不进历史：think 的原文（raw 里那一整段 content）只服务当前回合。
        # 但不能整条删——步骤编号会断，落盘的记录也对不上号；
        # 保留「第几步 / think」这个骨架，只把正文换成一句占位。
        if ([string]$st1.tool -eq 'think') {
            $sessRaw += ("== 第{0}步 think ==`n（思考仅服务当前回合，正文未写入历史）`n`n" -f $st1.n)
            continue
        }
        if ([string]$st1.raw) { $sessRaw += ("== 第{0}步 {1} ==`n{2}`n`n" -f $st1.n, $st1.tool, $st1.raw) }
        if ($st1.tok) { $sessTok += [int]$st1.tok }
    }
    Add-SessionTurn -Role 'assistant' -Content $sessText -Ok $sessOk -Files $sessFiles -Raw $sessRaw `
        -Tok $sessTok -Sec ([double]$state.elapsed) -Speed ([double]$state.speed) `
        -CacheHit ([double]$state.cacheHit) -CtxUsed ([int]$state.ctxUsed) -CtxLimit ([int]$state.ctxLimit)
} catch { }

# ---------- 记进历史（面板历史抽屉用）----------
try {
    $histSteps = foreach ($s in $state.steps) {
        if ($s.tool -eq 'check') { continue }
        [pscustomobject]@{
            n = $s.n; tool = $s.tool; arg = $s.arg; ok = $s.ok
            # think 只在当轮给用户看，历史抽屉里不留（存了也会把「历史」变长）。
            think = ''; note = $s.note; final = $s.final; obs = $s.obs
        }
    }
    $rec = [pscustomobject]@{
        ts      = (Get-Date -Format 'MM-dd HH:mm:ss')
        task    = $TaskText
        status  = $state.status
        elapsed = [Math]::Round($state.elapsed, 1)
        summary = $state.summary
        plan    = $state.plan
        steps   = @($histSteps)
    }
    $line = ConvertTo-Json -InputObject $rec -Depth 6 -Compress
    Add-Content -Path $HistFile -Value $line -Encoding UTF8
    $all = @(Get-Content -LiteralPath $HistFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
    if ($all.Count -gt 200) {
        [IO.File]::WriteAllLines($HistFile, @($all | Select-Object -Last 200), (New-Object Text.UTF8Encoding($false)))
    }
} catch { }

# ---------- 经验记忆：记结果 + 自动提炼教训 ----------
if ($MemoryLoaded) {
    try {
        Add-TaskRecord -Task $TaskText -Status $state.status -Steps @($state.steps) -Answer ([string]$state.answer)
        # 用过的教训记一次"被用上"，以后优先带出来
        if ($script:UsedLessons -and $script:UsedLessons.Count -gt 0) {
            Add-LessonHit -Lessons $script:UsedLessons
        }
        # 失败或者跑得不顺，自动提炼教训
        if ($state.status -in @('failed','error','maxsteps','timeout','stuck')) {
            $auto = @(Get-AutoLessons -Task $TaskText -Steps @($state.steps) -Status $state.status)
            $added = 0
            foreach ($a in $auto) {
                if (Add-Lesson -Task $TaskText -Mistake $a.Mistake -Fix $a.Fix -Source 'auto') { $added++ }
            }
            if ($added -gt 0) {
                Write-Log ("  从这次失败里记了 " + $added + " 条教训（下次不会再犯）")
            }
        }
        $st = Get-MemoryStats
        Write-Log ("  经验库：教训 " + $st.Lessons + " 条，任务记录 " + $st.Tasks + " 条")
    } catch { }
}

$clock.Stop()

# ---------- 兜底：保证退出时 state 不再是 running ----------
#
# 实测：lla-server 挂掉时 agent 会抛异常退出，此时 state.json 还停在
#   status=running  phase=准备  elapsed=0
# 面板照实显示 —— 用户看到的就是「任务在跑，但时间不走、状态还是准备」。
#
# 这里不管前面怎么结束的，只要 state 还是 running，就补一个终态进去。
try {
    if ($state -and [string]$state.status -eq 'running') {
        $state.status  = 'failed'
        $state.phase   = '没跑完就退出了'
        $state.answer  = '出错了：任务没有正常结束（进程异常退出）。'
        $state.summary = $state.answer
        $state.elapsed = [double]$clock.Elapsed.TotalSeconds
        Write-State $state
        Write-Log '  [兜底] 退出时状态还是 running，已补成 failed'
    }
} catch { }
