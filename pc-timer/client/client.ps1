# =====================================================================
#  아이 PC용: 로그인 화면 + 사용 시간 제한
#  - Windows가 켜지면 전체 화면 로그인 창을 띄웁니다.
#  - 아이가 이름/비밀번호로 로그인하면 관리 서버에 남은 시간을 물어보고 그만큼 쓸 수 있습니다.
#  - 설정은 같은 폴더의 config.json (이 파일은 수정하지 마세요)
# =====================================================================
param(
    [switch]$Resume,   # 감시 작업이 다시 띄울 때: 로그인 상태 이어가기
    [switch]$Test      # 시험 모드: 창 모드, 브라우저 안 닫음, 작업관리자 안 막음
)

$ErrorActionPreference = 'Continue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---------------------------------------------------------------- 설정
$defaults = @{
    ServerUrl          = 'http://관리컴퓨터이름:8787'
    CenterName         = '우리 센터'
    PcName             = ''
    LogoFile           = 'logo.png'
    ShowShutdownButton = $true
    WarnMinutes        = @(5, 1)
    EndAction          = 'Lock'        # Lock | Logoff | Shutdown
    GraceSeconds       = 30
    ExemptUsers        = @()
    Browsers           = @('chrome', 'msedge', 'whale', 'firefox', 'opera', 'brave', 'iexplore')
    DisableTaskManager = $true
    HeartbeatSeconds   = 30
}
$cfg = @{} + $defaults
try {
    $json = Get-Content (Join-Path $ScriptDir 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in $defaults.Keys) { if ($null -ne $json.$k) { $cfg[$k] = $json.$k } }
} catch { }
if ($Test) { $cfg.EndAction = 'Lock'; $cfg.GraceSeconds = 10 }

if (-not $Test -and (@($cfg.ExemptUsers) -contains $env:USERNAME)) { exit }

$mutexName = if ($Test) { 'Local\PCTimerClientTest' } else { 'Local\PCTimerClient' }
$created = $false
$Mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$created)
if (-not $created) { exit }

$ServerUrl = ([string]$cfg.ServerUrl).TrimEnd('/')
$PcName    = if ([string]$cfg.PcName) { ([string]$cfg.PcName).Trim() } else { $env:COMPUTERNAME }

# 이 PC만의 고유 번호: Windows 설치 번호 + 네트워크 카드 주소 (컴퓨터 이름이 같거나 복제된 PC도 구분됨)
function Get-PcId {
    $parts = @()
    try { $parts += [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop).MachineGuid } catch { }
    try {
        $macs = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object {
                ([string]$_.NetworkInterfaceType -in @('Ethernet', 'Wireless80211', 'GigabitEthernet')) -and
                ($_.Description -notmatch 'Virtual|Hyper-V|VMware|VirtualBox|TAP|Bluetooth|Loopback|VPN|WAN Miniport')
            } |
            ForEach-Object { $_.GetPhysicalAddress().ToString() } |
            Where-Object { $_ -and $_ -ne '000000000000' } |
            Sort-Object)
        if ($macs.Count -gt 0) { $parts += $macs[0] }
    } catch { }
    $parts += $env:COMPUTERNAME
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($parts -join '|')))
    return (($hash[0..7] | ForEach-Object { $_.ToString('x2') }) -join '')
}
$PcId = Get-PcId
$GraceSec  = [int]$cfg.GraceSeconds
$HbSec     = [Math]::Max(10, [int]$cfg.HeartbeatSeconds)
$Action    = [string]$cfg.EndAction
$Browsers  = @($cfg.Browsers | ForEach-Object { ([string]$_) -replace '\.exe$', '' })
$WarnList  = @($cfg.WarnMinutes | ForEach-Object { [double]$_ })

$DataDir     = Join-Path $env:ProgramData 'PCTimer'
$SessionFile = Join-Path $DataDir 'session.json'
$RosterFile  = Join-Path $DataDir 'roster.json'    # 관리 컴퓨터가 꺼졌을 때 쓸 명단
$PendingFile = Join-Path $DataDir 'pending.json'   # 관리 컴퓨터에 아직 못 보낸 사용 기록
$LogFile     = Join-Path $DataDir 'log.txt'
try { if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null } } catch { }
try { if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Move-Item $LogFile "$LogFile.old" -Force } } catch { }

function Write-Log([string]$msg) {
    if ($Test) { $msg = "[시험] $msg" }
    try { Add-Content -Path $LogFile -Encoding UTF8 -Value ('{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $env:USERNAME, $msg) } catch { }
}

# 작업 관리자로 로그인 창을 끄지 못하게 (이 Windows 계정에만 적용)
if (-not $Test) {
    try {
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\System'
        if ($cfg.DisableTaskManager) {
            if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
            New-ItemProperty -Path $key -Name 'DisableTaskMgr' -Value 1 -PropertyType DWord -Force | Out-Null
        } elseif (Test-Path $key) {
            Remove-ItemProperty -Path $key -Name 'DisableTaskMgr' -ErrorAction SilentlyContinue
        }
    } catch { }
}

# ---------------------------------------------------------------- 서버 통신
function Invoke-Api([string]$path, [hashtable]$body) {
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 6 -Compress))
        $req = [System.Net.HttpWebRequest]::Create($ServerUrl + $path)
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Timeout = 4000
        $req.ReadWriteTimeout = 4000
        $req.Proxy = $null
        $req.ContentLength = $bytes.Length
        $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd()
        $sr.Close(); $resp.Close()
        return ($txt | ConvertFrom-Json)
    } catch {
        return $null   # 연결 실패
    }
}

# ---------------------------------------------------------------- 로그인 정보 저장 (강제 종료 후 이어가기용)
function Save-SessionFile {
    if ($Test) { return }
    try {
        $o = @{
            mode = $S.Mode; token = $S.Token; name = $S.Name; childId = $S.ChildId
            remainingSec = [int](Get-LocalRemaining); savedTicks = [DateTime]::UtcNow.Ticks
            rid = $S.Rid; recStart = [long]$S.RecStart; recSec = [long](Get-RecSec); okSec = [long](Get-UnreportedSec)
        }
        Set-Content -Path $SessionFile -Value (ConvertTo-Json -InputObject $o -Compress) -Encoding UTF8
    } catch { }
}
function Read-SessionFile {
    try { if (Test-Path $SessionFile) { return (Get-Content $SessionFile -Raw -Encoding UTF8 | ConvertFrom-Json) } } catch { }
    return $null
}
function Remove-SessionFile { try { Remove-Item $SessionFile -Force -ErrorAction SilentlyContinue } catch { } }

# ---------------------------------------------------------------- 관리 컴퓨터가 꺼졌을 때 (오프라인)
function New-Rid { [guid]::NewGuid().ToString('N') }

function Get-WeekStartOf([DateTime]$day) {
    $d = $day.Date
    $off = ([int]$d.DayOfWeek + 6) % 7      # 월요일 = 0
    return $d.AddDays(-$off).ToString('yyyy-MM-dd')
}

function Test-PasswordHash([string]$pw, [string]$stored) {
    try {
        $parts = $stored.Split(':')
        $salt = [Convert]::FromBase64String($parts[0])
        $expected = [Convert]::FromBase64String($parts[1])
        $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($pw, $salt, 10000)
        $actual = $kdf.GetBytes(32)
        $diff = 0
        for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($actual[$i] -bxor $expected[$i]) }
        return ($diff -eq 0)
    } catch { return $false }
}

# 못 보낸 사용 기록 목록
function Read-Pending {
    try {
        if (Test-Path $PendingFile) {
            $x = Get-Content $PendingFile -Raw -Encoding UTF8 | ConvertFrom-Json
            return @($x | Where-Object { $_ })
        }
    } catch { }
    return @()
}
function Write-Pending($list) {
    if ($Test) { return }
    try { Set-Content -Path $PendingFile -Value (ConvertTo-Json -InputObject @($list) -Depth 4 -Compress) -Encoding UTF8 } catch { }
}
function Set-PendingRecord([string]$rid, [string]$childId, [string]$name, [long]$startTicks, [long]$sec, [bool]$open) {
    if ($Test -or -not $childId) { return }
    $list = @(Read-Pending | Where-Object { [string]$_.rid -ne $rid })
    $list += [pscustomobject]@{ rid = $rid; childId = $childId; name = $name; startTicks = $startTicks; sec = $sec; open = $open }
    Write-Pending $list
}
function Close-OpenRecords {
    $list = @(Read-Pending)
    $changed = $false
    foreach ($r in $list) { if ($r.open) { $r.open = $false; $changed = $true } }
    if ($changed) { Write-Pending $list }
}

# 못 보낸 기록을 관리 컴퓨터로 보내기
function Sync-Pending {
    $closed = @(Read-Pending | Where-Object { -not $_.open -and [long]$_.sec -gt 0 })
    if ($closed.Count -eq 0) { return $true }
    $recs = @($closed | ForEach-Object { @{ rid = [string]$_.rid; childId = [string]$_.childId; startTicks = [long]$_.startTicks; sec = [long]$_.sec } })
    $r = Invoke-Api '/api/offline-sync' @{ pc = $PcName; pcId = $PcId; records = $recs }
    if ($null -eq $r -or -not $r.ok) { return $false }
    $done = @($r.synced | ForEach-Object { [string]$_ })
    Write-Pending @(Read-Pending | Where-Object { $done -notcontains [string]$_.rid })
    Write-Log ('관리 컴퓨터에 못 보낸 사용 기록 {0}건 보냄' -f $done.Count)
    return $true
}

# 명단 받아 두기
function Update-Roster {
    $r = Invoke-Api '/api/roster' @{ pcId = $PcId }
    if ($null -eq $r -or -not $r.ok) { return }
    $S.Roster = $r
    if (-not $Test) { try { Set-Content -Path $RosterFile -Value (ConvertTo-Json -InputObject $r -Depth 6 -Compress) -Encoding UTF8 } catch { } }
}
function Get-Roster {
    if ($S.Roster) { return $S.Roster }
    try { if (Test-Path $RosterFile) { $S.Roster = Get-Content $RosterFile -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
    return $S.Roster
}

# 저장된 명단 + 이 PC에서 아직 못 보낸 기록으로 남은 시간 계산
function Get-OfflineRemaining($child) {
    $ros = Get-Roster
    $thisWeek = Get-WeekStartOf (Get-Date)
    if ([string]$ros.weekStart -eq $thisWeek) {
        $base = [Math]::Max(0, [double]$child.weeklySec - [double]$child.usedBaseSec)
        $bonus = [double]$child.bonusSec
    } else {
        $base = [double]$child.weeklySec                       # 월요일이 지났으면 다시 채움
        $bonus = if ($ros.bonusResetsWeekly) { 0 } else { [double]$child.bonusSec }
    }
    $used = 0.0
    foreach ($p in (Read-Pending)) {
        if ([string]$p.childId -ne [string]$child.id) { continue }
        $start = ([DateTime]::new([long]$p.startTicks, [DateTimeKind]::Utc)).ToLocalTime()
        if ((Get-WeekStartOf $start) -eq $thisWeek) { $used += [double]$p.sec }
    }
    return ($base + $bonus - $used)
}

# ---------------------------------------------------------------- 브라우저
function Get-BrowserWindows {
    @(Get-Process -Name $Browsers -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
}
function Stop-Browsers {
    if ($Test) { return }
    Get-Process -Name $Browsers -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- 상태
$S = @{
    Phase    = 'Locked'      # Locked | Active | Ending | Done
    Token    = ''
    Name     = ''
    Remaining = 0.0          # 마지막으로 서버에서 받은 남은 시간(초)
    SyncSw   = New-Object System.Diagnostics.Stopwatch   # 그 뒤로 흐른 시간
    HbSw     = New-Object System.Diagnostics.Stopwatch   # 마지막 서버 확인 이후
    EndSw    = New-Object System.Diagnostics.Stopwatch
    PingSw   = New-Object System.Diagnostics.Stopwatch
    Online   = $true
    Warned   = @{}
    Corner   = 'Bottom'
    Ticks    = 0
    Mode     = ''            # online: 관리 컴퓨터와 연결해서 사용 / offline: 저장된 명단으로 사용
    ChildId  = ''
    OkBase   = 0.0           # online: 관리 컴퓨터에 아직 알리지 못한 사용 시간(초) = OkBase + OkSw
    OkSw     = New-Object System.Diagnostics.Stopwatch
    Rid      = ''            # offline: 이 사용 기록 번호
    RecStart = [long]0
    RecBase  = 0.0           # offline: 기록된 사용 시간(초) = RecBase + RunSw
    RunSw    = New-Object System.Diagnostics.Stopwatch
    RecSaveSw = New-Object System.Diagnostics.Stopwatch
    RosterSw = New-Object System.Diagnostics.Stopwatch
    Roster   = $null
    Fails    = @{}
}
function Get-LocalRemaining { $S.Remaining - $S.SyncSw.Elapsed.TotalSeconds }
function Get-RecSec { if ($S.Mode -eq 'offline') { return ($S.RecBase + $S.RunSw.Elapsed.TotalSeconds) } return 0 }
function Get-UnreportedSec { if ($S.Mode -eq 'online') { return ($S.OkBase + $S.OkSw.Elapsed.TotalSeconds) } return 0 }

function Format-Left([double]$sec) {
    $s = [int][Math]::Ceiling([Math]::Max(0, $sec))
    $m = [int][Math]::Floor($s / 60)
    if ($m -ge 60) { return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($m / 60), ($m % 60), ($s % 60)) }
    return ('{0}:{1:00}' -f $m, ($s % 60))
}
function Format-Minutes([double]$sec) {
    $m = [int][Math]::Floor([Math]::Max(0, $sec) / 60)
    if ($m -ge 60) { return ('{0}시간 {1}분' -f [int][Math]::Floor($m / 60), ($m % 60)) }
    if ($m -lt 1) { return ('{0}초' -f [int][Math]::Max(0, $sec)) }
    return ('{0}분' -f $m)
}

# ---------------------------------------------------------------- 화면
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$FontName = 'Malgun Gothic'
function New-Font([float]$size, [switch]$Bold) {
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    New-Object System.Drawing.Font($FontName, $size, $style)
}
function New-Label([string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [float]$size, [switch]$Bold) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    $l.Font = New-Font $size -Bold:$Bold
    $l.BackColor = [System.Drawing.Color]::Transparent
    return $l
}
$BlockUserClose = {
    param($s, $e)
    if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) { $e.Cancel = $true }
}
$ColorDark  = [System.Drawing.Color]::FromArgb(40, 40, 40)
$ColorWarn  = [System.Drawing.Color]::FromArgb(220, 120, 20)
$ColorRed   = [System.Drawing.Color]::FromArgb(190, 30, 30)
$ColorBlue  = [System.Drawing.Color]::FromArgb(47, 111, 237)
$ColorNavy  = [System.Drawing.Color]::FromArgb(22, 32, 64)
$ColorGray  = [System.Drawing.Color]::FromArgb(110, 115, 130)

# ---- 로그인 화면 (모든 모니터를 덮음)
$LockForm = New-Object System.Windows.Forms.Form
$LockForm.FormBorderStyle = 'None'
$LockForm.StartPosition = 'Manual'
$LockForm.BackColor = $ColorNavy
$LockForm.ShowInTaskbar = $false
if ($Test) {
    $LockForm.FormBorderStyle = 'FixedSingle'
    $LockForm.Text = 'PC 로그인 화면 (시험)'
    $LockForm.ShowInTaskbar = $true
    $LockForm.ClientSize = New-Object System.Drawing.Size(900, 760)
    $LockForm.StartPosition = 'CenterScreen'
    $LockForm.add_FormClosed({ [System.Windows.Forms.Application]::Exit() })
} else {
    $LockForm.TopMost = $true
    $LockForm.Bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $LockForm.add_FormClosing($BlockUserClose)
}

function New-Button([string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [float]$size, [switch]$Primary) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.Font = New-Font $size -Bold:$Primary
    $b.FlatStyle = 'Flat'
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Primary) {
        $b.FlatAppearance.BorderSize = 0
        $b.BackColor = $ColorBlue
        $b.ForeColor = [System.Drawing.Color]::White
    } else {
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 204, 214)
        $b.BackColor = [System.Drawing.Color]::White
        $b.ForeColor = [System.Drawing.Color]::FromArgb(60, 64, 76)
    }
    return $b
}

$CardW = 520
$CardH = 640
$Card = New-Object System.Windows.Forms.Panel
$Card.Size = New-Object System.Drawing.Size($CardW, $CardH)
$Card.BackColor = [System.Drawing.Color]::White
if ($Test) {
    $LockForm.ClientSize = New-Object System.Drawing.Size(900, 760)
    $Card.Location = New-Object System.Drawing.Point(190, 90)
} else {
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $ps = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $cx = [int](($ps.X - $vs.X) + ($ps.Width - $CardW) / 2)
    $cy = [int][Math]::Max(0, ($ps.Y - $vs.Y) + ($ps.Height - $CardH) / 2 + 20)
    $Card.Location = New-Object System.Drawing.Point($cx, $cy)
}
$LockForm.Controls.Add($Card)

# 센터 로고
$Logo = New-Object System.Windows.Forms.PictureBox
$Logo.Location = New-Object System.Drawing.Point(180, 16)
$Logo.Size = New-Object System.Drawing.Size(160, 160)
$Logo.SizeMode = 'Zoom'
$LogoPath = Join-Path $ScriptDir ([string]$cfg.LogoFile)
if ([string]$cfg.LogoFile -and (Test-Path $LogoPath)) {
    try {
        $LogoStream = New-Object System.IO.MemoryStream(, [IO.File]::ReadAllBytes($LogoPath))
        $Logo.Image = [System.Drawing.Image]::FromStream($LogoStream)
    } catch { }
}

$TitleLabel = New-Label ([string]$cfg.CenterName) 0 182 $CardW 42 20 -Bold
$TitleLabel.TextAlign = 'MiddleCenter'
$TitleLabel.ForeColor = [System.Drawing.Color]::FromArgb(30, 120, 40)
$SubLabel = New-Label '이름과 비밀번호를 넣고 로그인하세요' 0 226 $CardW 26 12
$SubLabel.TextAlign = 'MiddleCenter'
$SubLabel.ForeColor = $ColorGray

$NameCaption = New-Label '이름' 60 262 400 24 11
$NameBox = New-Object System.Windows.Forms.TextBox
$NameBox.Location = New-Object System.Drawing.Point(60, 288)
$NameBox.Size = New-Object System.Drawing.Size(400, 40)
$NameBox.Font = New-Font 16
$NameBox.ImeMode = 'Hangul'

$PwCaption = New-Label '비밀번호' 60 338 400 24 11
$PwBox = New-Object System.Windows.Forms.TextBox
$PwBox.Location = New-Object System.Drawing.Point(60, 364)
$PwBox.Size = New-Object System.Drawing.Size(400, 40)
$PwBox.Font = New-Font 16
$PwBox.UseSystemPasswordChar = $true

$LoginBtn = New-Button '로그인' 60 422 400 54 16 -Primary

$MsgLabel = New-Label '' 20 482 480 52 12
$MsgLabel.TextAlign = 'MiddleCenter'
$MsgLabel.ForeColor = $ColorRed

$ShutdownBtn = New-Button '컴퓨터 끄기' 185 540 150 38 11
$ShutdownBtn.Visible = [bool]$cfg.ShowShutdownButton

$StatusLabel = New-Label '' 20 600 480 26 9
$StatusLabel.TextAlign = 'MiddleCenter'
$StatusLabel.ForeColor = $ColorGray

$Card.Controls.AddRange(@($Logo, $TitleLabel, $SubLabel, $NameCaption, $NameBox, $PwCaption, $PwBox, $LoginBtn, $MsgLabel, $ShutdownBtn, $StatusLabel))
$LockForm.AcceptButton = $LoginBtn

$ClockLabel = New-Label '' 0 0 400 56 26 -Bold
$ClockLabel.ForeColor = [System.Drawing.Color]::White
$ClockLabel.TextAlign = 'MiddleCenter'
$ClockLabel.Location = New-Object System.Drawing.Point(([int]($Card.Left + 60)), ([int][Math]::Max(0, $Card.Top - 60)))
$LockForm.Controls.Add($ClockLabel)
if ($Card.Top -lt 56) { $ClockLabel.Visible = $false }

function Set-Msg([string]$text, [switch]$Info) {
    $MsgLabel.ForeColor = if ($Info) { $ColorGray } else { $ColorRed }
    $MsgLabel.Text = $text
}
function Set-Status {
    $StatusLabel.Text = if ($S.Online) { "관리 컴퓨터 연결됨 · $PcName" }
        elseif (Get-Roster) { "관리 컴퓨터 꺼짐 · 저장된 명단으로 로그인할 수 있어요 · $PcName" }
        else { "⚠ 관리 컴퓨터에 연결 안 됨 · $PcName" }
}

# ---- 남은 시간 표시 (오른쪽 아래) + 그만하기 버튼
$Overlay = New-Object System.Windows.Forms.Form
$Overlay.FormBorderStyle = 'None'
$Overlay.TopMost = $true
$Overlay.ShowInTaskbar = $false
$Overlay.StartPosition = 'Manual'
$Overlay.Size = New-Object System.Drawing.Size(340, 66)
$Overlay.BackColor = $ColorDark
$Overlay.Opacity = 0.92
$Overlay.add_FormClosing($BlockUserClose)
$OverlayLabel = New-Label '' 8 4 232 58 13 -Bold
$OverlayLabel.ForeColor = [System.Drawing.Color]::White
$OverlayLabel.TextAlign = 'MiddleCenter'
$StopBtn = New-Object System.Windows.Forms.Button
$StopBtn.Text = '그만하기'
$StopBtn.Location = New-Object System.Drawing.Point(244, 13)
$StopBtn.Size = New-Object System.Drawing.Size(88, 40)
$StopBtn.Font = New-Font 11 -Bold
$StopBtn.FlatStyle = 'Flat'
$StopBtn.BackColor = [System.Drawing.Color]::White
$StopBtn.ForeColor = $ColorDark
$Overlay.Controls.AddRange(@($OverlayLabel, $StopBtn))

function Set-OverlayPosition {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $x = $wa.Right - $Overlay.Width - 12
    $y = if ($S.Corner -eq 'Top') { $wa.Top + 12 } else { $wa.Bottom - $Overlay.Height - 12 }
    $Overlay.Location = New-Object System.Drawing.Point($x, $y)
}
# 글자를 누르면 위/아래로 자리 옮김
$OverlayLabel.add_Click({
    $S.Corner = if ($S.Corner -eq 'Top') { 'Bottom' } else { 'Top' }
    Set-OverlayPosition
})

# ---- 시간 종료 안내창
$EndForm = New-Object System.Windows.Forms.Form
$EndForm.FormBorderStyle = 'None'
$EndForm.TopMost = $true
$EndForm.ShowInTaskbar = $false
$EndForm.StartPosition = 'CenterScreen'
$EndForm.Size = New-Object System.Drawing.Size(760, 330)
$EndForm.BackColor = [System.Drawing.Color]::FromArgb(25, 35, 70)
$EndForm.add_FormClosing($BlockUserClose)
$EndLabel = New-Label '' 0 0 760 330 20 -Bold
$EndLabel.ForeColor = [System.Drawing.Color]::White
$EndLabel.TextAlign = 'MiddleCenter'
$EndForm.Controls.Add($EndLabel)

# ---- 잠깐 떴다 사라지는 알림
function Show-Popup([string]$Text, [int]$Seconds = 8) {
    $f = New-Object System.Windows.Forms.Form
    $f.FormBorderStyle = 'None'
    $f.StartPosition = 'CenterScreen'
    $f.TopMost = $true
    $f.ShowInTaskbar = $false
    $f.Size = New-Object System.Drawing.Size(620, 210)
    $f.BackColor = [System.Drawing.Color]::FromArgb(230, 110, 20)
    $l = New-Object System.Windows.Forms.Label
    $l.Dock = 'Fill'
    $l.TextAlign = 'MiddleCenter'
    $l.ForeColor = [System.Drawing.Color]::White
    $l.Font = New-Object System.Drawing.Font($FontName, 18, [System.Drawing.FontStyle]::Bold)
    $l.Text = $Text + "`n`n(누르면 닫혀요)"
    $f.Controls.Add($l)
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = [Math]::Max(1, $Seconds) * 1000
    $t.add_Tick({ param($s, $e) $s.Stop(); $f.Close() }.GetNewClosure())
    $l.add_Click({ $f.Close() }.GetNewClosure())
    $f.add_FormClosed({ $t.Stop(); $t.Dispose() }.GetNewClosure())
    $f.Tag = $t
    $f.Show()
    $t.Start()
}

# ---------------------------------------------------------------- 단계 전환
function Show-Lock {
    $S.Phase = 'Locked'
    $S.Token = ''; $S.Name = ''; $S.Mode = ''; $S.ChildId = ''
    if ($Overlay.Visible) { $Overlay.Hide() }
    if ($EndForm.Visible) { $EndForm.Hide() }
    $NameBox.Text = ''; $PwBox.Text = ''
    Set-Msg ''
    Set-Status
    if (-not $LockForm.Visible) { $LockForm.Show() }
    $LockForm.WindowState = 'Normal'
    $LockForm.Activate()
    $NameBox.Focus() | Out-Null
}

function Update-Overlay {
    $left = Get-LocalRemaining
    $OverlayLabel.Text = "$($S.Name)`n남은 시간 $(Format-Left $left)"
    $Overlay.BackColor = if ($left -le 60) { $ColorRed } elseif ($left -le 300) { $ColorWarn } else { $ColorDark }
}

# 온라인 사용 시작 (관리 컴퓨터와 연결)
function Start-Active([string]$token, [string]$name, [double]$remaining, [string]$childId, [double]$unreported = 0, [switch]$Welcome) {
    $S.Mode = 'online'
    $S.ChildId = $childId
    $S.OkBase = $unreported
    $S.OkSw.Restart()
    Enter-Active $token $name $remaining -Welcome:$Welcome
}

# 오프라인 사용 시작 (관리 컴퓨터 꺼짐: 이 PC에 기록)
function Start-Offline([string]$childId, [string]$name, [double]$remaining, [string]$rid, [long]$recStart, [double]$recBase = 0, [switch]$Welcome) {
    $S.Mode = 'offline'
    $S.ChildId = $childId
    $S.Rid = $rid
    $S.RecStart = $recStart
    $S.RecBase = $recBase
    $S.RunSw.Restart()
    $S.RecSaveSw.Restart()
    Set-PendingRecord $rid $childId $name $recStart ([long]$recBase) $true
    Enter-Active '' $name $remaining -Welcome:$Welcome
    Write-Log "관리 컴퓨터가 꺼져 있어 이 PC에 기록하며 사용: $name"
}

function Enter-Active([string]$token, [string]$name, [double]$remaining, [switch]$Welcome) {
    $S.Phase = 'Active'
    $S.Token = $token
    $S.Name = $name
    $S.Remaining = $remaining
    $S.SyncSw.Restart()
    $S.HbSw.Restart()
    $S.Warned = @{}
    foreach ($w in $WarnList) { if ($w * 60 -ge $remaining) { $S.Warned["$w"] = $true } }
    Save-SessionFile
    if ($LockForm.Visible) { $LockForm.Hide() }
    Update-Overlay
    if (-not $Overlay.Visible) { Set-OverlayPosition; $Overlay.Show() }
    $Overlay.TopMost = $true
    if ($Welcome) {
        $note = if ($S.Mode -eq 'offline') { "`n(관리 컴퓨터가 꺼져 있어 이 컴퓨터에 기록해요)" } else { '' }
        Show-Popup "$name, 반가워요!`n이번 주 남은 시간: $(Format-Minutes $remaining)$note" 4
    }
    Write-Log ('로그인: {0} (남은 {1}초)' -f $name, [int]$remaining)
}

# 사용 끝: 관리 컴퓨터에 알리거나(온라인), 이 PC에 기록을 닫아 둠(오프라인). 화면 전환은 따로
function Close-ServerSession([string]$reason) {
    if ($S.Mode -eq 'offline') {
        Set-PendingRecord $S.Rid $S.ChildId $S.Name $S.RecStart ([long](Get-RecSec)) $false
        $S.RunSw.Reset()
    } elseif ($S.Token) {
        $r = Invoke-Api '/api/logout' @{ token = $S.Token; reason = $reason }
        if ($null -eq $r -or (-not $r.ok -and [string]$r.error -eq 'expired')) {
            # 관리 컴퓨터가 꺼져서 못 알린 시간은 기록해 뒀다가 나중에 보냄
            $sec = [long](Get-UnreportedSec)
            if ($sec -gt 0) { Set-PendingRecord (New-Rid) $S.ChildId $S.Name ([DateTime]::UtcNow.AddSeconds(-$sec).Ticks) $sec $false }
        }
    }
    $S.Token = ''
    $S.Mode = ''
    Remove-SessionFile
}

function Invoke-EndAction {
    Stop-Browsers
    switch ($Action) {
        'Logoff' {
            $S.Phase = 'Done'; $S.EndSw.Restart()
            Start-Process -FilePath 'shutdown.exe' -ArgumentList '/l', '/f' -WindowStyle Hidden
        }
        'Shutdown' {
            $S.Phase = 'Done'; $S.EndSw.Restart()
            Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s', '/f', '/t', '0' -WindowStyle Hidden
        }
        default { Show-Lock }
    }
}

function Update-EndText {
    $left = [int][Math]::Ceiling($GraceSec - $S.EndSw.Elapsed.TotalSeconds)
    $what = switch ($Action) { 'Logoff' { '로그아웃됩니다' } 'Shutdown' { '컴퓨터가 꺼집니다' } default { '브라우저가 닫히고 처음 화면으로 돌아가요' } }
    $EndLabel.Text = "$($S.Name), 남은 시간을 모두 썼어요!`n`n${left}초 후 $what.`n저장할 것이 있으면 지금 저장하세요."
}

function Start-Ending {
    Write-Log "시간 종료: $($S.Name)"
    Close-ServerSession '시간 다 씀'
    $S.Phase = 'Ending'
    if ($Overlay.Visible) { $Overlay.Hide() }
    $S.EndSw.Restart()
    Update-EndText
    $EndForm.Show()
    $EndForm.TopMost = $true
    $EndForm.Activate()
}

function Invoke-Login {
    $name = $NameBox.Text.Trim()
    $pw = $PwBox.Text
    if (-not $name -or -not $pw) { Set-Msg '이름과 비밀번호를 모두 넣어 주세요.'; return }
    $LoginBtn.Enabled = $false
    Set-Msg '확인하는 중...' -Info
    [System.Windows.Forms.Application]::DoEvents()
    $r = Invoke-Api '/api/login' @{ name = $name; password = $pw; pc = $PcName; pcId = $PcId }
    $LoginBtn.Enabled = $true
    $PwBox.Text = ''
    if ($null -eq $r) {
        $S.Online = $false; Set-Status
        Invoke-OfflineLogin $name $pw
        return
    }
    $S.Online = $true; Set-Status
    if (-not $r.ok) { Set-Msg ([string]$r.message); $PwBox.Focus() | Out-Null; return }
    Start-Active ([string]$r.token) ([string]$r.name) ([double]$r.remainingSec) ([string]$r.childId) -Welcome
}

# 관리 컴퓨터가 꺼져 있을 때: 저장된 명단으로 로그인
function Invoke-OfflineLogin([string]$name, [string]$pw) {
    $ros = Get-Roster
    if (-not $ros) { Set-Msg "관리 컴퓨터에 연결할 수 없어요.`n선생님께 알려 주세요."; return }
    $key = $name.ToLower()
    $f = $S.Fails[$key]
    if ($f -and $f.until -gt [DateTime]::UtcNow) { Set-Msg '비밀번호를 여러 번 틀렸어요. 1분 뒤에 다시 해 보세요.'; return }
    $child = @($ros.children | Where-Object { ([string]$_.name).Trim() -ieq $name }) | Select-Object -First 1
    if (-not $child -or -not (Test-PasswordHash $pw ([string]$child.hash))) {
        if (-not $f) { $f = @{ n = 0; until = [DateTime]::MinValue }; $S.Fails[$key] = $f }
        $f.n = [int]$f.n + 1
        if ($f.n -ge 5) { $f.n = 0; $f.until = [DateTime]::UtcNow.AddMinutes(1) }
        Set-Msg '이름 또는 비밀번호가 맞지 않아요.'
        $PwBox.Focus() | Out-Null
        return
    }
    $S.Fails.Remove($key)
    $rem = Get-OfflineRemaining $child
    if ($rem -le 0) { Set-Msg '이번 주 사용 시간을 모두 썼어요. 월요일에 다시 채워져요.'; return }
    Start-Offline ([string]$child.id) ([string]$child.name) $rem (New-Rid) ([DateTime]::UtcNow.Ticks) 0 -Welcome
}
$LoginBtn.add_Click({ Invoke-Login })

# 컴퓨터 끄기
function Invoke-Shutdown {
    Stop-Browsers
    Write-Log '컴퓨터 끄기'
    if ($Test) { Show-Lock; Show-Popup '시험 모드라서 실제로 끄지는 않아요.' 4; return }
    $S.Phase = 'Done'; $S.EndSw.Restart()
    Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s', '/f', '/t', '0' -WindowStyle Hidden
}
$ShutdownBtn.add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show($LockForm, '컴퓨터를 끌까요?', '컴퓨터 끄기',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes -and $S.Phase -eq 'Locked') { Invoke-Shutdown }
})

# '그만하기' 눌렀을 때 고르는 창: 로그아웃 / 로그아웃하고 컴퓨터 끄기 / 취소
function Show-StopDialog {
    $d = New-Object System.Windows.Forms.Form
    $d.FormBorderStyle = 'FixedDialog'
    $d.Text = '그만하기'
    $d.StartPosition = 'CenterScreen'
    $d.TopMost = $true
    $d.MaximizeBox = $false
    $d.MinimizeBox = $false
    $d.ShowInTaskbar = $false
    $d.BackColor = [System.Drawing.Color]::White
    $d.ClientSize = New-Object System.Drawing.Size(460, 260)
    $l = New-Label "사용을 끝낼까요?`n남은 시간은 저장되고, 브라우저가 닫혀요." 20 16 420 70 13
    $l.TextAlign = 'MiddleCenter'
    $first = if ($Action -eq 'Shutdown') { '로그아웃하고 컴퓨터 끄기' } else { '로그아웃 (다음 친구가 쓸 수 있게)' }
    $b1 = New-Button $first 30 96 400 48 13 -Primary
    $b1.DialogResult = [System.Windows.Forms.DialogResult]::Yes
    $b2 = New-Button '로그아웃하고 컴퓨터 끄기' 30 152 400 42 12
    $b2.DialogResult = [System.Windows.Forms.DialogResult]::No
    $b3 = New-Button '취소 (계속 쓰기)' 30 202 400 42 12
    $b3.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    if ($Action -eq 'Shutdown') { $b2.Visible = $false; $b3.Top = 152; $d.ClientSize = New-Object System.Drawing.Size(460, 210) }
    $d.Controls.AddRange(@($l, $b1, $b2, $b3))
    $d.AcceptButton = $b1
    $d.CancelButton = $b3
    $r = $d.ShowDialog($Overlay)
    $d.Dispose()
    if ($r -eq [System.Windows.Forms.DialogResult]::Yes) { return 'logout' }
    if ($r -eq [System.Windows.Forms.DialogResult]::No) { return 'shutdown' }
    return 'cancel'
}

$StopBtn.add_Click({
    $choice = Show-StopDialog
    if ($choice -eq 'cancel' -or $S.Phase -ne 'Active') { return }
    $left = Get-LocalRemaining
    Write-Log "그만하기($choice): $($S.Name)"
    Close-ServerSession '스스로 그만함'
    if ($choice -eq 'shutdown') { Invoke-Shutdown; return }
    Invoke-EndAction
    if ($S.Phase -eq 'Locked') { Set-Msg "수고했어요! 남은 시간 $(Format-Minutes $left)은 저장됐어요." -Info }
})

# 서버에 사용 중임을 알리고 남은 시간 받아오기
function Sync-Heartbeat {
    $S.HbSw.Restart()
    $r = Invoke-Api '/api/heartbeat' @{ token = $S.Token }
    if ($null -eq $r) { $S.Online = $false; Save-SessionFile; return }   # 연결 끊김: 내 시계로 계속 셈 (못 알린 시간 저장)
    $S.Online = $true
    if (-not $r.ok -and [string]$r.error -eq 'expired' -and $S.ChildId) {
        # 관리 컴퓨터가 오래 꺼졌다 켜져서 로그인이 끊긴 경우: 쫓아내지 않고 이 PC에 기록하며 계속 사용
        $left = Get-LocalRemaining
        $unrep = Get-UnreportedSec
        $S.Token = ''
        Start-Offline $S.ChildId $S.Name $left (New-Rid) ([DateTime]::UtcNow.AddSeconds(-$unrep).Ticks) $unrep
        return
    }
    if (-not $r.ok) {
        Write-Log "서버가 사용을 끝냄: $($r.message)"
        $S.Token = ''
        Remove-SessionFile
        Invoke-EndAction
        Show-Popup ([string]$r.message) 6
        return
    }
    $S.Remaining = [double]$r.remainingSec
    $S.SyncSw.Restart()
    $S.OkBase = 0; $S.OkSw.Restart()   # 여기까지 관리 컴퓨터가 시간을 뺐음
    # 선물로 시간이 늘었으면 경고를 다시 할 수 있게
    foreach ($w in $WarnList) { if ($S.Remaining -gt $w * 60 + 5) { $S.Warned["$w"] = $false } }
    Save-SessionFile
}

# ---------------------------------------------------------------- 1초마다
function Invoke-Tick {
    try {
        $S.Ticks++
        switch ($S.Phase) {
            'Locked' {
                $ClockLabel.Text = (Get-Date).ToString('tt h:mm')
                if ((Get-BrowserWindows).Count -gt 0) { Stop-Browsers }
                if (-not $Test) {
                    if (-not $LockForm.Visible) { $LockForm.Show() }
                    if ($LockForm.WindowState -ne 'Normal') { $LockForm.WindowState = 'Normal' }
                    $LockForm.TopMost = $true
                    if (($S.Ticks % 3) -eq 0 -and [System.Windows.Forms.Form]::ActiveForm -ne $LockForm) { $LockForm.Activate() }
                }
                if (-not $S.PingSw.IsRunning -or $S.PingSw.Elapsed.TotalSeconds -ge 30) {
                    $S.PingSw.Restart()
                    $S.Online = ($null -ne (Invoke-Api '/api/ping' @{}))
                    if ($S.Online) {
                        # 못 보낸 기록부터 보내고, 그다음 명단을 새로 받아 둠
                        $synced = Sync-Pending
                        if ($synced -and (-not $S.RosterSw.IsRunning -or $S.RosterSw.Elapsed.TotalSeconds -ge 120 -or -not $S.Roster)) {
                            Update-Roster; $S.RosterSw.Restart()
                        }
                    }
                    Set-Status
                }
            }
            'Active' {
                if ($S.Mode -eq 'offline') {
                    if ($S.RecSaveSw.Elapsed.TotalSeconds -ge 15) {
                        Set-PendingRecord $S.Rid $S.ChildId $S.Name $S.RecStart ([long](Get-RecSec)) $true
                        Save-SessionFile
                        $S.RecSaveSw.Restart()
                    }
                } else {
                    $hb = $S.HbSw.Elapsed.TotalSeconds
                    if ($hb -ge $HbSec -or ((Get-LocalRemaining) -le 0 -and $hb -ge 5)) { Sync-Heartbeat }
                }
                if ($S.Phase -ne 'Active') { break }

                $left = Get-LocalRemaining
                if ($left -le 0) { Start-Ending; break }
                Update-Overlay
                if (-not $Overlay.Visible) { $Overlay.Show() }
                $Overlay.TopMost = $true

                $crossed = $false
                foreach ($w in $WarnList) {
                    if (-not $S.Warned["$w"] -and $left -le $w * 60) { $S.Warned["$w"] = $true; $crossed = $true }
                }
                if ($crossed) {
                    $m = [int][Math]::Ceiling($left / 60)
                    Show-Popup "남은 시간이 ${m}분이에요.`n저장할 것은 미리 저장하세요."
                }
            }
            'Ending' {
                if ($S.EndSw.Elapsed.TotalSeconds -ge $GraceSec) { Invoke-EndAction }
                else { Update-EndText; $EndForm.TopMost = $true }
            }
            'Done' {
                if ($S.EndSw.Elapsed.TotalSeconds -ge 60) { Invoke-EndAction }   # 끄기 실패 시 재시도
            }
        }
    } catch {
        Write-Log "오류: $_"
    }
}

# ---------------------------------------------------------------- 시작
$saved = if ($Test) { $null } else { Read-SessionFile }
Write-Log ("시작 (이어가기: {0}, 서버: {1})" -f [bool]$Resume, $ServerUrl)
Show-Lock
if ($saved) {
    $elapsed = [Math]::Max(0, ([DateTime]::UtcNow.Ticks - [long]$saved.savedTicks) / 10000000)
    $savedRemain = [double]$saved.remainingSec - $elapsed
    if ($Resume -and [string]$saved.mode -eq 'offline' -and $saved.rid) {
        # 누가 프로그램을 강제로 껐다가 다시 켜진 경우: 오프라인 사용 그대로 이어감
        Start-Offline ([string]$saved.childId) ([string]$saved.name) $savedRemain ([string]$saved.rid) ([long]$saved.recStart) ([double]$saved.recSec + $elapsed)
    } elseif ($Resume -and $saved.token) {
        # 온라인 사용 이어가기
        $r = Invoke-Api '/api/heartbeat' @{ token = [string]$saved.token }
        if ($r -and $r.ok) {
            Start-Active ([string]$saved.token) ([string]$r.name) ([double]$r.remainingSec) ([string]$r.childId)
        } elseif ($null -eq $r) {
            Start-Active ([string]$saved.token) ([string]$saved.name) $savedRemain ([string]$saved.childId) ([double]$saved.okSec + $elapsed)
            $S.Online = $false
        } elseif ([string]$r.error -eq 'expired' -and $saved.childId) {
            $unrep = [double]$saved.okSec + $elapsed
            Start-Offline ([string]$saved.childId) ([string]$saved.name) $savedRemain (New-Rid) ([DateTime]::UtcNow.AddSeconds(-$unrep).Ticks) $unrep
        } else {
            Remove-SessionFile
        }
    } else {
        # 새로 로그인(재부팅 등): 지난 사용은 끝난 것으로 처리
        if ([string]$saved.mode -eq 'offline') {
            Close-OpenRecords
        } elseif ($saved.token) {
            # 꺼져 있던 시간까지 빼지 않도록, 마지막으로 기록된 사용 시간만 따로 보냄
            $null = Invoke-Api '/api/logout' @{ token = [string]$saved.token; reason = '재부팅/재로그인'; charge = $false }
            $sec = [long]$saved.okSec
            if ($sec -gt 0 -and $saved.childId) {
                Set-PendingRecord (New-Rid) ([string]$saved.childId) ([string]$saved.name) ([DateTime]::UtcNow.AddSeconds(-$sec).Ticks) $sec $false
            }
        }
        Remove-SessionFile
    }
}
if (-not $Resume) { Close-OpenRecords }

$Timer = New-Object System.Windows.Forms.Timer
$Timer.Interval = 1000
$Timer.add_Tick({ Invoke-Tick })
$Timer.Start()

$Context = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($Context)
