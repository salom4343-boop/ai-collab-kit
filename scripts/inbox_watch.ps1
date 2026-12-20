<#
  inbox_watch.ps1 — AI 협업 키트 받은함 감시기 (v3.0 초안)

  하는 일
    - 설정한 받은함/보낸함 파일을 IntervalSec 마다 본다 (수정 시각이 바뀐 파일만 연다).
    - 형식에 맞는 새 줄을 "내용 해시"로 찾는다. 줄 수가 아니라 해시라서,
      파일을 정리하거나 새 파일로 바꿔도 새 줄을 놓치지 않고, 같은 줄을 두 번 보내지 않는다.
    - [요청]·[확인]·[급함]·[결과] → 받는 AI를 설정한 명령(예: codex exec)으로 깨운다.
      [공유] → 기록만 (토큰 0).
    - LIMITS_STATUS.md 에서 상태가 '쉼'인 AI는 예비 AI로 돌린다.
    - 파일이 상한(MaxInboxBytes)을 넘으면 하루 한 번 경고를 남긴다.

  실행 (Windows PowerShell 5.1+)
    powershell -ExecutionPolicy Bypass -File .\inbox_watch.ps1 -ConfigPath .\inbox_watch.config.json
    -Once   : 한 번만 돌고 끝 (작업 스케줄러에서 1분마다 돌릴 때)
    -DryRun : 깨우지 않고 무엇을 보낼지 로그만

  주의
    - 이 파일은 UTF-8 (BOM 포함)으로 저장해야 PowerShell 5.1에서 한글이 깨지지 않는다.
    - 처음 실행하면 지금 있는 줄은 모두 '본 것'으로 표시만 하고 보내지 않는다(폭주 방지).
#>
param(
  [string]$ConfigPath = (Join-Path $PSScriptRoot 'inbox_watch.config.json'),
  [switch]$Once,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$LineRegex = '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2})\]\[([^\]]+?)→([^\]]+)\]\[(요청|확인|급함|결과|공유)\]\s*(.*)$'
# 번호 양식: [날짜] #MMDD-번호 [태그] 보낸이→받는이 | 할 일 | 경로 | 기한 | 검수자  (날짜 생략 가능)
$LineRegex2 = '^(?:\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2})\]\s*)?#\d{4}-\d+\s*\[(요청|확인|급함|결과|공유|받음)\]\s*([^|→]+?)\s*→\s*([^|]+?)\s*(?:\|.*)?$'

# ---------- 설정 ----------
$cfg = Get-Content -Raw -Encoding UTF8 $ConfigPath | ConvertFrom-Json
if (-not $cfg.IntervalSec)         { $cfg | Add-Member IntervalSec 30 }
if (-not $cfg.MaxInboxBytes)       { $cfg | Add-Member MaxInboxBytes 3072 }
if (-not $cfg.RetentionDays)       { $cfg | Add-Member RetentionDays 90 }
if (-not $cfg.IgnoreOlderThanDays) { $cfg | Add-Member IgnoreOlderThanDays 7 }
New-Item -ItemType Directory -Force -Path $cfg.LogDir | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path $cfg.StateFile) | Out-Null

function Write-Log([string]$msg) {
  $f = Join-Path $cfg.LogDir ('inbox_watch_' + (Get-Date -Format 'yyyyMMdd') + '.log')
  Add-Content -Path $f -Encoding UTF8 -Value ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $msg)
}

function Get-LineHash([string]$text) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($text.Trim())
  return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').Substring(0, 32)
}

# ---------- 상태 (본 줄 해시) ----------
$state = @{}
$firstRun = -not (Test-Path $cfg.StateFile)
if (-not $firstRun) {
  $raw = Get-Content -Raw -Encoding UTF8 $cfg.StateFile | ConvertFrom-Json
  foreach ($p in $raw.PSObject.Properties) { $state[$p.Name] = $p.Value }
}
function Save-State {
  $tmp = $cfg.StateFile + '.tmp'
  ($state | ConvertTo-Json -Depth 3 -Compress) | Set-Content -Encoding UTF8 -Path $tmp
  Move-Item -Force $tmp $cfg.StateFile
}

# ---------- 한도 상태판 ----------
function Get-Limits {
  $map = @{}
  if (-not $cfg.LimitsFile -or -not (Test-Path $cfg.LimitsFile)) { return $map }
  foreach ($l in (Get-Content -Encoding UTF8 $cfg.LimitsFile)) {
    if ($l -notmatch '^\|') { continue }
    $c = $l.Trim('|').Split('|') | ForEach-Object { $_.Trim() }
    if ($c.Count -ge 5 -and $c[0] -ne 'AI' -and $c[0] -notmatch '^-+$') {
      $map[$c[0]] = @{ Status = $c[3]; Backup = $c[4] }
    }
  }
  return $map
}

function Resolve-Agent([string]$name, $limits) {
  $target = $name
  if ($limits.ContainsKey($target) -and $limits[$target].Status -eq '쉼' -and $limits[$target].Backup) {
    Write-Log "한도: $target 쉼 → $($limits[$target].Backup)"
    $target = $limits[$target].Backup
  }
  if (-not ($cfg.Agents.PSObject.Properties.Name -contains $target)) { $target = $cfg.DefaultAgent }
  return $target
}

function Quote-Arg([string]$a) { '"' + ($a -replace '"', '\"') + '"' }

function Invoke-Agent([string]$agent, [string]$prompt) {
  $a = $cfg.Agents.$agent
  $args2 = @($a.Args | ForEach-Object { Quote-Arg ([string]$_).Replace('{prompt}', $prompt) })
  if ($DryRun) { Write-Log "DRYRUN → $agent : $($a.Command) $($args2 -join ' ')"; return $true }
  $out = Join-Path $cfg.LogDir ("run_{0}_{1}.log" -f $agent, (Get-Date -Format 'yyyyMMdd_HHmmss'))
  $sp = @{ FilePath = $a.Command; ArgumentList = $args2; NoNewWindow = $true; PassThru = $true
           RedirectStandardOutput = $out; RedirectStandardError = ($out + '.err') }
  if ($a.WorkDir) { $sp.WorkingDirectory = $a.WorkDir }
  try { Start-Process @sp | Out-Null; return $true }
  catch { Write-Log "실패 → $agent : $($_.Exception.Message)"; return $false }
}

# ---------- 한 주기 ----------
$lastWrite = @{}
function Invoke-Cycle {
  $limits = Get-Limits
  $today = Get-Date -Format 'yyyy-MM-dd'
  $cutoff = (Get-Date).AddDays(-[int]$cfg.IgnoreOlderThanDays)
  $changed = $false

  foreach ($file in $cfg.WatchFiles) {
    if (-not (Test-Path $file)) { continue }
    $info = Get-Item $file
    if ($lastWrite[$file] -eq $info.LastWriteTimeUtc) { continue }
    $lastWrite[$file] = $info.LastWriteTimeUtc
    $base = Split-Path $file -Leaf

    if ($info.Length -gt $cfg.MaxInboxBytes -and -not $state.ContainsKey("cap|$base|$today")) {
      Write-Log "상한 초과: $base $($info.Length)B > $($cfg.MaxInboxBytes)B — 처리완료로 옮길 것"
      $state["cap|$base|$today"] = @{ t = $today; st = 'cap' }; $changed = $true
    }

    foreach ($line in (Get-Content -Encoding UTF8 $file)) {
      $m = [regex]::Match($line.Trim(), $LineRegex)
      if ($m.Success) { $dt = $m.Groups[1].Value; $toList = $m.Groups[3].Value; $tag = $m.Groups[4].Value }
      else {
        $m = [regex]::Match($line.Trim(), $LineRegex2)
        if (-not $m.Success) { continue }
        $dt = $m.Groups[1].Value; $tag = $m.Groups[2].Value; $toList = $m.Groups[4].Value
      }
      $h = Get-LineHash $line
      if ($state.ContainsKey($h) -and $state[$h].st -ne 'retry') { continue }

      $when = if ($dt) { [datetime]::ParseExact($dt, 'yyyy-MM-dd HH:mm', $null) } else { Get-Date }
      $now = Get-Date -Format 'yyyy-MM-dd HH:mm'
      $changed = $true

      if ($firstRun)        { $state[$h] = @{ t = $now; st = 'baseline' }; continue }
      if ($when -lt $cutoff) { $state[$h] = @{ t = $now; st = 'stale' }; Write-Log "오래된 줄 건너뜀: $line"; continue }
      if ($cfg.LogOnlyTags -contains $tag -or $tag -eq '받음') { $state[$h] = @{ t = $now; st = 'logged' }; Write-Log "기록만 [$tag] $base : $line"; continue }

      $ok = $true
      foreach ($to in ($toList -split ',')) {
        $agent = Resolve-Agent $to.Trim() $limits
        $prompt = ([string]$cfg.PromptTemplate).Replace('{inbox}', $base).Replace('{line}', $line.Trim())
        if (-not (Invoke-Agent $agent $prompt)) { $ok = $false }
        else { Write-Log "전달 [$tag] $base → $agent" }
        if ($limits.ContainsKey($agent) -and $limits[$agent].Status -eq '주의') { Write-Log "주의: $agent 사용량 80%+" }
      }
      if ($tag -eq '급함' -and $cfg.NotifyAgent) { Invoke-Agent $cfg.NotifyAgent ("[급함] " + $line.Trim()) | Out-Null }

      $tries = 1; if ($state.ContainsKey($h) -and $state[$h].n) { $tries = [int]$state[$h].n + 1 }
      if ($ok) { $state[$h] = @{ t = $now; st = 'sent' } }
      elseif ($tries -ge 3) { $state[$h] = @{ t = $now; st = 'failed'; n = $tries }; Write-Log "3회 실패, 중단: $line" }
      else { $state[$h] = @{ t = $now; st = 'retry'; n = $tries }; $lastWrite.Remove($file) }
    }
  }

  # 오래된 해시 정리 (보존 기간이 지난 것만)
  $old = (Get-Date).AddDays(-[int]$cfg.RetentionDays).ToString('yyyy-MM-dd')
  foreach ($k in @($state.Keys)) { if ([string]$state[$k].t -lt $old) { $state.Remove($k); $changed = $true } }

  if ($changed) { Save-State }
  if ($firstRun) { Write-Log "첫 실행: 기존 줄 $($state.Count)개를 본 것으로 표시"; $script:firstRun = $false }
}

# ---------- 실행 ----------
$mutex = New-Object System.Threading.Mutex($false, 'Global\AICollabInboxWatch')
if (-not $mutex.WaitOne(0)) { Write-Log '이미 실행 중 — 종료'; exit 0 }
try {
  Write-Log "시작 (파일 $($cfg.WatchFiles.Count)개, $($cfg.IntervalSec)초, DryRun=$DryRun)"
  do {
    try { Invoke-Cycle } catch { Write-Log "오류: $($_.Exception.Message)" }
    if (-not $Once) { Start-Sleep -Seconds $cfg.IntervalSec }
  } while (-not $Once)
} finally { $mutex.ReleaseMutex() }
