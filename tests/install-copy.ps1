# install.ps1의 Copy-WhenUnlocked(잠긴 파일을 풀릴 때까지 기다려 교체)를 관리자 권한 없이 시험한다.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\install-copy.ps1
# install.ps1은 불러오면 바로 설치를 시작하므로, 구문 분석으로 이 함수만 꺼내 쓴다.
$ErrorActionPreference = 'Stop'
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path (Join-Path $PSScriptRoot '..\install.ps1')).Path, [ref]$null, [ref]$null)
$def = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Copy-WhenUnlocked' }, $true)
. ([scriptblock]::Create($def.Extent.Text))

$script:report = @()
function Write-Report($m) { $script:report += $m }
$script:failures = 0
function Assert-Equal($name, $actual, $expected) {
    if ("$actual" -ceq "$expected") { Write-Host "ok    $name" }
    else { Write-Host "FAIL  $name : '$actual' (기대값 '$expected')" -ForegroundColor Red; $script:failures++ }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('tfc-copy-test-' + [guid]::NewGuid().ToString('N'))
$src = Join-Path $root 'new'; $dst = Join-Path $root 'app'
New-Item -ItemType Directory -Path $src, $dst | Out-Null
$from = Join-Path $src 'app.exe'; $to = Join-Path $dst 'app.exe'
$lock = $null; $procs = @()
try {
    Set-Content -LiteralPath $from -Value 'new' -Encoding ASCII
    Set-Content -LiteralPath $to -Value 'old' -Encoding ASCII
    Copy-WhenUnlocked -Source $from -DestDir $dst
    Assert-Equal '잠기지 않았으면 바로 교체' (Get-Content -LiteralPath $to) 'new'
    Assert-Equal '기다리지 않았으면 기록하지 않음' $script:report.Count 0

    # 세 번째 시도 직전에 풀리는 잠금
    Set-Content -LiteralPath $to -Value 'old' -Encoding ASCII
    $lock = [IO.File]::Open($to, 'Open', 'Read', 'Read')
    $script:tries = 0
    Copy-WhenUnlocked -Source $from -DestDir $dst -BeforeTry { $script:tries++; if ($script:tries -eq 3) { $lock.Dispose() } }
    Assert-Equal '풀릴 때까지 다시 시도' $script:tries 3
    Assert-Equal '풀리면 교체' (Get-Content -LiteralPath $to) 'new'
    Assert-Equal '기다린 것을 기록' ("$($script:report)" -like '*app.exe 잠김이 풀려 교체함*') $true

    # 계속 잠겨 있으면 제한 시간 뒤 멈추고 파일은 그대로
    Set-Content -LiteralPath $to -Value 'old' -Encoding ASCII
    $lock = [IO.File]::Open($to, 'Open', 'Read', 'Read')
    $msg = try { Copy-WhenUnlocked -Source $from -DestDir $dst -TimeoutSec 1; 'no error' } catch { $_.Exception.Message }
    $lock.Dispose()
    Assert-Equal '제한 시간 뒤 알림' ($msg -like '*app.exe 파일을 다른 프로그램이 1초 넘게*') $true
    Assert-Equal '실패하면 이전 파일 유지' (Get-Content -LiteralPath $to) 'old'

    # 잠김이 아닌 오류는 바로 던진다
    $script:tries = 0
    $msg = try { Copy-WhenUnlocked -Source (Join-Path $src 'none.exe') -DestDir $dst -BeforeTry { $script:tries++ }; 'no error' } catch { 'error' }
    Assert-Equal '다른 오류는 다시 시도하지 않음' "$msg $($script:tries)" 'error 1'

    # 실행 중인 exe: 닫은 뒤 다시 떠도(알림 작업이 트레이를 띄운 경우) 또 닫고 교체
    $ping = Join-Path $env:SystemRoot 'System32\PING.EXE'
    Copy-Item -LiteralPath $ping -Destination $to -Force
    $procs += Start-Process -FilePath $to -ArgumentList '-n 60 127.0.0.1' -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 500
    $script:tries = 0
    Copy-WhenUnlocked -Source $from -DestDir $dst -BeforeTry {
        $script:tries++
        $procs | Where-Object { -not $_.HasExited } | Stop-Process -Force
        if ($script:tries -eq 1) {
            $procs[0].WaitForExit()
            $script:procs += Start-Process -FilePath $to -ArgumentList '-n 60 127.0.0.1' -WindowStyle Hidden -PassThru
            Start-Sleep -Milliseconds 500
        }
    }
    Assert-Equal '다시 뜬 프로세스도 닫고 교체' "$($script:tries -ge 2) $(Get-Content -LiteralPath $to)" 'True new'
} finally {
    if ($lock) { $lock.Dispose() }
    $procs | Where-Object { -not $_.HasExited } | Stop-Process -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures) { Write-Host "$($script:failures)개 실패" -ForegroundColor Red; exit 1 }
Write-Host '모두 통과'
exit 0
