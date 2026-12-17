# 按扩展名把文件分到子目录（默认只预览，加 -Apply 才真移动）
# 用法:
#   sort_by_ext.ps1 -Path workspace                预览
#   sort_by_ext.ps1 -Path workspace -Apply         真移动
#   sort_by_ext.ps1 -Path workspace -Apply -Recurse  连子目录里的文件一起归类
#
# 规则:
#   - 每个扩展名一个子目录，目录名就是扩展名小写、不带点（txt / ps1 / json ...）
#   - 没有扩展名的进「无扩展名」
#   - 目标目录里已有同名文件时绝不覆盖：自动改名成 name_1.txt / name_2.txt ...
#   - 已经在目标目录里的文件直接跳过

param(
    [string]$Path = '.',
    [switch]$Apply,
    [switch]$Recurse
)

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Output "目录不存在：$Path"
    exit 1
}

$root = Get-Item -LiteralPath $Path
if (-not $root.PSIsContainer) {
    Write-Output "这不是目录：$Path"
    exit 1
}

$files = @()
if ($Recurse) {
    $files = @(Get-ChildItem -LiteralPath $root.FullName -File -Recurse -ErrorAction SilentlyContinue)
} else {
    $files = @(Get-ChildItem -LiteralPath $root.FullName -File -ErrorAction SilentlyContinue)
}
if ($files.Count -eq 0) {
    Write-Output "这里没有文件"
    exit 0
}

$plan = [ordered]@{}
$conflicts = @()
foreach ($f in $files) {
    $ext = [IO.Path]::GetExtension($f.Name).ToLower()
    if ($ext -and $ext.Length -gt 1) {
        $folder = $ext.TrimStart('.').ToLower()
    } else {
        $folder = '无扩展名'
    }
    if (-not $plan.Contains($folder)) { $plan[$folder] = New-Object System.Collections.ArrayList }
    [void]$plan[$folder].Add($f)
}

Write-Output ($(if ($Apply) { "按扩展名分到子目录（执行）" } else { "按扩展名分到子目录（预览，加 -Apply 才动）" }) + "：")
foreach ($k in ($plan.Keys | Sort-Object)) {
    $arr = $plan[$k]
    Write-Output ("  " + $k + "/  <- " + $arr.Count + " 个文件")
    foreach ($f in ($arr | Select-Object -First 5)) {
        $dest = Join-Path (Join-Path $root.FullName $k) $f.Name
        $mark = ''
        if (Test-Path -LiteralPath $dest) { $mark = '  [重名，将改名不覆盖]'; $conflicts += $f.Name }
        Write-Output ("      " + $f.Name + $mark)
    }
    if ($arr.Count -gt 5) { Write-Output ("      ... 还有 " + ($arr.Count - 5) + " 个") }
}
Write-Output ""
Write-Output ("共 " + $files.Count + " 个文件，分到 " + $plan.Count + " 个子目录" + $(if ($conflicts.Count -gt 0) { "；其中 " + $conflicts.Count + " 个重名，移动时会自动加 _1/_2 后缀，不会覆盖" } else { "" }))

if (-not $Apply) { exit 0 }

$moved = 0
$renamed = 0
$failed = 0
foreach ($k in $plan.Keys) {
    $destDir = Join-Path $root.FullName $k
    try {
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        }
    } catch {
        Write-Output ("  建目录失败：" + $k + " — " + $_.Exception.Message)
        $failed += $plan[$k].Count
        continue
    }
    foreach ($f in $plan[$k]) {
        $dest = Join-Path $destDir $f.Name
        if ($f.DirectoryName.TrimEnd('\') -ieq $destDir.TrimEnd('\')) { continue }
        if (Test-Path -LiteralPath $dest) {
            $base = [IO.Path]::GetFileNameWithoutExtension($f.Name)
            $e = [IO.Path]::GetExtension($f.Name)
            $n = 1
            while ($true) {
                $cand = Join-Path $destDir ($base + '_' + $n + $e)
                if (-not (Test-Path -LiteralPath $cand)) { $dest = $cand; break }
                $n++
                if ($n -gt 9999) { break }
            }
            $renamed++
            Write-Output ("  重名改名：" + $f.Name + " -> " + [IO.Path]::GetFileName($dest))
        }
        try {
            Move-Item -LiteralPath $f.FullName -Destination $dest -ErrorAction Stop
            $moved++
        } catch {
            Write-Output ("  失败：" + $f.Name + " — " + $_.Exception.Message)
            $failed++
        }
    }
}
Write-Output ""
Write-Output ("完成：移动 $moved 个" + $(if ($renamed -gt 0) { "，其中重名改名 $renamed 个" } else { "" }) + $(if ($failed -gt 0) { "，失败 $failed 个" } else { "" }))