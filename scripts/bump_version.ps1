<#
.SYNOPSIS
    L 语言开发版本号自动累加脚本
    规则: L 0.1.{开发序号}.{时间戳}
#>
$ErrorActionPreference = "Stop"

$rootDir = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $rootDir "release-manifest.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "缺少 release-manifest.json"
}

$manifest = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$counter = [int]$manifest.development.patch + 1
$ts = Get-Date -Format "yyyyMMddHHmm"
$newVersion = "0.1.$counter.$ts"

$manifest.development.patch = $counter
$manifest.development.version = $newVersion
$manifest.development.date = (Get-Date -Format "yyyy-MM-dd")

$utf8 = New-Object System.Text.UTF8Encoding($false)
$manifestJson = $manifest | ConvertTo-Json -Depth 20
[IO.File]::WriteAllText($manifestPath, $manifestJson + "`n", $utf8)

Write-Host ">>> 自动累加生成新开发版本号: L $newVersion" -ForegroundColor Cyan
& (Join-Path $PSScriptRoot "release_check.ps1") -Sync
return $newVersion
