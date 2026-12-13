<#
.SYNOPSIS
    L 语言多平台打包构建脚本 (生成可直接执行的 exe 安装包以及分发包)
#>
param(
    [string]$DistDir = "$PSScriptRoot\..\dist"
)

$ErrorActionPreference = "Stop"

$rootDir = Split-Path -Parent $PSScriptRoot
$distPath = [System.IO.Path]::GetFullPath($DistDir)

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "      L 语言多平台安装分发包生成程序      " -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

# 确保 dist 目录存在
if (-not (Test-Path $distPath)) {
    New-Item -ItemType Directory -Path $distPath -Force | Out-Null
}

# 0. 自动递增累加小版本号与时间戳
$currentVersion = & "$PSScriptRoot\bump_version.ps1"

# 1. 编译最新的根目录 l.exe (优先 gcc, 未安装则回退 MSVC, 均内嵌 L 图标资源)
Write-Host "`n[1/3] 正在编译 L 语言独立解释器核心 (l.exe) 版本 $currentVersion..." -ForegroundColor Yellow
Push-Location $rootDir
try {
    $gcc = Get-Command gcc -ErrorAction SilentlyContinue
    if ($gcc) {
        & gcc -O2 -Wall -Wextra -Isrc/include src/core/*.c src/stdlib/*.c src/main/main.c -lwininet -lws2_32 -static -o "$rootDir\l.exe"
        if ($LASTEXITCODE -ne 0) { throw "Windows 二进制编译失败！" }
    } else {
        Write-Host "未检测到 gcc, 使用 MSVC 编译 (显式环境, 不调用 vcvars64.bat)..." -ForegroundColor DarkGray
        $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
        $vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if (-not $vsroot) { throw "未找到 gcc 或 MSVC 编译器, 无法编译!" }

        # 选最新的 MSVC 工具集与 Windows SDK
        $msvcDir = Get-ChildItem "$vsroot\VC\Tools\MSVC" -Directory |
                   Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
        if (-not $msvcDir) { throw "未找到 MSVC 工具集目录!" }
        $msvcRoot = $msvcDir.FullName
        $hostBin = "$msvcRoot\bin\Hostx64\x64"

        $kitRoot = "${env:ProgramFiles(x86)}\Windows Kits\10"
        $sdkVer = Get-ChildItem "$kitRoot\Lib" -Directory |
                  Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
                  Sort-Object { [version]$_.Name } -Descending |
                  Select-Object -First 1 -ExpandProperty Name
        if (-not $sdkVer) { throw "未找到 Windows SDK!" }
        $sdkBin = "$kitRoot\bin\$sdkVer\x64"

        # 显式注入编译环境, 规避 vcvars64.bat 内部 reg.exe 在受限环境下被拦截
        $env:PATH = "$hostBin;$sdkBin;$env:PATH"
        $env:INCLUDE = @(
            "$msvcRoot\include",
            "$kitRoot\Include\$sdkVer\ucrt", "$kitRoot\Include\$sdkVer\um",
            "$kitRoot\Include\$sdkVer\shared", "$kitRoot\Include\$sdkVer\winrt"
        ) -join ';'
        $env:LIB = @(
            "$msvcRoot\lib\x64",
            "$kitRoot\Lib\$sdkVer\ucrt\x64", "$kitRoot\Lib\$sdkVer\um\x64"
        ) -join ';'

        # rc 编译图标资源; 资源失败时退化为无图标编译
        $resArg = @()
        & rc /nologo /fo assets\l.res assets\l.rc
        if ($LASTEXITCODE -eq 0 -and (Test-Path assets\l.res)) { $resArg = @("assets\l.res") }
        else { Write-Warning "图标资源编译失败, 退化为无图标编译" }

        $srcFiles = @()
        $srcFiles += (Get-ChildItem src\core\*.c).FullName
        $srcFiles += (Get-ChildItem src\stdlib\*.c).FullName
        $srcFiles += (Get-Item src\main\main.c).FullName
        $clArgs = @('/nologo','/utf-8','/O2','/W3','/Isrc\include') + $srcFiles + $resArg + @('/Fe:l.exe','/link','wininet.lib','ws2_32.lib')
        & cl @clArgs
        if ($LASTEXITCODE -ne 0) { throw "MSVC 编译失败!" }
    }
} finally {
    Pop-Location
}
Write-Host "编译成功: $rootDir\l.exe" -ForegroundColor Green

# 2. 生成 Windows 独立可执行安装程序 (.exe 安装包)
Write-Host "`n[2/3] 正在生成 Windows 独立 .exe 安装程序 (Inno Setup)..." -ForegroundColor Yellow

$isccCandidates = @(
    (Get-Command iscc.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue),
    "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
)

$isccPath = $null
foreach ($c in $isccCandidates) {
    if ($c -and (Test-Path $c)) {
        $isccPath = $c
        break
    }
}

if ($isccPath) {
    Write-Host "使用 Inno Setup 编译器: $isccPath" -ForegroundColor DarkGray
    & $isccPath "$PSScriptRoot\setup.iss"
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Inno Setup 编译失败！"
    } else {
        $exeInstaller = Join-Path $distPath "lang-setup-windows-x86_64.exe"
        Write-Host "成功生成 Windows 独立安装包: $exeInstaller" -ForegroundColor Green
    }
} else {
    Write-Warning "未检测到 Inno Setup 编译器 (ISCC.exe)，跳过 .exe 安装程序生成。可运行 winget install JRSoftware.InnoSetup 安装。"
}

# 3. 生成 Windows 便携 Zip 与跨平台源码包
Write-Host "`n[3/3] 正在打包便携 Zip 与跨平台源码包..." -ForegroundColor Yellow
Write-Host "说明: 本脚本只能产出本机平台的二进制。" -ForegroundColor DarkGray
Write-Host "      - lang-windows-*: Windows 预编译安装/便携包 (本机生成)" -ForegroundColor DarkGray
Write-Host "      - lang-unix.zip : 源码包, Linux / macOS 用户解压后运行 install.sh 自动编译" -ForegroundColor DarkGray
Write-Host "      - Linux x86_64 与 macOS (arm64/x86_64) 的预编译 tar.gz 无法在 Windows 上交叉编译," -ForegroundColor DarkGray
Write-Host "        请推送 v* 标签或在 GitHub Actions 手动运行 'Release PC Packages' 产出。" -ForegroundColor DarkGray

# Windows 便携文件夹
$winPkgDir = Join-Path $distPath "lang-windows-x86_64"
New-Item -ItemType Directory -Path $winPkgDir -Force | Out-Null
Copy-Item "$rootDir\l.exe" "$winPkgDir\" -Force
Copy-Item "$rootDir\README.md" "$winPkgDir\" -Force
Copy-Item "$rootDir\INSTALL.md" "$winPkgDir\" -Force
Copy-Item "$PSScriptRoot\install.ps1" "$winPkgDir\" -Force
Copy-Item "$PSScriptRoot\uninstall.ps1" "$winPkgDir\" -Force
# 便携包同样携带 VS Code 扩展与安装脚本 (install.ps1 第 4 步会自动注册)
New-Item -ItemType Directory -Path "$winPkgDir\scripts" -Force | Out-Null
Copy-Item "$PSScriptRoot\install_vscode_ext.ps1" "$winPkgDir\scripts\" -Force
Copy-Item "$rootDir\editors\vscode" "$winPkgDir\editors\vscode" -Recurse -Force

$batContent = @"
@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
pause
"@
[System.IO.File]::WriteAllText("$winPkgDir\install.bat", $batContent, [System.Text.Encoding]::ASCII)

$winZip = "$distPath\lang-windows-x86_64.zip"
Compress-Archive -Path "$winPkgDir\*" -DestinationPath $winZip -Force

# Linux & macOS 通用源码与安装脚本包
$unixPkgDir = Join-Path $distPath "lang-unix"
New-Item -ItemType Directory -Path $unixPkgDir -Force | Out-Null

Copy-Item "$rootDir\README.md" "$unixPkgDir\" -Force
Copy-Item "$rootDir\INSTALL.md" "$unixPkgDir\" -Force

New-Item -ItemType Directory -Path "$unixPkgDir\src\include", "$unixPkgDir\src\core", "$unixPkgDir\src\stdlib", "$unixPkgDir\src\main" -Force | Out-Null
Copy-Item "$rootDir\src\include\*.h" "$unixPkgDir\src\include\" -Force
Copy-Item "$rootDir\src\core\*.c" "$unixPkgDir\src\core\" -Force
Copy-Item "$rootDir\src\stdlib\*.c" "$unixPkgDir\src\stdlib\" -Force
Copy-Item "$rootDir\src\main\main.c" "$unixPkgDir\src\main\" -Force
Copy-Item "$PSScriptRoot\install.sh" "$unixPkgDir\" -Force
Copy-Item "$PSScriptRoot\uninstall.sh" "$unixPkgDir\" -Force

$unixZip = "$distPath\lang-unix.zip"
Compress-Archive -Path "$unixPkgDir\*" -DestinationPath $unixZip -Force

Write-Host "`n本地打包全部完成！生成的安装与分发程序如下:" -ForegroundColor Cyan
Write-Host "(macOS arm64 / x86_64 预编译包由 GitHub Actions 'Release PC Packages' 工作流产出, 推送 v* 标签即自动构建)" -ForegroundColor DarkGray
Get-ChildItem $distPath | Select-Object Name, @{Name="Size(KB)";Expression={[math]::Round($_.Length/1KB,2)}}, LastWriteTime | Format-Table -AutoSize
