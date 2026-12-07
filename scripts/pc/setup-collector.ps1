# 다른 PC(한국 IP)를 "KOFIA 수집 예비/추가 PC"로 설치하는 스크립트. 한 번만 실행하면 된다.
#
# 하는 일
#   1) 이 PC가 kofiabond.or.kr 에 접속되는지 확인 (안 되면 해외 IP/차단이므로 중단)
#   2) Python 3.12(사용자 설치)와 패키지 설치 (없을 때만)
#   3) 수집 전용 복제본을 만들고 git 설정 (rates.collector=true, 푸시 계정)
#   4) GitHub 푸시 권한 확인 - 필요하면 로그인 창이 뜬다 (로그인은 직접 해야 한다)
#   5) KOFIA 실제 조회 시험, 작업 스케줄러 등록, push 없는 시험 수집 1회
#
# 사용법 (PowerShell, 관리자 권한 불필요):
#   git clone https://github.com/hanwha31020-bot/ratehisc.git
#   powershell -NoProfile -ExecutionPolicy Bypass -File ratehisc\scripts\pc\setup-collector.ps1
#
# 옵션
#   -CloneDir      수집 전용 복제본 위치 (기본: 사용자 폴더\ratehisc-collector). 이 폴더는 실행할 때마다 origin/main으로 초기화되니 작업용 폴더로 쓰지 말 것
#   -OffsetMinutes 실행 시각을 N분 뒤로 민다. 예비 PC는 20 정도를 권장 (먼저 도는 PC가 채우면 예비 PC는 변화 없이 끝난다)
#   -SkipTask      작업 스케줄러 등록을 건너뜀    -SkipTest  시험 수집을 건너뜀
#
# 두 PC가 동시에 돌아도 안전하다: 이미 "ok"인 값은 덮어쓰지 않고, 바뀐 게 없으면 커밋하지 않으며, push 가 겹치면 원격 최신에서 다시 수집한다.
param(
    [string]$CloneDir = (Join-Path $env:USERPROFILE 'ratehisc-collector'),
    [string]$GitHubUser = 'hanwha31020-bot',
    [string]$RepoUrl = 'https://github.com/hanwha31020-bot/ratehisc.git',
    [string]$TaskName = 'RatesTracker PC Collector',
    [int]$OffsetMinutes = 0,
    [switch]$SkipTask,
    [switch]$SkipTest
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

function Step([string]$m) { Write-Host "`n== $m" -ForegroundColor Cyan }
function Ok([string]$m) { Write-Host "  OK  $m" -ForegroundColor Green }
function Fail([string]$m) { Write-Host "  중단: $m" -ForegroundColor Red; exit 1 }
function Plain($items) {
    ($items | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" } }) -join "`n"
}

# --- 1. KOFIA 접속 ---------------------------------------------------------
Step '1/6  KOFIA 접속 확인'
$tcp = Test-NetConnection kofiabond.or.kr -Port 443 -WarningAction SilentlyContinue
if (-not $tcp.TcpTestSucceeded) {
    Fail 'kofiabond.or.kr:443 에 연결되지 않습니다. 한국 IP 회선인지(해외 VPN/클라우드가 아닌지) 확인하세요.'
}
try { Ok ("연결됨, 이 PC의 공개 IP = " + (Invoke-RestMethod https://api.ipify.org -TimeoutSec 8)) } catch { Ok '연결됨' }

# --- 2. Python ---------------------------------------------------------------
Step '2/6  Python 3.12'
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail 'git 이 없습니다. https://git-scm.com 에서 설치한 뒤 다시 실행하세요.' }
function Find-Python { Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312') -Filter python.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName }
$py = Find-Python
if (-not $py) {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Fail 'winget 이 없습니다. Python 3.12를 "현재 사용자용"으로 직접 설치한 뒤 다시 실행하세요.' }
    Write-Host '  Python 3.12 설치 중... (1~3분)'
    winget install --id Python.Python.3.12 --source winget --scope user --silent --accept-package-agreements --accept-source-agreements | Out-Null
    $py = Find-Python
    if (-not $py) { Fail 'Python 설치 후에도 python.exe 를 찾지 못했습니다.' }
}
Ok "$py ($(& $py --version))"
$null = Plain (& $py -m pip install --quiet --no-cache-dir --no-warn-script-location requests beautifulsoup4 openpyxl truststore tzdata 2>&1)
$null = & $py -c "import requests,bs4,openpyxl,truststore,tzdata"
if ($LASTEXITCODE -ne 0) { Fail 'Python 패키지 설치에 실패했습니다.' }
Ok '패키지 설치됨 (requests, beautifulsoup4, openpyxl, truststore, tzdata)'
# 콜시작금리(KMB PDF)는 Node 가 필요하다. 없어도 금리 수집은 되므로 중단하지 않는다 (pdf-parse 는 첫 수집 때 자동 설치)
if (Get-Command node -ErrorAction SilentlyContinue) { Ok "Node.js $(node -v) (콜시작금리 수집용)" }
else { Write-Host '  주의: Node.js 가 없어 콜시작금리는 수집되지 않습니다. https://nodejs.org 에서 LTS를 설치하면 됩니다.' -ForegroundColor Yellow }

# --- 3. 복제본 ---------------------------------------------------------------
Step "3/6  수집 전용 복제본: $CloneDir"
if (-not (Test-Path (Join-Path $CloneDir '.git'))) {
    $o = Plain (& git clone $RepoUrl $CloneDir 2>&1)
    if ($LASTEXITCODE -ne 0) { Write-Host $o; Fail '저장소 복제에 실패했습니다.' }
}
& git -C $CloneDir config user.name 'rates-bot-pc'
& git -C $CloneDir config user.email 'rates-bot@users.noreply.github.com'
& git -C $CloneDir config rates.collector true
& git -C $CloneDir config "credential.https://github.com.username" $GitHubUser
$null = & git -C $CloneDir fetch origin main 2>&1
$null = & git -C $CloneDir reset --hard origin/main 2>&1
Ok ("최신 커밋: " + (& git -C $CloneDir log --oneline -1))

# --- 4. 푸시 권한 ----------------------------------------------------------------
Step "4/6  GitHub 푸시 권한 ($GitHubUser)"
Write-Host '  로그인 창이 뜨면 이 저장소에 쓰기 권한이 있는 GitHub 계정으로 로그인하세요.'
$null = & git -C $CloneDir push --dry-run origin main 2>&1
if ($LASTEXITCODE -ne 0) { Fail '푸시 권한 확인에 실패했습니다 (로그인 취소 또는 권한 없음).' }
# 작업 스케줄러는 로그인 창을 띄울 수 없으므로 "사용자 입력 없이" 되는지 한 번 더 확인
$env:GCM_INTERACTIVE = 'never'; $env:GIT_TERMINAL_PROMPT = '0'
$null = & git -C $CloneDir push --dry-run origin main 2>&1
$noninteractive = $LASTEXITCODE
Remove-Item Env:\GCM_INTERACTIVE, Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
if ($noninteractive -ne 0) { Fail '로그인 정보가 저장되지 않아 자동 실행에서는 푸시할 수 없습니다. 다시 실행해 로그인 창이 뜨면 로그인(저장)하세요.' }
Ok '자동 실행(입력 없음)에서도 푸시 가능'

# --- 5. KOFIA 조회 시험 ----------------------------------------------------------
Step '5/6  KOFIA 실제 조회 시험'
$probe = Join-Path $env:TEMP 'ratehisc_probe.py'
@"
import sys
sys.path.insert(0, r"$CloneDir\scripts")
from datetime import date, timedelta
from sources import kofia
d = date.today()
for _ in range(10):
    d -= timedelta(days=1)
    if d.weekday() < 5:
        v = kofia.fetch_cd(d)
        if v is not None:
            print("CD(3개월)", d, v); sys.exit(0)
print("조회는 됐지만 값을 찾지 못함"); sys.exit(1)
"@ | Set-Content -Path $probe -Encoding UTF8
$o = Plain (& $py (Join-Path $CloneDir 'scripts\pc\run_with_system_certs.py') $probe 2>&1)
Remove-Item $probe -ErrorAction SilentlyContinue
if ($LASTEXITCODE -ne 0) { Write-Host $o; Fail 'KOFIA 조회 시험에 실패했습니다.' }
Ok $o.Trim()

# --- 6. 작업 스케줄러 + 시험 수집 --------------------------------------------------
Step '6/6  작업 스케줄러'
if ($SkipTask) { Write-Host '  -SkipTask: 건너뜀' } else {
    $script = Join-Path $CloneDir 'scripts\pc\collect.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
    $days = 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday'
    $triggers = @()
    foreach ($t in '06:10', '07:30', '09:00', '10:50', '13:00', '15:30') {
        $at = ([datetime]::ParseExact($t, 'HH:mm', $null)).AddMinutes($OffsetMinutes)
        $triggers += New-ScheduledTaskTrigger -Weekly -DaysOfWeek $days -At $at
    }
    $logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $logon.Delay = 'PT2M'
    $triggers += $logon
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    try {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force -ErrorAction Stop `
            -Description 'KOFIA 등 금리 수집을 한국 IP(이 PC)에서 실행하고 ratehisc 저장소에 push 한다. 로그: %LOCALAPPDATA%\ratehisc-collector\collect.log' | Out-Null
        Ok "등록됨: '$TaskName' (월~금 06:10·07:30·09:00·10:50·13:00·15:30 +${OffsetMinutes}분, 로그인 2분 후, 절전 해제 후 실행)"
    } catch { Fail "작업 등록 실패: $($_.Exception.Message)" }
}

if ($SkipTest) { Write-Host "`n시험 수집 건너뜀 (-SkipTest)" } else {
    Write-Host "`n  push 없는 시험 수집을 1회 실행합니다 (1~2분)..."
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $CloneDir 'scripts\pc\collect.ps1') -NoPush
    if ($LASTEXITCODE -ne 0) { Write-Host "  시험 수집 종료코드 $LASTEXITCODE - 위 로그를 확인하세요 (3 = 일부 KOFIA 항목 비어 있음)." -ForegroundColor Yellow }
}

Write-Host "`n설치 완료. 로그: $env:LOCALAPPDATA\ratehisc-collector\collect.log" -ForegroundColor Green
Write-Host "수동 실행: Start-ScheduledTask -TaskName '$TaskName'"
