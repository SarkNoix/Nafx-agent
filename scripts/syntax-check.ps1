# ============================================================
#  Nafx · 语法体检
#  把核心 .ps1 全解析一遍（不执行），有语法错就列出来并非零退出。
#  改完 agent / monitor / 脚本后跑一下，比等运行时报错快得多。
#  用法：pwsh -NoProfile -File scripts\syntax-check.ps1
# ============================================================
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$files = @(
    'launcher.ps1', 'monitor.ps1',
    'agent\agent.ps1', 'agent\tools.ps1', 'agent\editor.ps1', 'agent\memory.ps1',
    'agent\autopilot.ps1', 'agent\webtools.ps1', 'agent\nettools.ps1', 'agent\git.ps1',
    'agent\flows.ps1', 'agent\mods.ps1',
    'scripts\scheduler.ps1', 'scripts\watchdog.ps1', 'scripts\tools-smoke.ps1',
    'scripts\nafx-memory.ps1', 'scripts\nafx-warmup.ps1', 'scripts\panel-window.ps1'
)
$bad = 0
$checked = 0
foreach ($rel in $files) {
    $p = Join-Path $root $rel
    if (-not (Test-Path -LiteralPath $p)) { continue }
    $checked++
    $tokens = $null
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) {
        $bad++
        Write-Host ("x $rel ：$($errs.Count) 个语法错误") -ForegroundColor Red
        foreach ($e in ($errs | Select-Object -First 5)) {
            Write-Host ("    第 $($e.Extent.StartLineNumber) 行：$($e.Message)")
        }
    }
}
Write-Host ("语法体检：检查 $checked 个脚本，出错 $bad 个")
if ($bad -gt 0) { exit 1 } else { Write-Host 'OK' -ForegroundColor Green }