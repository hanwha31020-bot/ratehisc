# PC(한국 IP)에서 금리를 수집해 저장소에 올리는 스크립트 - 작업 스케줄러가 주기적으로 실행한다.
#
# 배경: GitHub Actions 서버(해외/Azure IP)에서는 kofiabond.or.kr 연결이 막혀 KOFIA 항목이 수집되지 않는다.
#       이 PC에서 같은 수집 코드(scripts/fetch_rates.py, scripts/backfill.py)를 그대로 돌려 결과를 push 한다.
#       콜시작금리(scripts/fetch_call_start.js, KMB PDF)도 같이 돌린다 - GitHub에서 KMB 접속이 실패하는 날에 대비 (Node 필요).
#       이미 "ok"인 값은 덮어쓰지 않고 변화가 없으면 커밋도 없으므로 여러 번 실행해도 안전하다.
#
# 반드시 "수집 전용 복제본"에서만 실행한다 (작업 디렉터리를 origin/main 으로 강제로 맞추기 때문).
#   설정 확인:  git config rates.collector   -> true 여야 실행된다.
#
# 사용법:  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\pc\collect.ps1 [-NoPush] [-BackfillDays 5]
param(
    [switch]$NoPush,
    [int]$BackfillDays = 5
)

$ErrorActionPreference = 'Continue'
$Repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$LogDir = Join-Path $env:LOCALAPPDATA 'ratehisc-collector'
$Log = Join-Path $LogDir 'collect.log'
New-Item -ItemType Directory -Force $LogDir | Out-Null

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $Log -Value $line -Encoding UTF8
    Write-Host $line
}

# 네이티브 명령의 stderr 줄(git 진행 메시지 등)을 PowerShell 오류 레코드가 아닌 일반 텍스트로 받는다
function ConvertTo-PlainLines($items) {
    ($items | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
    }) -join "`n"
}

function Invoke-Git {
    $out = ConvertTo-PlainLines (& git -C $Repo @args 2>&1)
    $code = $LASTEXITCODE
    if ($out.Trim()) { Write-Log ("git {0}: {1}" -f ($args -join ' '), $out.Trim()) }
    return $code
}

# 콜시작금리 수집(Node)에 필요한 준비. 성공하면 $true.
#  - Node 는 자체 인증서 목록을 쓰므로, Windows 가 신뢰하는 루트 인증서(회사 보안 소프트웨어 것 포함)를
#    파일로 내보내 NODE_EXTRA_CA_CERTS 로 알려준다 (Python 쪽의 truststore 와 같은 역할)
#  - pdf-parse 는 저장소 밖($LogDir\node)에 한 번만 설치한다
function Initialize-Node {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Log '경고: Node.js 가 없어 콜시작금리를 건너뜁니다.'; return $false }

    $pem = Join-Path $LogDir 'windows-roots.pem'
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in (Get-ChildItem Cert:\LocalMachine\Root, Cert:\CurrentUser\Root | Sort-Object Thumbprint -Unique)) {
        [void]$sb.AppendLine('-----BEGIN CERTIFICATE-----')
        [void]$sb.AppendLine([Convert]::ToBase64String($c.RawData, 'InsertLineBreaks'))
        [void]$sb.AppendLine('-----END CERTIFICATE-----')
    }
    Set-Content -Path $pem -Value $sb.ToString() -Encoding Ascii
    $env:NODE_EXTRA_CA_CERTS = $pem

    $nodeDir = Join-Path $LogDir 'node'
    $env:NODE_PATH = Join-Path $nodeDir 'node_modules'
    if (-not (Test-Path (Join-Path $env:NODE_PATH 'pdf-parse\package.json'))) {
        New-Item -ItemType Directory -Force $nodeDir | Out-Null
        $out = ConvertTo-PlainLines (& npm.cmd install --prefix $nodeDir --no-save --no-package-lock --no-audit --no-fund pdf-parse@1.1.1 2>&1)
        if ($LASTEXITCODE -ne 0) { Write-Log ("경고: pdf-parse 설치 실패`n" + $out.Trim()); return $false }
        Write-Log 'pdf-parse@1.1.1 설치 완료'
    }
    return $true
}

# 로그가 너무 커지면 앞부분을 버린다 (약 1MB 초과 시 마지막 2000줄만 유지)
if ((Test-Path $Log) -and ((Get-Item $Log).Length -gt 1MB)) {
    $tail = Get-Content $Log -Tail 2000 -Encoding UTF8
    Set-Content -Path $Log -Value $tail -Encoding UTF8
}

# 동시에 두 번 돌지 않게 한다
$mutex = New-Object System.Threading.Mutex($false, 'Global\ratehisc-collector')
if (-not $mutex.WaitOne(0)) { Write-Log '이미 실행 중이라 건너뜁니다.'; exit 0 }

try {
    $guard = (& git -C $Repo config --get rates.collector 2>$null)
    if ("$guard".Trim() -ne 'true') {
        Write-Log "중단: $Repo 는 수집 전용 복제본이 아닙니다 (git config rates.collector=true 필요)."
        exit 2
    }

    $env:GCM_INTERACTIVE = 'never'
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:PYTHONIOENCODING = 'utf-8'
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8

    $py = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
    if (-not (Test-Path $py)) { Write-Log "중단: Python을 찾을 수 없습니다 ($py)"; exit 2 }
    $wrapper = Join-Path $Repo 'scripts\pc\run_with_system_certs.py'

    Write-Log '=== 수집 시작 ==='

    $pushed = $false
    for ($attempt = 1; $attempt -le 2 -and -not $pushed; $attempt++) {
        # 항상 원격 최신 상태에서 시작한다 (GitHub 봇이 먼저 커밋했을 수 있음)
        if ((Invoke-Git fetch origin main) -ne 0) { Write-Log 'fetch 실패 (네트워크/인증 확인)'; exit 1 }
        if ((Invoke-Git reset --hard origin/main) -ne 0) { Write-Log 'reset 실패'; exit 1 }

        foreach ($step in @(
                @('scripts\fetch_rates.py'),
                @('scripts\backfill.py', '--days', "$BackfillDays")
            )) {
            $out = ConvertTo-PlainLines (& $py $wrapper (Join-Path $Repo $step[0]) @($step | Select-Object -Skip 1) 2>&1)
            $code = $LASTEXITCODE
            $summary = ($out -split "`r?`n" | Where-Object { $_ -match '완료|실패|누락|Traceback|Error' } | Select-Object -First 12) -join ' | '
            Write-Log ("{0} 종료코드={1} {2}" -f $step[0], $code, $summary)
            if ($code -ne 0) { Write-Log ("실행 출력:`n" + $out.Trim()) }
        }

        # 콜시작금리 (한국자금중개 PDF). 실패해도 위의 금리 수집 결과는 그대로 올린다
        $callOk = $false
        if (Initialize-Node) {
            $out = ConvertTo-PlainLines (& node (Join-Path $Repo 'scripts\fetch_call_start.js') 2>&1)
            $callOk = ($LASTEXITCODE -eq 0)
            $summary = ($out -split "`r?`n" | Where-Object { $_ -match '콜시작금리|완료|::|Error' } | Select-Object -First 12) -join ' | '
            Write-Log ("scripts\fetch_call_start.js 종료코드={0} {1}" -f $LASTEXITCODE, $summary)
        }

        [void](Invoke-Git add docs/data/history.json docs/data/history.xlsx docs/data/call_start.json)
        & git -C $Repo diff --cached --quiet
        if ($LASTEXITCODE -eq 0) { Write-Log '변경 사항 없음'; $pushed = $true; break }

        $msg = 'chore: update rates (PC {0} KST)' -f (Get-Date -Format 'yyyy-MM-dd HH:mm')
        if ((Invoke-Git commit -m $msg) -ne 0) { Write-Log '커밋 실패'; exit 1 }
        if ($NoPush) { Write-Log '-NoPush: 커밋만 만들고 push 하지 않습니다.'; $pushed = $true; break }
        if ((Invoke-Git push origin main) -eq 0) { Write-Log 'push 완료'; $pushed = $true }
        else { Write-Log "push 실패 (시도 $attempt/2) - 원격 최신으로 다시 수집합니다." }
    }
    if (-not $pushed) { Write-Log '실패: push 하지 못했습니다.'; exit 1 }

    # 최근 5일 기록 중 KOFIA 항목이 아직 비어 있으면 경고한다
    $hist = Get-Content (Join-Path $Repo 'docs\data\history.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $kofia = 'cd91', 'cp1m', 'cp3m', 'corp_aa_1y', 'corp_aa_2y', 'corp_aa_3y', 'treasury_3y'
    $today = Get-Date -Format 'yyyy-MM-dd'
    $recent = $hist.days.PSObject.Properties | Where-Object { $_.Name -le $today } | Sort-Object Name -Descending | Select-Object -First 5
    $missing = @()
    foreach ($d in $recent) {
        foreach ($m in $kofia) {
            if ($d.Value.status.$m -ne 'ok') { $missing += ('{0}:{1}={2}' -f $d.Name, $m, $d.Value.status.$m) }
        }
    }
    if ($missing.Count -gt 0) { Write-Log ('경고: KOFIA 미수집 -> ' + ($missing -join ', ')); exit 3 }
    if (-not $callOk) { Write-Log '경고: 콜시작금리 수집에 실패했습니다 (금리 항목은 모두 ok).'; exit 3 }
    Write-Log '=== 수집 완료 (최근 5일 KOFIA 항목 모두 ok, 콜시작금리 확인) ==='
    exit 0
}
finally {
    $mutex.ReleaseMutex()
}
