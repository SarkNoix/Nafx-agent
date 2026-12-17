# ============================================================
#  Nafx · 子智能体（subagent）
#
#  父智能体用 subagent 工具开/管理若干「子智能体」：
#    start  新建（可同时带 message 下第一条指令）
#    order  给指定子智能体下令，等它回复
#    status 看某一个的状态      list  看全部
#    stop   暂停（对话记录保留，start 可恢复）
#    close  关闭并删除
#
#  约束（硬规矩，写在代码里）：
#   1) 每个子智能体上下文上限 4096 token（含回复预留 600）
#   2) 能不能开、能不能跑，看当前可用内存：
#      每个按 4K 上下文估 400 MB，另给系统留 250 MB；
#      装不下就拒绝，绝不硬开把机器拖垮
#   3) 子智能体只有对话，不拿工具、不动文件
# ============================================================

$script:SubagentDir       = Join-Path $script:ToolDir 'subagents'
$script:SubagentCtxMax    = 4096   # 上下文硬上限
$script:SubagentOutMax    = 600    # 单次回复预留 max_tokens
$script:SubagentMargin    = 80     # 估算误差余量
$script:SubagentNeedMB    = 400    # 每个子智能体（4K 上下文）的内存估算
$script:SubagentReserveMB = 250    # 给系统留的余量
$script:SubagentMaxCount  = 6      # 注册表上限

function Get-SubagentFreeMB {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        return [int]($os.FreePhysicalMemory / 1024)
    } catch { }
    return -1
}

function Get-SubagentCapacity {
    # 当前可用内存还装得下几个子智能体
    $free = Get-SubagentFreeMB
    if ($free -lt 0) { return [pscustomobject]@{ FreeMB = -1; Max = 1 } }
    $usable = $free - $script:SubagentReserveMB
    if ($usable -lt $script:SubagentNeedMB) { return [pscustomobject]@{ FreeMB = $free; Max = 0 } }
    $max = [int][Math]::Floor($usable / $script:SubagentNeedMB)
    if ($max -lt 1) { $max = 0 }
    if ($max -gt $script:SubagentMaxCount) { $max = $script:SubagentMaxCount }
    return [pscustomobject]@{ FreeMB = $free; Max = $max }
}

function Get-SubagentTokens {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return 0 }
    $cjk = ([regex]::Matches($Text, '[\u4e00-\u9fa5]')).Count
    $other = $Text.Length - $cjk
    return [int][Math]::Ceiling($cjk / 1.47 + $other / 3.5)
}

function Get-SubagentSafeName {
    param([string]$Name)
    $n = ([string]$Name).Trim()
    $n = $n -replace '[^\w\u4e00-\u9fa5\-]', '_'
    if (-not $n) { $n = 'sub' }
    if ($n.Length -gt 32) { $n = $n.Substring(0, 32) }
    return $n
}

function Get-SubagentFilePath {
    param([string]$Name)
    if (-not (Test-Path -LiteralPath $script:SubagentDir)) {
        New-Item -ItemType Directory -Force -Path $script:SubagentDir | Out-Null
    }
    return (Join-Path $script:SubagentDir ((Get-SubagentSafeName $Name) + '.json'))
}

function Read-Subagent {
    param([string]$Name)
    $p = Get-SubagentFilePath $Name
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Save-Subagent {
    param($Obj)
    $p = Get-SubagentFilePath ([string]$Obj.name)
    $json = ConvertTo-Json -InputObject $Obj -Depth 8 -Compress
    $tmp = $p + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Get-SubagentAll {
    $out = @()
    if (-not (Test-Path -LiteralPath $script:SubagentDir)) { return $out }
    foreach ($f in @(Get-ChildItem -LiteralPath $script:SubagentDir -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
        try {
            $o = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($o -and $o.name) { $out += $o }
        } catch { }
    }
    return $out
}

function Get-SubagentApiUrl {
    $u = ''
    try { $u = [string]$Api } catch { }
    if (-not $u) {
        try {
            $cfgF = Join-Path (Split-Path -Parent $script:ToolDir) 'config.json'
            $c = Get-Content -LiteralPath $cfgF -Raw -Encoding UTF8 | ConvertFrom-Json
            $h2 = if ($c.host) { [string]$c.host } else { '127.0.0.1' }
            $p2 = if ($c.port) { [int]$c.port } else { 8080 }
            $u = 'http://' + $h2 + ':' + $p2
        } catch { $u = 'http://127.0.0.1:8080' }
    }
    return $u.TrimEnd('/')
}

function Get-SubagentListText {
    $cap = Get-SubagentCapacity
    $all = @(Get-SubagentAll)
    $capTxt = '当前可用内存 ' + $cap.FreeMB + ' MB，按每个子智能体留 ' + $script:SubagentNeedMB + ' MB 算，最多装得下 ' + $cap.Max + ' 个。'
    if ($all.Count -eq 0) {
        return ('现在还没有子智能体。' + $capTxt + ' 用 action=start, name=名字, role=职责 新建一个。')
    }
    $lines = @()
    foreach ($s in $all) {
        $stTxt = '待命'
        if ([string]$s.status -eq 'stopped') { $stTxt = '已停' }
        $last = [string]$s.last
        if ($last.Length -gt 50) { $last = $last.Substring(0, 50) + '…' }
        $line = '- ' + [string]$s.name + '：' + $stTxt + ' · ' + [int]$s.rounds + ' 轮 · 上下文 ≈' + [int]$s.ctxTokens + '/' + $script:SubagentCtxMax + ' tok'
        if ($last) { $line += ' · 最后：' + $last }
        $lines += $line
    }
    return ('子智能体 ' + $all.Count + ' 个。' + $capTxt + "`n" + ($lines -join "`n"))
}

function Invoke-SubagentOrder {
    param($Sub, [string]$Message)

    $msg = ([string]$Message).Trim()
    if (-not $msg) { return '错误：order 需要 message（给它下的指令）。' }
    $subName = [string]$Sub.name
    if ([string]$Sub.status -eq 'stopped') {
        return ('子智能体「' + $subName + '」已经停了。要再用它，先 action=start, name=' + $subName + '（会恢复原来的对话记录）。')
    }
    $cap = Get-SubagentCapacity
    if ($cap.Max -lt 1) {
        return ('错误：内存不够，子智能体跑不了。当前可用 ' + $cap.FreeMB + ' MB，要至少留 ' + ($script:SubagentNeedMB + $script:SubagentReserveMB) + ' MB 才放心让它跑。')
    }

    $roleText = [string]$Sub.role
    if (-not $roleText) { $roleText = '按父智能体的指令办事。' }
    $sys = '你是父智能体派出来的子智能体「' + $subName + '」。' + "`n" +
           '你的职责：' + $roleText + "`n" +
           '规矩：' + "`n" +
           '- 只做交给你的活，做完直接给结论；别反问、别客套。' + "`n" +
           '- 你和父智能体是多轮对话，记得前面说过的内容。' + "`n" +
           '- 上下文上限只有 4096 token，回答尽量短（300 字以内）。' + "`n" +
           '- 你没有工具，不能读写文件、不能执行命令；需要动手的事直接说办不了。'

    $hist = @()
    if ($Sub.history) { $hist = @($Sub.history) }

    # 预算：4096 - 回复预留 - 余量
    $budget = $script:SubagentCtxMax - $script:SubagentOutMax - $script:SubagentMargin
    $sysTok  = Get-SubagentTokens $sys
    $msgTok  = Get-SubagentTokens $msg
    $histTok = 0
    foreach ($h in $hist) { $histTok += (Get-SubagentTokens ([string]$h.content)) + 6 }
    $total = $sysTok + $histTok + $msgTok

    # 超预算：从最老的对话开始丢（一轮 user+assistant 成对丢）
    while ($total -gt $budget -and $hist.Count -ge 2) {
        $total -= (Get-SubagentTokens ([string]$hist[0].content)) + 6
        $total -= (Get-SubagentTokens ([string]$hist[1].content)) + 6
        $hist = @($hist | Select-Object -Skip 2)
    }
    if ($total -gt $budget) {
        return ('错误：指令太长（约 ' + $msgTok + ' token）。子智能体上下文上限 ' + $script:SubagentCtxMax + ' token（回复要留 ' + $script:SubagentOutMax + '），把 message 压短一点再来。')
    }

    $msgs = @()
    $msgs += ([ordered]@{ role = 'system'; content = $sys })
    foreach ($h in $hist) { $msgs += ([ordered]@{ role = [string]$h.role; content = [string]$h.content }) }
    $msgs += ([ordered]@{ role = 'user'; content = $msg })

    $apiBase = Get-SubagentApiUrl
    $subModel = ''
    try { $subModel = [string]$script:ApiModelName } catch { }
    if (-not $subModel) { $subModel = 'qwen' }

    $bodyJson = ConvertTo-Json -InputObject ([ordered]@{
        model       = $subModel
        messages    = $msgs
        temperature = 0.4
        top_p       = 0.85
        max_tokens  = [int]$script:SubagentOutMax
        stream      = $false
    }) -Depth 8 -Compress

    $bytes = [Text.Encoding]::UTF8.GetBytes($bodyJson)
    $respText = ''
    try {
        $req = [System.Net.HttpWebRequest]::Create($apiBase + '/chat/completions')
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Timeout = 300000
        $req.ReadWriteTimeout = 300000
        try { if ($script:ApiKey) { $req.Headers.Add('Authorization', 'Bearer ' + [string]$script:ApiKey) } } catch { }
        $req.ContentLength = $bytes.Length
        $rs = $req.GetRequestStream()
        $rs.Write($bytes, 0, $bytes.Length)
        $rs.Close()
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $respText = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
    } catch {
        $em = [string]$_.Exception.Message
        try {
            if ($_.Exception.Response) {
                $er = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                $eb = $er.ReadToEnd(); $er.Close()
                if ($eb) { $em = $em + ' | ' + $eb.Substring(0, [Math]::Min(200, $eb.Length)) }
            }
        } catch { }
        return ('错误：子智能体调用模型失败：' + $em)
    }

    $reply = ''
    try {
        $j = $respText | ConvertFrom-Json
        $reply = [string]$j.choices[0].message.content
        if (-not $reply) { $reply = [string]$j.choices[0].message.reasoning_content }
    } catch { }
    if ([string]::IsNullOrWhiteSpace($reply)) {
        return '错误：子智能体没拿到模型回复（空响应）。'
    }
    $reply = $reply.Trim()

    # 更新对话记录（裁剪过的历史 + 这一轮）
    $hist = @($hist) + @(
        [pscustomobject]@{ role = 'user'; content = $msg },
        [pscustomobject]@{ role = 'assistant'; content = $reply }
    )
    $usedTok = [int]($total + (Get-SubagentTokens $reply))
    $Sub.history   = $hist
    $Sub.rounds    = [int]$Sub.rounds + 1
    $Sub.ctxTokens = $usedTok
    $Sub.updated   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Sub.last      = $reply
    $Sub.status    = 'idle'
    Save-Subagent $Sub

    return ('子智能体「' + $subName + '」回复：' + "`n" + $reply + "`n" +
            '（上下文 ≈' + $usedTok + '/' + $script:SubagentCtxMax + ' token · 第 ' + [int]$Sub.rounds + ' 轮）')
}

function Invoke-SubagentTool {
    param($Action)

    $name = ([string]$Action.name).Trim()
    $msg  = ([string]$Action.message).Trim()
    $role = ([string]$Action.role).Trim()
    $act  = ([string]$Action.action).Trim().ToLower()

    # 容错：模型有时写中文或换说法
    switch -Regex ($act) {
        '^(start|new|create|init|新建|创建|启动|开工)$'                  { $act = 'start' }
        '^(order|send|tell|ask|instruct|下令|命令|指令|派活|发指令)$'      { $act = 'order' }
        '^(status|info|show|状态|查看|详情)$'                             { $act = 'status' }
        '^(list|ls|all|列表|全部|所有)$'                                   { $act = 'list' }
        '^(stop|pause|停止|暂停|停)$'                                      { $act = 'stop' }
        '^(close|delete|remove|destroy|关闭|删除|销毁|解散)$'              { $act = 'close' }
    }
    if (-not $act) {
        if ($msg) { $act = 'order' } elseif ($role -and $name) { $act = 'start' } else { $act = 'list' }
    }

    # ---------- list ----------
    if ($act -eq 'list') {
        return (Get-SubagentListText)
    }

    if (-not $name) {
        return ('错误：' + $act + ' 需要 name（子智能体的名字）。用 action=list 看有哪些。')
    }

    # ---------- status ----------
    if ($act -eq 'status') {
        $s = Read-Subagent $name
        if (-not $s) { return ('没有叫「' + $name + '」的子智能体。用 action=list 看有哪些，或 action=start 新建。') }
        $stTxt = '待命'
        if ([string]$s.status -eq 'stopped') { $stTxt = '已停（start 可恢复）' }
        $cap = Get-SubagentCapacity
        $txt = '子智能体「' + [string]$s.name + '」' + "`n" +
               '- 状态：' + $stTxt + "`n" +
               '- 职责：' + $(if ([string]$s.role) { [string]$s.role } else { '（没写）' }) + "`n" +
               '- 轮数：' + [int]$s.rounds + ' · 上下文 ≈' + [int]$s.ctxTokens + '/' + $script:SubagentCtxMax + ' token' + "`n" +
               '- 创建：' + [string]$s.created + ' · 最近：' + [string]$s.updated + "`n" +
               '- 当前可用内存 ' + $cap.FreeMB + ' MB，最多可容纳 ' + $cap.Max + ' 个子智能体' + "`n"
        if ([string]$s.last) {
            $last = [string]$s.last
            if ($last.Length -gt 800) { $last = $last.Substring(0, 800) + '…' }
            $txt += '最后回复：' + "`n" + $last
        } else {
            $txt += '还没跟它说过话。用 action=order, name=' + [string]$s.name + ', message=指令 给它下令。'
        }
        return $txt
    }

    # ---------- start ----------
    if ($act -eq 'start') {
        $existing = Read-Subagent $name
        $cap = Get-SubagentCapacity

        if ($existing) {
            if ([string]$existing.status -ne 'stopped') {
                if ($msg) { return (Invoke-SubagentOrder -Sub $existing -Message $msg) }
                return ('子智能体「' + $name + '」已经存在了（待命中）。直接 action=order 给它下令就行。')
            }
            # 已停止 → 恢复运行（保留对话记录，可更新职责）
            if ($cap.Max -lt 1) {
                return ('错误：内存不够，子智能体起不来。当前可用 ' + $cap.FreeMB + ' MB，要至少留 ' + ($script:SubagentNeedMB + $script:SubagentReserveMB) + ' MB。')
            }
            $existing.status = 'idle'
            if ($role) { if ($role.Length -gt 400) { $role = $role.Substring(0, 400) }; $existing.role = $role }
            $existing.updated = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
            Save-Subagent $existing
            $head2 = '子智能体「' + $name + '」已恢复运行（原来的对话记录还在）。'
            if ($msg) { return ($head2 + "`n" + (Invoke-SubagentOrder -Sub $existing -Message $msg)) }
            return ($head2 + ' 用 action=order 给它下令。')
        }

        # 内存闸门：只开当前内存装得下的
        if ($cap.Max -lt 1) {
            return ('错误：内存不够，开不了子智能体。当前可用 ' + $cap.FreeMB + ' MB；一个子智能体按 4K 上下文要留 ' + $script:SubagentNeedMB + ' MB，另给系统留 ' + $script:SubagentReserveMB + ' MB。等内存宽裕点再试，或先关掉点别的东西。')
        }
        $all = @(Get-SubagentAll)
        $alive = @($all | Where-Object { [string]$_.status -ne 'stopped' })
        if ($alive.Count -ge $cap.Max) {
            return ('错误：当前内存只装得下 ' + $cap.Max + ' 个子智能体（可用 ' + $cap.FreeMB + ' MB），已经有 ' + $alive.Count + ' 个了。先 close 掉不用的，或等内存宽裕点。')
        }
        if ($all.Count -ge $script:SubagentMaxCount) {
            return ('错误：子智能体最多保存 ' + $script:SubagentMaxCount + ' 个，先 close 掉不用的。')
        }
        if ($role.Length -gt 400) { $role = $role.Substring(0, 400) }

        $now = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $sub = [ordered]@{
            name      = $name
            role      = $role
            status    = 'idle'
            created   = $now
            updated   = $now
            rounds    = 0
            ctxTokens = 0
            last      = ''
            history   = @()
        }
        Save-Subagent $sub
        $head = '已创建子智能体「' + $name + '」' + $(if ($role) { '（职责：' + $role + '）' } else { '' }) +
                '。可用内存 ' + $cap.FreeMB + ' MB，最多装得下 ' + $cap.Max + ' 个。'
        if ($msg) {
            $fresh = Read-Subagent $name
            return ($head + "`n" + (Invoke-SubagentOrder -Sub $fresh -Message $msg))
        }
        return ($head + ' 用 action=order, name=' + $name + ', message=指令 给它下令。')
    }

    # ---------- order ----------
    if ($act -eq 'order') {
        $s = Read-Subagent $name
        if (-not $s) { return ('没有叫「' + $name + '」的子智能体。先用 action=start, name=' + $name + ', role=职责 建一个。') }
        return (Invoke-SubagentOrder -Sub $s -Message $msg)
    }

    # ---------- stop ----------
    if ($act -eq 'stop') {
        $s = Read-Subagent $name
        if (-not $s) { return ('没有叫「' + $name + '」的子智能体。用 action=list 看有哪些。') }
        $s.status = 'stopped'
        $s.updated = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Save-Subagent $s
        return ('已停用子智能体「' + $name + '」。对话记录保留着：action=start, name=' + $name + ' 可恢复；action=close 可彻底删掉。')
    }

    # ---------- close ----------
    if ($act -eq 'close') {
        $p = Get-SubagentFilePath $name
        if (-not (Test-Path -LiteralPath $p)) { return ('没有叫「' + $name + '」的子智能体。用 action=list 看有哪些。') }
        try { Remove-Item -LiteralPath $p -Force } catch { return ('错误：删不掉「' + $name + '」：' + $_.Exception.Message) }
        return ('已关闭并删除子智能体「' + $name + '」。')
    }

    return ('错误：不认识的 action「' + $act + '」。能用的是：start / order / status / list / stop / close。')
}