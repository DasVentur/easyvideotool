<# :
@echo off
:: ====================================================
::  VIDEO TOOL — обрізка, Discord, звук, склеювання, GIF, H.265
::  by dasventur & Claude · https://github.com/DasVentur/easyvideotool
:: ====================================================
chcp 65001 >nul
set "VT_SCRIPT=%~f0"
set "VT_N=0"
:vt_args
if "%~1"=="" goto vt_run
set /a VT_N+=1
set "VT_ARG%VT_N%=%~1"
shift
goto vt_args
:vt_run
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (Get-Content -LiteralPath $env:VT_SCRIPT -Raw -Encoding UTF8)"
:: код 98 = скачано оновлення: підміняємо файл і перезапускаємось (весь блок читається одразу, тому підміна безпечна)
if %errorlevel% equ 98 (
    move /y "%VT_SCRIPT%.new" "%VT_SCRIPT%" >nul
    start "" "%VT_SCRIPT%"
    exit /b
)
:: якщо PowerShell впав і сам не показав помилку — не закриваємо вікно
if %errorlevel% neq 0 if %errorlevel% neq 99 (
    echo.
    echo [X] Скрипт завершився з помилкою, код %errorlevel%
    pause
)
exit /b
#>

# ================= PowerShell-частина =================
$ErrorActionPreference = 'Stop'
$Inv = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}

trap {
    try { [Console]::CursorVisible = $true } catch {}
    Write-Host "`n[X] Помилка: $($_.Exception.Message)" -ForegroundColor Red
    if ($_.InvocationInfo) {
        Write-Host "    Рядок $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())" -ForegroundColor DarkGray
    }
    Read-Host "`nНатисни Enter, щоб закрити" | Out-Null
    exit 99
}

$ToolDir = Join-Path $env:LOCALAPPDATA 'dasventur\ffmpeg'
$TmpDir  = Join-Path $env:LOCALAPPDATA 'dasventur\tmp'
$Version = '2.1'
$Repo    = 'DasVentur/easyvideotool'
$StateDir = Join-Path $env:LOCALAPPDATA 'dasventur'
$Host.UI.RawUI.WindowTitle = "Video Tool v$Version by dasventur & Claude"
$CpuEnc = @{
    h264 = @{ Kind = 'cpu'; IsCpu = $true; Name = 'процесор (x264)'; Enc = 'libx264' }
    hevc = @{ Kind = 'cpu'; IsCpu = $true; Name = 'процесор (x265)'; Enc = 'libx265' }
}
$script:EncCache = @{}
$script:EncList = $null
$script:FFVer = ''
$script:MenuStart = 0
$script:CurrentFile = $null
$script:FreshDrop = $false
$script:Dropped = @()
$script:Section = ''
$script:FFNote = $null

# ======================= Утиліти =======================
function Fail($msg) {
    Write-Host "`n[X] $msg" -ForegroundColor Red
    Read-Host "`nНатисни Enter, щоб закрити" | Out-Null
    exit 99
}

function Pause-Key([string]$msg = 'Натисни будь-яку клавішу, щоб продовжити...') {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
    Write-Host "`n  $msg" -ForegroundColor DarkGray
    [void][Console]::ReadKey($true)
}

# Закриття: Enter — одразу, або через $sec секунд
function Wait-Close([int]$sec = 3) {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
    for ($i = $sec; $i -gt 0; $i--) {
        Write-Host "`r  Закриття через $i с... (Enter — закрити зараз) " -NoNewline -ForegroundColor DarkGray
        $until = (Get-Date).AddSeconds(1)
        while ((Get-Date) -lt $until) {
            if ([Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'Enter') { Write-Host ''; return }
            Start-Sleep -Milliseconds 50
        }
    }
    Write-Host ''
}

# Видалення файлу через .NET: Remove-Item ламається на коротких шляхах типу C:\Users\6145~1
function Remove-FileSafe([string]$path) {
    try { if ($path -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) } } catch {}
}

function Get-FileSize([string]$path) {
    try { if ($path -and [IO.File]::Exists($path)) { return (New-Object IO.FileInfo($path)).Length } } catch {}
    return 0
}
function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return '{0} ГБ' -f ($bytes / 1GB).ToString('0.00', $Inv) }
    return '{0} МБ' -f ($bytes / 1MB).ToString('0.0', $Inv)
}

# Розбиває текст на рядки заданої ширини (максимум $Max рядків)
function Wrap-Text([string]$Text, [int]$Width, [int]$Max) {
    if (-not $Text) { return }
    $lines = New-Object System.Collections.Generic.List[string]
    $cur = ''
    foreach ($word in ($Text -split '\s+')) {
        if (-not $word) { continue }
        if ($cur.Length -eq 0) { $cur = $word }
        elseif ($cur.Length + 1 + $word.Length -le $Width) { $cur += ' ' + $word }
        else { $lines.Add($cur); $cur = $word }
    }
    if ($cur) { $lines.Add($cur) }
    if ($lines.Count -gt $Max) {
        $lines = $lines.GetRange(0, $Max)
        $last = $lines[$Max - 1]
        if ($last.Length -gt $Width - 1) { $last = $last.Substring(0, $Width - 1) }
        $lines[$Max - 1] = $last + '…'
    }
    return $lines.ToArray()
}

function Get-ConWidth {
    try { return [math]::Max(40, [math]::Min([Console]::WindowWidth, [Console]::BufferWidth) - 1) } catch { return 79 }
}

function Plural([int]$n, $one, $few, $many) {
    $m10 = $n % 10; $m100 = $n % 100
    if ($m10 -eq 1 -and $m100 -ne 11) { return "$n $one" }
    if ($m10 -ge 2 -and $m10 -le 4 -and ($m100 -lt 12 -or $m100 -gt 14)) { return "$n $few" }
    return "$n $many"
}

# "90" / "1:30" / "01:02:03" / "1:30.5" -> секунди
function ConvertTo-Seconds([string]$s) {
    $s = $s.Trim().Replace(',', '.')
    $parts = $s.Split(':')
    if ($parts.Count -gt 3) { return $null }
    $total = 0.0
    foreach ($p in $parts) {
        $v = 0.0
        if (-not [double]::TryParse($p, [Globalization.NumberStyles]::Float, $Inv, [ref]$v) -or $v -lt 0) { return $null }
        $total = $total * 60 + $v
    }
    return $total
}

# "1" / "0.5" / "150%" -> множник гучності
function ConvertTo-Volume([string]$s) {
    $s = $s.Trim().Replace(',', '.')
    $pct = $s.EndsWith('%')
    if ($pct) { $s = $s.TrimEnd('%').Trim() }
    $v = 0.0
    if (-not [double]::TryParse($s, [Globalization.NumberStyles]::Float, $Inv, [ref]$v) -or $v -lt 0 -or $v -gt 20) { return $null }
    if ($pct) { $v = $v / 100 }
    return $v
}

function Format-Time([double]$sec) {
    $t = [TimeSpan]::FromSeconds($sec)
    '{0:00}:{1:00}:{2:00}.{3:000}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds, $t.Milliseconds
}
function Format-Short([double]$sec) {
    $t = [TimeSpan]::FromSeconds([math]::Max(0, $sec))
    if ($t.TotalHours -ge 1) { return '{0}:{1:00}:{2:00}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }
    return '{0:00}:{1:00}' -f $t.Minutes, $t.Seconds
}
function Format-Elapsed([double]$sec) {
    if ($sec -lt 60) { return '{0} с' -f $sec.ToString('0.0', $Inv) }
    $t = [TimeSpan]::FromSeconds($sec)
    if ($t.TotalHours -ge 1) { return '{0} год {1} хв {2} с' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }
    return '{0} хв {1} с' -f $t.Minutes, $t.Seconds
}
function Format-Stamp([double]$sec) {
    $t = [TimeSpan]::FromSeconds($sec)
    '{0:00}-{1:00}-{2:00}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds
}
function Num([double]$x) { $x.ToString('0.###', $Inv) }

function Get-FreePath($dir, $name, $ext) {
    $out = Join-Path $dir ($name + $ext)
    $i = 2
    while (Test-Path -LiteralPath $out) { $out = Join-Path $dir ('{0}_{1}{2}' -f $name, $i, $ext); $i++ }
    return $out
}

# Якщо перекодовуємо в «дивний» контейнер (webm/avi) — краще mkv, він приймає все
function Get-OutExt([string]$ext, [bool]$reencode) {
    if (-not $reencode -or $ext -in '.mp4', '.mkv', '.mov', '.m4v') { return $ext }
    return '.mkv'
}
function Get-MovFlags([string]$ext) {
    if ($ext -in '.mp4', '.mov', '.m4v') { return @('-movflags', '+faststart') }
    return @()
}

# ===================== Інтерфейс =====================
function Show-Header([string]$Sub) {
    Clear-Host
    $w = 40
    $rows = @(
        @("VIDEO TOOL  v$Version", 'Cyan'),
        @('by dasventur & Claude', 'Gray')
    )
    if ($script:FFVer) { $rows += ,@("ffmpeg $($script:FFVer)", 'DarkGray') }
    Write-Host ''
    Write-Host ('  ╔' + ('═' * $w) + '╗') -ForegroundColor DarkCyan
    foreach ($row in $rows) {
        $t = $row[0]
        $l = [int][math]::Floor(($w - $t.Length) / 2); $r = $w - $t.Length - $l
        Write-Host '  ║' -NoNewline -ForegroundColor DarkCyan
        Write-Host ((' ' * $l) + $t + (' ' * $r)) -NoNewline -ForegroundColor $row[1]
        Write-Host '║' -ForegroundColor DarkCyan
    }
    Write-Host ('  ╚' + ('═' * $w) + '╝') -ForegroundColor DarkCyan
    if ($Sub) { Write-Host "`n  » $Sub" -ForegroundColor Yellow }
    Write-Host ''
}

# Меню зі стрілками. Пункт може мати опис: 'Назва|пояснення'.
# Опис вибраного пункту показується під меню. Повертає індекс або -1 (Esc)
function Show-Menu([string[]]$Items, [int]$Sel = 0) {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
    $n = $Items.Count
    if ($Sel -lt 0 -or $Sel -ge $n) { $Sel = 0 }
    $names = @(); $descs = @()
    foreach ($it in $Items) {
        $p = $it.Split([char]'|', 2)
        $names += $p[0]
        if ($p.Count -gt 1) { $descs += $p[1] } else { $descs += '' }
    }
    $conW = Get-ConWidth
    $descRows = 0; if (@($descs | Where-Object { $_ }).Count -gt 0) { $descRows = 3 }
    $wrapped = @(foreach ($desc in $descs) { ,@(Wrap-Text $desc ($conW - 6) $descRows) })
    $labels = @(for ($i = 0; $i -lt $n; $i++) { ' {0}  {1} ' -f ($i + 1), $names[$i] })
    $w = ($labels | Measure-Object -Property Length -Maximum).Maximum + 2
    $w = [math]::Min($w, $conW - 4)

    $mid = 0; if ($descRows -gt 0) { $mid = $descRows + 1 }
    $total = $n + $mid + 3
    for ($i = 0; $i -lt $total - 1; $i++) { Write-Host '' }
    Write-Host '  ↑↓ вибір · Enter ок · Esc назад' -ForegroundColor DarkGray
    $start = [Console]::CursorTop - $total
    $script:MenuStart = $start
    $top = $start + 1

    $cv = $true
    try { $cv = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch {}
    try {
        while ($true) {
            for ($i = 0; $i -lt $n; $i++) {
                [Console]::SetCursorPosition(0, $top + $i)
                $t = $labels[$i]
                if ($t.Length -gt $w) { $t = $t.Substring(0, $w) }
                $t = $t.PadRight($w)
                if ($i -eq $Sel) {
                    Write-Host '  ' -NoNewline
                    Write-Host ('>' + $t) -NoNewline -ForegroundColor Black -BackgroundColor Cyan
                } else {
                    Write-Host ('   ' + $t) -NoNewline -ForegroundColor Gray
                }
            }
            if ($descRows -gt 0) {
                $dl = @($wrapped[$Sel])
                for ($j = 0; $j -lt $descRows; $j++) {
                    [Console]::SetCursorPosition(0, $top + $n + 1 + $j)
                    $t = ''
                    if ($j -lt $dl.Count -and $dl[$j]) { $t = '    ' + $dl[$j] }
                    Write-Host $t.PadRight($conW).Substring(0, $conW) -NoNewline -ForegroundColor DarkYellow
                }
            }
            [Console]::SetCursorPosition(0, $start + $total)
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq 'UpArrow')   { $Sel = ($Sel - 1 + $n) % $n; continue }
            if ($k.Key -eq 'DownArrow') { $Sel = ($Sel + 1) % $n; continue }
            if ($k.Key -eq 'Enter')     { return $Sel }
            if ($k.Key -eq 'Escape')    { return -1 }
            $d = [int]$k.KeyChar - 48
            if ($d -ge 1 -and $d -le $n) { $Sel = $d - 1; return $Sel }
        }
    } finally {
        try { [Console]::CursorVisible = $cv } catch {}
    }
}

# Рядок вводу з підтримкою Esc (повертає $null)
function Read-Input([string]$Prompt, [string]$Hint = '') {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
    Write-Host "  $Prompt" -NoNewline -ForegroundColor White
    if ($Hint) { Write-Host " ($Hint)" -NoNewline -ForegroundColor DarkGray }
    Write-Host ': ' -NoNewline
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq 'Enter')  { Write-Host ''; return $sb.ToString() }
        if ($k.Key -eq 'Escape') { Write-Host ''; return $null }
        if ($k.Key -eq 'Backspace') {
            if ($sb.Length -gt 0) { [void]$sb.Remove($sb.Length - 1, 1); [Console]::Write("`b `b") }
            continue
        }
        $ch = $k.KeyChar
        if (-not [char]::IsControl($ch)) { [void]$sb.Append($ch); [Console]::Write($ch) }
    }
}

# Час: $null = Esc, порожньо = $default
function Read-Time($Prompt, $Hint, [double]$Default) {
    while ($true) {
        $s = Read-Input $Prompt $Hint
        if ($null -eq $s) { return $null }
        if ([string]::IsNullOrWhiteSpace($s)) { return $Default }
        $v = ConvertTo-Seconds $s
        if ($null -ne $v) { return $v }
        Write-Host '    Не зрозумів час. Приклади: 90 | 1:30 | 01:02:03 | 1:30.5' -ForegroundColor Yellow
    }
}

# Відрізок «з … по …». Повертає @{Start; End; Len} або $null (Esc)
function Read-Range($info, [string]$EndHint = 'Enter = до кінця') {
    $dur = $info.Duration
    Write-Host "`n  Формат часу: 90 | 1:30 | 01:02:03 | 1:30.5   ·  Esc — назад`n" -ForegroundColor DarkGray
    while ($true) {
        $start = Read-Time 'Початок' 'Enter = з самого початку' 0
        if ($null -eq $start) { return $null }
        $end = Read-Time 'Кінець ' $EndHint (-1)
        if ($null -eq $end) { return $null }
        if ($end -lt 0) { $end = $null }
        if ($null -ne $dur -and $start -ge $dur) { Write-Host '    Початок за межами відео, спробуй ще раз.' -ForegroundColor Yellow; continue }
        if ($null -ne $end -and $end -le $start) { Write-Host '    Кінець має бути пізніше за початок.' -ForegroundColor Yellow; continue }
        if ($null -ne $end -and $null -ne $dur -and $end -ge $dur) { $end = $null }
        $len = $null
        if ($null -ne $end) { $len = $end - $start } elseif ($null -ne $dur) { $len = $dur - $start }
        return @{ Start = $start; End = $end; Len = $len }
    }
}

function Pick-File([string]$Title, [switch]$Multi) {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = $Title
    $dlg.Multiselect = [bool]$Multi
    $dlg.Filter = 'Відео (*.mp4;*.mkv;*.mov;*.m4v;*.avi;*.webm;*.ts)|*.mp4;*.mkv;*.mov;*.m4v;*.avi;*.webm;*.ts|Усі файли (*.*)|*.*'
    if ($script:CurrentFile) { $dlg.InitialDirectory = [IO.Path]::GetDirectoryName($script:CurrentFile) }
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }
    try { $res = $dlg.ShowDialog($owner) } finally { $owner.Dispose() }
    if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return @() }
    $files = @($dlg.FileNames | Sort-Object)
    $script:CurrentFile = $files[0]
    return $files
}

function Open-InFolder($path) {
    Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $path)
}

# Меню «що далі» після успішної операції
function Show-Done($out, [string[]]$Extra = @()) {
    $homeItem = 'Головне меню|Повернутися до вибору дії.'
    if (-not $out -or -not [IO.File]::Exists($out)) {
        $items = @($Extra) + @($homeItem)
        $c = Show-Menu $items
        if ($c -lt 0 -or $c -eq $items.Count - 1) { return -1 }
        return $c
    }
    $items = @($Extra) + @('Показати файл у папці|Відкриє Провідник і одразу виділить готовий файл.', $homeItem)
    $sel = 0
    while ($true) {
        $c = Show-Menu $items $sel
        if ($c -eq $items.Count - 2) {
            Open-InFolder $out
            $sel = $c
            [Console]::SetCursorPosition(0, $script:MenuStart)
            continue
        }
        if ($c -lt 0 -or $c -eq $items.Count - 1) { return -1 }
        return $c
    }
}

# ================ ffmpeg: пошук і автоскачування ================
function Find-Tool($name) {
    $here = Join-Path ([IO.Path]::GetDirectoryName($env:VT_SCRIPT)) "$name.exe"
    if (Test-Path -LiteralPath $here) { return $here }
    $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Path }
    $local = Join-Path $ToolDir "$name.exe"
    if (Test-Path -LiteralPath $local) { return $local }
    return $null
}

function Install-FFmpeg {
    Show-Header 'ПЕРШИЙ ЗАПУСК'
    Write-Host '  На цьому компі не знайшов ffmpeg, а без нього нічого не вийде.' -ForegroundColor Yellow
    Write-Host '  Можу скачати його сам (~100–200 МБ). Це один раз, далі запускатиметься одразу.'
    Write-Host "  Куди: $ToolDir" -ForegroundColor DarkGray
    $c = Show-Menu @('Скачати автоматично|Скачає ffmpeg з GitHub у папку AppData. Це один раз — далі все працюватиме без інтернету.', 'Вийти|Закрити, нічого не качаючи.')
    if ($c -ne 0) { exit 0 }

    New-Item -ItemType Directory -Force -Path $ToolDir | Out-Null
    [void][IO.Directory]::CreateDirectory($TmpDir)
    $zip = Join-Path $TmpDir ('vt_ffmpeg_{0}.zip' -f [guid]::NewGuid().ToString('N'))
    # Джерела по черзі: спершу GitHub (швидкий CDN), сайт gyan.dev — в останню чергу
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
    $srcs = New-Object System.Collections.Generic.List[object]
    Write-Host "`n  Шукаю найсвіжішу збірку на GitHub..." -ForegroundColor DarkGray
    try {
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/GyanD/codexffmpeg/releases/latest' -Headers @{ 'User-Agent' = 'video-tool-dasventur' } -TimeoutSec 15
        $asset = @($rel.assets) | Where-Object { $_.name -like '*essentials_build.zip' } | Select-Object -First 1
        if ($asset) { $srcs.Add(@{ Name = "GitHub · GyanD $($rel.tag_name)"; Url = $asset.browser_download_url }) }
    } catch {}
    $srcs.Add(@{ Name = 'GitHub · BtbN'; Url = 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' })
    $srcs.Add(@{ Name = 'gyan.dev'; Url = 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' })

    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    foreach ($src in $srcs) {
        $u = $src.Url
        Write-Host "`n  Качаю з $($src.Name)" -ForegroundColor Cyan
        Write-Host "  $u" -ForegroundColor DarkGray
        $ok = $false
        if (Test-Path -LiteralPath $curl) {
            # якщо швидкість < 100 КБ/с протягом 20 с — кидаємо й беремо наступне джерело
            & $curl -L --fail --retry 2 --connect-timeout 20 --speed-limit 102400 --speed-time 20 -# -o $zip $u
            $ok = ($LASTEXITCODE -eq 0)
        } else {
            Write-Host '  (без прогресу, зачекай пару хвилин...)' -ForegroundColor DarkGray
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                (New-Object Net.WebClient).DownloadFile($u, $zip); $ok = $true
            } catch { $ok = $false }
        }
        if ($ok -and [IO.File]::Exists($zip) -and (New-Object IO.FileInfo($zip)).Length -gt 10MB) {
            Write-Host '  Розпаковую...' -ForegroundColor Cyan
            try {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $z = [IO.Compression.ZipFile]::OpenRead($zip)
                try {
                    foreach ($e in $z.Entries) {
                        if ($e.Name -in 'ffmpeg.exe', 'ffprobe.exe' -and $e.FullName -match '/bin/') {
                            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, (Join-Path $ToolDir $e.Name), $true)
                        }
                    }
                } finally { $z.Dispose() }
            } catch { Write-Host "  Не вдалося розпакувати: $($_.Exception.Message)" -ForegroundColor Yellow }
        }
        Remove-FileSafe $zip
        if ((Test-Path -LiteralPath (Join-Path $ToolDir 'ffmpeg.exe')) -and (Test-Path -LiteralPath (Join-Path $ToolDir 'ffprobe.exe'))) {
            Write-Host "`n  [OK] ffmpeg встановлено!" -ForegroundColor Green
            Start-Sleep -Milliseconds 800
            return
        }
        Write-Host '  З цього джерела не вийшло (або дуже повільно) — пробую інше...' -ForegroundColor Yellow
    }
    Fail 'Не вдалося скачати ffmpeg. Перевір інтернет або поклади ffmpeg.exe і ffprobe.exe поруч зі скриптом.'
}

# ================ Інформація про файл ================
function Get-Info([string]$file) {
    $raw = & $ffprobe -v error -print_format json -show_format -show_streams -i $file
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
    $j = ($raw -join "`n") | ConvertFrom-Json
    $streams = @($j.streams)
    $v = $streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and $_.disposition.attached_pic -eq 1) } | Select-Object -First 1
    $dur = $null
    try { if ($j.format.duration) { $dur = [double]$j.format.duration } } catch {}
    if ($null -eq $dur -and $v -and $v.duration) { try { $dur = [double]$v.duration } catch {} }
    [pscustomobject]@{
        Path     = $file
        Name     = [IO.Path]::GetFileName($file)
        Dir      = [IO.Path]::GetDirectoryName($file)
        Base     = [IO.Path]::GetFileNameWithoutExtension($file)
        Ext      = [IO.Path]::GetExtension($file)
        Duration = $dur
        V        = $v
        Audio    = @($streams | Where-Object { $_.codec_type -eq 'audio' })
    }
}

function Get-Fps($v) {
    if (-not $v) { return $null }
    foreach ($r in @($v.avg_frame_rate, $v.r_frame_rate)) {
        if ("$r" -match '^(\d+)/(\d+)$' -and [double]$matches[1] -gt 0 -and [double]$matches[2] -gt 0) {
            return @{ Str = "$r"; Val = [double]$matches[1] / [double]$matches[2] }
        }
    }
    return $null
}

function Get-TrackLabel($a) {
    $t = $null
    if ($a.tags) {
        $t = $a.tags.title
        if (-not $t) {
            $h = $a.tags.handler_name
            if ($h -and $h -notmatch 'SoundHandler|^Sound|Core Media|^ISO Media') { $t = $h }
        }
    }
    $desc = '{0}, {1} кан.' -f $a.codec_name, $a.channels
    if ($t) { return "$t ($desc)" }
    return $desc
}

function Get-InfoLine($x) {
    $p = @()
    if ($null -ne $x.Duration) { $p += Format-Time $x.Duration }
    if ($x.V) {
        $p += '{0}x{1}' -f $x.V.width, $x.V.height
        $f = Get-Fps $x.V
        if ($f) { $p += '{0} fps' -f [math]::Round($f.Val, 2).ToString($Inv) }
        $p += $x.V.codec_name
    } else { $p += 'без відео' }
    $p += Plural $x.Audio.Count 'аудіодоріжка' 'аудіодоріжки' 'аудіодоріжок'
    return ($p -join ' · ')
}

function Show-Info($x) {
    Write-Host '  Файл:  ' -NoNewline -ForegroundColor DarkGray; Write-Host $x.Name -ForegroundColor Cyan
    Write-Host '  Інфо:  ' -NoNewline -ForegroundColor DarkGray; Write-Host (Get-InfoLine $x)
    for ($j = 0; $j -lt $x.Audio.Count; $j++) {
        Write-Host ('         аудіо {0}: {1}' -f ($j + 1), (Get-TrackLabel $x.Audio[$j])) -ForegroundColor DarkGray
    }
}

# ================ Кодувальник (відеокарта, якщо є) ================
# Аргументи кодувальника. Mode 'q' = постійна якість (Val ~ CRF), 'br' = бітрейт у кбіт/с
function Get-VideoArgs($enc, [string]$Mode, [double]$Val) {
    $v = [int][math]::Round($Val)
    $a = @('-c:v', $enc.Enc)
    $br = @('-b:v', ('{0}k' -f $v), '-maxrate', ('{0}k' -f [int]($v * 1.5)), '-bufsize', ('{0}k' -f [int]($v * 2)))
    if ($enc.Kind -eq 'nvenc') {
        $a += @('-preset', 'p5')
        if ($Mode -eq 'q') { $a += @('-rc', 'vbr', '-cq', "$v", '-b:v', '0') } else { $a += @('-rc', 'vbr') + $br }
    } elseif ($enc.Kind -eq 'amf') {
        $a += @('-quality', 'balanced')
        if ($Mode -eq 'q') { $a += @('-rc', 'cqp', '-qp_i', "$v", '-qp_p', "$($v + 2)") } else { $a += @('-rc', 'vbr_peak') + $br }
    } elseif ($enc.Kind -eq 'qsv') {
        $a += @('-preset', 'medium')
        if ($Mode -eq 'q') { $a += @('-global_quality', "$v") } else { $a += $br }
    } else {
        if ($enc.Enc -eq 'libx265') { $a += @('-preset', 'fast', '-x265-params', 'log-level=error') }
        elseif ($Mode -eq 'q') { $a += @('-preset', 'veryfast') }
        else { $a += @('-preset', 'fast') }
        if ($Mode -eq 'q') { $a += @('-crf', "$v") } else { $a += $br }
        $a += @('-pix_fmt', 'yuv420p')
    }
    return $a
}

# Шукаємо робочий кодувальник відеокарти для h264 / hevc (результат кешується)
function Get-Encoder([string]$Codec = 'h264') {
    if ($script:EncCache.ContainsKey($Codec)) { return $script:EncCache[$Codec] }
    Write-Host '  Перевіряю, чи можна кодувати відеокартою...' -ForegroundColor DarkGray
    $p = 'h264'; if ($Codec -eq 'hevc') { $p = 'hevc' }
    $cands = @(
        @{ Kind = 'nvenc'; Name = 'відеокарта NVIDIA (NVENC)'; Enc = "$($p)_nvenc" },
        @{ Kind = 'amf';   Name = 'відеокарта AMD (AMF)';      Enc = "$($p)_amf" },
        @{ Kind = 'qsv';   Name = 'Intel Quick Sync';          Enc = "$($p)_qsv" }
    )
    if (-not $script:EncList) { $script:EncList = (& $ffmpeg -hide_banner -encoders) -join "`n" }
    foreach ($c in $cands) {
        if ($script:EncList -notmatch [regex]::Escape($c.Enc)) { continue }
        $t = @('-hide_banner', '-nostdin', '-loglevel', 'quiet', '-f', 'lavfi', '-i', 'color=c=black:s=640x360:r=30:d=0.5') + (Get-VideoArgs $c 'q' 25) + @('-f', 'null', '-')
        & $ffmpeg @t | Out-Null
        if ($LASTEXITCODE -eq 0) { $script:EncCache[$Codec] = $c; return $c }
    }
    $script:EncCache[$Codec] = $CpuEnc[$Codec]
    return $CpuEnc[$Codec]
}

# ================ Запуск ffmpeg з прогресом і логом ================
function ConvertTo-ArgString([string[]]$list) {
    $q = foreach ($s in $list) {
        if ($s -eq '') { '""' }
        elseif ($s -notmatch '[\s"]') { $s }
        else {
            $s = $s -replace '(\\*)"', '$1$1\"'
            $s = $s -replace '(\\+)$', '$1$1'
            '"' + $s + '"'
        }
    }
    return ($q -join ' ')
}

$LogLines = 6

function Draw-Progress($top, [double]$cur, [double]$total, [string]$speed, $log, [string]$stat, [string]$label) {
    $W = Get-ConWidth
    if ($total -gt 0) {
        $pct = [math]::Min(1.0, [math]::Max(0.0, $cur / $total))
        $barW = [math]::Max(10, [math]::Min(40, $W - 50))
        $fill = [int][math]::Floor($pct * $barW)
        $bar = ('█' * $fill) + ('░' * ($barW - $fill))
        $info = '{0} / {1}' -f (Format-Short $cur), (Format-Short $total)
        $sp = 0.0
        if ($speed -and [double]::TryParse($speed.TrimEnd('x').Trim(), [Globalization.NumberStyles]::Float, $Inv, [ref]$sp) -and $sp -gt 0) {
            $info += ' · {0}x · ще ~{1}' -f $sp.ToString('0.0', $Inv), (Format-Short (($total - $cur) / $sp))
        }
        $pctTxt = '{0,3}%' -f [int][math]::Floor($pct * 100)
    } else {
        $bar = ''; $pctTxt = ''
        $info = 'оброблено {0}' -f (Format-Short $cur)
        if ($speed) { $info += " · $speed" }
    }
    [Console]::SetCursorPosition(0, $top)
    Write-Host ('  ' + $label).PadRight($W).Substring(0, $W) -NoNewline -ForegroundColor Cyan
    [Console]::SetCursorPosition(0, $top + 1)
    if ($bar) {
        Write-Host '  0% ' -NoNewline -ForegroundColor DarkGray
        Write-Host $bar -NoNewline -ForegroundColor Green
        Write-Host ' 100% ' -NoNewline -ForegroundColor DarkGray
        Write-Host $pctTxt -NoNewline -ForegroundColor White
        $rest = $W - (5 + $bar.Length + 6 + $pctTxt.Length)
        if ($rest -gt 0) { Write-Host ('  ' + $info).PadRight($rest).Substring(0, $rest) -NoNewline -ForegroundColor Gray }
    } else {
        Write-Host ('  ' + $info).PadRight($W).Substring(0, $W) -NoNewline -ForegroundColor Gray
    }
    [Console]::SetCursorPosition(0, $top + 3)
    Write-Host ('  ── лог ffmpeg ' + ('─' * 30)).PadRight($W).Substring(0, $W) -NoNewline -ForegroundColor DarkGray
    $arr = @($log)
    $show = $LogLines; if ($stat) { $show-- }
    $from = [math]::Max(0, $arr.Count - $show)
    $lines = @(for ($i = $from; $i -lt $arr.Count; $i++) { $arr[$i] })
    for ($i = 0; $i -lt $LogLines; $i++) {
        [Console]::SetCursorPosition(0, $top + 4 + $i)
        $t = ''; $col = 'DarkGray'
        if ($i -lt $lines.Count) { $t = '  ' + $lines[$i] }
        elseif ($stat -and $i -eq $LogLines - 1) { $t = '  ' + $stat; $col = 'Gray' }
        Write-Host $t.PadRight($W).Substring(0, $W) -NoNewline -ForegroundColor $col
    }
}

# Повертає @{ Code; Cancelled; Log }
function Invoke-FF([string[]]$FFArgs, [double]$Total, [string]$Label = 'Обробка...') {
    $all = @('-hide_banner', '-nostdin', '-loglevel', 'info', '-stats', '-progress', 'pipe:1') + $FFArgs
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $ffmpeg
    $psi.Arguments = ConvertTo-ArgString $all
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8

    # чистий екран: тільки шапка, прогрес і лог
    Show-Header $script:Section
    if ($script:FFNote) { Write-Host "  $($script:FFNote)" -ForegroundColor Yellow; Write-Host ''; $script:FFNote = $null }
    # резервуємо місце: заголовок, смуга, порожній, «лог», N рядків логу, підказка
    $rows = 4 + $LogLines + 2
    for ($i = 0; $i -lt $rows; $i++) { Write-Host '' }
    $top = [Console]::CursorTop - $rows
    [Console]::SetCursorPosition(0, $top + $rows - 1)
    Write-Host '  Esc — зупинити' -NoNewline -ForegroundColor DarkGray

    $log = New-Object System.Collections.Generic.List[string]
    $cur = 0.0; $speed = ''; $stat = ''; $cancelled = $false
    $cv = $true
    try { $cv = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch {}
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }

    $p = [Diagnostics.Process]::Start($psi)
    try {
        $to = $p.StandardOutput.ReadLineAsync()
        $te = $p.StandardError.ReadLineAsync()
        $outDone = $false; $errDone = $false
        $tick = [Diagnostics.Stopwatch]::StartNew()
        Draw-Progress $top $cur $Total $speed $log $stat $Label
        while (-not ($outDone -and $errDone)) {
            $busy = $false
            if (-not $outDone -and $to.IsCompleted) {
                $busy = $true
                $l = $to.Result
                if ($null -eq $l) { $outDone = $true } else {
                    if ($l -match '^out_time_(?:us|ms)=(\d+)') { $cur = [double]$matches[1] / 1e6 }
                    elseif ($l -match '^speed=\s*(.+)$') { $speed = $matches[1].Trim() }
                    $to = $p.StandardOutput.ReadLineAsync()
                }
            }
            if (-not $errDone -and $te.IsCompleted) {
                $busy = $true
                $l = $te.Result
                if ($null -eq $l) { $errDone = $true } else {
                    $l = $l.TrimEnd()
                    if ($l) {
                        if ($l -match '^(frame|size)=') { $stat = $l }
                        else { $log.Add($l); if ($log.Count -gt 200) { $log.RemoveAt(0) } }
                    }
                    $te = $p.StandardError.ReadLineAsync()
                }
            }
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'Escape') {
                    $cancelled = $true
                    try { $p.Kill() } catch {}
                }
            }
            if ($tick.ElapsedMilliseconds -ge 120) { Draw-Progress $top $cur $Total $speed $log $stat $Label; $tick.Restart() }
            if (-not $busy) { Start-Sleep -Milliseconds 25 }
        }
        $p.WaitForExit()
        $code = $p.ExitCode
        if ($code -eq 0 -and $Total -gt 0) { $cur = $Total }
        Draw-Progress $top $cur $Total $speed $log $stat $Label
    } finally {
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
        try { [Console]::CursorVisible = $cv } catch {}
        [Console]::SetCursorPosition(0, $top + $rows - 1)
        Write-Host (' ' * 20)
    }
    if ($stat) { $log.Add($stat) }
    return @{ Code = $code; Cancelled = $cancelled; Log = $log; Total = $Total; Enc = $null }
}

# Перекодування: пробуємо відеокарту, якщо не вийшло — процесор
function Invoke-Encode([string[]]$Pre, [string[]]$Post, [string]$Out, [double]$Total, [string]$Label,
                       [string]$Codec = 'h264', [string]$Mode = 'q', [double]$Val = 19) {
    $enc = Get-Encoder $Codec
    $r = Invoke-FF ($Pre + (Get-VideoArgs $enc $Mode $Val) + $Post) $Total ("$Label  [$($enc.Name)]")
    if ($r.Code -ne 0 -and -not $r.Cancelled -and -not $enc.IsCpu) {
        Remove-FileSafe $Out
        $script:FFNote = 'Відеокарта не впоралась з цим файлом — кодую процесором.'
        $enc = $CpuEnc[$Codec]
        $script:EncCache[$Codec] = $enc
        $r = Invoke-FF ($Pre + (Get-VideoArgs $enc $Mode $Val) + $Post) $Total ("$Label  [$($enc.Name)]")
    }
    $r.Enc = $enc.Name
    return $r
}

function Show-Result($r, $out, $sw) {
    $el = $sw.Elapsed.TotalSeconds
    Show-Header $script:Section
    if ($r.Cancelled) {
        Remove-FileSafe $out
        Write-Host '  Зупинено. Недороблений файл видалив.' -ForegroundColor Yellow
        Write-Host ('  Встиг попрацювати: {0}' -f (Format-Elapsed $el)) -ForegroundColor DarkGray
        return $false
    }
    if ($r.Code -eq 0 -and [IO.File]::Exists($out)) {
        $mb = (Get-FileSize $out) / 1MB
        Write-Host '  [OK] Готово!' -ForegroundColor Green
        Write-Host ''
        Write-Host '  Файл:     ' -NoNewline -ForegroundColor DarkGray; Write-Host ([IO.Path]::GetFileName($out)) -ForegroundColor Cyan
        Write-Host '  Папка:    ' -NoNewline -ForegroundColor DarkGray; Write-Host ([IO.Path]::GetDirectoryName($out))
        $info = '{0} МБ' -f $mb.ToString('0.0', $Inv)
        if ($r.Total -gt 0) { $info = (Format-Time $r.Total) + ' · ' + $info }
        Write-Host '  Відео:    ' -NoNewline -ForegroundColor DarkGray; Write-Host $info
        $t = Format-Elapsed $el
        if ($r.Total -gt 0 -and $el -gt 0.05) { $t += '  (швидкість {0}x від реального часу)' -f ($r.Total / $el).ToString('0.0', $Inv) }
        Write-Host '  Зайняло:  ' -NoNewline -ForegroundColor DarkGray; Write-Host $t -ForegroundColor White
        if ($r.Enc) { Write-Host '  Кодував:  ' -NoNewline -ForegroundColor DarkGray; Write-Host $r.Enc }
        return $true
    }
    Remove-FileSafe $out
    Write-Host ('  [X] ffmpeg завершився з помилкою (код {0}) через {1}' -f $r.Code, (Format-Elapsed $el)) -ForegroundColor Red
    Write-Host '  Останні рядки логу:' -ForegroundColor DarkGray
    @($r.Log) | Select-Object -Last 14 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkRed }
    return $false
}

function Select-InputFile([string]$Title) {
    $script:Section = $Title
    if ($script:FreshDrop -and $script:CurrentFile) { $script:FreshDrop = $false; return $script:CurrentFile }
    if ($script:CurrentFile -and (Test-Path -LiteralPath $script:CurrentFile)) {
        Show-Header $Title
        Write-Host '  Останній файл: ' -NoNewline -ForegroundColor DarkGray
        Write-Host ([IO.Path]::GetFileName($script:CurrentFile)) -ForegroundColor Cyan
        $c = Show-Menu @('Взяти цей файл|Працювати з тим самим відео, що й минулого разу.', 'Обрати інший файл...|Відкриється вікно вибору файлу.')
        if ($c -lt 0) { return $null }
        if ($c -eq 0) { return $script:CurrentFile }
    }
    $f = @(Pick-File 'Обери відео')
    if ($f.Count -eq 0) { return $null }
    return $f[0]
}

# ======================= ОБРІЗКА =======================
function Do-Cut {
    $file = Select-InputFile 'ОБРІЗКА'
    if (-not $file) { return }
    $info = Get-Info $file
    if (-not $info) { Show-Header 'ОБРІЗКА'; Write-Host '  Не вдалося прочитати файл — це точно відео?' -ForegroundColor Red; Pause-Key; return }
    $dur = $info.Duration

    while ($true) {
        Show-Header 'ОБРІЗКА'
        Show-Info $info
        $rg = Read-Range $info
        if (-not $rg) { return }
        $start = $rg.Start; $end = $rg.End

        $m = Show-Menu @(
            'Швидко, без перекодування|Миттєво і без втрати якості. Але початок «прилипає» до найближчого ключового кадру, тож може зʼїхати на секунду-дві раніше.',
            'Точно до кадру|Ріже рівно там, де сказав. Відео перекодовується (відеокартою, якщо є), тому довше. Звук лишається як був.'
        )
        if ($m -lt 0) { continue }
        $precise = ($m -eq 1)

        $endLabel = if ($null -eq $end) { 'end' } else { Format-Stamp $end }
        $ext = Get-OutExt $info.Ext $precise
        $out = Get-FreePath $info.Dir ('{0}_cut_{1}_to_{2}' -f $info.Base, (Format-Stamp $start), $endLabel) $ext

        $total = 0.0
        if ($null -ne $end) { $total = $end - $start } elseif ($null -ne $dur) { $total = $dur - $start }

        $pre = @('-ss', (Num $start), '-i', $file)
        if ($null -ne $end) { $pre += @('-t', (Num ($end - $start))) }
        $pre += @('-map', '0:V?', '-map', '0:a?', '-map', '0:s?', '-map_metadata', '0', '-c', 'copy')
        $post = (Get-MovFlags $ext) + @('-n', $out)

        $endText = if ($null -eq $end) { 'кінця' } else { Format-Time $end }
        $label = 'Ріжу {0} -> {1}' -f (Format-Time $start), $endText
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if ($precise) {
            $r = Invoke-Encode $pre $post $out $total $label
        } else {
            $r = Invoke-FF ($pre + @('-avoid_negative_ts', 'make_zero') + $post) $total $label
        }
        [void](Show-Result $r $out $sw)

        $c = Show-Done $out @('Вирізати ще шматок з цього файлу|Той самий відос — новий відрізок.')
        if ($c -ne 0) { return }
    }
}

# =================== ЗМІШУВАННЯ АУДІО ===================
function Do-Mix {
    $file = Select-InputFile 'ЗМІШУВАННЯ АУДІО'
    if (-not $file) { return }
    $info = Get-Info $file
    Show-Header 'ЗМІШУВАННЯ АУДІО'
    if (-not $info) { Write-Host '  Не вдалося прочитати файл — це точно відео?' -ForegroundColor Red; Pause-Key; return }
    Show-Info $info
    $na = $info.Audio.Count
    if ($na -lt 2) {
        Write-Host ("`n  Тут {0} — нема чого змішувати." -f (Plural $na 'аудіодоріжка' 'аудіодоріжки' 'аудіодоріжок')) -ForegroundColor Yellow
        Pause-Key; return
    }

    $m = Show-Menu @(
        ("Змішати всі {0} 1:1|Усі доріжки однаково голосні — як було в оригіналі." -f (Plural $na 'доріжку' 'доріжки' 'доріжок')),
        'Налаштувати гучність кожної доріжки|Наприклад, зробити гру тихішою, щоб краще чути голос.'
    )
    if ($m -lt 0) { return }
    $weights = @(1.0) * $na
    if ($m -eq 1) {
        Write-Host '  1 = як є · 0.5 = вдвічі тихіше · 2 = вдвічі голосніше · 0 = вимкнути · можна 150%' -ForegroundColor DarkGray
        for ($j = 0; $j -lt $na; $j++) {
            while ($true) {
                $s = Read-Input ('Доріжка {0} — {1}' -f ($j + 1), (Get-TrackLabel $info.Audio[$j])) 'Enter = 1'
                if ($null -eq $s) { return }
                if ([string]::IsNullOrWhiteSpace($s)) { break }
                $v = ConvertTo-Volume $s
                if ($null -ne $v) { $weights[$j] = $v; break }
                Write-Host '    Не зрозумів. Приклади: 1 | 0.5 | 1.5 | 80%' -ForegroundColor Yellow
            }
        }
    }

    $k = Show-Menu @('Тільки змішана доріжка|Одна доріжка з усім звуком — найкраще для Discord, YouTube і телефону.', 'Змішана + оригінали окремо|Перша доріжка — змішана, а за нею оригінальні. Якщо потім захочеш перезмішати по-іншому.')
    if ($k -lt 0) { return }
    $keep = ($k -eq 1)

    $ext = Get-OutExt $info.Ext $true
    $out = Get-FreePath $info.Dir ($info.Base + '_mixed') $ext

    $ins = (0..($na - 1) | ForEach-Object { '[0:{0}]' -f $info.Audio[$_].index }) -join ''
    $w = ($weights | ForEach-Object { Num $_ }) -join ' '
    $filter = '{0}amix=inputs={1}:duration=longest:normalize=0:weights={2}[mix]' -f $ins, $na, $w

    $a = @('-i', $file, '-filter_complex', $filter, '-map', '0:V?', '-map', '[mix]')
    if ($keep) { $a += @('-map', '0:a') }
    $a += @('-map', '0:s?', '-map_metadata', '0', '-c', 'copy', '-c:a:0', 'aac', '-b:a:0', '192k', '-metadata:s:a:0', 'title=Mix')
    if ($keep) { $a += @('-disposition:a', '0', '-disposition:a:0', 'default') }
    $a += (Get-MovFlags $ext) + @('-n', $out)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $total = 0.0; if ($null -ne $info.Duration) { $total = $info.Duration }
    $r = Invoke-FF $a $total ('Змішую {0} (ваги: {1})' -f (Plural $na 'доріжку' 'доріжки' 'доріжок'), $w)
    [void](Show-Result $r $out $sw)
    [void](Show-Done $out)
}

# ===================== СКЛЕЮВАННЯ =====================
function Get-CompatIssues($list) {
    $f = $list[0]
    for ($i = 1; $i -lt $list.Count; $i++) {
        $x = $list[$i]; $n = $x.Name
        if (-not $x.V -or -not $f.V) { '{0}: нема відео' -f $n; continue }
        if ($x.V.codec_name -ne $f.V.codec_name) { '{0}: інший кодек ({1}, а в першому {2})' -f $n, $x.V.codec_name, $f.V.codec_name }
        if ($x.V.width -ne $f.V.width -or $x.V.height -ne $f.V.height) { '{0}: інша роздільність ({1}x{2}, а в першому {3}x{4})' -f $n, $x.V.width, $x.V.height, $f.V.width, $f.V.height }
        $a = Get-Fps $x.V; $b = Get-Fps $f.V
        if ($a -and $b -and [math]::Abs($a.Val - $b.Val) -gt 0.01) { '{0}: інший FPS ({1}, а в першому {2})' -f $n, [math]::Round($a.Val, 2).ToString($Inv), [math]::Round($b.Val, 2).ToString($Inv) }
        if ($x.V.pix_fmt -ne $f.V.pix_fmt) { '{0}: інший формат пікселів ({1} / {2})' -f $n, $x.V.pix_fmt, $f.V.pix_fmt }
        if ($x.V.profile -ne $f.V.profile) { '{0}: інший профіль кодека ({1} / {2})' -f $n, $x.V.profile, $f.V.profile }
        if ($x.Audio.Count -ne $f.Audio.Count) { '{0}: інша кількість аудіодоріжок ({1}, а в першому {2})' -f $n, $x.Audio.Count, $f.Audio.Count }
        else {
            for ($j = 0; $j -lt $x.Audio.Count; $j++) {
                $p = $x.Audio[$j]; $q = $f.Audio[$j]
                if ($p.codec_name -ne $q.codec_name -or $p.sample_rate -ne $q.sample_rate -or $p.channels -ne $q.channels) {
                    '{0}: інші параметри аудіо {1}' -f $n, ($j + 1)
                }
            }
        }
    }
}

function Run-Concat($list) {
    Show-Header 'СКЛЕЮВАННЯ ВІДЕО'
    for ($i = 0; $i -lt $list.Count; $i++) {
        Write-Host ('  {0}. {1}' -f ($i + 1), $list[$i].Name) -ForegroundColor Cyan
    }
    Write-Host ''
    $first = $list[0]
    foreach ($x in $list) { if (-not $x.V) { Write-Host "  У файлі $($x.Name) нема відео — склеювати нема що." -ForegroundColor Red; Pause-Key; return $false } }

    $total = 0.0
    foreach ($x in $list) { if ($null -ne $x.Duration) { $total += $x.Duration } else { $total = 0.0; break } }

    $issues = @(Get-CompatIssues $list)
    if ($issues.Count -eq 0) {
        Write-Host '  Файли однакові за параметрами — можна склеїти миттєво, без втрати якості.' -ForegroundColor Green
        $m = Show-Menu @('Швидко, без перекодування (рекомендую)|Склеює за секунди і без втрати якості — файли просто стають один за одним.', 'З перекодуванням|Довше, але надійніше. Якщо у швидкому варіанті на стику фриз, зелені квадрати чи звук зʼїжджає.')
        if ($m -lt 0) { return $false }
        $re = ($m -eq 1)
    } else {
        Write-Host '  Файли різні, тому без перекодування склеїти не вийде:' -ForegroundColor Yellow
        foreach ($s in $issues) { Write-Host "   • $s" -ForegroundColor DarkYellow }
        $m = Show-Menu @('Перекодувати й склеїти|Усі відео підженуться під перше: роздільність, FPS і звук. Займе якийсь час.', 'Назад|Повернутися до списку файлів.')
        if ($m -ne 0) { return $false }
        $re = $true
    }

    $ext = Get-OutExt $first.Ext $re
    $out = Get-FreePath $first.Dir ($first.Base + '_merged') $ext
    $label = 'Склеюю ' + (Plural $list.Count 'файл' 'файли' 'файлів')
    $sw = [Diagnostics.Stopwatch]::StartNew()

    if (-not $re) {
        [void][IO.Directory]::CreateDirectory($TmpDir)
        $lst = Join-Path $TmpDir ('vt_concat_{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $txt = ($list | ForEach-Object { "file '" + $_.Path.Replace("'", "'\''") + "'" }) -join "`n"
        [IO.File]::WriteAllText($lst, $txt + "`n", (New-Object Text.UTF8Encoding($false)))
        $a = @('-f', 'concat', '-safe', '0', '-i', $lst, '-map', '0:V?', '-map', '0:a?', '-c', 'copy', '-map_metadata', '0') + (Get-MovFlags $ext) + @('-n', $out)
        try { $r = Invoke-FF $a $total $label }
        finally { Remove-FileSafe $lst }
    } else {
        $W = [int]$first.V.width; $H = [int]$first.V.height
        $W -= $W % 2; $H -= $H % 2
        $fps = Get-Fps $first.V
        $fpsStr = if ($fps) { $fps.Str } else { '30' }

        $K = ($list | ForEach-Object { $_.Audio.Count } | Measure-Object -Maximum).Maximum
        foreach ($x in $list) {
            if ($x.Audio.Count -lt $K -and $null -eq $x.Duration) {
                $K = ($list | ForEach-Object { $_.Audio.Count } | Measure-Object -Minimum).Minimum; break
            }
        }

        $inputs = @()
        foreach ($x in $list) { $inputs += @('-i', $x.Path) }
        $nextIn = $list.Count
        $fc = @(); $seg = ''
        for ($i = 0; $i -lt $list.Count; $i++) {
            $x = $list[$i]
            $fc += '[{0}:{1}]scale={2}:{3}:force_original_aspect_ratio=decrease:force_divisible_by=2,pad={2}:{3}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps={4},format=yuv420p[v{0}]' -f $i, $x.V.index, $W, $H, $fpsStr
            $seg += '[v{0}]' -f $i
            for ($j = 0; $j -lt $K; $j++) {
                if ($j -lt $x.Audio.Count) {
                    $src = '[{0}:{1}]' -f $i, $x.Audio[$j].index
                } else {
                    # у цьому файлі нема такої доріжки — підставляємо тишу
                    $inputs += @('-f', 'lavfi', '-t', (Num $x.Duration), '-i', 'anullsrc=r=48000:cl=stereo')
                    $src = '[{0}:a]' -f $nextIn
                    $nextIn++
                }
                $fc += '{0}aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[a{1}_{2}]' -f $src, $i, $j
                $seg += '[a{0}_{1}]' -f $i, $j
            }
        }
        $outs = '[v]'
        for ($j = 0; $j -lt $K; $j++) { $outs += '[a{0}]' -f $j }
        $fc += '{0}concat=n={1}:v=1:a={2}{3}' -f $seg, $list.Count, $K, $outs

        $pre = $inputs + @('-filter_complex', ($fc -join ';'), '-map', '[v]')
        for ($j = 0; $j -lt $K; $j++) { $pre += @('-map', ('[a{0}]' -f $j)) }
        $post = @()
        if ($K -gt 0) {
            $post += @('-c:a', 'aac', '-b:a', '192k')
            for ($j = 0; $j -lt $K; $j++) {
                $src = $list | Where-Object { $_.Audio.Count -gt $j -and $_.Audio[$j].tags -and $_.Audio[$j].tags.title } | Select-Object -First 1
                if ($src) { $post += @(('-metadata:s:a:{0}' -f $j), ('title=' + $src.Audio[$j].tags.title)) }
            }
        }
        $post += (Get-MovFlags $ext) + @('-n', $out)
        $r = Invoke-Encode $pre $post $out $total $label
    }
    [void](Show-Result $r $out $sw)
    [void](Show-Done $out)
    return $true
}

function Do-Concat {
    $script:Section = 'СКЛЕЮВАННЯ ВІДЕО'
    $list = New-Object System.Collections.ArrayList
    foreach ($f in $script:Dropped) { $x = Get-Info $f; if ($x) { [void]$list.Add($x) } }
    $script:Dropped = @(); $script:FreshDrop = $false
    $sel = -1
    while ($true) {
        Show-Header 'СКЛЕЮВАННЯ ВІДЕО'
        if ($list.Count -eq 0) { Write-Host '  Список порожній. Додай відео (можна виділити кілька одразу).' -ForegroundColor DarkGray }
        for ($i = 0; $i -lt $list.Count; $i++) {
            Write-Host ('  {0}. ' -f ($i + 1)) -NoNewline -ForegroundColor White
            Write-Host $list[$i].Name -ForegroundColor Cyan
            Write-Host ('     ' + (Get-InfoLine $list[$i])) -ForegroundColor DarkGray
        }
        if ($list.Count -eq 1) { Write-Host "`n  Потрібно хоча б 2 відео." -ForegroundColor DarkGray }

        $items = @(); $acts = @()
        if ($list.Count -ge 2) { $items += 'Склеїти ({0})|Почати склеювання в тому порядку, як у списку.' -f (Plural $list.Count 'файл' 'файли' 'файлів'); $acts += 'go' }
        $items += 'Додати відео...|Відкриється вікно — можна виділити кілька файлів одразу (Ctrl або Shift).'; $acts += 'add'
        if ($list.Count -ge 2) { $items += 'Перевернути порядок|Останнє відео стане першим і навпаки.'; $acts += 'rev' }
        if ($list.Count -ge 1) { $items += 'Прибрати останнє|Викинути зі списку останнє додане відео.'; $acts += 'pop' }
        $items += 'Назад|У головне меню. Список не збережеться.'; $acts += 'back'
        if ($sel -lt 0) { $sel = 0 }

        $c = Show-Menu $items $sel
        if ($c -lt 0) { return }
        $sel = $c
        switch ($acts[$c]) {
            'back' { return }
            'add' {
                foreach ($f in @(Pick-File 'Обери відео для склеювання (можна кілька)' -Multi)) {
                    $x = Get-Info $f
                    if ($x) { [void]$list.Add($x) } else { Write-Host "  Пропускаю $([IO.Path]::GetFileName($f)) — не схоже на відео" -ForegroundColor Yellow; Start-Sleep 1 }
                }
                if ($list.Count -ge 2) { $sel = 0 }
            }
            'rev' { $list.Reverse() }
            'pop' { $list.RemoveAt($list.Count - 1); $sel = 0 }
            'go'  { if (Run-Concat $list) { return } }
        }
    }
}

# Вибір одного або кількох файлів (для пакетної обробки)
function Select-Files([string]$Title) {
    $script:Section = $Title
    if ($script:Dropped.Count -ge 1) {
        $f = @($script:Dropped); $script:Dropped = @(); $script:FreshDrop = $false
        return $f
    }
    if ($script:CurrentFile -and [IO.File]::Exists($script:CurrentFile)) {
        Show-Header $Title
        Write-Host '  Останній файл: ' -NoNewline -ForegroundColor DarkGray
        Write-Host ([IO.Path]::GetFileName($script:CurrentFile)) -ForegroundColor Cyan
        $c = Show-Menu @(
            'Взяти цей файл|Працювати з тим самим відео, що й минулого разу.',
            'Обрати файли...|Відкриється вікно — можна виділити кілька відео одразу (Ctrl або Shift), вони обробляться по черзі.'
        )
        if ($c -lt 0) { return @() }
        if ($c -eq 0) { return @($script:CurrentFile) }
    }
    return @(Pick-File 'Обери відео (можна кілька)' -Multi)
}

# ===================== СТИСНЕННЯ ПІД DISCORD =====================
# Скільки бітрейту можна дати і в якій роздільності, щоб влізти в ліміт
function Get-DiscordPlan([double]$Len, [double]$Limit, $info) {
    $all = $Limit * 0.96 * 8 / 1000 / $Len          # кбіт/с на все (4% — запас на контейнер)
    $aK = 0
    if ($info.Audio.Count -gt 0) {
        if ($all -ge 2500) { $aK = 128 } elseif ($all -ge 700) { $aK = 96 } else { $aK = 64 }
    }
    $vK = $all - $aK
    $srcH = [int]$info.V.height
    $f = Get-Fps $info.V
    $srcFps = 30.0; if ($f) { $srcFps = $f.Val }
    if     ($vK -ge 6000) { $h = 1080; $fc = 60 }
    elseif ($vK -ge 3000) { $h = 720;  $fc = 60 }
    elseif ($vK -ge 1500) { $h = 720;  $fc = 30 }
    elseif ($vK -ge 700)  { $h = 480;  $fc = 30 }
    else                  { $h = 360;  $fc = 30 }
    $h = [math]::Min($h, $srcH)
    return @{ VK = $vK; AK = $aK; H = $h; Fps = $fc; Scale = ($srcH -gt $h); FpsCut = ($srcFps -gt $fc + 0.5) }
}

# Максимальна довжина шматка, щоб у ліміт влізло ~720p30 у нормальній якості
function Get-DiscordPartMax([double]$Limit) { return $Limit * 0.96 * 8 / 1000 / 1600 }

# Кодує один шматок під ліміт; якщо перелізло — перекодовує слабше (до 3 спроб)
function Invoke-DiscordPart($info, [double]$Start, [double]$Len, [double]$Limit, [string]$Out, [string]$Label) {
    $plan = Get-DiscordPlan $Len $Limit $info
    $vK = $plan.VK
    $na = $info.Audio.Count
    $chain = @()
    if ($plan.Scale)  { $chain += 'scale=-2:{0}:flags=lanczos' -f $plan.H }
    if ($plan.FpsCut) { $chain += 'fps={0}' -f $plan.Fps }
    $chain += 'format=yuv420p'
    $fc = ('[0:{0}]' -f $info.V.index) + ($chain -join ',') + '[v]'
    $maps = @('-map', '[v]')
    if ($na -ge 2) {
        # Discord грає тільки першу доріжку — тому зливаємо всі в одну
        $ins = (0..($na - 1) | ForEach-Object { '[0:{0}]' -f $info.Audio[$_].index }) -join ''
        $fc += ';{0}amix=inputs={1}:duration=longest:normalize=0[a]' -f $ins, $na
        $maps += @('-map', '[a]')
    } elseif ($na -eq 1) {
        $maps += @('-map', ('0:{0}' -f $info.Audio[0].index))
    }
    $aArgs = @()
    if ($na -gt 0) { $aArgs = @('-c:a', 'aac', '-b:a', ('{0}k' -f $plan.AK), '-ac', '2') }

    for ($try = 1; $try -le 3; $try++) {
        $pre = @('-ss', (Num $Start), '-i', $info.Path, '-t', (Num $Len), '-filter_complex', $fc) + $maps + $aArgs + @('-map_metadata', '0')
        $post = @('-movflags', '+faststart', '-n', $Out)
        $lab = '{0} · {1}p · {2} кбіт/с' -f $Label, $plan.H, [int]$vK
        $r = Invoke-Encode $pre $post $Out $Len $lab 'h264' 'br' $vK
        if ($r.Code -ne 0 -or $r.Cancelled) { return @{ R = $r; Fit = $false; Size = 0 } }
        $size = Get-FileSize $Out
        if ($size -le $Limit -or $try -eq 3) { return @{ R = $r; Fit = ($size -le $Limit); Size = $size } }
        # перелізло — зменшуємо бітрейт пропорційно і пробуємо ще
        $vK = [math]::Max(80, ($vK + $plan.AK) * ($Limit * 0.95 / $size) - $plan.AK)
        Remove-FileSafe $Out
        $script:FFNote = 'Вийшло {0} — трохи більше за ліміт. Перекодовую слабше (спроба {1} з 3).' -f (Format-Size $size), ($try + 1)
    }
}

# Нарізка на частини, кожна під ліміт
function Run-DiscordParts($info, $rg, [double]$Limit, [double]$MB, [int]$Parts) {
    $partLen = $rg.Len / $Parts
    $outs = @(); $fail = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Parts; $i++) {
        $out = Get-FreePath $info.Dir ('{0}_discord_part{1}of{2}' -f $info.Base, ($i + 1), $Parts) '.mp4'
        $res = Invoke-DiscordPart $info ($rg.Start + $i * $partLen) $partLen $Limit $out ('Частина {0} з {1} · під {2} МБ' -f ($i + 1), $Parts, (Num $MB))
        if ($res.R.Cancelled -or $res.R.Code -ne 0) { $fail = $res.R; Remove-FileSafe $out; break }
        $outs += @{ Path = $out; Size = $res.Size; Fit = $res.Fit }
    }
    Show-Header $script:Section
    if ($fail -and $fail.Cancelled) { Write-Host '  Зупинено. Недороблену частину видалив.' -ForegroundColor Yellow }
    elseif ($fail) {
        Write-Host ('  [X] ffmpeg завершився з помилкою (код {0}). Останні рядки логу:' -f $fail.Code) -ForegroundColor Red
        @($fail.Log) | Select-Object -Last 10 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkRed }
    } else {
        Write-Host ('  [OK] Готово! {0} по ~{1}' -f (Plural $Parts 'частина' 'частини' 'частин'), (Format-Short $partLen)) -ForegroundColor Green
    }
    Write-Host ''
    for ($i = 0; $i -lt $outs.Count; $i++) {
        $o = $outs[$i]
        Write-Host ('  {0}. ' -f ($i + 1)) -NoNewline -ForegroundColor White
        Write-Host ([IO.Path]::GetFileName($o.Path)) -NoNewline -ForegroundColor Cyan
        if ($o.Fit) { Write-Host ('  {0} — влазить' -f (Format-Size $o.Size)) -ForegroundColor Green }
        else { Write-Host ('  {0} — не влізла, навіть після 3 спроб' -f (Format-Size $o.Size)) -ForegroundColor Yellow }
    }
    Write-Host ''
    Write-Host '  Зайняло:  ' -NoNewline -ForegroundColor DarkGray; Write-Host (Format-Elapsed $sw.Elapsed.TotalSeconds) -ForegroundColor White
    $last = ''; if ($outs.Count -gt 0) { $last = $outs[0].Path }
    [void](Show-Done $last)
}

function Do-Discord {
    $file = Select-InputFile 'СТИСНЕННЯ ПІД DISCORD'
    if (-not $file) { return }
    $info = Get-Info $file
    Show-Header $script:Section
    if (-not $info -or -not $info.V) { Write-Host '  Не вдалося прочитати відео з цього файлу.' -ForegroundColor Red; Pause-Key; return }
    Show-Info $info
    $rg = Read-Range $info
    if (-not $rg) { return }
    if (-not $rg.Len) { Write-Host '  Не можу визначити тривалість — вкажи кінець вручну.' -ForegroundColor Yellow; Pause-Key; return }

    Write-Host ''
    Write-Host ('  Відрізок: {0}' -f (Format-Short $rg.Len)) -ForegroundColor Cyan
    $m = Show-Menu @(
        '20 МБ — звичайний Discord|Ліміт для акаунта без Nitro (з серпня 2026). Нормально влазять моменти до ~1,5–2 хвилин.',
        '50 МБ — Nitro Basic|Якщо в тебе Nitro Basic. Влізе відео до ~4 хвилин у нормальній якості.',
        '500 МБ — Nitro|Повний Nitro. Майже будь-яке відео влізе без помітної втрати якості.',
        '10 МБ — з запасом|Старий ліміт. Якщо кидаєш туди, де обмеження менше, або Discord знову його зменшить.',
        'Свій розмір...|Ввести будь-який розмір у мегабайтах — наприклад, для Telegram чи сервера з бустами.'
    )
    if ($m -lt 0) { return }
    $mbList = @(20, 50, 500, 10)
    if ($m -eq 4) {
        while ($true) {
            $s = Read-Input 'Розмір у МБ' 'наприклад 25'
            if ($null -eq $s) { return }
            $mb = 0.0
            if ([double]::TryParse($s.Trim().Replace(',', '.'), [Globalization.NumberStyles]::Float, $Inv, [ref]$mb) -and $mb -ge 1) { break }
            Write-Host '    Введи число від 1, наприклад 25' -ForegroundColor Yellow
        }
    } else { $mb = [double]$mbList[$m] }
    $limit = $mb * 1000 * 1000

    $plan = Get-DiscordPlan $rg.Len $limit $info
    $need = [math]::Max(2, [int][math]::Ceiling($rg.Len / (Get-DiscordPartMax $limit)))

    # Якщо якість вийде кашею — пропонуємо порізати
    if ($plan.VK -lt 700) {
        Show-Header $script:Section
        Show-Info $info
        Write-Host ''
        if ($plan.VK -lt 150) {
            Write-Host ('  {0} в {1} МБ одним файлом не влізе взагалі.' -f (Format-Short $rg.Len), (Num $mb)) -ForegroundColor Yellow
        } else {
            Write-Host ('  {0} в {1} МБ влізе тільки в дуже поганій якості (~{2}p, {3} кбіт/с — мило й квадратики).' -f (Format-Short $rg.Len), (Num $mb), $plan.H, [int]$plan.VK) -ForegroundColor Yellow
        }
        $items = @(('Порізати на {0}|Кожна частина ~{1} і влазить у {2} МБ у нормальній якості (720p). Потім скидаєш їх по черзі.' -f (Plural $need 'частину' 'частини' 'частин'), (Format-Short ($rg.Len / $need)), (Num $mb)))
        $acts = @('split')
        if ($plan.VK -ge 150) { $items += 'Все одно одним файлом|Влізе, але якість буде погана. Норм хіба щоб просто показати, що сталося.'; $acts += 'one' }
        $items += 'Назад|Повернутись і вибрати коротший шматок або більший ліміт.'; $acts += 'back'
        $c = Show-Menu $items
        if ($c -lt 0 -or $acts[$c] -eq 'back') { return }
        if ($acts[$c] -eq 'split') { Run-DiscordParts $info $rg $limit $mb $need; return }
    }

    $out = Get-FreePath $info.Dir ($info.Base + '_discord') '.mp4'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = Invoke-DiscordPart $info $rg.Start $rg.Len $limit $out ('Стискаю під {0} МБ' -f (Num $mb))
    $ok = Show-Result $res.R $out $sw
    if ($ok) {
        if ($res.Fit) {
            Write-Host '  Ліміт:    ' -NoNewline -ForegroundColor DarkGray
            Write-Host ('{0} з {1} МБ — влазить, можна кидати' -f (Format-Size $res.Size), (Num $mb)) -ForegroundColor Green
        } else {
            Write-Host ''
            Write-Host ('  Навіть після стиснення вийшло {0} — у {1} МБ не влазить.' -f (Format-Size $res.Size), (Num $mb)) -ForegroundColor Yellow
            $c = Show-Menu @(
                ('Порізати на {0}|Видалю цей файл і поріжу відео на частини по ~{1}, кожна влізе в {2} МБ.' -f (Plural $need 'частину' 'частини' 'частин'), (Format-Short ($rg.Len / $need)), (Num $mb)),
                'Залишити як є|Файл лишиться, але кинути його в Discord без Nitro не вийде.'
            )
            if ($c -eq 0) { Remove-FileSafe $out; Run-DiscordParts $info $rg $limit $mb $need; return }
        }
    }
    [void](Show-Done $out)
}

# =========================== GIF ===========================
function Do-Gif {
    $file = Select-InputFile 'GIF'
    if (-not $file) { return }
    $info = Get-Info $file
    if (-not $info -or -not $info.V) { Show-Header $script:Section; Write-Host '  Не вдалося прочитати відео з цього файлу.' -ForegroundColor Red; Pause-Key; return }
    while ($true) {
        Show-Header $script:Section
        Show-Info $info
        $rg = Read-Range $info 'Enter = до кінця відео'
        if (-not $rg) { return }
        if (-not $rg.Len) { Write-Host '  Не можу визначити тривалість — вкажи кінець вручну.' -ForegroundColor Yellow; Pause-Key; continue }
        if ($rg.Len -gt 20) {
            Write-Host ('  Увага: {0} — задовго для гіфки, файл може вийти на десятки мегабайт.' -f (Format-Short $rg.Len)) -ForegroundColor Yellow
        }
        $m = Show-Menu @(
            'Легка — 480px, 12 кадрів/с|Найменший файл. Для мемів і реакцій у чаті, але деталі трохи розмиті.',
            'Нормальна — 640px, 15 кадрів/с (рекомендую)|Золота середина між якістю і розміром.',
            'Чітка — 960px, 24 кадри/с|Плавна й детальна, але важить у кілька разів більше. Тільки для коротких моментів.'
        ) 1
        if ($m -lt 0) { continue }
        $gw = @(480, 640, 960)[$m]; $gf = @(12, 15, 24)[$m]
        $gw = [math]::Min($gw, [int]$info.V.width)
        $fc = '[0:{0}]fps={1},scale={2}:-2:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle[g]' -f $info.V.index, $gf, $gw
        $endLabel = if ($null -eq $rg.End) { 'end' } else { Format-Stamp $rg.End }
        $out = Get-FreePath $info.Dir ('{0}_gif_{1}_to_{2}' -f $info.Base, (Format-Stamp $rg.Start), $endLabel) '.gif'
        $a = @('-ss', (Num $rg.Start), '-i', $info.Path, '-t', (Num $rg.Len), '-filter_complex', $fc, '-map', '[g]', '-loop', '0', '-n', $out)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-FF $a $rg.Len ('Роблю GIF · {0}px · {1} кадрів/с' -f $gw, $gf)
        [void](Show-Result $r $out $sw)
        $c = Show-Done $out @('Зробити ще одну гіфку з цього відео|Той самий файл — інший момент або інша якість.')
        if ($c -ne 0) { return }
    }
}

# ===================== H.265 ДЛЯ АРХІВУ =====================
function Do-H265 {
    $files = @(Select-Files 'СТИСНЕННЯ В H.265 (АРХІВ)')
    if ($files.Count -eq 0) { return }
    Show-Header $script:Section
    Write-Host '  Читаю файли...' -ForegroundColor DarkGray
    $infos = @(foreach ($f in $files) { $x = Get-Info $f; if ($x -and $x.V) { $x } })
    Show-Header $script:Section
    if ($infos.Count -eq 0) { Write-Host '  Серед вибраних файлів нема відео.' -ForegroundColor Red; Pause-Key; return }

    Write-Host '  Що це: H.265 (HEVC) — новіший формат стиснення відео. Картинка та сама,' -ForegroundColor Gray
    Write-Host '  а файл важить у 2–3 рази менше. Зручно, щоб записи не забивали диск.' -ForegroundColor Gray
    Write-Host '  Мінус: старі телефони й деякі програми його не відкриють, а Discord у браузері' -ForegroundColor DarkGray
    Write-Host '  може не показати відео. Для пересилання краще «Стиснути під Discord».' -ForegroundColor DarkGray
    Write-Host ''
    $sum = 0.0
    for ($i = 0; $i -lt $infos.Count; $i++) {
        $x = $infos[$i]; $sz = Get-FileSize $x.Path; $sum += $sz
        Write-Host ('  {0}. ' -f ($i + 1)) -NoNewline -ForegroundColor White
        Write-Host $x.Name -NoNewline -ForegroundColor Cyan
        Write-Host ('  {0}' -f (Format-Size $sz)) -NoNewline -ForegroundColor DarkGray
        if ($x.V.codec_name -eq 'hevc') { Write-Host '  (вже H.265 — виграшу майже не буде)' -ForegroundColor DarkYellow } else { Write-Host '' }
    }
    if ($infos.Count -gt 1) { Write-Host ('     Разом: {0}' -f (Format-Size $sum)) -ForegroundColor DarkGray }

    $m = Show-Menu @(
        'Висока якість (рекомендую)|На око не відрізнити від оригіналу. Файл зазвичай у 2–3 рази менший.',
        'Менший розмір|Ще легший файл, але в динамічних сценах (вибухи, різкі повороти камери) може трохи милити.'
    )
    if ($m -lt 0) { return }
    $q = 24; if ($m -eq 1) { $q = 28 }

    $results = @()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $infos.Count; $i++) {
        $x = $infos[$i]
        $ext = Get-OutExt $x.Ext $true
        $out = Get-FreePath $x.Dir ($x.Base + '_h265') $ext
        $pre = @('-i', $x.Path, '-map', '0:V?', '-map', '0:a?', '-map', '0:s?', '-map_metadata', '0', '-c', 'copy')
        $post = @()
        if ($ext -in '.mp4', '.mov', '.m4v') { $post += @('-tag:v', 'hvc1') }   # щоб відкривалось і на iPhone/Mac
        $post += (Get-MovFlags $ext) + @('-n', $out)
        $total = 0.0; if ($null -ne $x.Duration) { $total = $x.Duration }
        $label = 'Файл {0} з {1}: {2}' -f ($i + 1), $infos.Count, $x.Name
        $r = Invoke-Encode $pre $post $out $total $label 'hevc' 'q' $q
        $before = Get-FileSize $x.Path
        if ($r.Code -eq 0 -and -not $r.Cancelled -and [IO.File]::Exists($out)) {
            $results += @{ Name = $x.Name; Out = $out; Before = $before; After = (Get-FileSize $out); Ok = $true; Enc = $r.Enc }
        } else {
            Remove-FileSafe $out
            $err = ''; if (@($r.Log).Count -gt 0) { $err = @($r.Log)[-1] }
            $results += @{ Name = $x.Name; Ok = $false; Cancelled = $r.Cancelled; Err = $err }
            if ($r.Cancelled) { break }
        }
    }

    Show-Header $script:Section
    $okR = @($results | Where-Object { $_.Ok })
    foreach ($res in $results) {
        if ($res.Ok) {
            $d = 0.0; if ($res.Before -gt 0) { $d = (1 - $res.After / $res.Before) * 100 }
            Write-Host '  [OK] ' -NoNewline -ForegroundColor Green; Write-Host $res.Name -ForegroundColor Cyan
            if ($d -ge 0) {
                Write-Host ('       {0} -> {1}  (-{2}%)' -f (Format-Size $res.Before), (Format-Size $res.After), [int]$d) -ForegroundColor Gray
            } else {
                Write-Host ('       {0} -> {1}  (+{2}% — вийшов більшим, краще лиши оригінал)' -f (Format-Size $res.Before), (Format-Size $res.After), [int](-$d)) -ForegroundColor Yellow
            }
        } elseif ($res.Cancelled) {
            Write-Host ('  [--] {0} — зупинено' -f $res.Name) -ForegroundColor Yellow
        } else {
            Write-Host ('  [X]  {0} — помилка: {1}' -f $res.Name, $res.Err) -ForegroundColor Red
        }
    }
    Write-Host ''
    if ($okR.Count -gt 0) {
        $b = 0.0; $a = 0.0
        foreach ($res in $okR) { $b += $res.Before; $a += $res.After }
        Write-Host '  Разом:    ' -NoNewline -ForegroundColor DarkGray
        Write-Host ('{0} -> {1}, звільниться {2}, якщо видалиш оригінали' -f (Format-Size $b), (Format-Size $a), (Format-Size ([math]::Max(0, $b - $a)))) -ForegroundColor White
        Write-Host '  Кодував:  ' -NoNewline -ForegroundColor DarkGray; Write-Host $okR[0].Enc
    }
    Write-Host '  Зайняло:  ' -NoNewline -ForegroundColor DarkGray; Write-Host (Format-Elapsed $sw.Elapsed.TotalSeconds) -ForegroundColor White
    Write-Host "`n  Оригінали я не чіпав — переглянь нові файли і видали старі сам, якщо все ок." -ForegroundColor DarkGray
    $last = ''; if ($okR.Count -gt 0) { $last = $okR[$okR.Count - 1].Out }
    [void](Show-Done $last)
}

# ===================== ОНОВЛЕННЯ З GITHUB =====================
# Дивиться останній реліз на GitHub. Повертає реліз, якщо він новіший, інакше $null.
# Без -Force перевіряє не частіше ніж раз на 6 годин, щоб не гальмувати запуск.
function Get-NewRelease([switch]$Force) {
    $stamp = Join-Path $StateDir 'update_check.txt'
    if (-not $Force) {
        try {
            if ([IO.File]::Exists($stamp)) {
                $last = [DateTime]::Parse([IO.File]::ReadAllText($stamp).Trim(), $Inv, [Globalization.DateTimeStyles]::RoundtripKind)
                if (((Get-Date) - $last).TotalHours -lt 6) { return $null }
            }
        } catch {}
    }
    try {
        [void][IO.Directory]::CreateDirectory($StateDir)
        [IO.File]::WriteAllText($stamp, (Get-Date).ToString('o', $Inv))
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'video-tool-dasventur' } -TimeoutSec 5
    } catch { return $null }
    $new = $null; $cur = $null
    $tag = "$($rel.tag_name)".TrimStart('v', 'V')
    if (-not [version]::TryParse($tag, [ref]$new) -or -not [version]::TryParse($Version, [ref]$cur)) { return $null }
    if ($new -le $cur) { return $null }
    return $rel
}

function Offer-Update($rel) {
    Show-Header 'ОНОВЛЕННЯ'
    Write-Host ('  Вийшла нова версія: {0}  (у тебе v{1})' -f $rel.tag_name, $Version) -ForegroundColor Green
    $notes = @("$($rel.body)" -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 8)
    if ($notes.Count -gt 0) {
        Write-Host "`n  Що нового:" -ForegroundColor Yellow
        foreach ($l in $notes) { Write-Host "    $l" -ForegroundColor Gray }
    }
    $c = Show-Menu @(
        'Оновити зараз|Скачаю нову версію з GitHub і перезапущу програму. Займе кілька секунд, ffmpeg качати заново не треба.',
        'Пізніше|Нагадаю наступного разу (перевіряю не частіше ніж раз на 6 годин).'
    )
    if ($c -eq 0) { Install-Update $rel }
}

# Качає новий .bat поруч зі старим (*.new) і виходить з кодом 98 — далі батник сам підміняє файл
function Install-Update($rel) {
    $urls = @()
    $asset = @($rel.assets) | Where-Object { $_.name -like '*.bat' } | Select-Object -First 1
    if ($asset) { $urls += $asset.browser_download_url }
    $urls += "https://raw.githubusercontent.com/$Repo/$($rel.tag_name)/VideoTool.bat"
    $tmp = $env:VT_SCRIPT + '.new'
    $ok = $false
    foreach ($u in $urls) {
        Write-Host "`n  Качаю: $u" -ForegroundColor DarkGray
        try {
            try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
            $wc = New-Object Net.WebClient
            $wc.Headers['User-Agent'] = 'video-tool-dasventur'
            $text = (New-Object Text.UTF8Encoding($false)).GetString($wc.DownloadData($u))
            if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }   # BOM ламає батник
            if (-not $text.StartsWith('<# :') -or $text -notmatch '\$Version\s*=') { throw 'скачаний файл не схожий на Video Tool' }
            $text = $text.Replace("`r`n", "`n").Replace("`n", "`r`n")                               # батнику потрібні CRLF
            [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding($false)))
            $ok = $true
            break
        } catch { Write-Host "  Не вийшло: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    if ($ok) {
        Write-Host "`n  [OK] Скачав. Перезапускаю..." -ForegroundColor Green
        Start-Sleep -Milliseconds 800
        exit 98
    }
    Remove-FileSafe $tmp
    Write-Host "`n  Оновитись не вдалося — спробуй пізніше або скачай вручну з GitHub." -ForegroundColor Red
    Pause-Key
}

# ===================== ПРО ПРОГРАМУ =====================
function Show-About {
    $script:Section = 'ПРО ПРОГРАМУ'
    Show-Header $script:Section
    Write-Host "  Video Tool v$Version" -ForegroundColor Cyan
    Write-Host '  by dasventur & Claude' -ForegroundColor Gray
    $repoUrl = "https://github.com/$Repo"
    $repoLink = if ($env:WT_SESSION) { "$([char]27)]8;;$repoUrl$([char]27)\$repoUrl$([char]27)]8;;$([char]27)\" } else { $repoUrl }
    Write-Host '  GitHub:   ' -NoNewline -ForegroundColor DarkGray; Write-Host $repoLink -ForegroundColor Cyan
    Write-Host ''
    Write-Host '  ffmpeg:   ' -NoNewline -ForegroundColor DarkGray; Write-Host ("$($script:FFVer)  ($ffmpeg)")
    foreach ($k in @('h264', 'hevc')) {
        $name = if ($script:EncCache.ContainsKey($k)) { $script:EncCache[$k].Name } else { 'визначиться при першому перекодуванні' }
        Write-Host ('  {0}:     ' -f $k.ToUpper()) -NoNewline -ForegroundColor DarkGray; Write-Host $name
    }
    Write-Host ''
    Write-Host '  Що нового:' -ForegroundColor Yellow
    $log = @(
        @('v2.1', 'автооновлення з GitHub; фікс підказок у меню (у PowerShell $W і $w — одна й та сама змінна, знайшов Gemini)'),
        @('v2.0', 'стиснення під Discord (з нарізкою на частини), GIF, H.265 для архіву, підказки під пунктами меню'),
        @('v1.3', 'фікс помилки, коли в імені користувача кирилиця (шлях типу 6145~1)'),
        @('v1.2', 'ffmpeg качається з GitHub, а не з повільного gyan.dev'),
        @('v1.1', 'окремий екран прогресу й результату, час кодування, лог без дублів'),
        @('v1.0', 'обрізка, змішування звуку, склеювання, меню стрілками, автоскачування ffmpeg')
    )
    foreach ($e in $log) {
        Write-Host ('  {0}  ' -f $e[0]) -NoNewline -ForegroundColor White
        Write-Host $e[1] -ForegroundColor Gray
    }
    $c = Show-Menu @(
        'Перевірити оновлення|Подивитися, чи нема новішої версії на GitHub.',
        'Відкрити GitHub|Сторінка проєкту в браузері: код, релізи, історія змін.',
        'Назад|У головне меню.'
    )
    if ($c -eq 0) {
        Write-Host '  Перевіряю...' -ForegroundColor DarkGray
        $rel = Get-NewRelease -Force
        if ($rel) { Offer-Update $rel }
        else { Write-Host ('  У тебе остання версія (v{0}).' -f $Version) -ForegroundColor Green; Pause-Key }
    } elseif ($c -eq 1) {
        Start-Process $repoUrl
    }
}

# ======================= СТАРТ =======================
$ffmpeg = Find-Tool 'ffmpeg'
$ffprobe = Find-Tool 'ffprobe'
if (-not $ffmpeg -or -not $ffprobe) {
    Install-FFmpeg
    $ffmpeg = Find-Tool 'ffmpeg'
    $ffprobe = Find-Tool 'ffprobe'
    if (-not $ffmpeg -or -not $ffprobe) { Fail 'ffmpeg так і не знайшовся.' }
}

try {
    $vl = "$(@(& $ffmpeg -hide_banner -version)[0])"
    if ($vl -match 'ffmpeg version (\S+)') {
        $fv = $matches[1]
        if ($fv -match '^(\d+(?:\.\d+)*)') { $fv = $matches[1] } elseif ($fv.Length -gt 14) { $fv = $fv.Substring(0, 14) }
        $script:FFVer = $fv
    }
} catch {}

# файли, перетягнуті на .bat
$n = 0; [void][int]::TryParse("$env:VT_N", [ref]$n)
$droppedNow = @()
for ($i = 1; $i -le $n; $i++) {
    $p = [Environment]::GetEnvironmentVariable("VT_ARG$i")
    if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { $droppedNow += $p }
}
$main = @(
    @{ Act = 'cut';   Item = 'Обрізати відео|Вирізати потрібний шматок. «Швидко» — миттєво й без втрати якості, «Точно» — рівно до кадру, але з перекодуванням.' },
    @{ Act = 'dc';    Item = 'Стиснути під Discord|Підганяє відео під ліміт Discord: сам рахує якість, за потреби зменшує роздільність і зливає звук в одну доріжку. Не влазить — поріже на частини.' },
    @{ Act = 'mix';   Item = 'Змішати аудіодоріжки (гра + мікрофон)|Гра й мікрофон пишуться окремими доріжками, а більшість плеєрів і Discord грають тільки першу — і тебе не чути. Тут вони зливаються в одну.' },
    @{ Act = 'cat';   Item = 'Склеїти кілька відео в одне|Кілька записів в один файл. Однакові параметри — склеїть миттєво, різні — перекодує під перше відео.' },
    @{ Act = 'gif';   Item = 'Зробити GIF|Вибираєш момент «з … по …» — отримуєш гіфку. Краще до 10 секунд, бо гіфки дуже важкі.' },
    @{ Act = 'h265';  Item = 'Стиснути в H.265 (для архіву)|Те саме відео, але займає в 2–3 рази менше місця на диску. Для зберігання записів, не для пересилання. Можна кілька файлів одразу.' },
    @{ Act = 'about'; Item = 'Про програму|Версія, ffmpeg, яким кодувальником працює, що нового і перевірка оновлень.' },
    @{ Act = 'exit';  Item = 'Вихід|Закрити програму.' }
)
$mainItems = @($main | ForEach-Object { $_.Item })

# Тихо перевіряємо оновлення (не частіше ніж раз на 6 годин)
$upd = Get-NewRelease
if ($upd) { Offer-Update $upd }

$mainSel = 0
if ($droppedNow.Count -ge 2) { $script:Dropped = $droppedNow; $mainSel = 3 }
elseif ($droppedNow.Count -eq 1) { $script:CurrentFile = $droppedNow[0]; $script:FreshDrop = $true; $script:Dropped = $droppedNow }

while ($true) {
    $script:Section = ''
    Show-Header ''
    if ($script:Dropped.Count -ge 2) {
        Write-Host ('  Перетягнуто ' + (Plural $script:Dropped.Count 'файл' 'файли' 'файлів')) -ForegroundColor DarkGray
    } elseif ($script:CurrentFile) {
        Write-Host '  Файл: ' -NoNewline -ForegroundColor DarkGray
        Write-Host ([IO.Path]::GetFileName($script:CurrentFile)) -ForegroundColor Cyan
    }
    $c = Show-Menu $mainItems $mainSel
    if ($c -lt 0) { break }
    $mainSel = $c
    $act = $main[$c].Act
    if ($act -eq 'exit') { break }
    if     ($act -eq 'cut')   { Do-Cut }
    elseif ($act -eq 'dc')    { Do-Discord }
    elseif ($act -eq 'mix')   { Do-Mix }
    elseif ($act -eq 'cat')   { Do-Concat }
    elseif ($act -eq 'gif')   { Do-Gif }
    elseif ($act -eq 'h265')  { Do-H265 }
    elseif ($act -eq 'about') { Show-About }
    if ($script:Dropped.Count -eq 1) { $script:Dropped = @() }
}

Write-Host "`n  Дякую, що користуєшся! Video Tool v$Version by dasventur & Claude" -ForegroundColor DarkGray
Wait-Close 2
exit 0
