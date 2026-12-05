#Requires -Version 5.1
<#
.SYNOPSIS
    本地复刻 .github/workflows/MSBuild-Windows-vcpkg.yml：编译 + 签名 + 打包 Win32-OpenSSH。

.DESCRIPTION
    步骤与流水线一一对应：
      检查 VS 2026 / Windows SDK → 组装版本号 → 准备 vcpkg → 安装 vcpkg 依赖 (x64-custom)
      → 编译 Win32-OpenSSH → 数字签名 → 压缩打包

    与流水线的差异：
      1) 不执行 vcpkg integrate install —— 它会往 C:\Program Files (x86)\MSBuild\... 写
         vcpkg.system.props，本机非管理员必失败。改成把 VcpkgRoot 传给 MSBuild。
      2) 不写机器级 PATH，只在当前进程内把 vcpkg / MSBuild 目录加进 $env:PATH。
      3) 本机没有 $env:GITHUB_ENV，所有环境变量只设当前进程。

.EXAMPLE
    pwsh -File .\.github\workflows\mydata\Build-OpenSSH.ps1
#>

$ErrorActionPreference = 'Stop'

$scriptStart = Get-Date

# ================================================================ 配置（对应 workflow 顶层 env:）
# 脚本位置 <repo>\.github\workflows\mydata
$RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))

$env:VCPKG_TRIPLET        = 'x64-custom'
$env:VCPKG_SRC_DIR        = Join-Path $RepoRoot 'vcpkg-src'
$env:VCPKG_CACHE_DIR      = Join-Path $RepoRoot 'vcpkg-cache'
$env:VCPKG_BINARY_SOURCES = "clear;files,$($env:VCPKG_CACHE_DIR),readwrite"

# 编译配置（对应 msbuild /p:Configuration /p:Platform）
$Configuration = 'Release'
$Platform      = 'x64'

# 调试速度：默认增量编译（Build），需要全量重编时改成 $true（Rebuild）
$Rebuild = $false

Write-Host "VCPKG_TRIPLET = $env:VCPKG_TRIPLET"
Write-Host "VCPKG_SRC_DIR = $env:VCPKG_SRC_DIR"

# ================================================================ 函数
$vcpkgJson     = Join-Path $RepoRoot 'contrib\win32\openssh\vcpkg.json'
$vcpkgBaseline = '486a3d0c50d99d9a58d1bbe479a846f62d831c6f'

# 备份 + 把 vcpkg.json 的 builtin-baseline 换成指定值（幂等：已是目标值就只记状态）
function Set-VcpkgBaseline {
    param(
        [Parameter(Mandatory)][string]$JsonPath,
        [Parameter(Mandatory)][string]$Baseline
    )

    if (-not (Test-Path -LiteralPath $JsonPath)) { throw "找不到 $JsonPath" }

    $bak = "$JsonPath.bak"
    # 上次异常退出留下的备份先复原，避免在带补丁的内容上再改
    if (Test-Path -LiteralPath $bak) {
        Write-Warning "发现上次残留的备份，先复原 $JsonPath"
        Copy-Item -LiteralPath $bak -Destination $JsonPath -Force
        Remove-Item -LiteralPath $bak -Force
    }

    $text = Get-Content -LiteralPath $JsonPath -Raw
    if ($text -notmatch '"builtin-baseline"\s*:\s*"([0-9a-f]{40})"') {
        throw "在 $JsonPath 里找不到 builtin-baseline"
    }
    $script:vcOldBaseline = $matches[1]
    $script:vcJsonPath    = $JsonPath

    Copy-Item -LiteralPath $JsonPath -Destination $bak -Force
    $patched = $text -replace '("builtin-baseline"\s*:\s*")[0-9a-f]{40}(")', "`${1}$Baseline`${2}"
    if ($patched -ne $text) {
        Set-Content -LiteralPath $JsonPath -Value $patched -NoNewline -Encoding utf8
    }
    Write-Host "builtin-baseline: $script:vcOldBaseline -> $Baseline"
}

# 从备份复原 builtin-baseline（没有备份时静默跳过）
function Restore-VcpkgBaseline {
    if (-not $script:vcJsonPath) { return }

    $bak = "$script:vcJsonPath.bak"
    if (Test-Path -LiteralPath $bak) {
        Copy-Item -LiteralPath $bak -Destination $script:vcJsonPath -Force
        Remove-Item -LiteralPath $bak -Force
        Write-Host "builtin-baseline 已复原为 $script:vcOldBaseline"
    }
}

# ================================================================ [1] 检查 VS 2026 / Windows SDK
Write-Host "=== [1] 检查 VS 2026 / Windows SDK ===" -ForegroundColor Cyan

$prog86 = ${env:ProgramFiles(x86)}

# SDK 位置以注册表 KitsRoot10 为准（本机在 D:\Windows Kits\10），回落 Program Files (x86)
$sdkRoot = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots' `
                             -Name KitsRoot10 -ErrorAction SilentlyContinue).KitsRoot10
if (-not $sdkRoot) { $sdkRoot = Join-Path $prog86 'Windows Kits\10\' }

$sdkVersion = '10.0.26100.0'   # paths.targets 里写死的版本
$sdkLib = Join-Path $sdkRoot 'Lib'
if (-not (Test-Path -LiteralPath $sdkLib)) { throw "找不到 SDK 目录：$sdkLib" }

$sdks = Get-ChildItem -LiteralPath $sdkLib -Directory | Select-Object -ExpandProperty Name
Write-Host "可用 SDK: $($sdks -join ', ')  (根目录 $sdkRoot)"
if ($sdks -notcontains $sdkVersion) {
    throw "缺少 Windows SDK $sdkVersion（paths.targets 里写死的版本）"
}

$vswhere = Join-Path $prog86 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere)) { throw "找不到 vswhere.exe：$vswhere" }

$vsPath = & $vswhere -products * -version '[18.0,19.0)' `
                     -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
                     -property installationPath | Select-Object -First 1
if (-not $vsPath) { throw '未找到 Visual Studio 2026 (18.x) + x64 C++ 工具集' }
Write-Host "VS: $vsPath"

$msbuildPath = Join-Path $vsPath 'MSBuild\Current\Bin\amd64\MSBuild.exe'
if (-not (Test-Path -LiteralPath $msbuildPath)) { throw "找不到 MSBuild：$msbuildPath" }
Write-Host "MSBuild: $msbuildPath"

# 不设置 VCPKG_VISUAL_STUDIO_PATH：vcpkg 会把它 almost_canonical 成大写盘符（D:\...），
# 而 toolsets 列表里的路径来自 vswhere（小写 d:\...），两者是字符串相等比较，
# 大小写不一致就恒不匹配，报 "Unable to find a valid Visual Studio instance"。
# 父终端里可能残留这个变量，会随进程继承进来，这里显式清掉，交给 vcpkg 自己探测。
if (Test-Path Env:\VCPKG_VISUAL_STUDIO_PATH) {
    Write-Host "清除继承来的 VCPKG_VISUAL_STUDIO_PATH=$env:VCPKG_VISUAL_STUDIO_PATH"
    Remove-Item Env:\VCPKG_VISUAL_STUDIO_PATH -Force
}

# 等价流水线的 "Add msbuild to PATH"，只改当前进程
$env:PATH = "$(Split-Path -Parent $msbuildPath);$env:PATH"
Write-Host "已把 MSBuild 目录加入当前进程 PATH（并清除了 VCPKG_VISUAL_STUDIO_PATH）"
Write-Host "[1] 完成" -ForegroundColor Green

# ================================================================ [2] 组装版本号
Write-Host "`n=== [2] 组装版本号 ===" -ForegroundColor Cyan

# 脚本位置 <repo>\.github\workflows\mydata（$RepoRoot 见顶部配置）
$rcPath = Join-Path $RepoRoot 'contrib\win32\openssh\version.rc'
if (-not (Test-Path -LiteralPath $rcPath)) { throw "找不到 $rcPath" }

$rc = Get-Content -LiteralPath $rcPath -Raw
if ($rc -notmatch 'FILEVERSION\s+([\d,\s]+)') { throw "在 $rcPath 里找不到 FILEVERSION" }

# 等价 awk '{print $2}' + sed 's/,/./g'：10,5,0,0 -> 10.5.0.0
$version = ($matches[1] -replace '\s', '' -replace ',', '.')

# 等价 date '+%F_%T' 去掉 : 和 -：20261205_012230
$tagName = "$version-$(Get-Date -Format 'yyyyMMdd_HHmmss')"
$name    = "OpenSSH-Win64 $tagName"
$zipName = "Win32-OpenSSH-$tagName.zip"

Write-Host "version  = $version"
Write-Host "tag_name = $tagName"
Write-Host "name     = $name"
Write-Host "zip_name = $zipName"
Write-Host "[2] 完成" -ForegroundColor Green

# ================================================================ [3] 准备 vcpkg
Write-Host "`n=== [3] 准备 vcpkg ===" -ForegroundColor Cyan

# 对应 VCPKG_SRC_DIR（见脚本顶部配置）；想复用已有的完整克隆可改成 <repo>\vcpkg
$vcpkgDir = $env:VCPKG_SRC_DIR
Write-Host "vcpkg 目录: $vcpkgDir"

# 历史起点：只要这个时间之后到 HEAD 的提交（--shallow-since 按提交时间过滤，
# GitHub 不支持 --shallow-exclude，会直接 fatal: expected 'packfile'）
$vcpkgSince = '2026-01-01T00:00:00Z'

if (-not (Test-Path -LiteralPath $vcpkgDir)) {
    Write-Host "浅克隆 $vcpkgSince 之后的历史"
    git clone --shallow-since=$vcpkgSince https://github.com/microsoft/vcpkg $vcpkgDir
    if ($LASTEXITCODE -ne 0) {
        Write-Warning '按时间起点浅克隆失败，回退 --depth 50'
        if (Test-Path -LiteralPath $vcpkgDir) { Remove-Item -LiteralPath $vcpkgDir -Recurse -Force }
        git clone --depth 50 https://github.com/microsoft/vcpkg $vcpkgDir
        if ($LASTEXITCODE -ne 0) { throw 'git clone vcpkg 失败' }
    }
}
else {
    $shallow = git -C $vcpkgDir rev-parse --is-shallow-repository
    Write-Host "vcpkg 仓库已存在，浅克隆: $shallow"
}

# 确认实际拿到多少提交，便于判断历史范围够不够
git -C $vcpkgDir rev-list --count HEAD 2>$null | ForEach-Object { Write-Host "本地可见提交数: $_" }

# --- 3.0 临时改 manifest 的 builtin-baseline，让版本解析落在新基线上
# （浅克隆只到 2026-01-01，原来的 a345bbd 基线取不到 tree）
# 补丁在 [4] 结束时复原；若脚本中途异常退出，下次运行会先自动复原。
Set-VcpkgBaseline -JsonPath $vcpkgJson -Baseline $vcpkgBaseline

Push-Location $vcpkgDir
try {
    if (Test-Path -LiteralPath (Join-Path $vcpkgDir 'vcpkg.exe')) {
        Write-Host "已存在 vcpkg.exe，跳过 bootstrap/下载"
    }
    else {
        Write-Host '未找到 vcpkg.exe，执行 bootstrap-vcpkg.bat'
        & .\bootstrap-vcpkg.bat -disableMetrics
        if ($LASTEXITCODE -ne 0) { throw 'bootstrap-vcpkg 失败' }
    }

    # 流水线里这步在 runner 上是管理员，会往 C:\Program Files (x86)\MSBuild\... 写
    # vcpkg.system.props；本机非管理员会失败，但 MSBuild 侧我们用 VcpkgRoot 属性兜底，
    # 所以失败只警告、不中断。
    & .\vcpkg.exe integrate install
    if ($LASTEXITCODE -ne 0) {
        Write-Warning 'vcpkg integrate install 未成功（通常是没权限写 Program Files），已忽略'
    }
}
finally {
    Pop-Location
}

# 等价 GITHUB_ENV / GITHUB_PATH，本机只作用于当前进程
$env:VCPKG_ROOT = $vcpkgDir
$env:PATH = "$vcpkgDir;$env:PATH"
Write-Host "VCPKG_ROOT = $vcpkgDir"
Write-Host "[3] 完成" -ForegroundColor Green

# ================================================================ [4] 安装 vcpkg 依赖 (x64-custom)
Write-Host "`n=== [4] 安装 vcpkg 依赖 ($env:VCPKG_TRIPLET) ===" -ForegroundColor Cyan

$manifestDir = Join-Path $RepoRoot 'contrib\win32\openssh'
if (-not (Test-Path -LiteralPath (Join-Path $manifestDir 'vcpkg.json'))) {
    throw "找不到 manifest：$manifestDir\vcpkg.json"
}

New-Item -ItemType Directory -Force -Path $env:VCPKG_CACHE_DIR | Out-Null

# 排查用：打印当前进程的全部环境变量
Write-Host '--- 当前环境变量 ---'
Get-ChildItem env: | Sort-Object Name | ForEach-Object { Write-Host ("{0}={1}" -f $_.Name, $_.Value) }
Write-Host '--- 环境变量结束 ---'

$installStart = Get-Date
Write-Host "开始时间: $($installStart.ToString('yyyy-MM-dd HH:mm:ss'))"

Push-Location $manifestDir
try {
    & "$env:VCPKG_ROOT\vcpkg.exe" install `
        --triplet $env:VCPKG_TRIPLET `
        --overlay-triplets=.\vcpkg_triplets `
        --overlay-ports=.\vcpkg_overlay_ports
    if ($LASTEXITCODE -ne 0) { throw "vcpkg install 失败，退出码 $LASTEXITCODE" }

    Get-ChildItem -Path .\vcpkg_installed -Directory | Select-Object -ExpandProperty Name
}
finally {
    Pop-Location

    $installEnd = Get-Date
    $elapsed = $installEnd - $installStart
    Write-Host "结束时间: $($installEnd.ToString('yyyy-MM-dd HH:mm:ss'))"
    Write-Host ("耗时: {0:hh\:mm\:ss}（{1:N1} 分钟）" -f $elapsed, $elapsed.TotalMinutes)

    # 复原 manifest 的 builtin-baseline
    Restore-VcpkgBaseline
}
Write-Host "[4] 完成" -ForegroundColor Green

# ================================================================ [5] 编译 Win32-OpenSSH
Write-Host "`n=== [5] 编译 Win32-OpenSSH（$Configuration|$Platform）===" -ForegroundColor Cyan

git branch -vv

$SolutionFile = Join-Path $RepoRoot 'contrib\win32\openssh\Win32-OpenSSH.sln'
if (-not (Test-Path -LiteralPath $SolutionFile)) { throw "找不到解决方案：$SolutionFile" }

$buildLog = Join-Path $PSScriptRoot ("MSBuild-{0}-{1}.log" -f $Configuration, $Platform)
if (Test-Path -LiteralPath $buildLog) { Remove-Item -LiteralPath $buildLog -Force }

$buildStart = Get-Date
Write-Host "开始时间: $($buildStart.ToString('yyyy-MM-dd HH:mm:ss'))"

$buildTarget  = if ($Rebuild) { '/t:Rebuild' } else { '/t:Build' }
$buildMode    = if ($Rebuild) { 'Rebuild（全量）' } else { 'Build（增量）' }
Write-Host "编译方式: $buildMode"

# MSBuild 的 manifest 模式会重新读取 vcpkg.json，同样需要一个能解析的 baseline
Set-VcpkgBaseline -JsonPath $vcpkgJson -Baseline $vcpkgBaseline

try {
    # /p:VcpkgRoot 显式指明 vcpkg 根目录，避免依赖用户级 integrate 注册
    & $msbuildPath $SolutionFile $buildTarget "/p:Configuration=$Configuration" "/p:Platform=$Platform" `
        "/p:VcpkgRoot=$vcpkgDir" /m /nologo /fl "/flp:LogFile=$buildLog;Append;Verbosity=normal"
    $msbuildExit = $LASTEXITCODE
}
finally {
    Restore-VcpkgBaseline
}

$buildEnd = Get-Date
$elapsed = $buildEnd - $buildStart
Write-Host "结束时间: $($buildEnd.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host ("耗时: {0:hh\:mm\:ss}（{1:N1} 分钟）" -f $elapsed, $elapsed.TotalMinutes)
Write-Host "编译日志: $buildLog"

if ($msbuildExit -ne 0) { throw "编译失败，MSBuild 退出码 $msbuildExit（详见 $buildLog）" }

# 产物目录：x64 -> bin\x64\Release
$binPlatform = if ($Platform -eq 'x64') { 'x64' } else { 'Win32' }
$ReleaseDir = Join-Path $RepoRoot "bin\$binPlatform\$Configuration"
Write-Host "产物目录: $ReleaseDir"

Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'bin') -Directory | Select-Object -ExpandProperty Name

if (-not (Test-Path -LiteralPath $ReleaseDir)) { throw "编译产物目录不存在：$ReleaseDir" }

# 等价 del /q *.pdb
$pdbs = @(Get-ChildItem -LiteralPath $ReleaseDir -Filter *.pdb -File)
foreach ($p in $pdbs) { Remove-Item -LiteralPath $p.FullName -Force }
Write-Host "已删除 $($pdbs.Count) 个 pdb"

# 单元测试产物目录（unittest-bitmap / -crypto / -sshkey ...）不参与打包，顺手清掉
$testDirs = @(Get-ChildItem -LiteralPath $ReleaseDir -Directory -Filter 'unittest-*')
foreach ($d in $testDirs) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
Write-Host "已删除 $($testDirs.Count) 个 unittest 目录：$($testDirs.Name -join ', ')"

Write-Host "Release 目录共 $((Get-ChildItem -LiteralPath $ReleaseDir).Count) 项"
Write-Host "[5] 完成" -ForegroundColor Green

# ================================================================ [6] 数字签名
Write-Host "`n=== [6] 数字签名 ===" -ForegroundColor Cyan

$signtoolPath = Join-Path $PSScriptRoot 'signtool.exe'
$pfxPath      = Join-Path $PSScriptRoot 'tick.pfx'
$pfxPassword  = $env:PFX_PASS

if (-not (Test-Path -LiteralPath $signtoolPath)) {
    Write-Warning "找不到 $signtoolPath，跳过签名"
}
elseif (-not (Test-Path -LiteralPath $pfxPath)) {
    Write-Warning "找不到证书 $pfxPath，跳过签名"
}
elseif (-not $pfxPassword) {
    Write-Warning '未设置环境变量 PFX_PASS（证书密码），跳过签名'
}
else {
    # signtool 只能签 PE / 脚本类文件；LICENSE.txt、moduli、NOTICE.txt、*.man、
    # sshd_config_default 会让它整体返回非零，所以按扩展名白名单过滤
    $signableExt = @('.exe', '.dll', '.sys', '.ps1', '.psd1', '.psm1', '.cat', '.cmd', '.vbs', '.js', '.msi')
    $files   = @(Get-ChildItem -LiteralPath $ReleaseDir -File |
                 Where-Object { $signableExt -contains $_.Extension.ToLower() })
    $skipped = @(Get-ChildItem -LiteralPath $ReleaseDir -File |
                 Where-Object { $signableExt -notcontains $_.Extension.ToLower() })

    Write-Host "可签名 $($files.Count) 个；跳过 $($skipped.Count) 个：$($skipped.Name -join ', ')"
    if ($files.Count -eq 0) { throw 'Release 目录里没有可签名的文件' }

    $signStart = Get-Date
    Write-Host "开始时间: $($signStart.ToString('yyyy-MM-dd HH:mm:ss'))"

    & $signtoolPath sign /fd SHA256 /f $pfxPath /p $pfxPassword `
        /tr http://timestamp.digicert.com /td SHA256 /debug $files.FullName
    $signExit = $LASTEXITCODE

    $signEnd = Get-Date
    $elapsed = $signEnd - $signStart
    Write-Host "结束时间: $($signEnd.ToString('yyyy-MM-dd HH:mm:ss'))"
    Write-Host ("耗时: {0:hh\:mm\:ss}（{1:N1} 分钟）" -f $elapsed, $elapsed.TotalMinutes)

    if ($signExit -ne 0) { throw "signtool 签名失败，退出码 $signExit" }
    Write-Host "签名完成：$($files.Count) 个文件"
}
Write-Host "[6] 完成" -ForegroundColor Green

# ================================================================ [7] 压缩打包
Write-Host "`n=== [7] 压缩打包 ===" -ForegroundColor Cyan

$zipPath = Join-Path $RepoRoot $zipName
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }

$zipStart = Get-Date
Write-Host "开始时间: $($zipStart.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host "目标: $zipPath"

# 优先 7z（与流水线一致），没有就用 Compress-Archive
# 注意：7z 的 a 命令把 Release 目录内容作为压缩包根，而不是带一层目录
$sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
if ($sevenZip) {
    Write-Host "使用 7z: $($sevenZip.Source)"
    Push-Location $ReleaseDir
    try {
        & $sevenZip.Source a -tzip $zipPath *
        if ($LASTEXITCODE -ne 0) { throw "7z 打包失败，退出码 $LASTEXITCODE" }
    }
    finally {
        Pop-Location
    }
}
else {
    Write-Host '未找到 7z，改用 Compress-Archive'
    Compress-Archive -Path (Join-Path $ReleaseDir '*') -DestinationPath $zipPath -CompressionLevel Optimal -Force
}

$zipEnd = Get-Date
$elapsed = $zipEnd - $zipStart
Write-Host "结束时间: $($zipEnd.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host ("耗时: {0:hh\:mm\:ss}（{1:N1} 分钟）" -f $elapsed, $elapsed.TotalMinutes)

$item = Get-Item -LiteralPath $zipPath
Write-Host ("生成: {0}  {1:N2} MB" -f $item.Name, ($item.Length / 1MB))

# 复制一份到 <repo>\bin，方便直接取用
$binCopyDir = Join-Path $RepoRoot 'bin'
New-Item -ItemType Directory -Force -Path $binCopyDir | Out-Null
$zipCopy = Join-Path $binCopyDir $item.Name
Copy-Item -LiteralPath $zipPath -Destination $zipCopy -Force
Write-Host "已复制到: $zipCopy"

if ($sevenZip) {
    & $sevenZip.Source l $zipPath | Select-Object -Last 6
}
Write-Host "[7] 完成" -ForegroundColor Green

# ================================================================ 全局耗时
$scriptEnd = Get-Date
$total = $scriptEnd - $scriptStart
Write-Host ''
Write-Host '================ 总耗时 ================' -ForegroundColor Yellow
Write-Host "开始: $($scriptStart.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host "结束: $($scriptEnd.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host ("总计: {0:hh\:mm\:ss}（{1:N1} 分钟）" -f $total, $total.TotalMinutes)
Write-Host '========================================' -ForegroundColor Yellow