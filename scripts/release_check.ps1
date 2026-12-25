<#
.SYNOPSIS
    Validate release metadata against every derived source.

.DESCRIPTION
    release-manifest.json is the source of truth for release/development
    versions, test count, Flash capacity and website release data.

    The default mode is read-only and exits non-zero on drift. Use -Sync to
    regenerate derived files from the manifest before committing.
#>
param(
    [switch]$Sync
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding($false)
$errors = New-Object System.Collections.Generic.List[string]
$changed = New-Object System.Collections.Generic.List[string]

function Read-RepoText([string]$relativePath) {
    $path = Join-Path $root $relativePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "缺少文件: $relativePath"
    }
    return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
}

function Write-RepoText([string]$relativePath, [string]$content) {
    $path = Join-Path $root $relativePath
    $parent = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [IO.File]::WriteAllText($path, $content, $utf8)
}

function Add-CheckError([string]$message) {
    $errors.Add($message)
}

function Apply-ExpectedText([string]$relativePath, [string]$expected) {
    $actual = Read-RepoText $relativePath
    $actualNormalized = $actual.Replace("`r`n", "`n")
    $expectedNormalized = $expected.Replace("`r`n", "`n")
    if ($actualNormalized -ceq $expectedNormalized) {
        return
    }

    if ($Sync) {
        Write-RepoText $relativePath $expectedNormalized
        $changed.Add($relativePath)
        return
    }

    Add-CheckError("$relativePath 与 release-manifest.json 不一致，请运行 scripts/release_check.ps1 -Sync")
}

function Replace-Required([string]$text, [string]$pattern, [string]$replacement, [string]$label) {
    if (-not [regex]::IsMatch($text, $pattern)) {
        Add-CheckError("未找到可更新的发布字段: $label")
        return $text
    }
    return [regex]::Replace($text, $pattern, $replacement)
}

function ConvertTo-JsString([string]$value) {
    return $value.Replace('\', '\\').Replace('"', '\"')
}

function Convert-FlashSizeToBytes([string]$value) {
    $trimmed = $value.Trim()
    if ($trimmed -notmatch '^(\d+)\s*([KM])$') {
        throw "无法解析 Flash 容量: $value"
    }
    $number = [int64]$Matches[1]
    switch ($Matches[2]) {
        "K" { return $number * 1024 }
        "M" { return $number * 1024 * 1024 }
    }
    throw "无法解析 Flash 容量: $value"
}

$manifestPath = Join-Path $root "release-manifest.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "缺少 release-manifest.json"
}
$manifest = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json

if ($manifest.release.tag -notmatch '^v\d+\.\d+\.\d+$') {
    Add-CheckError("release.tag 格式无效: $($manifest.release.tag)")
}
if ($manifest.release.packageVersion -notmatch '^\d+\.\d+\.\d+$') {
    Add-CheckError("release.packageVersion 格式无效: $($manifest.release.packageVersion)")
}
if ($manifest.release.packageVersion -ne $manifest.release.tag.TrimStart('v')) {
    Add-CheckError("release.packageVersion 与 release.tag 不一致")
}
if ($manifest.release.buildVersion -notmatch '^\d+\.\d+\.\d+(\.\d{12})?$') {
    Add-CheckError("release.buildVersion 格式无效: $($manifest.release.buildVersion)")
}
if ($manifest.development.version -notmatch '^\d+\.\d+\.\d+\.\d{12}$') {
    Add-CheckError("development.version 格式无效: $($manifest.development.version)")
}
if ($env:GITHUB_REF -like 'refs/tags/*' -and $env:GITHUB_REF_NAME -ne $manifest.release.tag) {
    Add-CheckError("Git tag $env:GITHUB_REF_NAME 与 release.tag $($manifest.release.tag) 不一致")
}

$releaseDisplayVersion = ($manifest.release.buildVersion -split '\.')[0..2] -join '.'
$displayBuildVersion = "v$($manifest.release.buildVersion)"

$releaseTag = [string]$manifest.release.tag
$localTag = ""
try {
    $localTag = (& git -C $root rev-parse -q --verify "refs/tags/$releaseTag" 2>$null)
} catch {
    $localTag = ""
}
$remoteTag = ""
try {
    $remoteTag = (& git -C $root ls-remote --tags origin "refs/tags/$releaseTag" 2>$null)
} catch {
    $remoteTag = ""
}
if (-not $localTag -and -not $remoteTag) {
    Add-CheckError("release.tag $releaseTag 在本地与 origin 上都不存在；官网 Latest 必须对应真实 GitHub Release")
}
$flashSizeBytes = [int64]$manifest.flash.sizeBytes
if ($flashSizeBytes -le 0 -or ($flashSizeBytes % 1024) -ne 0) {
    Add-CheckError("flash.sizeBytes 必须是大于 0 的 KiB 整数倍")
}
$flashKiB = [int64]($flashSizeBytes / 1024)

Apply-ExpectedText "scripts/patch_version.txt" ([string]$manifest.development.patch)

$versionHeader = @"
#ifndef L_VERSION_H
#define L_VERSION_H

#define L_VERSION "$($manifest.development.version)"
#define L_COPYRIGHT_YEAR "$($manifest.copyrightYear)"

#endif
"@
Apply-ExpectedText "src/include/version.h" $versionHeader

$setupIss = Read-RepoText "scripts/setup.iss"
$setupIss = Replace-Required $setupIss '(?m)^(#define MyAppVersion\s+)"[^"]+"' ('$1"' + $manifest.development.version + '"') "scripts/setup.iss MyAppVersion"
Apply-ExpectedText "scripts/setup.iss" $setupIss

$configHeader = Read-RepoText "src/include/l_config.h"
$configHeader = Replace-Required $configHeader '(?m)^(#\s*define\s+L_FLASH_PART_SIZE\s+)(\([^)]*\))' ('$1(' + $flashKiB + ' * 1024)') "src/include/l_config.h L_FLASH_PART_SIZE"
Apply-ExpectedText "src/include/l_config.h" $configHeader

$halSource = Read-RepoText "src/stdlib/hal.c"
$halSource = Replace-Required $halSource '\* 在 PC 宿主下使用 \d+KB 模拟 Flash 缓冲区' "* 在 PC 宿主下使用 $($manifest.flash.sizeLabel) 模拟 Flash 缓冲区" "src/stdlib/hal.c PC Flash 模拟容量"
Apply-ExpectedText "src/stdlib/hal.c" $halSource

$flashTestOutput = Read-RepoText "tests/17_hal_flash_m4.out"
$flashTestOutput = Replace-Required $flashTestOutput '(flash_size:\s*)\d+' ('${1}' + $flashSizeBytes) "tests/17_hal_flash_m4.out flash_size"
Apply-ExpectedText "tests/17_hal_flash_m4.out" $flashTestOutput

$otaTestOutput = Read-RepoText "tests/26_ota.out"
$otaTestOutput = Replace-Required $otaTestOutput '(大小:\s*)\d+(\s*字节)' ('${1}' + $flashSizeBytes + '${2}') "tests/26_ota.out Flash 容量"
Apply-ExpectedText "tests/26_ota.out" $otaTestOutput

$partitionCsv = Read-RepoText "esp32/partitions.csv"
$partitionMatch = [regex]::Match($partitionCsv, '(?m)^l_script\s*,\s*data\s*,\s*0x99\s*,\s*,\s*([^,\s]+)\s*,')
if (-not $partitionMatch.Success) {
    Add-CheckError("esp32/partitions.csv 未找到 l_script 分区")
} else {
    $partitionBytes = Convert-FlashSizeToBytes $partitionMatch.Groups[1].Value
    if ($partitionBytes -ne $flashSizeBytes) {
        Add-CheckError("l_script 分区为 $partitionBytes 字节，但 release-manifest.json 为 $flashSizeBytes 字节")
    }
}

$testFiles = @(Get-ChildItem -LiteralPath (Join-Path $root "tests") -File |
    Where-Object { $_.Name -match '^\d{2}_.*\.l$' } |
    Sort-Object Name)
$testNames = @($testFiles | Select-Object -ExpandProperty Name)
$expectedTestCount = [int]$manifest.tests.count
if ($testFiles.Count -ne $expectedTestCount) {
    Add-CheckError("实际测试文件 $($testFiles.Count) 个，但 release-manifest.json 记录 $expectedTestCount 个")
}
foreach ($testFile in $testFiles) {
    $expectedOutput = [IO.Path]::ChangeExtension($testFile.FullName, ".out")
    if (-not (Test-Path -LiteralPath $expectedOutput)) {
        Add-CheckError("缺少期望输出: tests/$($testFile.BaseName).out")
    }
}

$runnerText = Read-RepoText "tests/runner.l"
$runnerNames = @([regex]::Matches($runnerText, '"name"\s*:\s*"(\d{2}_[^"]+\.l)"') |
    ForEach-Object { $_.Groups[1].Value })
$missingFromRunner = @($testNames | Where-Object { $_ -notin $runnerNames })
$staleInRunner = @($runnerNames | Where-Object { $_ -notin $testNames })
if ($missingFromRunner.Count -gt 0) {
    Add-CheckError("tests/runner.l 缺少用例: $($missingFromRunner -join ', ')")
}
if ($staleInRunner.Count -gt 0) {
    Add-CheckError("tests/runner.l 包含不存在的用例: $($staleInRunner -join ', ')")
}

$lastTestName = $testNames[-1]
$readme = (Read-RepoText "README.md").Replace("`r`n", "`n")
$readme = Replace-Required $readme '(version-)\d+\.\d+\.\d+(-38bdf8)' ('${1}' + $releaseDisplayVersion + '${2}') "README.md version badge"
$readme = Replace-Required $readme '(tests-)\d+%2F\d+(%20passing)' ('${1}' + $expectedTestCount + '%2F' + $expectedTestCount + '${2}') "README.md tests badge"
$readme = Replace-Required $readme '(?m)^├── tests/\s+#\s+\d+ 组自动化回归测试 \(01_basic\.l ~ [^,]+, 含期望输出 \.out\)$' ("├── tests/                   # $expectedTestCount 组自动化回归测试 (01_basic.l ~ $lastTestName, 含期望输出 .out)") "README.md test matrix"
$readme = Replace-Required $readme 'L \d+\.\d+\.\d+ \(' ("L $releaseDisplayVersion (") "README.md banner"
Apply-ExpectedText "README.md" $readme

$siteDocs = (Read-RepoText "site/docs.html").Replace("`r`n", "`n")
$siteDocs = Replace-Required $siteDocs '(回归测试 \()\d+/\d+( 全量覆盖\))' ('${1}' + $expectedTestCount + '/' + $expectedTestCount + '${2}') "site/docs.html regression count"
Apply-ExpectedText "site/docs.html" $siteDocs

$siteDocsEn = (Read-RepoText "site/en/docs.html").Replace("`r`n", "`n")
$siteDocsEn = Replace-Required $siteDocsEn '(Regression tests \()\d+/\d+( PASS\))' ('${1}' + $expectedTestCount + '/' + $expectedTestCount + '${2}') "site/en/docs.html regression count"
Apply-ExpectedText "site/en/docs.html" $siteDocsEn

$roadmap = (Read-RepoText "docs/改进.md").Replace("`r`n", "`n")
$roadmap = Replace-Required $roadmap '(当前版本 `)\d+\.\d+\.\d+\.\d{12}(`)' ('${1}' + $manifest.development.version + '${2}') "docs/改进.md current development version"
$roadmap = Replace-Required $roadmap '(官网 Release 版本 `)v?\d+\.\d+\.\d+(`)' ('${1}' + $manifest.release.tag + '${2}') "docs/改进.md current release version"
$roadmap = Replace-Required $roadmap '(发布轨 `)[^`]+(`)' ('${1}' + $manifest.release.buildVersion + '${2}') "docs/改进.md current release build version"
Apply-ExpectedText "docs/改进.md" $roadmap

$assetLines = New-Object System.Collections.Generic.List[string]
$assetProperties = @($manifest.site.assets.PSObject.Properties)
for ($i = 0; $i -lt $assetProperties.Count; $i++) {
    $property = $assetProperties[$i]
    $asset = $property.Value
    $published = if ($asset.published) { "true" } else { "false" }
    $line = '    ' + $property.Name + ': { file: "' + (ConvertTo-JsString $asset.file) +
        '", published: ' + $published + ', note: "' + (ConvertTo-JsString $asset.note) + '" }'
    if ($i -lt $assetProperties.Count - 1) {
        $line += ","
    }
    $assetLines.Add($line)
}

$releasesJs = @"
/* ============================================================
   Generated from release-manifest.json by scripts/release_check.ps1.
   Do not edit manually; run the script with -Sync after changing the manifest.
   ============================================================ */
window.L_RELEASES = {
  version: "$($manifest.release.tag)",
  full_version: "$displayBuildVersion",
  build_date: "$($manifest.site.buildDate)",
  released: "$($manifest.release.released)",
  repo: "$($manifest.site.repo)",
  assets: {
$($assetLines -join "`n")
  }
};
"@
$releasesJs += "`n"
Apply-ExpectedText "site/assets/js/releases.js" $releasesJs

$siteHtmlFiles = @(Get-ChildItem -LiteralPath (Join-Path $root "site") -Recurse -File -Filter "*.html")
foreach ($htmlFile in $siteHtmlFiles) {
    $relativePath = $htmlFile.FullName.Substring($root.Length + 1)
    $html = [IO.File]::ReadAllText($htmlFile.FullName, [Text.Encoding]::UTF8)
    $original = $html
    $html = [regex]::Replace($html, '(data-version(?: class="mono")?>)[^<]+', ('${1}' + $manifest.release.tag))
    $html = [regex]::Replace($html, '(data-full-version(?: class="mono")?>)[^<]+', ('${1}' + $displayBuildVersion))
    $html = [regex]::Replace($html, '(data-update-date(?: class="mono")?>)[^<]+', ('${1}' + $manifest.site.buildDate))
    $html = [regex]::Replace($html, 'L \d+\.\d+\.\d+', ('L ' + $releaseDisplayVersion))
    if ($html -cne $original) {
        Apply-ExpectedText $relativePath $html
    }
}

if ($errors.Count -gt 0) {
    Write-Host ""
    Write-Host "发布检查失败，共 $($errors.Count) 项：" -ForegroundColor Red
    foreach ($errorItem in $errors) {
        Write-Host "  - $errorItem" -ForegroundColor Red
    }
    exit 1
}

if ($Sync) {
    if ($changed.Count -eq 0) {
        Write-Host "发布数据已是最新，无需修改。"
    } else {
        Write-Host "已从 release-manifest.json 同步 $($changed.Count) 个文件：" -ForegroundColor Cyan
        foreach ($relativePath in $changed) {
            Write-Host "  - $relativePath"
        }
    }
} else {
    Write-Host "发布检查通过：版本、测试数、Flash 容量和官网数据与 release-manifest.json 一致。"
}
