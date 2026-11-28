# 把 Nafx 打成一个安装包（Nafx-Setup.exe）+ 一个启动器（Nafx.exe）
#
#   powershell -ExecutionPolicy Bypass -File scripts\build-installer.ps1
#
# 打进去什么：代码、脚本、面板 HTML、skills、llama 二进制、启动器
# 不打进去什么：models（10.5 GB）、slots、logs、cache、outputs、workspace（抓包等用户数据）、
#              _archive_*、api-key.json（密钥不能外流）
#
# 产物：dist\Nafx-Setup.exe、dist\Nafx.exe

param(
    [string]$OutDir = '',
    [switch]$SkipPayload
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $OutDir) { $OutDir = Join-Path $Root 'dist' }
$Build = Join-Path $Root '_build'
$Payload = Join-Path $Build 'payload'
$SrcDir = Join-Path $Root 'scripts\installer'
$Csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$Manifest = Join-Path $SrcDir 'app.manifest'

if (-not (Test-Path $Csc)) { throw "找不到 csc.exe：$Csc" }

Write-Host '== 1) 清理构建目录 ==' -ForegroundColor Cyan
foreach ($p in @($Payload, (Join-Path $Build 'payload.zip'), (Join-Path $Build 'setup-body.exe'))) {
    if (Test-Path $p) { Remove-Item $p -Recurse -Force }
}
New-Item -ItemType Directory -Force -Path $Payload, $OutDir | Out-Null

Write-Host '== 2) 拷负载（排除模型与用户数据）==' -ForegroundColor Cyan
$exDirs = @('models', 'slots', 'logs', 'cache', 'outputs', 'workspace', '_archive_20261127',
            'stress-tmp', '_build', 'dist', 'net', 'Document')
$exFiles = @('api-key.json', '*.zip', '*.pcapng', '*.etl', '*.wfw', '*.log', '*.7z')
$roboArgs = @($Root, $Payload, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
# 注意：robocopy 的 /XD /XF 后面每个模式都必须是独立参数，
# 拼成一串（'/XD', 'models slots logs'）会被当成一个名字，等于什么都没排除
$roboArgs += '/XD'
foreach ($d in $exDirs) { $roboArgs += $d }
$roboArgs += '/XF'
foreach ($f in $exFiles) { $roboArgs += $f }
& robocopy @roboArgs | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy 失败（exit=$LASTEXITCODE）" }

# 接口 key 的模板（真 key 不进包）
$example = @'
{
  "provider": "zhipu",
  "apiKey": ""
}
'@
[IO.File]::WriteAllText((Join-Path $Payload 'api-key.example.json'), $example, (New-Object Text.UTF8Encoding($false)))

$readme = @'
Nafx 安装说明

1. 启动
   双击「Nafx」（会弹一次 UAC，因为 80 端口是系统端口）。
   第一次启动会拉起面板和看门狗，浏览器会打开 http://127.0.0.1:8090/

2. 停止
   双击「Nafx 停止」，或者 Nafx.exe -stop

3. 接口模式（默认）
   把 api-key.json 放到安装目录（字段 provider / apiKey）。
   config.json 里 modelMode = "api"，apiBase / apiModel 按需改。
   接口模式不需要 models 目录。

4. 本地模式
   把 gguf 放进 models\，config.json 里 model 指向它，modelMode 改成 "local"。
   llama 二进制已经在 llama\ 里了，不用另外下。

5. 本安装包不含
   models\（模型，几个 GB）、workspace\（工作区与抓包）、logs\、api-key.json。
   这些属于你自己的数据，升级安装时也不会被覆盖。
'@
[IO.File]::WriteAllText((Join-Path $Payload '安装说明.txt'), $readme, (New-Object Text.UTF8Encoding($false)))

Write-Host '== 3) 编启动器 Nafx.exe ==' -ForegroundColor Cyan
$launcherOut = Join-Path $Payload 'Nafx.exe'
$launcherSrc = Join-Path $SrcDir 'Nafx.cs'
& $Csc /nologo /target:winexe /codepage:65001 "/win32manifest:$Manifest" `
    /r:System.dll /r:System.Core.dll /r:System.Windows.Forms.dll `
    "/out:$launcherOut" $launcherSrc
if ($LASTEXITCODE -ne 0) { throw "Nafx.exe 编译失败（exit=$LASTEXITCODE）" }

$files = (Get-ChildItem -Recurse -File $Payload).Count
$size = [math]::Round(((Get-ChildItem -Recurse -File $Payload | Measure-Object Length -Sum).Sum / 1MB), 1)
Write-Host ("   负载：{0} 个文件 / {1} MB" -f $files, $size)

Write-Host '== 4) 压缩负载 ==' -ForegroundColor Cyan
$zip = Join-Path $Build 'payload.zip'
# 用 .NET 的 ZipFile，比 Compress-Archive 快，也能压到最优
Add-Type -AssemblyName System.IO.Compression.FileSystem
$level = [System.IO.Compression.CompressionLevel]::Optimal
[System.IO.Compression.ZipFile]::CreateFromDirectory($Payload, $zip, $level, $false)
Write-Host ("   zip：" + [math]::Round((Get-Item $zip).Length / 1MB, 1) + " MB")

Write-Host '== 5) 编安装器并追加载 ==' -ForegroundColor Cyan
$body = Join-Path $Build 'setup-body.exe'
$setupSrc = Join-Path $SrcDir 'Setup.cs'
& $Csc /nologo /target:exe /codepage:65001 "/win32manifest:$Manifest" `
    /r:System.dll /r:System.Core.dll `
    /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll `
    "/out:$body" $setupSrc
if ($LASTEXITCODE -ne 0) { throw "安装器编译失败（exit=$LASTEXITCODE）" }

$setup = Join-Path $OutDir 'Nafx-Setup.exe'
$fs = [IO.File]::Create($setup)
try {
    $bodyBytes = [IO.File]::ReadAllBytes($body)
    $fs.Write($bodyBytes, 0, $bodyBytes.Length)
    $zipBytes = [IO.File]::ReadAllBytes($zip)
    $fs.Write($zipBytes, 0, $zipBytes.Length)
    $lenBytes = [BitConverter]::GetBytes([int64]$zipBytes.Length)
    $fs.Write($lenBytes, 0, 8)
} finally { $fs.Close() }

Copy-Item (Join-Path $Payload 'Nafx.exe') (Join-Path $OutDir 'Nafx.exe') -Force

Write-Host ''
Write-Host ('完成：' + $setup) -ForegroundColor Green
Write-Host ("  安装包 {0:N1} MB（含 llama 二进制，不含模型）" -f ((Get-Item $setup).Length / 1MB))
Write-Host ('  启动器：' + (Join-Path $OutDir 'Nafx.exe'))
Write-Host ''
Write-Host '自测：' -ForegroundColor Yellow
Write-Host ('  & "' + $setup + '" --dir=$env:TEMP\nafx_install_test --silent --no-shortcut')
