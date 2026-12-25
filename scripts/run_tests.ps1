# Regression tests: run tests/*.l and compare stdout with the sibling .out file.
# Usage: .\scripts\run_tests.ps1            run tests
#        .\scripts\run_tests.ps1 -Update    regenerate .out from current output
param([switch]$Update)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$utf8 = New-Object System.Text.UTF8Encoding($false)
$root = Split-Path -Parent $PSScriptRoot
$exeName = if ($env:OS -eq "Windows_NT") { "l.exe" } else { "l" }
$exe = Join-Path $root $exeName
$tmp = Join-Path ([IO.Path]::GetTempPath()) "l_test_out.txt"
$errTmp = Join-Path ([IO.Path]::GetTempPath()) "l_test_err.txt"
$pass = 0; $fail = 0

if (-not (Test-Path -LiteralPath $exe)) {
    Write-Host "找不到解释器: $exe" -ForegroundColor Red
    exit 1
}

function Invoke-Lang([string]$scriptPath, [string]$stdoutPath) {
    $arg = '"' + $scriptPath + '"'
    $proc = Start-Process -FilePath $exe -ArgumentList $arg -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $errTmp
    return $proc.ExitCode
}

# TCP loopback echo server on 127.0.0.1:23075 (needed by tests/21_tcp_socket.l)
$echoProc = $null
if (Test-Path -LiteralPath (Join-Path (Join-Path $root "tests") "21_tcp_socket.l")) {
    $echoScript = Join-Path $PSScriptRoot "echo_server.l"
    $echoStart = @{
        FilePath = $exe
        ArgumentList = ('"' + $echoScript + '"')
        PassThru = $true
    }
    if ($env:OS -eq "Windows_NT") { $echoStart.WindowStyle = "Hidden" }
    $echoProc = Start-Process @echoStart
    # 动态探测直至回显监听器就绪 (最多等待 2 秒)
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $probe = [System.Net.Sockets.TcpClient]::new()
            $probe.Connect([System.Net.IPAddress]::Loopback, 23075)
            $probe.Close()
            break
        } catch {
            Start-Sleep -Milliseconds 100
        }
    }
}

foreach ($src in Get-ChildItem (Join-Path $root "tests") -Filter *.l | Sort-Object Name) {
    if ($src.Name -notmatch '^\d\d_') { continue }
    $expectFile = [IO.Path]::ChangeExtension($src.FullName, ".out")
    [void](Invoke-Lang $src.FullName $tmp)
    $actual = ""
    if (Test-Path -LiteralPath $tmp) {
        $actual = [IO.File]::ReadAllText($tmp, $utf8).Replace("`r`n", "`n")
    }

    if ($Update) {
        [IO.File]::WriteAllText($expectFile, $actual, $utf8)
        Write-Host "UPDATE  $($src.Name)"
        continue
    }
    if (-not (Test-Path $expectFile)) { Write-Host "MISSING  $($src.Name)" -ForegroundColor Yellow; $fail++; continue }
    $expected = [IO.File]::ReadAllText($expectFile, $utf8).Replace("`r`n", "`n")
    if ($actual -eq $expected) { Write-Host "PASS  $($src.Name)" -ForegroundColor Green; $pass++ }
    else { Write-Host "FAIL  $($src.Name)" -ForegroundColor Red; $fail++ }
}

if ($echoProc) {
    try { $echoProc.Kill() } catch {}
}

if (-not $Update) {
    Write-Host ""
    Write-Host "passed $pass, failed $fail"
    if ($fail -gt 0) { exit 1 }
}
