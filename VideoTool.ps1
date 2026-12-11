
# =====================================================================
#  VIDEO TOOL — сама програма (ядро)
#  by dasventur & Claude · https://github.com/DasVentur/easyvideotool
#
#  Запускати не напряму, а через VideoTool.bat: він щоразу підтягує
#  свіжу версію цього файлу з GitHub (гілка main) і запускає її.
#  Файл: UTF-8 з BOM, CRLF.
# =====================================================================
$ErrorActionPreference = 'Stop'
$Inv = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}

trap {
    if ($script:GuiChild) {
        # прихований процес (вікно): консолі не видно, тому показуємо помилку віконцем
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $__m = "Помилка: $($_.Exception.Message)"
            if ($_.InvocationInfo) { $__m += "`n`nРядок $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())" }
            [void][System.Windows.Forms.MessageBox]::Show($__m, 'Video Tool', 'OK', 'Error')
        } catch {}
        exit 99
    }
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
$Version = '4.0'
$Repo    = 'DasVentur/easyvideotool'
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
    if ($script:GuiChild) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][System.Windows.Forms.MessageBox]::Show("$msg", 'Video Tool', 'OK', 'Error')
        } catch {}
        exit 99
    }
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
    if ($env:VT_SCRIPT) {
        $here = Join-Path ([IO.Path]::GetDirectoryName($env:VT_SCRIPT)) "$name.exe"
        if (Test-Path -LiteralPath $here) { return $here }
    }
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
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/GyanD/codexffmpeg/releases/latest' -UserAgent 'video-tool-dasventur' -TimeoutSec 15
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
    if ($script:Sync) { return Invoke-FFSync $FFArgs $Total $Label }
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

# Те саме, що Invoke-FF, але для вікна: працює у фоновому потоці (Start-GuiJob)
# і замість малювання в консолі пише прогрес у $Sync, а вікно читає його таймером
function Invoke-FFSync([string[]]$FFArgs, [double]$Total, [string]$Label) {
    $s = $script:Sync
    $log = New-Object System.Collections.Generic.List[string]
    if ($s.Cancel) { return @{ Code = -1; Cancelled = $true; Log = $log; Total = $Total; Enc = $null } }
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

    $s.Label = $Label; $s.Total = $Total; $s.Cur = 0.0; $s.Speed = ''; $s.Stat = ''; $s.Tail = ''
    $s.Note = if ($script:FFNote) { $script:FFNote } else { '' }
    $script:FFNote = $null
    $stat = ''; $cancelled = $false; $code = -1
    $pk = @{}

    $p = [Diagnostics.Process]::Start($psi)
    try {
        $to = $p.StandardOutput.ReadLineAsync()
        $te = $p.StandardError.ReadLineAsync()
        $outDone = $false; $errDone = $false
        while (-not ($outDone -and $errDone)) {
            $busy = $false
            if (-not $outDone -and $to.IsCompleted) {
                $busy = $true
                $l = $to.Result
                if ($null -eq $l) { $outDone = $true } else {
                    if ($l -match '^out_time_(?:us|ms)=(\d+)') { $s.Cur = [double]$matches[1] / 1e6 }
                    elseif ($l -match '^speed=\s*(.+)$') { $s.Speed = $matches[1].Trim(); $pk['speed'] = $s.Speed }
                    elseif ($l -match '^(frame|fps|bitrate|total_size|out_time)=\s*(.*)$') { $pk[$matches[1]] = $matches[2].Trim() }
                    elseif ($l -match '^progress=') {
                        # рядок «frame=… fps=… time=…» для логу (stderr з -stats приходить не завжди)
                        $sz = ''
                        $tsz = 0.0
                        if ([double]::TryParse("$($pk['total_size'])", [ref]$tsz) -and $tsz -gt 0) { $sz = ' size=' + (Format-Size $tsz) }
                        $tm = "$($pk['out_time'])" -replace '\.\d+$', ''
                        $s.Stat = 'frame={0} fps={1}{2} time={3} bitrate={4} speed={5}' -f $pk['frame'], $pk['fps'], $sz, $tm, $pk['bitrate'], $pk['speed']
                    }
                    $to = $p.StandardOutput.ReadLineAsync()
                }
            }
            if (-not $errDone -and $te.IsCompleted) {
                $busy = $true
                $l = $te.Result
                if ($null -eq $l) { $errDone = $true } else {
                    $l = $l.TrimEnd()
                    if ($l) {
                        if ($l -match '^(frame|size)=') { $stat = $l; $s.Stat = $l }
                        else {
                            $log.Add($l); if ($log.Count -gt 200) { $log.RemoveAt(0) }
                            $n = [math]::Min(6, $log.Count)
                            $s.Tail = $log.GetRange($log.Count - $n, $n) -join "`n"
                        }
                    }
                    $te = $p.StandardError.ReadLineAsync()
                }
            }
            if ($s.Cancel -and -not $cancelled) {
                $cancelled = $true
                try { $p.Kill() } catch {}
            }
            if (-not $busy) { Start-Sleep -Milliseconds 25 }
        }
        $p.WaitForExit()
        $code = $p.ExitCode
        if ($code -eq 0 -and $Total -gt 0) { $s.Cur = $Total }
    } finally {
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
    }
    if ($stat) { $log.Add($stat) } elseif ($s.Stat) { $log.Add($s.Stat) }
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
# Що і як різати (спільне для консолі й вікна). $End = $null — до кінця
function Get-CutJob($info, [double]$Start, $End, [bool]$Precise) {
    $endLabel = if ($null -eq $End) { 'end' } else { Format-Stamp $End }
    $ext = Get-OutExt $info.Ext $Precise
    $out = Get-FreePath $info.Dir ('{0}_cut_{1}_to_{2}' -f $info.Base, (Format-Stamp $Start), $endLabel) $ext
    $total = 0.0
    if ($null -ne $End) { $total = $End - $Start } elseif ($null -ne $info.Duration) { $total = $info.Duration - $Start }
    $pre = @('-ss', (Num $Start), '-i', $info.Path)
    if ($null -ne $End) { $pre += @('-t', (Num ($End - $Start))) }
    $pre += @('-map', '0:V?', '-map', '0:a?', '-map', '0:s?', '-map_metadata', '0', '-c', 'copy')
    $post = (Get-MovFlags $ext) + @('-n', $out)
    $endText = if ($null -eq $End) { 'кінця' } else { Format-Time $End }
    $label = 'Ріжу {0} -> {1}' -f (Format-Time $Start), $endText
    return @{ Pre = $pre; Post = $post; Out = $out; Total = $total; Label = $label; Precise = $Precise }
}

function Invoke-CutJob($job) {
    if ($job.Precise) { return Invoke-Encode $job.Pre $job.Post $job.Out $job.Total $job.Label }
    return Invoke-FF ($job.Pre + @('-avoid_negative_ts', 'make_zero') + $job.Post) $job.Total $job.Label
}

function Do-Cut {
    $file = Select-InputFile 'ОБРІЗКА'
    if (-not $file) { return }
    $info = Get-Info $file
    if (-not $info) { Show-Header 'ОБРІЗКА'; Write-Host '  Не вдалося прочитати файл — це точно відео?' -ForegroundColor Red; Pause-Key; return }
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
        $job = Get-CutJob $info $start $end ($m -eq 1)
        $out = $job.Out
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-CutJob $job
        [void](Show-Result $r $out $sw)

        $c = Show-Done $out @('Вирізати ще шматок з цього файлу|Той самий відос — новий відрізок.')
        if ($c -ne 0) { return }
    }
}

# =================== ЗМІШУВАННЯ АУДІО ===================
# Що і як змішувати. $Weights — множники гучності по доріжках (1 = як є), $Keep — лишити оригінали
function Get-MixJob($info, $Weights, [bool]$Keep) {
    $na = $info.Audio.Count
    $wl = @($Weights)
    $ext = Get-OutExt $info.Ext $true
    $out = Get-FreePath $info.Dir ($info.Base + '_mixed') $ext
    $ins = (0..($na - 1) | ForEach-Object { '[0:{0}]' -f $info.Audio[$_].index }) -join ''
    $w = ($wl | ForEach-Object { Num $_ }) -join ' '
    $filter = '{0}amix=inputs={1}:duration=longest:normalize=0:weights={2}[mix]' -f $ins, $na, $w

    $a = @('-i', $info.Path, '-filter_complex', $filter, '-map', '0:V?', '-map', '[mix]')
    if ($Keep) { $a += @('-map', '0:a') }
    $a += @('-map', '0:s?', '-map_metadata', '0', '-c', 'copy', '-c:a:0', 'aac', '-b:a:0', '192k', '-metadata:s:a:0', 'title=Mix')
    if ($Keep) { $a += @('-disposition:a', '0', '-disposition:a:0', 'default') }
    $a += (Get-MovFlags $ext) + @('-n', $out)

    $total = 0.0; if ($null -ne $info.Duration) { $total = $info.Duration }
    $label = 'Змішую {0} (ваги: {1})' -f (Plural $na 'доріжку' 'доріжки' 'доріжок'), $w
    return @{ Args = $a; Out = $out; Total = $total; Label = $label; Filter = $filter }
}

function Invoke-MixJob($job) {
    return Invoke-FF $job.Args $job.Total $job.Label
}

# Список доріжок з повзунками під поточний файл
function Update-MixTracks {
    $u = $script:Ui
    $info = $script:CurInfo
    $script:MixSliders = @()
    $u.MixTracks.Children.Clear()
    if (-not $info) { return }
    Set-FileCard 'Mix' $info
    $na = $info.Audio.Count
    if ($na -lt 2) {
        $u.MixNoneText.Text = if ($na -eq 0) { 'У цьому файлі нема аудіодоріжок — нема чого змішувати. Можна обрати інший файл.' }
                              else { 'Тут 1 аудіодоріжка — нема чого змішувати. Можна обрати інший файл.' }
        $u.MixNone.Visibility = 'Visible'
        $u.MixTrackBox.Visibility = 'Collapsed'
        $u.MixKeepBox.Visibility = 'Collapsed'
        $u.MixGo.IsEnabled = $false
        return
    }
    $u.MixNone.Visibility = 'Collapsed'
    $u.MixTrackBox.Visibility = 'Visible'
    $u.MixKeepBox.Visibility = 'Visible'
    $u.MixGo.IsEnabled = $true
    Set-OptionIndex 'MixKeep' 0
    $list = @()
    for ($j = 0; $j -lt $na; $j++) {
        $row = New-Object Windows.Controls.Grid
        $row.Margin = '0,4,0,4'
        foreach ($wd in @('*', '260', '56')) {
            $cd = New-Object Windows.Controls.ColumnDefinition
            $cd.Width = if ($wd -eq '*') { New-Object Windows.GridLength(1, 'Star') } else { New-Object Windows.GridLength([double]$wd) }
            $row.ColumnDefinitions.Add($cd)
        }
        $label = Get-TrackLabel $info.Audio[$j]
        $nm = New-TextBlock ('{0}. {1}' -f ($j + 1), $label) 13 '#F2F2F5'
        $nm.VerticalAlignment = 'Center'
        $nm.Margin = '0,0,14,0'
        $nm.ToolTip = $label
        $sl = New-UiElement '<Slider Minimum="0" Maximum="200" Value="100" TickFrequency="5" IsSnapToTickEnabled="True" SmallChange="5" LargeChange="10" Style="{DynamicResource Vol}" VerticalAlignment="Center"/>'
        $pc = New-TextBlock '100%' 14 '#F2F2F5' -Bold
        $pc.HorizontalAlignment = 'Right'
        $pc.VerticalAlignment = 'Center'
        $sl.Tag = $pc
        $sl.Add_ValueChanged({
            param($s, $e)
            Invoke-Safe {
                $v = [int][math]::Round($s.Value)
                $s.Tag.Text = '{0}%' -f $v
                $s.Tag.Foreground = if ($v -eq 0) { '#8B8B97' } else { '#F2F2F5' }
            }
        })
        [Windows.Controls.Grid]::SetColumn($sl, 1); [Windows.Controls.Grid]::SetColumn($pc, 2)
        [void]$row.Children.Add($nm); [void]$row.Children.Add($sl); [void]$row.Children.Add($pc)
        [void]$u.MixTracks.Children.Add($row)
        $list += $sl
    }
    $script:MixSliders = $list
}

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

    $job = Get-MixJob $info $weights ($k -eq 1)
    $out = $job.Out
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-MixJob $job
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

# ---------- спільна логіка (консоль і вікно) ----------
# Що і як склеювати. $Reencode = $false — швидко (concat-список, -c copy), $true — через filter_complex.
# Нічого не створює на диску: тимчасовий concat-список пишеться в Invoke-ConcatJob і там же видаляється.
function Get-ConcatJob($list, [bool]$Reencode) {
    $list = @($list)
    $first = $list[0]
    $total = 0.0
    foreach ($x in $list) { if ($null -ne $x.Duration) { $total += $x.Duration } else { $total = 0.0; break } }
    $ext = Get-OutExt $first.Ext $Reencode
    $out = Get-FreePath $first.Dir ($first.Base + '_merged') $ext
    $label = 'Склеюю ' + (Plural $list.Count 'файл' 'файли' 'файлів')

    if (-not $Reencode) {
        $lst = Join-Path $TmpDir ('vt_concat_{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $txt = (($list | ForEach-Object { "file '" + $_.Path.Replace("'", "'\''") + "'" }) -join "`n") + "`n"
        $a = @('-f', 'concat', '-safe', '0', '-i', $lst, '-map', '0:V?', '-map', '0:a?', '-c', 'copy', '-map_metadata', '0') + (Get-MovFlags $ext) + @('-n', $out)
        return @{ Reencode = $false; Args = $a; ListPath = $lst; ListText = $txt; Out = $out; Total = $total; Label = $label; Count = $list.Count }
    }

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
    return @{ Reencode = $true; Pre = $pre; Post = $post; Out = $out; Total = $total; Label = $label; Count = $list.Count }
}

# Запуск зібраної роботи. Повертає результат Invoke-FF / Invoke-Encode
function Invoke-ConcatJob($job) {
    if ($job.Reencode) { return Invoke-Encode $job.Pre $job.Post $job.Out $job.Total $job.Label }
    [void][IO.Directory]::CreateDirectory($TmpDir)
    [IO.File]::WriteAllText($job.ListPath, $job.ListText, (New-Object Text.UTF8Encoding($false)))
    try { return Invoke-FF $job.Args $job.Total $job.Label }
    finally { Remove-FileSafe $job.ListPath }
}

function Run-Concat($list) {
    Show-Header 'СКЛЕЮВАННЯ ВІДЕО'
    for ($i = 0; $i -lt $list.Count; $i++) {
        Write-Host ('  {0}. {1}' -f ($i + 1), $list[$i].Name) -ForegroundColor Cyan
    }
    Write-Host ''
    foreach ($x in $list) { if (-not $x.V) { Write-Host "  У файлі $($x.Name) нема відео — склеювати нема що." -ForegroundColor Red; Pause-Key; return $false } }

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

    $job = Get-ConcatJob $list $re
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ConcatJob $job
    [void](Show-Result $r $job.Out $sw)
    [void](Show-Done $job.Out)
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
    $s = Invoke-DiscordSplit $info $rg $Limit $MB $Parts
    $outs = @($s.Outs); $fail = $s.Fail; $partLen = $s.PartLen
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
    Write-Host '  Зайняло:  ' -NoNewline -ForegroundColor DarkGray; Write-Host (Format-Elapsed $s.Sw.Elapsed.TotalSeconds) -ForegroundColor White
    $last = ''; if ($outs.Count -gt 0) { $last = $outs[0].Path }
    [void](Show-Done $last)
}

# ---------- спільна логіка (консоль і вікно) ----------
# Що рахуємо перед стисненням: ліміт, план якості, на скільки частин різати
function Get-DiscordJob($info, $rg, [double]$MB) {
    $limit = $MB * 1000 * 1000
    $plan = Get-DiscordPlan $rg.Len $limit $info
    $need = [math]::Max(2, [int][math]::Ceiling($rg.Len / (Get-DiscordPartMax $limit)))
    return @{ MB = $MB; Limit = $limit; Start = $rg.Start; Len = $rg.Len; Plan = $plan; Need = $need; PartLen = ($rg.Len / $need) }
}

# Стиснути одним файлом (з повторними спробами всередині Invoke-DiscordPart)
function Invoke-DiscordSingle($info, $job) {
    $out = Get-FreePath $info.Dir ($info.Base + '_discord') '.mp4'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = Invoke-DiscordPart $info $job.Start $job.Len $job.Limit $out ('Стискаю під {0} МБ' -f (Num $job.MB))
    return @{ R = $res.R; Fit = $res.Fit; Size = $res.Size; Out = $out; Sw = $sw }
}

# Нарізка на частини, кожна під ліміт. Нічого не показує, повертає дані:
#   Outs = @( @{ Path; Size; Fit } ), Fail = результат ffmpeg, що впав/зупинений ($null = все ок), PartLen, Sw
function Invoke-DiscordSplit($info, $rg, [double]$Limit, [double]$MB, [int]$Parts) {
    $partLen = $rg.Len / $Parts
    $outs = @(); $fail = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Parts; $i++) {
        $out = Get-FreePath $info.Dir ('{0}_discord_part{1}of{2}' -f $info.Base, ($i + 1), $Parts) '.mp4'
        $res = Invoke-DiscordPart $info ($rg.Start + $i * $partLen) $partLen $Limit $out ('Частина {0} з {1} · під {2} МБ' -f ($i + 1), $Parts, (Num $MB))
        if ($res.R.Cancelled -or $res.R.Code -ne 0) { $fail = $res.R; Remove-FileSafe $out; break }
        $outs += @{ Path = $out; Size = $res.Size; Fit = $res.Fit }
    }
    return @{ Outs = $outs; Fail = $fail; PartLen = $partLen; Sw = $sw }
}

# Результат для вікна: один файл. NeedSplit = не влізло, можна запропонувати порізати
function New-DiscordOneResult($res, $job) {
    $r = New-JobResult $res.R $res.Out $res.Sw
    if ($r.Status -ne 'ok') { return $r }
    $f = $r.Files[0]
    if ($res.Fit) {
        $f.Note = 'влазить'; $f.Good = $true
        $r.Rows += , @('Ліміт', ('{0} з {1} МБ — влазить, можна кидати' -f (Format-Size $res.Size), (Num $job.MB)))
    } else {
        $f.Note = 'не влазить'; $f.Good = $false
        $r.Status = 'warn'
        $r.Warn = 'Навіть після стиснення вийшло {0} — у {1} МБ не влазить. Можна порізати відео на частини: кожна влізе.' -f (Format-Size $res.Size), (Num $job.MB)
        $r.NeedSplit = $true
    }
    return $r
}

# Результат для вікна: нарізка на частини
function New-DiscordPartsResult($s, [double]$MB) {
    $outs = @($s.Outs)
    $files = @($outs | ForEach-Object {
        if ($_.Fit) { @{ Path = $_.Path; Size = $_.Size; Note = 'влазить'; Good = $true } }
        else { @{ Path = $_.Path; Size = $_.Size; Note = 'не влізла'; Good = $false } }
    })
    $el = $s.Sw.Elapsed.TotalSeconds
    if ($s.Fail -and $s.Fail.Cancelled) {
        $sub = 'Недороблену частину видалив.'
        if ($outs.Count) { $sub = 'Недороблену частину видалив, готові частини ({0}) лишились.' -f $outs.Count }
        return @{ Status = 'cancelled'; Sub = $sub; Files = $files; Rows = @(, @('Встиг попрацювати', (Format-Elapsed $el))) }
    }
    if ($s.Fail) {
        return @{
            Status = 'error'; Files = $files
            Sub    = 'ffmpeg завершився з помилкою (код {0}). Останні рядки логу:' -f $s.Fail.Code
            Log    = @(@($s.Fail.Log) | Select-Object -Last 10)
        }
    }
    $rows = @()
    if ($outs.Count) { $rows += , @('Папка', [IO.Path]::GetDirectoryName($outs[0].Path)) }
    $rows += , @('Зайняло', (Format-Elapsed $el))
    $res = @{
        Status = 'ok'
        Sub    = '{0} по ~{1}' -f (Plural $outs.Count 'частина' 'частини' 'частин'), (Format-Short $s.PartLen)
        Files  = $files; Rows = $rows
    }
    if (@($outs | Where-Object { -not $_.Fit }).Count) {
        $res.Status = 'warn'
        $res.Warn = 'Не всі частини влізли в {0} МБ навіть після 3 спроб. Спробуй більший ліміт або коротший відрізок.' -f (Num $MB)
    }
    return $res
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

    $job = Get-DiscordJob $info $rg $mb
    $limit = $job.Limit; $plan = $job.Plan; $need = $job.Need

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

    $res = Invoke-DiscordSingle $info $job
    $out = $res.Out
    $ok = Show-Result $res.R $out $res.Sw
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
# Три якості GIF: @(ширина, к/с). Індекс = номер картки/пункту меню
function Get-GifQualities {
    return @(@(480, 12), @(640, 15), @(960, 24))
}

# Попередження про задовгий відрізок (або $null, якщо все гаразд)
function Get-GifWarning($len) {
    if ($null -ne $len -and $len -gt 20) {
        return ('Увага: {0} — задовго для гіфки, файл може вийти на десятки мегабайт.' -f (Format-Short $len))
    }
    return $null
}

# Що і як робити: palettegen/paletteuse. $quality = 0..2. $end = $null — до кінця
function Get-GifJob($info, [double]$Start, $End, $Len, [int]$Quality) {
    $q = (Get-GifQualities)[$Quality]
    $gw = [math]::Min([int]$q[0], [int]$info.V.width)
    $gf = $q[1]
    $fc = '[0:{0}]fps={1},scale={2}:-2:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle[g]' -f $info.V.index, $gf, $gw
    $endLabel = if ($null -eq $End) { 'end' } else { Format-Stamp $End }
    $out = Get-FreePath $info.Dir ('{0}_gif_{1}_to_{2}' -f $info.Base, (Format-Stamp $Start), $endLabel) '.gif'
    $a = @('-ss', (Num $Start), '-i', $info.Path, '-t', (Num $Len), '-filter_complex', $fc, '-map', '[g]', '-loop', '0', '-n', $out)
    $label = 'Роблю GIF · {0}px · {1} кадрів/с' -f $gw, $gf
    return @{ Args = $a; Out = $out; Total = [double]$Len; Label = $label }
}

function Invoke-GifJob($job) {
    return Invoke-FF $job.Args $job.Total $job.Label
}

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
        $warn = Get-GifWarning $rg.Len
        if ($warn) { Write-Host ('  ' + $warn) -ForegroundColor Yellow }
        $m = Show-Menu @(
            'Легка — 480px, 12 кадрів/с|Найменший файл. Для мемів і реакцій у чаті, але деталі трохи розмиті.',
            'Нормальна — 640px, 15 кадрів/с (рекомендую)|Золота середина між якістю і розміром.',
            'Чітка — 960px, 24 кадри/с|Плавна й детальна, але важить у кілька разів більше. Тільки для коротких моментів.'
        ) 1
        if ($m -lt 0) { continue }
        $job = Get-GifJob $info $rg.Start $rg.End $rg.Len $m
        $out = $job.Out
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-GifJob $job
        [void](Show-Result $r $out $sw)
        $c = Show-Done $out @('Зробити ще одну гіфку з цього відео|Той самий файл — інший момент або інша якість.')
        if ($c -ne 0) { return }
    }
}

# ===================== H.265 ДЛЯ АРХІВУ =====================
# ---------- спільна логіка ----------
# Що кодувати для одного файлу. $Index/$Count — для підпису «Файл 1 з 3: назва»
function Get-HevcJob($info, [int]$Quality, [int]$Index = 1, [int]$Count = 1) {
    $ext = Get-OutExt $info.Ext $true
    $out = Get-FreePath $info.Dir ($info.Base + '_h265') $ext
    $pre = @('-i', $info.Path, '-map', '0:V?', '-map', '0:a?', '-map', '0:s?', '-map_metadata', '0', '-c', 'copy')
    $post = @()
    if ($ext -in '.mp4', '.mov', '.m4v') { $post += @('-tag:v', 'hvc1') }   # щоб відкривалось і на iPhone/Mac
    $post += (Get-MovFlags $ext) + @('-n', $out)
    $total = 0.0; if ($null -ne $info.Duration) { $total = $info.Duration }
    $label = 'Файл {0} з {1}: {2}' -f $Index, $Count, $info.Name
    return @{ Pre = $pre; Post = $post; Out = $out; Total = $total; Label = $label; Quality = $Quality; Name = $info.Name; Src = $info.Path }
}

# Кодує один файл і повертає запис результату
function Invoke-HevcJob($job) {
    $r = Invoke-Encode $job.Pre $job.Post $job.Out $job.Total $job.Label 'hevc' 'q' $job.Quality
    $before = Get-FileSize $job.Src
    if ($r.Code -eq 0 -and -not $r.Cancelled -and [IO.File]::Exists($job.Out)) {
        return @{ Name = $job.Name; Src = $job.Src; Out = $job.Out; Before = $before; After = (Get-FileSize $job.Out); Ok = $true; Enc = $r.Enc }
    }
    Remove-FileSafe $job.Out
    $err = ''; if (@($r.Log).Count -gt 0) { $err = @($r.Log)[-1] }
    return @{ Name = $job.Name; Src = $job.Src; Ok = $false; Cancelled = [bool]$r.Cancelled; Err = $err }
}

# Усі файли по черзі; на «Зупинити» виходить з циклу
function Invoke-HevcBatch($infos, [int]$Quality) {
    $infos = @($infos)
    $results = @()
    for ($i = 0; $i -lt $infos.Count; $i++) {
        $job = Get-HevcJob $infos[$i] $Quality ($i + 1) $infos.Count
        $res = Invoke-HevcJob $job
        $results += , $res
        if ($res.Cancelled) { break }
    }
    return $results
}

# Підсумок «було -> стало» (без виводу). Pct > 0 — файл став меншим
function Get-HevcSummary($results) {
    $items = @()
    $b = 0.0; $a = 0.0; $enc = ''; $okN = 0; $bad = 0; $stopped = $false; $lastOut = ''
    foreach ($res in @($results)) {
        if ($res.Ok) {
            $d = 0.0; if ($res.Before -gt 0) { $d = (1 - $res.After / $res.Before) * 100 }
            $items += , @{ Name = $res.Name; Src = $res.Src; Out = $res.Out; Ok = $true; Before = $res.Before; After = $res.After; Pct = [int][math]::Abs($d); Smaller = ($d -ge 0) }
            $b += $res.Before; $a += $res.After; $okN++; $lastOut = $res.Out
            if (-not $enc) { $enc = "$($res.Enc)" }
        } elseif ($res.Cancelled) {
            $items += , @{ Name = $res.Name; Src = $res.Src; Ok = $false; Cancelled = $true }
            $stopped = $true
        } else {
            $items += , @{ Name = $res.Name; Src = $res.Src; Ok = $false; Cancelled = $false; Err = $res.Err }
            $bad++
        }
    }
    return @{ Items = $items; OkCount = $okN; Failed = $bad; Stopped = $stopped; Before = $b; After = $a
              Saved = [math]::Max(0, $b - $a); Enc = $enc; LastOut = $lastOut }
}

# Додати файли в список (не відео пропускає з поясненням, дублі ігнорує)
function Add-HevcFiles([string[]]$Paths) {
    $skipped = @()
    foreach ($p in $Paths) {
        if (-not $p -or -not [IO.File]::Exists($p)) { continue }
        $dup = $false
        foreach ($x in @($script:HevcInfos)) { if ("$($x.Path)" -ieq $p) { $dup = $true } }
        if ($dup) { continue }
        $info = Get-Info $p
        if (-not $info -or -not $info.V) { $skipped += [IO.Path]::GetFileName($p); continue }
        $script:HevcInfos = @($script:HevcInfos) + @($info)
    }
    Update-HevcList
    if ($skipped.Count -gt 0) { Show-GuiError ('Це не схоже на відео, пропустив: ' + ($skipped -join ', ')) }
    else { $script:Ui.ErrBar.Visibility = 'Collapsed' }
}

function Remove-HevcFile([string]$Path) {
    $script:HevcInfos = @(@($script:HevcInfos) | Where-Object { "$($_.Path)" -ne $Path })
    Update-HevcList
}

# Перемалювати список файлів, суму й текст на кнопці
function Update-HevcList {
    $u = $script:Ui
    $list = $u.HevcList
    $list.Children.Clear()
    $infos = @($script:HevcInfos)
    $sum = 0.0
    if ($infos.Count -eq 0) {
        $empty = New-TextBlock 'Перетягни відео у вікно або натисни «Додати…».' 13 '#8B8B97' -Wrap
        $empty.Margin = '4,10,4,14'
        [void]$list.Children.Add($empty)
    }
    foreach ($x in $infos) {
        $sz = Get-FileSize $x.Path
        $sum += $sz
        $chip = ''
        if ($x.V.codec_name -eq 'hevc') {
            $chip = '<Border Grid.Column="1" Background="#2A2619" CornerRadius="6" Padding="8,2,8,3" Margin="12,0,0,0" VerticalAlignment="Center"><TextBlock Text="вже H.265 — виграшу майже не буде" FontSize="12" Foreground="#FFD58A"/></Border>'
        }
        $xaml = @'
<Grid Margin="4,3,0,3">
  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
  <TextBlock Text="%NAME%" ToolTip="%PATH%" FontSize="13" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
  %CHIP%
  <TextBlock Grid.Column="2" Text="%SIZE%" FontSize="13" Foreground="#A1A1AD" Margin="14,0,6,0" VerticalAlignment="Center"/>
  <Button Grid.Column="3" Style="{DynamicResource IconBtn}" Width="30" Height="28" Tag="%PATH%" ToolTip="Прибрати зі списку">%X%</Button>
</Grid>
'@
        $xaml = $xaml.Replace('%NAME%', (ConvertTo-Xml $x.Name)).Replace('%PATH%', (ConvertTo-Xml $x.Path)).Replace('%SIZE%', (Format-Size $sz)).Replace('%CHIP%', $chip).
            Replace('%X%', (Get-IconXaml $script:Icons.Close 12 '#A1A1AD' 2))
        $row = New-UiElement $xaml
        foreach ($c in $row.Children) {
            if ($c -is [Windows.Controls.Button]) {
                $c.Add_Click({ param($s, $e) $p = "$($s.Tag)"; Invoke-Safe { Remove-HevcFile $p } })
            }
        }
        [void]$list.Children.Add($row)
    }
    $u.HevcTotal.Text = if ($infos.Count -eq 0) { 'Файлів поки нема' } elseif ($infos.Count -gt 1) { 'Разом: ' + (Format-Size $sum) + ' · ' + (Plural $infos.Count 'файл' 'файли' 'файлів') } else { 'Разом: ' + (Format-Size $sum) }
    $u.HevcGoText.Text = if ($infos.Count -gt 0) { 'Стиснути (' + (Plural $infos.Count 'файл' 'файли' 'файлів') + ')' } else { 'Стиснути' }
}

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

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $results = @(Invoke-HevcBatch $infos $q)
    $sum = Get-HevcSummary $results

    Show-Header $script:Section
    foreach ($it in $sum.Items) {
        if ($it.Ok) {
            Write-Host '  [OK] ' -NoNewline -ForegroundColor Green; Write-Host $it.Name -ForegroundColor Cyan
            if ($it.Smaller) {
                Write-Host ('       {0} -> {1}  (-{2}%)' -f (Format-Size $it.Before), (Format-Size $it.After), $it.Pct) -ForegroundColor Gray
            } else {
                Write-Host ('       {0} -> {1}  (+{2}% — вийшов більшим, краще лиши оригінал)' -f (Format-Size $it.Before), (Format-Size $it.After), $it.Pct) -ForegroundColor Yellow
            }
        } elseif ($it.Cancelled) {
            Write-Host ('  [--] {0} — зупинено' -f $it.Name) -ForegroundColor Yellow
        } else {
            Write-Host ('  [X]  {0} — помилка: {1}' -f $it.Name, $it.Err) -ForegroundColor Red
        }
    }
    Write-Host ''
    if ($sum.OkCount -gt 0) {
        Write-Host '  Разом:    ' -NoNewline -ForegroundColor DarkGray
        Write-Host ('{0} -> {1}, звільниться {2}, якщо видалиш оригінали' -f (Format-Size $sum.Before), (Format-Size $sum.After), (Format-Size $sum.Saved)) -ForegroundColor White
        Write-Host '  Кодував:  ' -NoNewline -ForegroundColor DarkGray; Write-Host $sum.Enc
    }
    Write-Host '  Зайняло:  ' -NoNewline -ForegroundColor DarkGray; Write-Host (Format-Elapsed $sw.Elapsed.TotalSeconds) -ForegroundColor White
    Write-Host "`n  Оригінали я не чіпав — переглянь нові файли і видали старі сам, якщо все ок." -ForegroundColor DarkGray
    [void](Show-Done $sum.LastOut)
}

# ===================== ПРО ПРОГРАМУ =====================
# «Що нового» — спільне для консолі й вікна. Звідси ж GitHub Actions бере опис релізу
# (шукає рядок @('vX.Y', '...')), тому формат рядків не міняти.
function Get-WhatsNew {
    return @(
        @('v4.0', 'нормальне вікно замість консолі: темна тема, перетягування файлів прямо у вікно, живий прогрес і лог ffmpeg, кнопка «Зупинити»; консольна версія лишилась запасною'),
        @('v3.0', 'один запускач: програма сама підтягує свіжу версію з GitHub при кожному запуску; встановлення однією командою з ярликами'),
        @('v2.1', 'автооновлення з GitHub; фікс підказок у меню (у PowerShell $W і $w — одна й та сама змінна, знайшов Gemini)'),
        @('v2.0', 'стиснення під Discord (з нарізкою на частини), GIF, H.265 для архіву, підказки під пунктами меню'),
        @('v1.3', 'фікс помилки, коли в імені користувача кирилиця (шлях типу 6145~1)'),
        @('v1.2', 'ffmpeg качається з GitHub, а не з повільного gyan.dev'),
        @('v1.1', 'окремий екран прогресу й результату, час кодування, лог без дублів'),
        @('v1.0', 'обрізка, змішування звуку, склеювання, меню стрілками, автоскачування ffmpeg')
    )
}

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
    foreach ($e in (Get-WhatsNew)) {
        Write-Host ('  {0}  ' -f $e[0]) -NoNewline -ForegroundColor White
        Write-Host $e[1] -ForegroundColor Gray
    }
    Write-Host ''
    Write-Host '  Оновлення: програма сама бере свіжу версію з GitHub при кожному запуску.' -ForegroundColor DarkGray
    if ($env:VT_SCRIPT) { Write-Host "  Запускач:  $($env:VT_SCRIPT)" -ForegroundColor DarkGray }
    $c = Show-Menu @(
        'Відкрити GitHub|Сторінка проєкту в браузері: код, історія змін.',
        'Назад|У головне меню.'
    )
    if ($c -eq 0) { Start-Process $repoUrl }
}

# ======================= ВІКНО (WPF) =======================
# Як це працює:
#  1) звичайний запуск (з консолі) перевіряє, що WPF є, і перезапускає себе
#     прихованим (VT_GUI_CHILD=1) — консоль закривається. Сховати консоль на місці
#     не можна: у Windows Terminal ShowWindow(GetConsoleWindow()) нічого не ховає;
#  2) прихований процес відкриває вікно;
#  3) кодування йде у фоновому потоці (Start-GuiJob): там працюють ті самі функції,
#     що й у консолі (Invoke-FF / Invoke-Encode / Invoke-DiscordPart ...), тільки
#     Invoke-FF замість малювання в консолі пише прогрес у $Sync, а вікно його читає таймером;
#  4) дії, яких ще нема у вікні, відкриваються в окремій консолі (VT_CONSOLE=1, VT_ACTION=...).
#
# Екрани: кожен екран — функція Get-Scr<Імʼя>Xaml (корінь <Grid x:Name="Scr<Імʼя>">),
# необовʼязкова Initialize-Scr<Імʼя> (підписати події) і Open-Gui<дія> (відкрити з головної).
# Їх знаходить сам Start-Gui за назвою, реєструвати ніде не треба.
# Усі x:Name доступні як $script:Ui.<Імʼя>. Імена елементів починати з імені екрана (CutStart, DcLimit...).
$script:GuiChild = $false
$script:Win = $null
$script:Ui = @{}
$script:CurInfo = $null
$script:EncProbe = $null
$script:Bridge = $null
$script:Job = $null
$script:Screen = 'ScrHome'
$script:BackAction = $null
$script:ScreenDrop = @{}
$script:RangeChanged = @{}
$script:PendingFiles = @()
$script:WorkerDefs = $null
$script:BaseTitle = ''

$script:GuiActions = @(
    @{ Act = 'cut';  Title = 'Обрізати';             Desc = 'Вирізати момент — миттєво або точно до кадру';
       Icon = 'M6 9 A3 3 0 1 0 6 3 A3 3 0 0 0 6 9 Z M6 21 A3 3 0 1 0 6 15 A3 3 0 0 0 6 21 Z M20 4 L8.1 15.9 M14.5 14.5 L20 20 M8.1 8.1 L12 12' },
    @{ Act = 'dc';   Title = 'Стиснути під Discord'; Desc = 'Влізе в ліміт, а не влізе — поріже на частини';
       Icon = 'M4 5 H20 V16 H9 L4 20 Z M9 10.5 H15' },
    @{ Act = 'mix';  Title = 'Змішати звук';         Desc = 'Гра й мікрофон в одну доріжку';
       Icon = 'M4 10 V14 M8 7 V17 M12 4 V20 M16 8 V16 M20 11 V13' },
    @{ Act = 'cat';  Title = 'Склеїти відео';        Desc = 'Кілька записів в один файл';
       Icon = 'M4 7 H13 V17 H4 Z M13 10 L20 7 V17 L13 14' },
    @{ Act = 'gif';  Title = 'Зробити GIF';          Desc = 'Момент «з … по …» у гіфку';
       Icon = 'M4 5 H20 V19 H4 Z M8 15 L11 11 L13 13.5 L15 12 L18 15' },
    @{ Act = 'h265'; Title = 'Стиснути в H.265';     Desc = 'Для архіву: у 2–3 рази менше місця';
       Icon = 'M4 7 L12 3 L20 7 V17 L12 21 L4 17 Z M4 7 L12 11 L20 7 M12 11 V21' }
)

# Іконки (контурні шляхи 24×24)
$script:Icons = @{
    App    = 'M5 5 H19 A2 2 0 0 1 21 7 V17 A2 2 0 0 1 19 19 H5 A2 2 0 0 1 3 17 V7 A2 2 0 0 1 5 5 Z M10 9 L15 12 L10 15 Z'
    Back   = 'M15 5 L8 12 L15 19'
    Info   = 'M12 3 A9 9 0 1 1 12 21 A9 9 0 1 1 12 3 Z M12 11 V17 M12 7.5 V7.51'
    Close  = 'M6 6 L18 18 M18 6 L6 18'
    Upload = 'M12 15 V4 M7.5 8.5 L12 4 L16.5 8.5 M4 15 V18 A2 2 0 0 0 6 20 H18 A2 2 0 0 0 20 18 V15'
    Term   = 'M4 5 H20 V19 H4 Z M8 10 L11 12.5 L8 15 M13 15 H16'
    Check  = 'M5 12.5 L10 17.5 L19 7.5'
    Stop   = 'M7 7 H17 V17 H7 Z'
    Folder = 'M3 7 A2 2 0 0 1 5 5 H9.5 L11.5 7 H19 A2 2 0 0 1 21 9 V17 A2 2 0 0 1 19 19 H5 A2 2 0 0 1 3 17 Z'
    Again  = 'M4 12 A8 8 0 1 0 6.5 6.2 M4 4 V9 H9'
    Home   = 'M4 11 L12 4 L20 11 M6 9.5 V20 H18 V9.5'
    Play   = 'M9 7 L17 12 L9 17 Z'
}

function Test-Wpf {
    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        return $true
    } catch { return $false }
}

function Initialize-Native {
    if ('VT.Native' -as [type]) { return }
    Add-Type -Namespace VT -Name Native -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
'@
}

# Шлях до файлу програми, щоб запустити її ще раз (прихованою або в окремій консолі)
function Get-SelfPath {
    if ($PSCommandPath) { return $PSCommandPath }
    # запуск через VideoTool.bat (iex): код лежить у змінній запускача
    if (-not $__vtCode) { return $null }
    [void][IO.Directory]::CreateDirectory($TmpDir)
    $p = Join-Path $TmpDir 'VideoTool-run.ps1'
    $code = $__vtCode.Replace("`r`n", "`n").Replace("`n", "`r`n")
    $same = $false
    # той самий код уже лежить — не переписуємо (новий файл антивірус щоразу перевіряє заново)
    try { if ([IO.File]::Exists($p)) { $same = ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) -ceq $code) } } catch {}
    if (-not $same) { [IO.File]::WriteAllText($p, $code, (New-Object Text.UTF8Encoding($true))) }
    return $p
}

function Start-Self([hashtable]$EnvVars, [switch]$Hidden) {
    $self = Get-SelfPath
    if (-not $self) { return $null }
    $old = @{}
    foreach ($k in $EnvVars.Keys) {
        $old[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $EnvVars[$k])
    }
    try {
        $argStr = ConvertTo-ArgString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $self)
        $ps = Join-Path $PSHOME 'powershell.exe'
        if ($Hidden) { return Start-Process -FilePath $ps -ArgumentList $argStr -WindowStyle Hidden -PassThru }
        return Start-Process -FilePath $ps -ArgumentList $argStr -PassThru
    } finally {
        foreach ($k in $old.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) }
    }
}

# Окрема консоль: одна дія (VT_ACTION) або вся консольна версія (якщо $Act порожній)
function Start-ConsoleCopy([string]$Act, [string[]]$Files, [string]$ResultFile) {
    $ev = @{ VT_CONSOLE = '1'; VT_GUI_CHILD = $null; VT_UPDATED = $null; VT_ACTION = $Act; VT_RESULT = $ResultFile }
    $list = @($Files | Where-Object { $_ })
    $ev['VT_N'] = "$($list.Count)"
    for ($i = 0; $i -lt $list.Count; $i++) { $ev["VT_ARG$($i + 1)"] = $list[$i] }
    return Start-Self $ev
}

# ================ Дрібниці для XAML ================
function ConvertTo-Xml([string]$s) { return [Security.SecurityElement]::Escape($s) }

# Контурна іконка 24×24 у потрібному розмірі. $Brush — колір або '{TemplateBinding Foreground}'
function Get-IconXaml([string]$PathData, [int]$Size, [string]$Brush, [double]$Thick = 1.8) {
    return ('<Viewbox Width="{0}" Height="{0}"><Canvas Width="24" Height="24"><Path Data="{1}" Stroke="{2}" StrokeThickness="{3}" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/></Canvas></Viewbox>' -f $Size, $PathData, $Brush, $Thick.ToString($Inv))
}

# Розібрати шматок XAML у живий елемент (для списків, які будуються в коді).
# У таких шматках стилі вікна брати через {DynamicResource Btn}, а не StaticResource.
function New-UiElement([string]$Xaml) {
    $x = $Xaml.Trim()
    $i = $x.IndexOfAny([char[]]@(' ', '>', '/'))
    $x = $x.Substring(0, $i) + ' xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"' + $x.Substring($i)
    return [Windows.Markup.XamlReader]::Parse($x)
}

function New-TextBlock([string]$Text, [double]$Size = 13, [string]$Color = '#A1A1AD', [switch]$Bold, [switch]$Wrap, [switch]$Mono) {
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $Text
    $t.FontSize = $Size
    $t.Foreground = $Color
    if ($Bold) { $t.FontWeight = 'SemiBold' }
    if ($Wrap) { $t.TextWrapping = 'Wrap' } else { $t.TextTrimming = 'CharacterEllipsis' }
    if ($Mono) { $t.FontFamily = 'Cascadia Mono, Consolas' }
    return $t
}

# Маленька плашка з текстом (тривалість, роздільність, «влазить»...)
function New-Chip([string]$Text, [string]$Bg = '#2E2E38', [string]$Fg = '#C9C9D2') {
    $b = New-Object Windows.Controls.Border
    $b.Background = $Bg
    $b.CornerRadius = 6
    $b.Padding = '8,3,8,4'
    $b.Margin = '0,0,6,6'
    $b.Child = New-TextBlock $Text 12 $Fg
    return $b
}

# ================ Стилі вікна ================
function Get-GuiResources {
    return @'
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#2A2A33"/>
      <Setter Property="Foreground" Value="#F2F2F5"/>
      <Setter Property="BorderBrush" Value="#44444F"/>
      <Setter Property="Padding" Value="10,6"/>
      <Setter Property="MaxWidth" Value="360"/>
      <Setter Property="ContentTemplate">
        <Setter.Value>
          <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" FontSize="13"/></DataTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="MinWidth" Value="10"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border CornerRadius="4" Background="#44444F" Margin="2"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Звичайна кнопка -->
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#F2F2F5"/>
      <Setter Property="Background" Value="#2A2A33"/>
      <Setter Property="BorderBrush" Value="#44444F"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="16,0"/>
      <Setter Property="Height" Value="36"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                      BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8"/>
              <Border x:Name="Hov" Background="#FFFFFF" Opacity="0" CornerRadius="8"/>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Hov" Property="Opacity" Value="0.07"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Hov" Property="Opacity" Value="0.02"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#7FD3FF"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Велика кнопка (низ екрана) -->
    <Style x:Key="BtnL" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Height" Value="44"/>
      <Setter Property="Padding" Value="20,0"/>
      <Setter Property="FontSize" Value="15"/>
    </Style>
    <!-- Головна дія -->
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource BtnL}">
      <Setter Property="Background" Value="#4CC2FF"/>
      <Setter Property="BorderBrush" Value="#4CC2FF"/>
      <Setter Property="Foreground" Value="#0B0B0F"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="26,0"/>
    </Style>
    <!-- Небезпечна дія (Зупинити) -->
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource BtnL}">
      <Setter Property="Background" Value="#2A1F22"/>
      <Setter Property="BorderBrush" Value="#6B3A3A"/>
      <Setter Property="Foreground" Value="#FFB4B4"/>
    </Style>
    <!-- Кнопка-текст (Сховати, Показати) -->
    <Style x:Key="LinkBtn" TargetType="Button">
      <Setter Property="Foreground" Value="#A1A1AD"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button"><ContentPresenter VerticalAlignment="Center"/></ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#F2F2F5"/></Trigger>
      </Style.Triggers>
    </Style>
    <!-- Кнопка-іконка -->
    <Style x:Key="IconBtn" TargetType="Button">
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="8">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A2A33"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Background" Value="#24242C"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#4CC2FF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Кнопка «Назад» біля заголовка екрана -->
    <Style x:Key="BackBtn" TargetType="Button" BasedOn="{StaticResource IconBtn}">
      <Setter Property="Width" Value="36"/>
      <Setter Property="Height" Value="36"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="Transparent" BorderBrush="#34343F" BorderThickness="1" CornerRadius="8">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A2A33"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#4CC2FF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Картка дії на головній -->
    <Style x:Key="Card" TargetType="Button">
      <Setter Property="Foreground" Value="#F2F2F5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12" Padding="18" MinHeight="96">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#2A2A33"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="#4A4A58"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Background" Value="#26262E"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#4CC2FF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Картка-перемикач (вибір режиму). Content = StackPanel з назвою і поясненням -->
    <Style x:Key="OptCard" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#F2F2F5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Bd" Background="#24242C" BorderBrush="#3A3A46" BorderThickness="1.5" CornerRadius="12" Padding="16,14">
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <Grid Width="18" Height="18" VerticalAlignment="Top" Margin="0,2,12,0">
                  <Ellipse x:Name="Ring" Stroke="#4A4A58" StrokeThickness="2"/>
                  <Ellipse x:Name="Dot" Width="8" Height="8" Fill="#4CC2FF" Visibility="Collapsed"/>
                </Grid>
                <ContentPresenter Grid.Column="1"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A2A33"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#1E2A33"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="#4CC2FF"/>
                <Setter TargetName="Ring" Property="Stroke" Value="#4CC2FF"/>
                <Setter TargetName="Dot" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#7FD3FF"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Поле вводу. Tag = підказка, коли поле порожнє -->
    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Foreground" Value="#F2F2F5"/>
      <Setter Property="CaretBrush" Value="#F2F2F5"/>
      <Setter Property="SelectionBrush" Value="#4CC2FF"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="Bd" Background="#1F1F26" BorderBrush="#44444F" BorderThickness="1" CornerRadius="8">
              <Grid Margin="12,0">
                <TextBlock x:Name="Ph" Text="{TemplateBinding Tag}" Foreground="#6E6E7A" VerticalAlignment="Center" Visibility="Collapsed" IsHitTestVisible="False"/>
                <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="Center"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="Text" Value=""><Setter TargetName="Ph" Property="Visibility" Value="Visible"/></Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#55556A"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#4CC2FF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Смуга прогресу -->
    <Style x:Key="Bar" TargetType="ProgressBar">
      <Setter Property="Height" Value="12"/>
      <Setter Property="Maximum" Value="100"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" Background="#34343F" CornerRadius="6"/>
              <Border x:Name="PART_Indicator" Background="#4CC2FF" CornerRadius="6" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Повзунок (гучність) -->
    <Style x:Key="SliderFill" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Height="4" CornerRadius="2" Background="#4CC2FF"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SliderEmpty" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Vol" TargetType="Slider">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Grid Height="22">
              <Border Height="4" CornerRadius="2" Background="#34343F" VerticalAlignment="Center"/>
              <Track x:Name="PART_Track">
                <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Style="{StaticResource SliderFill}"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Style="{StaticResource SliderEmpty}"/></Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb"><Ellipse Width="16" Height="16" Fill="#F2F2F5" Stroke="#4CC2FF" StrokeThickness="2"/></ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
'@
}

# ================ Спільні шматки екранів ================

# Картка файлу: {P}FileName, {P}FileChips, {P}FilePick («Інший файл…»).
# Кнопку «Інший файл…» підписує Register-FileCard.
function New-FileCardXaml([string]$P) {
    $x = @'
<Border Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12" Padding="14">
  <Grid>
    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <Border Width="64" Height="64" CornerRadius="10" Background="#1F4CC2FF" VerticalAlignment="Center">%ICON%</Border>
    <StackPanel Grid.Column="1" Margin="16,0,16,0" VerticalAlignment="Center">
      <TextBlock x:Name="%P%FileName" FontSize="15" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" Margin="0,0,0,8"/>
      <WrapPanel x:Name="%P%FileChips" Margin="0,0,0,-6"/>
    </StackPanel>
    <Button x:Name="%P%FilePick" Grid.Column="2" Style="{StaticResource Btn}" Content="Інший файл…" VerticalAlignment="Center"/>
  </Grid>
</Border>
'@
    return $x.Replace('%P%', $P).Replace('%ICON%', (Get-IconXaml $script:Icons.Play 28 '#4CC2FF'))
}

function Get-TrackShort($a) {
    if ($a.tags) {
        if ($a.tags.title) { return "$($a.tags.title)" }
        $h = $a.tags.handler_name
        if ($h -and $h -notmatch 'SoundHandler|^Sound|Core Media|^ISO Media') { return "$h" }
    }
    return "$($a.codec_name)"
}

function Set-FileCard([string]$P, $info) {
    $script:Ui["${P}FileName"].Text = $info.Name
    $script:Ui["${P}FileName"].ToolTip = $info.Path
    $chips = $script:Ui["${P}FileChips"]
    $chips.Children.Clear()
    if ($null -ne $info.Duration) { [void]$chips.Children.Add((New-Chip (Format-Short $info.Duration))) }
    if ($info.V) {
        [void]$chips.Children.Add((New-Chip ('{0}×{1}' -f $info.V.width, $info.V.height)))
        $f = Get-Fps $info.V
        if ($f) { [void]$chips.Children.Add((New-Chip ('{0} fps' -f [math]::Round($f.Val, 2).ToString($Inv)))) }
        [void]$chips.Children.Add((New-Chip "$($info.V.codec_name)"))
    } else { [void]$chips.Children.Add((New-Chip 'без відео')) }
    $na = $info.Audio.Count
    $t = Plural $na 'аудіодоріжка' 'аудіодоріжки' 'аудіодоріжок'
    if ($na -gt 0) { $t += ': ' + (($info.Audio | ForEach-Object { Get-TrackShort $_ }) -join ', ') }
    [void]$chips.Children.Add((New-Chip $t))
}

# «Інший файл…»: вибрати відео, запамʼятати як поточне, потім $OnChanged (оновити екран)
function Register-FileCard([string]$P, [scriptblock]$OnChanged) {
    $script:Ui["${P}FilePick"].Tag = $OnChanged
    $script:Ui["${P}FilePick"].Add_Click({
        param($s, $e)
        $cb = $s.Tag
        Invoke-Safe {
            $f = @(Select-GuiFiles)
            if ($f.Count -ge 1 -and (Set-GuiFile $f[0])) { & $cb }
        }
    })
}

# Відрізок «з … по …»: {P}Start, {P}End, {P}RangeLen, {P}RangeHint.
# Get-GuiRange читає й перевіряє; $script:RangeChanged[$P] викликається при кожній зміні.
function New-RangeXaml([string]$P) {
    $x = @'
<Grid>
  <Grid.ColumnDefinitions><ColumnDefinition Width="200"/><ColumnDefinition Width="200"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
  <StackPanel>
    <TextBlock Text="Початок" FontSize="13" Foreground="#C9C9D2" Margin="0,0,0,6"/>
    <TextBox x:Name="%P%Start" Style="{StaticResource Field}" Tag="з самого початку"/>
  </StackPanel>
  <StackPanel Grid.Column="1" Margin="16,0,0,0">
    <TextBlock Text="Кінець" FontSize="13" Foreground="#C9C9D2" Margin="0,0,0,6"/>
    <TextBox x:Name="%P%End" Style="{StaticResource Field}" Tag="до кінця"/>
  </StackPanel>
  <StackPanel Grid.Column="2" Margin="18,0,0,1" VerticalAlignment="Bottom">
    <TextBlock x:Name="%P%RangeLen" Text="Відрізок: —" FontSize="14" FontWeight="SemiBold"/>
    <TextBlock x:Name="%P%RangeHint" FontSize="12" Foreground="#8B8B97" TextWrapping="Wrap" Margin="0,2,0,0"
               Text="Формат: 90 · 1:30 · 01:02:03 · 1:30.5 · порожньо = від початку / до кінця"/>
  </StackPanel>
</Grid>
'@
    return $x.Replace('%P%', $P)
}

function Register-Range([string]$P) {
    foreach ($n in @("${P}Start", "${P}End")) {
        $script:Ui[$n].Add_TextChanged([Windows.Controls.TextChangedEventHandler]{
            param($s, $e)
            Invoke-Safe { Update-RangeHint ($s.Name -replace '(Start|End)$', '') }
        })
    }
}

# Повертає @{ Start; End ($null = до кінця); Len ($null = невідомо); Error }
function Get-GuiRange([string]$P, $info) {
    $dur = $info.Duration
    $s1 = $script:Ui["${P}Start"].Text
    $s2 = $script:Ui["${P}End"].Text
    $start = 0.0
    if (-not [string]::IsNullOrWhiteSpace($s1)) {
        $start = ConvertTo-Seconds $s1
        if ($null -eq $start) { return @{ Error = 'Не зрозумів початок. Приклади: 90 · 1:30 · 01:02:03 · 1:30.5' } }
    }
    $end = $null
    if (-not [string]::IsNullOrWhiteSpace($s2)) {
        $end = ConvertTo-Seconds $s2
        if ($null -eq $end) { return @{ Error = 'Не зрозумів кінець. Приклади: 90 · 1:30 · 01:02:03 · 1:30.5' } }
    }
    if ($null -ne $dur -and $start -ge $dur) { return @{ Error = ('Початок за межами відео — воно триває {0}.' -f (Format-Short $dur)) } }
    if ($null -ne $end -and $end -le $start) { return @{ Error = 'Кінець має бути пізніше за початок.' } }
    if ($null -ne $end -and $null -ne $dur -and $end -ge $dur) { $end = $null }
    $len = $null
    if ($null -ne $end) { $len = $end - $start } elseif ($null -ne $dur) { $len = $dur - $start }
    return @{ Start = [double]$start; End = $end; Len = $len; Error = $null }
}

function Update-RangeHint([string]$P) {
    $info = $script:CurInfo
    if (-not $info) { return }
    $r = Get-GuiRange $P $info
    $u = $script:Ui
    if ($r.Error) {
        $u["${P}RangeLen"].Text = 'Відрізок: —'
        $u["${P}RangeHint"].Text = $r.Error
        $u["${P}RangeHint"].Foreground = '#FFB4B4'
    } else {
        $u["${P}RangeLen"].Text = if ($null -ne $r.Len) { 'Відрізок: ' + (Format-Short $r.Len) } else { 'Відрізок: до кінця' }
        $u["${P}RangeHint"].Text = 'Формат: 90 · 1:30 · 01:02:03 · 1:30.5 · порожньо = від початку / до кінця'
        $u["${P}RangeHint"].Foreground = '#8B8B97'
    }
    if ($script:RangeChanged.ContainsKey($P)) { & $script:RangeChanged[$P] $r }
}

function Reset-Range([string]$P) {
    $script:Ui["${P}Start"].Text = ''
    $script:Ui["${P}End"].Text = ''
    Update-RangeHint $P
}

# Картки-перемикачі: $Items = @( @('Назва', 'пояснення'), ... ). Get-OptionIndex / Set-OptionIndex
function New-OptionsXaml([string]$Name, $Items, [int]$Columns = 2) {
    $rb = foreach ($it in $Items) {
        '<RadioButton Style="{{StaticResource OptCard}}" GroupName="{0}" Margin="7"><StackPanel><TextBlock Text="{1}" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/><TextBlock Text="{2}" FontSize="13" Foreground="#A1A1AD" TextWrapping="Wrap" Margin="0,4,0,0" LineHeight="18"/></StackPanel></RadioButton>' -f $Name, (ConvertTo-Xml $it[0]), (ConvertTo-Xml $it[1])
    }
    return ('<UniformGrid x:Name="{0}" Columns="{1}" Margin="-7">{2}</UniformGrid>' -f $Name, $Columns, ($rb -join ''))
}

function Get-OptionIndex([string]$Name) {
    $i = 0
    foreach ($c in $script:Ui[$Name].Children) { if ($c.IsChecked) { return $i }; $i++ }
    return -1
}

function Set-OptionIndex([string]$Name, [int]$Index) {
    $script:Ui[$Name].Children[$Index].IsChecked = $true
}

# ================ Екрани: головна і «працює в консолі» ================
function Get-ScrHomeXaml {
    $cards = foreach ($a in $script:GuiActions) {
        $tip = ($main | Where-Object { $_.Act -eq $a.Act } | Select-Object -First 1).Item
        if ($tip) { $tip = $tip.Split('|')[1] }
        @'
<Button Style="{{StaticResource Card}}" Tag="{0}" Margin="7" ToolTip="{4}">
  <Grid>
    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
    <Border Width="40" Height="40" CornerRadius="10" Background="#1F4CC2FF" VerticalAlignment="Top">{3}</Border>
    <StackPanel Grid.Column="1" Margin="14,0,0,0">
      <TextBlock Text="{1}" FontSize="15" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
      <TextBlock Text="{2}" FontSize="13" Foreground="#A1A1AD" TextWrapping="Wrap" Margin="0,4,0,0" LineHeight="18"/>
    </StackPanel>
  </Grid>
</Button>
'@ -f $a.Act, (ConvertTo-Xml $a.Title), (ConvertTo-Xml $a.Desc), (Get-IconXaml $a.Icon 22 '#4CC2FF'), (ConvertTo-Xml $tip)
    }
    $x = @'
<Grid x:Name="ScrHome">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
  <StackPanel>
    <TextBlock Text="Що робимо з відео?" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="26" FontWeight="SemiBold"/>
    <TextBlock Text="Перетягни файл у вікно або одразу обери дію — файл спитаю потім." FontSize="14" Foreground="#A1A1AD" Margin="0,6,0,0"/>
  </StackPanel>
  <Grid Grid.Row="1" Height="96" Margin="0,20,0,20">
    <Rectangle x:Name="DropRect" RadiusX="12" RadiusY="12" Stroke="#3A3A46" StrokeThickness="1.5" StrokeDashArray="4 3" Fill="#1F1F26"/>
    <StackPanel x:Name="DropEmpty" Orientation="Horizontal" HorizontalAlignment="Center" VerticalAlignment="Center">
      %UPLOAD%
      <StackPanel Margin="16,0,0,0" VerticalAlignment="Center">
        <TextBlock Text="Перетягни відео сюди" FontSize="15" FontWeight="SemiBold"/>
        <TextBlock Text="mp4, mkv, mov, webm · можна кілька — тоді одразу склеювання" FontSize="13" Foreground="#A1A1AD" Margin="0,2,0,0"/>
      </StackPanel>
      <Button x:Name="BtnPick" Style="{StaticResource Btn}" Content="Обрати файл…" Margin="28,0,0,0" VerticalAlignment="Center"/>
    </StackPanel>
    <Grid x:Name="DropFile" Visibility="Collapsed" Margin="22,0,16,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Border Width="44" Height="44" CornerRadius="10" Background="#1F4CC2FF" VerticalAlignment="Center">%FILM%</Border>
      <StackPanel Grid.Column="1" Margin="16,0,16,0" VerticalAlignment="Center">
        <TextBlock x:Name="FileName" FontSize="15" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
        <TextBlock x:Name="FileInfo" FontSize="13" Foreground="#A1A1AD" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
      <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnPick2" Style="{StaticResource Btn}" Content="Інший файл…"/>
        <Button x:Name="BtnForget" Style="{StaticResource IconBtn}" Margin="6,0,0,0" ToolTip="Забути файл">%CLOSE%</Button>
      </StackPanel>
    </Grid>
  </Grid>
  <UniformGrid Grid.Row="2" x:Name="Cards" Columns="3" Rows="2" Margin="-7" VerticalAlignment="Top">
%CARDS%
  </UniformGrid>
</Grid>
'@
    return $x.Replace('%CARDS%', ($cards -join "`n")).Replace('%UPLOAD%', (Get-IconXaml $script:Icons.Upload 28 '#4CC2FF')).
        Replace('%FILM%', (Get-IconXaml $script:Icons.App 22 '#4CC2FF')).Replace('%CLOSE%', (Get-IconXaml $script:Icons.Close 14 '#C9C9D2' 2))
}

function Initialize-ScrHome {
    foreach ($c in $script:Ui.Cards.Children) {
        $c.Add_Click({ param($s, $e) Invoke-Safe { Invoke-GuiAction $s.Tag } })
    }
    $pick = {
        Invoke-Safe {
            $f = @(Select-GuiFiles -Multi)
            if ($f.Count -eq 1) { [void](Set-GuiFile $f[0]) }
            elseif ($f.Count -ge 2) { $script:PendingFiles = $f; Invoke-GuiAction 'cat' }
        }
    }
    $script:Ui.BtnPick.Add_Click($pick)
    $script:Ui.BtnPick2.Add_Click($pick)
    $script:Ui.BtnForget.Add_Click({ Invoke-Safe { [void](Set-GuiFile $null) } })
}

function Get-ScrConsoleXaml {
    $x = @'
<Grid x:Name="ScrConsole" Visibility="Collapsed">
  <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center" MaxWidth="520">
    <Border Width="56" Height="56" CornerRadius="14" Background="#1F4CC2FF" HorizontalAlignment="Center">%TERM%</Border>
    <TextBlock x:Name="ConTitle" Text="Працює в окремому вікні" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="24" FontWeight="SemiBold" HorizontalAlignment="Center" Margin="0,18,0,0"/>
    <TextBlock Text="Ця дія ще не переїхала у вікно, тому відкрилась у консолі, як раніше. Коли закінчиш там — повернешся сюди." FontSize="14" Foreground="#A1A1AD" TextWrapping="Wrap" TextAlignment="Center" Margin="0,8,0,0"/>
  </StackPanel>
</Grid>
'@
    return $x.Replace('%TERM%', (Get-IconXaml $script:Icons.Term 28 '#4CC2FF'))
}

# ================ Екран кодування (спільний для всіх дій) ================
function Get-ScrProgressXaml {
    $x = @'
<Grid x:Name="ScrProgress" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <StackPanel>
    <TextBlock x:Name="ProgTitle" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="24" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
    <TextBlock x:Name="ProgLabel" FontSize="13" Foreground="#A1A1AD" Margin="0,4,0,0" TextTrimming="CharacterEllipsis"/>
    <Border x:Name="ProgNoteBox" Visibility="Collapsed" Margin="0,10,0,0" Padding="12,8" Background="#2A2619" BorderBrush="#5C4F26" BorderThickness="1" CornerRadius="8">
      <TextBlock x:Name="ProgNote" FontSize="13" Foreground="#FFD58A" TextWrapping="Wrap"/>
    </Border>
  </StackPanel>
  <Border Grid.Row="1" Margin="0,18,0,0" Padding="20,18" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12">
    <StackPanel>
      <Grid>
        <TextBlock x:Name="ProgPct" Text="0%" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="44" FontWeight="SemiBold"/>
        <TextBlock x:Name="ProgEta" FontSize="14" Foreground="#C9C9D2" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8"/>
      </Grid>
      <ProgressBar x:Name="ProgBar" Style="{StaticResource Bar}" Margin="0,8,0,12"/>
      <WrapPanel>
        <TextBlock x:Name="ProgDone" FontSize="13" Foreground="#A1A1AD" Margin="0,0,24,0"/>
        <TextBlock x:Name="ProgSpeed" FontSize="13" Foreground="#A1A1AD" Margin="0,0,24,0"/>
        <TextBlock x:Name="ProgElapsed" FontSize="13" Foreground="#A1A1AD"/>
      </WrapPanel>
      <TextBlock x:Name="ProgEnc" FontSize="13" Foreground="#A1A1AD" Margin="0,6,0,0"/>
    </StackPanel>
  </Border>
  <Border Grid.Row="2" Margin="0,18,0,0" Background="#111115" BorderBrush="#26262E" BorderThickness="1" CornerRadius="12" VerticalAlignment="Top">
    <Grid>
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <Grid Height="34" Margin="14,0">
        <TextBlock Text="Лог ffmpeg" FontSize="12" Foreground="#A1A1AD" VerticalAlignment="Center"/>
        <Button x:Name="ProgLogToggle" Style="{StaticResource LinkBtn}" Content="Сховати" HorizontalAlignment="Right"/>
      </Grid>
      <StackPanel x:Name="ProgLogBody" Grid.Row="1">
        <Border Height="1" Background="#26262E"/>
        <StackPanel Margin="14,10,14,12">
          <TextBlock x:Name="ProgLog" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="#8B8B97" LineHeight="19" TextTrimming="CharacterEllipsis"/>
          <TextBlock x:Name="ProgStat" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="#C9C9D2" LineHeight="19" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
      </StackPanel>
    </Grid>
  </Border>
  <Grid Grid.Row="3" Margin="0,16,0,0">
    <TextBlock Text="Esc — теж зупиняє" FontSize="12" Foreground="#6E6E7A" VerticalAlignment="Center"/>
    <Button x:Name="ProgStop" Style="{StaticResource Danger}" HorizontalAlignment="Right">
      <StackPanel Orientation="Horizontal">
        <Rectangle Width="12" Height="12" RadiusX="2" RadiusY="2" Fill="#FFB4B4" VerticalAlignment="Center" Margin="0,0,10,0"/>
        <TextBlock x:Name="ProgStopText" Text="Зупинити" VerticalAlignment="Center"/>
      </StackPanel>
    </Button>
  </Grid>
</Grid>
'@
    return $x
}

function Initialize-ScrProgress {
    $script:Ui.ProgStop.Add_Click({ Invoke-Safe { Stop-GuiJob } })
    $script:Ui.ProgLogToggle.Add_Click({
        $b = $script:Ui.ProgLogBody
        if ($b.Visibility -eq 'Visible') { $b.Visibility = 'Collapsed'; $script:Ui.ProgLogToggle.Content = 'Показати' }
        else { $b.Visibility = 'Visible'; $script:Ui.ProgLogToggle.Content = 'Сховати' }
    })
}

# ================ Екран «Готово» (спільний) ================
function Get-ScrDoneXaml {
    $x = @'
<Grid x:Name="ScrDone" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
    <StackPanel Margin="0,0,8,0">
      <StackPanel Orientation="Horizontal">
        <Border x:Name="DoneBadge" Width="44" Height="44" CornerRadius="22" Background="#1F3DDC97">
          <Viewbox Width="22" Height="22"><Canvas Width="24" Height="24">
            <Path x:Name="DoneIcon" Stroke="#3DDC97" StrokeThickness="2.4" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
          </Canvas></Viewbox>
        </Border>
        <StackPanel Margin="14,0,0,0" VerticalAlignment="Center">
          <TextBlock x:Name="DoneTitle" Text="Готово!" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="26" FontWeight="SemiBold"/>
          <TextBlock x:Name="DoneSub" FontSize="13" Foreground="#A1A1AD" TextWrapping="Wrap" Margin="0,2,0,0"/>
        </StackPanel>
      </StackPanel>
      <StackPanel x:Name="DoneFiles" Margin="0,20,0,0"/>
      <Grid x:Name="DoneRows" Margin="2,14,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      </Grid>
      <Border x:Name="DoneWarnBox" Visibility="Collapsed" Margin="0,16,0,0" Padding="14,10" Background="#2A2619" BorderBrush="#5C4F26" BorderThickness="1" CornerRadius="8">
        <TextBlock x:Name="DoneWarn" FontSize="13" Foreground="#FFD58A" TextWrapping="Wrap"/>
      </Border>
      <TextBlock x:Name="DoneMsg" Visibility="Collapsed" FontSize="13" Foreground="#8B8B97" TextWrapping="Wrap" Margin="2,14,0,0"/>
      <Border x:Name="DoneLogBox" Visibility="Collapsed" Margin="0,16,0,0" Padding="14,10" Background="#1A1214" BorderBrush="#4A2A2E" BorderThickness="1" CornerRadius="12">
        <TextBlock x:Name="DoneLog" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="#FF9A9A" TextWrapping="Wrap" LineHeight="18"/>
      </Border>
    </StackPanel>
  </ScrollViewer>
  <Grid Grid.Row="1" Margin="0,16,0,0">
    <Button x:Name="DoneFolder" Style="{StaticResource BtnL}" HorizontalAlignment="Left">
      <StackPanel Orientation="Horizontal">%FOLDER%<TextBlock Text="Показати у папці" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="DoneAgain" Style="{StaticResource BtnL}" Margin="0,0,10,0">
        <StackPanel Orientation="Horizontal">%AGAIN%<TextBlock x:Name="DoneAgainText" Text="Ще раз" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
      </Button>
      <Button x:Name="DoneExtra" Style="{StaticResource Primary}" Margin="0,0,10,0"/>
      <Button x:Name="DoneHome" Style="{StaticResource Primary}" Content="На головну"/>
    </StackPanel>
  </Grid>
</Grid>
'@
    return $x.Replace('%FOLDER%', (Get-IconXaml $script:Icons.Folder 18 '#F2F2F5')).Replace('%AGAIN%', (Get-IconXaml $script:Icons.Again 18 '#F2F2F5'))
}

function Initialize-ScrDone {
    $script:Ui.DoneHome.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.DoneFolder.Add_Click({ Invoke-Safe { if ($script:DoneFolderPath) { Open-InFolder $script:DoneFolderPath } } })
    $script:Ui.DoneAgain.Add_Click({ Invoke-Safe { if ($script:DoneAgainAction) { & $script:DoneAgainAction } } })
    $script:Ui.DoneExtra.Add_Click({ Invoke-Safe { if ($script:DoneExtraAction) { & $script:DoneExtraAction } } })
}

# Показати результат. $Res — хештаблиця (її зазвичай повертає робота з фону):
#   Status  = 'ok' | 'warn' | 'cancelled' | 'error'
#   Title   = заголовок (за замовчуванням: Готово! / Зупинено / Не вийшло)
#   Sub     = рядок під заголовком
#   Files   = @( @{ Path; Size; Note; Good } )  — Good: $true = зелена позначка, $false = жовта
#   Rows    = @( @('Назва', 'значення'), ... )
#   Warn    = жовтий блок;  Message = тихий текст унизу;  Log = рядки логу (червоним)
#   Folder  = що виділити в Провіднику (за замовчуванням перший файл)
# -AgainText/-AgainAction — кнопка «ще раз»; -ExtraText/-ExtraAction — головна кнопка (тоді «На головну» звичайна).
function Show-GuiResult($Res, [string]$AgainText, [scriptblock]$AgainAction, [string]$ExtraText, [scriptblock]$ExtraAction) {
    $u = $script:Ui
    $st = "$($Res.Status)"
    $look = @{
        ok        = @('#3DDC97', '#1F3DDC97', $script:Icons.Check, 'Готово!')
        warn      = @('#FFB547', '#1FFFB547', $script:Icons.Check, 'Готово, але…')
        cancelled = @('#FFB547', '#1FFFB547', $script:Icons.Stop, 'Зупинено')
        error     = @('#FF6B6B', '#1FFF6B6B', $script:Icons.Close, 'Не вийшло')
    }
    if (-not $look.ContainsKey($st)) { $st = 'error' }
    $lk = $look[$st]
    $u.DoneIcon.Stroke = $lk[0]
    $u.DoneBadge.Background = $lk[1]
    $u.DoneIcon.Data = [Windows.Media.Geometry]::Parse($lk[2])
    $u.DoneTitle.Text = if ($Res.Title) { $Res.Title } else { $lk[3] }
    $sub = "$($Res.Sub)"
    if (-not $sub -and $st -eq 'cancelled') { $sub = 'Недороблений файл видалив.' }
    $u.DoneSub.Text = $sub
    $u.DoneSub.Visibility = if ($sub) { 'Visible' } else { 'Collapsed' }

    # файли
    $u.DoneFiles.Children.Clear()
    $files = @($Res.Files | Where-Object { $_ })
    foreach ($f in $files) {
        $card = New-Object Windows.Controls.Border
        $card.Background = '#24242C'; $card.BorderBrush = '#2E2E38'; $card.BorderThickness = 1
        $card.CornerRadius = 10; $card.Padding = '14,10'; $card.Margin = '0,0,0,8'
        $g = New-Object Windows.Controls.Grid
        foreach ($w in @('*', 'Auto', 'Auto')) {
            $cd = New-Object Windows.Controls.ColumnDefinition
            $cd.Width = if ($w -eq '*') { New-Object Windows.GridLength(1, 'Star') } else { [Windows.GridLength]::Auto }
            $g.ColumnDefinitions.Add($cd)
        }
        $name = New-TextBlock ([IO.Path]::GetFileName("$($f.Path)")) 14 '#F2F2F5' -Bold
        $name.ToolTip = "$($f.Path)"
        $name.VerticalAlignment = 'Center'
        [void]$g.Children.Add($name)
        if ($f.Size) {
            $sz = New-TextBlock (Format-Size $f.Size) 13 '#A1A1AD'
            $sz.Margin = '16,0,0,0'; $sz.VerticalAlignment = 'Center'
            [Windows.Controls.Grid]::SetColumn($sz, 1)
            [void]$g.Children.Add($sz)
        }
        if ($f.Note) {
            if ($f.Good -eq $false) { $chip = New-Chip "$($f.Note)" '#2A2619' '#FFD58A' }
            elseif ($f.Good -eq $true) { $chip = New-Chip "$($f.Note)" '#16291F' '#7FE8B8' }
            else { $chip = New-Chip "$($f.Note)" }
            $chip.Margin = '12,0,0,0'; $chip.VerticalAlignment = 'Center'
            [Windows.Controls.Grid]::SetColumn($chip, 2)
            [void]$g.Children.Add($chip)
        }
        $card.Child = $g
        [void]$u.DoneFiles.Children.Add($card)
    }
    $u.DoneFiles.Visibility = if ($files.Count) { 'Visible' } else { 'Collapsed' }

    # рядки «назва — значення»
    $rg = $u.DoneRows
    $rg.Children.Clear(); $rg.RowDefinitions.Clear()
    $rows = @($Res.Rows | Where-Object { $_ })
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $rg.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition))
        $k = New-TextBlock "$($rows[$i][0])" 13 '#8B8B97'
        $k.Margin = '0,0,18,6'
        $v = New-TextBlock "$($rows[$i][1])" 13 '#F2F2F5' -Wrap
        $v.Margin = '0,0,0,6'
        [Windows.Controls.Grid]::SetRow($k, $i); [Windows.Controls.Grid]::SetRow($v, $i); [Windows.Controls.Grid]::SetColumn($v, 1)
        [void]$rg.Children.Add($k); [void]$rg.Children.Add($v)
    }

    $u.DoneWarn.Text = "$($Res.Warn)"
    $u.DoneWarnBox.Visibility = if ($Res.Warn) { 'Visible' } else { 'Collapsed' }
    $u.DoneMsg.Text = "$($Res.Message)"
    $u.DoneMsg.Visibility = if ($Res.Message) { 'Visible' } else { 'Collapsed' }
    $log = @($Res.Log | Where-Object { $_ })
    $u.DoneLog.Text = ($log -join "`n")
    $u.DoneLogBox.Visibility = if ($log.Count) { 'Visible' } else { 'Collapsed' }

    # кнопки
    $folder = "$($Res.Folder)"
    if (-not $folder -and $files.Count) { $folder = "$($files[0].Path)" }
    $script:DoneFolderPath = if ($folder -and [IO.File]::Exists($folder)) { $folder } else { $null }
    $u.DoneFolder.Visibility = if ($script:DoneFolderPath) { 'Visible' } else { 'Collapsed' }
    $script:DoneAgainAction = $AgainAction
    $u.DoneAgainText.Text = $AgainText
    $u.DoneAgain.Visibility = if ($AgainText -and $AgainAction) { 'Visible' } else { 'Collapsed' }
    $script:DoneExtraAction = $ExtraAction
    $u.DoneExtra.Content = $ExtraText
    $u.DoneExtra.Visibility = if ($ExtraText -and $ExtraAction) { 'Visible' } else { 'Collapsed' }
    $u.DoneHome.Style = if ($ExtraText -and $ExtraAction) { $script:Win.FindResource('BtnL') } else { $script:Win.FindResource('Primary') }

    Show-Screen 'ScrDone'
    $u.DoneHome.Focus() | Out-Null
}

# ================ Фонова робота (кодування) ================
# Робота ($Work) виконується в окремому потоці зі своєю копією всіх функцій програми.
# Там можна викликати Invoke-FF / Invoke-Encode / Get-Info / Invoke-DiscordPart тощо —
# прогрес сам потрапляє на екран кодування. $Work отримує $Params і має повернути
# хештаблицю результату для Show-GuiResult (див. New-JobResult).
# Увага: $Work переноситься в потік як ТЕКСТ — змінні вікна ($script:...) там недоступні,
# усе потрібне передавай через $Params. Не можна викликати функції WPF у $Work.
# $OnDone (в потоці вікна) отримує результат; якщо не задано — просто Show-GuiResult.
$script:WorkerRunner = @'
param($V, $Defs, $WorkText, $P)
$ErrorActionPreference = 'Stop'
foreach ($k in $V.Keys) { Set-Variable -Name $k -Value $V[$k] -Scope Global }
. ([scriptblock]::Create($Defs))
& ([scriptblock]::Create($WorkText)) $P
'@

function Get-WorkerDefs {
    if ($script:WorkerDefs) { return $script:WorkerDefs }
    $skip = '^([A-Z]:|cd.*|prompt|TabExpansion2|Clear-Host|more|help|mkdir|oss|Pause|ImportSystemModules|Get-Verb)$'
    $script:WorkerDefs = (Get-ChildItem function: | Where-Object { -not $_.Source -and $_.Name -notmatch $skip } |
        ForEach-Object { "function $($_.Name) {`n$($_.Definition)`n}" }) -join "`n"
    return $script:WorkerDefs
}

function Start-GuiJob([string]$Title, [scriptblock]$Work, $Params, [scriptblock]$OnDone) {
    if ($script:Job) { return }
    $sync = [hashtable]::Synchronized(@{ Cancel = $false; Label = 'Готуюсь…'; Total = 0.0; Cur = 0.0; Speed = ''; Stat = ''; Tail = ''; Note = '' })
    $vars = @{
        Sync = $sync; ffmpeg = $ffmpeg; ffprobe = $ffprobe; Inv = $Inv; CpuEnc = $CpuEnc; TmpDir = $TmpDir; ToolDir = $ToolDir
        LogLines = $LogLines; Version = $Version; Repo = $Repo; EncCache = $script:EncCache; EncList = $script:EncList
        FFVer = $script:FFVer; FFNote = $null; GuiChild = $true; Section = $Title
    }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($script:WorkerRunner).AddArgument($vars).AddArgument((Get-WorkerDefs)).AddArgument($Work.ToString()).AddArgument($Params)
    $script:Job = @{ PS = $ps; Sync = $sync; Title = $Title; OnDone = $OnDone; SW = [Diagnostics.Stopwatch]::StartNew(); Stopping = $false }
    $script:Job.Handle = $ps.BeginInvoke()

    $u = $script:Ui
    $u.ProgTitle.Text = $Title
    $u.ProgLabel.Text = 'Готуюсь…'
    $u.ProgPct.Text = '0%'; $u.ProgBar.Value = 0
    $u.ProgEta.Text = ''; $u.ProgDone.Text = ''; $u.ProgSpeed.Text = ''; $u.ProgElapsed.Text = ''; $u.ProgEnc.Text = ''
    $u.ProgLog.Text = ''; $u.ProgStat.Text = ''
    $u.ProgNoteBox.Visibility = 'Collapsed'
    $u.ProgStop.IsEnabled = $true; $u.ProgStopText.Text = 'Зупинити'
    Show-Screen 'ScrProgress'
}

function Stop-GuiJob {
    $j = $script:Job
    if (-not $j -or $j.Stopping) { return }
    $j.Stopping = $true
    $j.Sync.Cancel = $true
    $script:Ui.ProgStop.IsEnabled = $false
    $script:Ui.ProgStopText.Text = 'Зупиняю…'
}

function Update-GuiProgress($j) {
    $s = $j.Sync; $u = $script:Ui
    $lab = "$($s.Label)"; $enc = ''
    if ($lab -match '^(.*?)\s+\[(.+)\]$') { $lab = $matches[1]; $enc = $matches[2] }
    $u.ProgLabel.Text = $lab
    $u.ProgEnc.Text = if ($enc) { "Кодує: $enc" } else { '' }
    $note = "$($s.Note)"
    $u.ProgNote.Text = $note
    $u.ProgNoteBox.Visibility = if ($note) { 'Visible' } else { 'Collapsed' }
    $tot = [double]$s.Total; $cur = [double]$s.Cur
    $sp = 0.0
    $spTxt = "$($s.Speed)".Trim()
    $hasSp = ($spTxt -and [double]::TryParse($spTxt.TrimEnd('x').Trim(), [Globalization.NumberStyles]::Float, $Inv, [ref]$sp) -and $sp -gt 0)
    $u.ProgSpeed.Text = if ($hasSp) { 'Швидкість {0}x від реального часу' -f $sp.ToString('0.0', $Inv) } else { '' }
    if ($tot -gt 0) {
        $pct = [math]::Min(1.0, [math]::Max(0.0, $cur / $tot))
        $p100 = [int][math]::Floor($pct * 100)
        $u.ProgPct.Text = "$p100%"
        $u.ProgBar.Value = $pct * 100
        $u.ProgDone.Text = 'Оброблено {0} з {1}' -f (Format-Short $cur), (Format-Short $tot)
        $u.ProgEta.Text = if ($hasSp -and $cur -gt 0) { 'ще ~' + (Format-Short (($tot - $cur) / $sp)) } else { '' }
        $script:Win.Title = "$p100% · $($j.Title) — $script:BaseTitle"
    } else {
        $u.ProgPct.Text = Format-Short $cur
        $u.ProgBar.Value = 0
        $u.ProgDone.Text = 'Оброблено ' + (Format-Short $cur)
        $u.ProgEta.Text = ''
        $script:Win.Title = "$($j.Title) — $script:BaseTitle"
    }
    $u.ProgElapsed.Text = 'Минуло ' + (Format-Elapsed $j.SW.Elapsed.TotalSeconds)
    $u.ProgLog.Text = "$($s.Tail)"
    $u.ProgStat.Text = "$($s.Stat)"
}

function Receive-GuiJob([switch]$Force) {
    $j = $script:Job
    if (-not $j) { return }
    if (-not $j.Handle.IsCompleted) { Update-GuiProgress $j; return }
    $script:Job = $null
    $res = $null; $err = $null
    try {
        # увага: $x.BaseObject на хештаблиці читає КЛЮЧ BaseObject, тому -is [hashtable] напряму
        foreach ($o in @($j.PS.EndInvoke($j.Handle))) {
            if ($o -is [hashtable] -and $o.ContainsKey('Status')) { $res = $o }
        }
    } catch {
        $ex = $_.Exception
        while ($ex.InnerException -and $ex -is [Management.Automation.MethodInvocationException]) { $ex = $ex.InnerException }
        $err = $ex.Message
        if ($ex -is [Management.Automation.IContainsErrorRecord] -and $ex.ErrorRecord.InvocationInfo) {
            $ii = $ex.ErrorRecord.InvocationInfo
            if ($ii.Line) { $err += "`n" + $ii.Line.Trim() }
        }
    }
    if (-not $res) {
        if (-not $err -and $j.PS.Streams.Error.Count) { $err = "$($j.PS.Streams.Error[0])" }
        if (-not $err) { $err = 'Робота завершилась і нічого не повернула.' }
        $res = @{ Status = 'error'; Sub = 'Щось пішло не так у програмі (не в ffmpeg).'; Log = @($err) }
    }
    try { $j.PS.Dispose() } catch {}
    $script:Win.Title = $script:BaseTitle
    Update-GuiStatus
    if ($Force) { return }
    if ($j.OnDone) { & $j.OnDone $res } else { Show-GuiResult $res }
}

# Результат однієї операції ffmpeg (як Show-Result у консолі). Викликати у $Work.
function New-JobResult($r, [string]$Out, $Sw) {
    $el = $Sw.Elapsed.TotalSeconds
    if ($r.Cancelled) {
        Remove-FileSafe $Out
        return @{ Status = 'cancelled'; Rows = @(, @('Встиг попрацювати', (Format-Elapsed $el))) }
    }
    if ($r.Code -eq 0 -and [IO.File]::Exists($Out)) {
        $rows = @(, @('Папка', [IO.Path]::GetDirectoryName($Out)))
        if ($r.Total -gt 0) { $rows += , @('Тривалість', (Format-Short $r.Total)) }
        $t = Format-Elapsed $el
        if ($r.Total -gt 0 -and $el -gt 0.05) { $t += ' · швидкість {0}x від реального часу' -f ($r.Total / $el).ToString('0.0', $Inv) }
        $rows += , @('Зайняло', $t)
        if ($r.Enc) { $rows += , @('Кодував', $r.Enc) }
        return @{ Status = 'ok'; Files = @(@{ Path = $Out; Size = (Get-FileSize $Out) }); Rows = $rows }
    }
    Remove-FileSafe $Out
    return @{
        Status = 'error'
        Sub    = 'ffmpeg завершився з помилкою (код {0}) через {1}. Останні рядки логу:' -f $r.Code, (Format-Elapsed $el)
        Log    = @(@($r.Log) | Select-Object -Last 14)
    }
}

# ================ Навігація ================
# Показати екран. -Title — заголовок з кнопкою «Назад» (без нього заголовка нема).
# -Back — що робить «Назад» / Esc (за замовчуванням — на головну).
function Show-Screen([string]$Name, [string]$Title, [scriptblock]$Back) {
    foreach ($k in $script:ScreenNames) {
        $script:Ui[$k].Visibility = if ($k -eq $Name) { 'Visible' } else { 'Collapsed' }
    }
    $script:Screen = $Name
    $script:BackAction = $Back
    if ($Title) {
        $script:Ui.ScreenTitle.Text = $Title
        $script:Ui.ScreenHead.Visibility = 'Visible'
    } else {
        $script:Ui.ScreenHead.Visibility = 'Collapsed'
    }
    $script:Ui.ErrBar.Visibility = 'Collapsed'
}

function Show-Home {
    Show-Screen 'ScrHome'
    Update-GuiFile
}

function Invoke-GuiBack {
    if ($script:BackAction) { & $script:BackAction } else { Show-Home }
}

function Show-GuiError([string]$msg) {
    $script:Ui.ErrText.Text = $msg
    $script:Ui.ErrBar.Visibility = 'Visible'
}

# Обгортка для обробників подій: помилка не губиться, а видно у вікні
function Invoke-Safe([scriptblock]$Action) {
    try { & $Action }
    catch {
        $m = $_.Exception.Message
        if ($_.InvocationInfo) { $m += "  (рядок $($_.InvocationInfo.ScriptLineNumber))" }
        try { Show-GuiError "Щось пішло не так: $m" } catch {}
    }
}

function Update-GuiStatus {
    $p = @()
    if ($script:FFVer) { $p += "ffmpeg $($script:FFVer)" }
    if ($script:EncCache.ContainsKey('h264')) { $p += "кодує $($script:EncCache['h264'].Name)" }
    else { $p += 'перевіряю відеокарту…' }
    $script:Ui.StatusText.Text = $p -join ' · '
}

# ================ Поточний файл ================
function Update-GuiFile {
    if ($script:CurInfo) {
        $script:Ui.FileName.Text = $script:CurInfo.Name
        $script:Ui.FileInfo.Text = Get-InfoLine $script:CurInfo
        $script:Ui.DropFile.Visibility = 'Visible'
        $script:Ui.DropEmpty.Visibility = 'Collapsed'
    } else {
        $script:Ui.DropFile.Visibility = 'Collapsed'
        $script:Ui.DropEmpty.Visibility = 'Visible'
    }
}

# Запамʼятати файл як поточний. Повертає $true, якщо це відео
function Set-GuiFile([string]$path) {
    if (-not $path) { $script:CurrentFile = $null; $script:CurInfo = $null; Update-GuiFile; return $false }
    $x = Get-Info $path
    if (-not $x -or -not $x.V) {
        Show-GuiError ("Це не схоже на відео: {0}" -f [IO.Path]::GetFileName($path))
        return $false
    }
    $script:Ui.ErrBar.Visibility = 'Collapsed'
    $script:CurrentFile = $path
    $script:CurInfo = $x
    Update-GuiFile
    return $true
}

# Для дій з одним файлом: поточний файл, а якщо нема — спитати. $null = передумали
function Get-GuiInputInfo {
    if ($script:CurInfo -and [IO.File]::Exists($script:CurInfo.Path)) { return $script:CurInfo }
    $f = @(Select-GuiFiles)
    if ($f.Count -eq 0) { return $null }
    if (-not (Set-GuiFile $f[0])) { return $null }
    return $script:CurInfo
}

function Select-GuiFiles([switch]$Multi) {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = if ($Multi) { 'Обери відео (можна кілька)' } else { 'Обери відео' }
    $dlg.Multiselect = [bool]$Multi
    $dlg.Filter = 'Відео (*.mp4;*.mkv;*.mov;*.m4v;*.avi;*.webm;*.ts)|*.mp4;*.mkv;*.mov;*.m4v;*.avi;*.webm;*.ts|Усі файли (*.*)|*.*'
    if ($script:CurrentFile) { $dlg.InitialDirectory = [IO.Path]::GetDirectoryName($script:CurrentFile) }
    if ($dlg.ShowDialog($script:Win) -ne $true) { return @() }
    return @($dlg.FileNames | Sort-Object)
}

function Get-DroppedFiles($e) {
    if (-not $e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { return @() }
    return @($e.Data.GetData([Windows.DataFormats]::FileDrop) | Where-Object { [IO.File]::Exists($_) } | Sort-Object)
}

function Set-DropHighlight([bool]$on) {
    if ($on) {
        $script:Ui.DropRect.Stroke = '#4CC2FF'
        $script:Ui.DropRect.Fill = '#1A4CC2FF'
    } else {
        $script:Ui.DropRect.Stroke = '#3A3A46'
        $script:Ui.DropRect.Fill = '#1F1F26'
    }
}

# Файли кинули у вікно. Екран може мати свій обробник: $script:ScreenDrop['ScrXxx'] = { param($files) ... }
function Invoke-GuiDrop([string[]]$Files) {
    if ($script:Job -or $script:Bridge -or $Files.Count -eq 0) { return }
    if ($script:ScreenDrop.ContainsKey($script:Screen)) { & $script:ScreenDrop[$script:Screen] $Files; return }
    if ($Files.Count -ge 2) { $script:PendingFiles = $Files; Invoke-GuiAction 'cat'; return }
    if ((Set-GuiFile $Files[0]) -and $script:Screen -ne 'ScrHome') { Show-Home }
}

# ================ Відеокарта (у фоні при старті) ================
function Start-EncoderProbe {
    if ($script:EncCache.ContainsKey('h264')) { return }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('ffmpeg', $ffmpeg)
    $rs.SessionStateProxy.SetVariable('CpuEnc', $CpuEnc)
    $code = "function Get-VideoArgs {`n${function:Get-VideoArgs}`n}`nfunction Get-Encoder {`n${function:Get-Encoder}`n}`n" +
            '$EncCache = @{}; $EncList = $null; Get-Encoder ''h264'''
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($code)
    $script:EncProbe = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }
}

function Receive-EncoderProbe {
    $p = $script:EncProbe
    if (-not $p -or -not $p.Handle.IsCompleted) { return }
    $script:EncProbe = $null
    try {
        $out = @($p.PS.EndInvoke($p.Handle))
        $enc = $null
        if ($out.Count) { $enc = $out[$out.Count - 1] }
        if ($enc -is [hashtable] -and $enc.Enc -and -not $script:EncCache.ContainsKey('h264')) { $script:EncCache['h264'] = $enc }
    } catch {}
    finally { $p.PS.Dispose(); $p.RS.Dispose() }
    if (-not $script:EncCache.ContainsKey('h264')) { $script:EncCache['h264'] = $CpuEnc['h264'] }
    Update-GuiStatus
}

# ================ Дії, яких ще нема у вікні: окрема консоль ================
function Invoke-GuiConsole([string]$Act, [string[]]$Files) {
    if ($script:Bridge) { return }
    [void][IO.Directory]::CreateDirectory($TmpDir)
    $res = Join-Path $TmpDir ('vt_res_{0}.txt' -f [guid]::NewGuid().ToString('N'))
    $p = Start-ConsoleCopy $Act $Files $res
    if (-not $p) { Show-GuiError 'Не вдалося відкрити консоль.'; return }
    $script:Bridge = @{ Proc = $p; Res = $res }
    $t = ($script:GuiActions | Where-Object { $_.Act -eq $Act } | Select-Object -First 1)
    $script:Ui.ConTitle.Text = if ($t) { "$($t.Title) — у консолі" } else { 'Працює в окремому вікні' }
    Show-Screen 'ScrConsole'
}

function Receive-GuiConsole {
    $b = $script:Bridge
    if (-not $b -or -not $b.Proc.HasExited) { return }
    $script:Bridge = $null
    $last = $null
    if ([IO.File]::Exists($b.Res)) {
        try { $last = [IO.File]::ReadAllText($b.Res, [Text.Encoding]::UTF8).Trim() } catch {}
        Remove-FileSafe $b.Res
    }
    Show-Home
    if ($last -and $last -ne $script:CurrentFile -and [IO.File]::Exists($last)) { [void](Set-GuiFile $last) }
    $script:Win.Activate() | Out-Null
}

# Кнопка дії на головній: екран у вікні (Open-Gui<дія>), а якщо його ще нема — консоль
function Invoke-GuiAction([string]$Act) {
    if ($script:Job -or $script:Bridge) { return }
    $fn = Get-Command ('Open-Gui' + $Act) -CommandType Function -ErrorAction SilentlyContinue
    if ($fn) { & $fn.Name; return }
    $files = @()
    if ($script:PendingFiles.Count) { $files = @($script:PendingFiles); $script:PendingFiles = @() }
    elseif ($script:CurrentFile -and [IO.File]::Exists($script:CurrentFile)) { $files = @($script:CurrentFile) }
    Invoke-GuiConsole $Act $files
}

# ======================= ЕКРАН: ОБРІЗКА =======================
function Get-ScrCutXaml {
    $x = @'
<Grid x:Name="ScrCut" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  %CARD%
  <ContentControl Grid.Row="1" Margin="0,20,0,0">%RANGE%</ContentControl>
  <ContentControl Grid.Row="2" Margin="0,22,0,0">%MODE%</ContentControl>
  <StackPanel Grid.Row="4" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
    <Button x:Name="CutCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
    <Button x:Name="CutGo" Style="{StaticResource Primary}">
      <StackPanel Orientation="Horizontal">%ICON%<TextBlock Text="Вирізати" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </StackPanel>
</Grid>
'@
    $mode = New-OptionsXaml 'CutMode' @(
        @('Швидко, без перекодування', 'Миттєво і без втрати якості. Але початок «прилипає» до найближчого ключового кадру, тож може зʼїхати на секунду-дві раніше.'),
        @('Точно до кадру', 'Ріже рівно там, де сказав. Відео перекодовується (відеокартою, якщо є), тому довше. Звук лишається як був.')
    )
    $cutIcon = ($script:GuiActions | Where-Object { $_.Act -eq 'cut' }).Icon
    return $x.Replace('%CARD%', (New-FileCardXaml 'Cut')).Replace('%RANGE%', (New-RangeXaml 'Cut')).Replace('%MODE%', $mode).
        Replace('%ICON%', (Get-IconXaml $cutIcon 18 '#0B0B0F' 2))
}

function Initialize-ScrCut {
    Register-FileCard 'Cut' { Set-FileCard 'Cut' $script:CurInfo; Reset-Range 'Cut' }
    Register-Range 'Cut'
    Set-OptionIndex 'CutMode' 0
    $script:Ui.CutCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.CutGo.Add_Click({ Invoke-Safe { Start-GuiCut } })
    $script:ScreenDrop['ScrCut'] = {
        param($files)
        if (Set-GuiFile $files[0]) { Set-FileCard 'Cut' $script:CurInfo; Reset-Range 'Cut' }
    }
}

function Open-GuiCut {
    $info = Get-GuiInputInfo
    if (-not $info) { return }
    if ($script:CutFile -ne $info.Path) { Reset-Range 'Cut'; $script:CutFile = $info.Path }
    Set-FileCard 'Cut' $info
    Update-RangeHint 'Cut'
    Show-Screen 'ScrCut' 'Обрізка'
    $script:Ui.CutStart.Focus() | Out-Null
}

function Start-GuiCut {
    $info = $script:CurInfo
    $rg = Get-GuiRange 'Cut' $info
    if ($rg.Error) { Show-GuiError $rg.Error; return }
    $precise = ((Get-OptionIndex 'CutMode') -eq 1)
    $job = Get-CutJob $info $rg.Start $rg.End $precise
    Start-GuiJob 'Обрізка' {
        param($P)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-CutJob $P.Job
        New-JobResult $r $P.Job.Out $sw
    } @{ Job = $job } {
        param($res)
        Show-GuiResult $res -AgainText 'Вирізати ще шматок' -AgainAction { Open-GuiCut }
    }
}

# ---------- вікно ----------
function Get-ScrAboutXaml {
    $x = @'
<Grid x:Name="ScrAbout" Visibility="Collapsed">
  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="20"/><ColumnDefinition Width="1.2*"/></Grid.ColumnDefinitions>
  <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <StackPanel>
    <StackPanel Orientation="Horizontal">
      <Border Width="52" Height="52" CornerRadius="12" Background="#1F4CC2FF">%APP%</Border>
      <StackPanel Margin="14,0,0,0" VerticalAlignment="Center">
        <TextBlock x:Name="AboutVer" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock Text="by dasventur &amp; Claude" FontSize="13" Foreground="#A1A1AD" Margin="0,2,0,0"/>
      </StackPanel>
    </StackPanel>
    <Border Margin="0,18,0,0" Padding="16,12" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12">
      <Grid x:Name="AboutRows">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      </Grid>
    </Border>
    <TextBlock Text="Оновлюється саме: при кожному запуску програма бере свіжу версію з GitHub." FontSize="13" Foreground="#8B8B97" TextWrapping="Wrap" Margin="2,14,0,0"/>
  </StackPanel>
  <Border Grid.Column="2" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12">
    <Grid>
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
      <TextBlock Text="Що нового" FontSize="15" FontWeight="SemiBold" Margin="16,14,16,8"/>
      <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <StackPanel x:Name="AboutNews" Margin="16,0,10,12"/>
      </ScrollViewer>
    </Grid>
  </Border>
  <StackPanel Grid.Row="1" Grid.ColumnSpan="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
    <Button x:Name="AboutGitHub" Style="{StaticResource BtnL}" Content="Відкрити GitHub" Margin="0,0,10,0" ToolTip="Сторінка проєкту в браузері: код, історія змін."/>
    <Button x:Name="AboutHome" Style="{StaticResource Primary}" Content="На головну"/>
  </StackPanel>
</Grid>
'@
    return $x.Replace('%APP%', (Get-IconXaml $script:Icons.App 26 '#4CC2FF' 2))
}

function Initialize-ScrAbout {
    $script:Ui.AboutGitHub.Add_Click({ Invoke-Safe { Start-Process "https://github.com/$Repo" } })
    $script:Ui.AboutHome.Add_Click({ Invoke-Safe { Show-Home } })
}

function Open-GuiAbout {
    $u = $script:Ui
    $u.AboutVer.Text = "Video Tool v$Version"
    $rows = @(
        @('GitHub', "github.com/$Repo"),
        @('ffmpeg', "$($script:FFVer)"),
        @('Де лежить', "$ffmpeg")
    )
    foreach ($k in @('h264', 'hevc')) {
        $name = if ($script:EncCache.ContainsKey($k)) { $script:EncCache[$k].Name } else { 'визначиться при першому перекодуванні' }
        $rows += , @($k.ToUpper(), $name)
    }
    if ($env:VT_SCRIPT) { $rows += , @('Запускач', "$($env:VT_SCRIPT)") }
    $g = $u.AboutRows
    $g.Children.Clear(); $g.RowDefinitions.Clear()
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $g.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition))
        $k = New-TextBlock $rows[$i][0] 13 '#8B8B97'
        $k.Margin = '0,3,16,3'
        $v = New-TextBlock $rows[$i][1] 13 '#F2F2F5'
        $v.Margin = '0,3,0,3'
        $v.ToolTip = $rows[$i][1]
        [Windows.Controls.Grid]::SetRow($k, $i); [Windows.Controls.Grid]::SetRow($v, $i); [Windows.Controls.Grid]::SetColumn($v, 1)
        [void]$g.Children.Add($k); [void]$g.Children.Add($v)
    }
    $u.AboutNews.Children.Clear()
    foreach ($e in (Get-WhatsNew)) {
        $row = New-Object Windows.Controls.DockPanel
        $row.Margin = '0,0,0,10'
        $chip = New-Chip $e[0] '#1F4CC2FF' '#7FD3FF'
        $chip.Margin = '0,0,10,0'
        $chip.VerticalAlignment = 'Top'
        [Windows.Controls.DockPanel]::SetDock($chip, 'Left')
        [void]$row.Children.Add($chip)
        [void]$row.Children.Add((New-TextBlock $e[1] 13 '#C9C9D2' -Wrap))
        [void]$u.AboutNews.Children.Add($row)
    }
    Show-Screen 'ScrAbout' 'Про програму'
}

# ---------- вікно ----------
function Get-ScrDcXaml {
    $x = @'
<Grid x:Name="ScrDc" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
    <StackPanel Margin="0,0,4,0">
      %CARD%
      <ContentControl Margin="0,16,0,0">%RANGE%</ContentControl>
      <Grid Margin="0,12,0,6" MinHeight="40">
        <TextBlock Text="Куди кидаєш?" FontSize="13" Foreground="#C9C9D2" VerticalAlignment="Center"/>
        <StackPanel x:Name="DcCustomRow" Orientation="Horizontal" Visibility="Collapsed" HorizontalAlignment="Right">
          <TextBlock Text="Свій розмір, МБ" FontSize="13" Foreground="#C9C9D2" VerticalAlignment="Center" Margin="0,0,12,0"/>
          <TextBox x:Name="DcMB" Style="{StaticResource Field}" Tag="число від 1, напр. 25" Width="190" Text="25"/>
        </StackPanel>
      </Grid>
      <ContentControl>%LIMIT%</ContentControl>
      <Border x:Name="DcWarnBox" Visibility="Collapsed" Margin="0,12,0,0" Padding="14,10,14,6" Background="#2A2619" BorderBrush="#5C4F26" BorderThickness="1" CornerRadius="8">
        <StackPanel>
          <TextBlock x:Name="DcWarnText" FontSize="13" Foreground="#FFD58A" TextWrapping="Wrap"/>
          <ContentControl Margin="0,10,0,0">%FIT%</ContentControl>
        </StackPanel>
      </Border>
    </StackPanel>
  </ScrollViewer>
  <Grid Grid.Row="1" Margin="0,12,0,0">
    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <TextBlock x:Name="DcPlan" FontSize="14" FontWeight="SemiBold" TextWrapping="Wrap" VerticalAlignment="Center" Margin="2,0,16,0"/>
    <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="DcCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
      <Button x:Name="DcGo" Style="{StaticResource Primary}">
        <StackPanel Orientation="Horizontal">%ICON%<TextBlock x:Name="DcGoText" Text="Стиснути" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
      </Button>
    </StackPanel>
  </Grid>
</Grid>
'@
    $limit = New-OptionsXaml 'DcLimit' @(
        @('20 МБ', 'Без Nitro. Влазять моменти до ~1,5–2 хв.'),
        @('50 МБ', 'Nitro Basic. Відео до ~4 хв у нормальній якості.'),
        @('500 МБ', 'Nitro. Майже будь-яке відео без втрат.'),
        @('10 МБ', 'З запасом: старий ліміт чи де менше.'),
        @('Свій розмір', 'Будь-які МБ: Telegram, сервер з бустами.')
    ) 5
    $fit = New-OptionsXaml 'DcFit' @(
        @('Порізати на частини', '...'),
        @('Все одно одним файлом', 'Влізе, але якість буде погана. Норм хіба щоб просто показати, що сталося.')
    ) 2
    $dcIcon = ($script:GuiActions | Where-Object { $_.Act -eq 'dc' }).Icon
    return $x.Replace('%CARD%', (New-FileCardXaml 'Dc')).Replace('%RANGE%', (New-RangeXaml 'Dc')).Replace('%LIMIT%', $limit).Replace('%FIT%', $fit).
        Replace('%ICON%', (Get-IconXaml $dcIcon 18 '#0B0B0F' 2))
}

function Initialize-ScrDc {
    Register-FileCard 'Dc' { Set-FileCard 'Dc' $script:CurInfo; Reset-Range 'Dc' }
    Register-Range 'Dc'
    Set-OptionIndex 'DcLimit' 0
    Set-OptionIndex 'DcFit' 0
    $script:DcWarnOn = $false
    $script:RangeChanged['Dc'] = { param($r) Invoke-Safe { Update-GuiDcPlan } }
    foreach ($c in @($script:Ui.DcLimit.Children) + @($script:Ui.DcFit.Children)) {
        $c.Add_Checked({ Invoke-Safe { Update-GuiDcPlan } })
    }
    $script:Ui.DcMB.Add_TextChanged([Windows.Controls.TextChangedEventHandler]{ Invoke-Safe { Update-GuiDcPlan } })
    $script:Ui.DcCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.DcGo.Add_Click({ Invoke-Safe { Start-GuiDc } })
    $script:ScreenDrop['ScrDc'] = {
        param($files)
        if (Set-GuiFile $files[0]) { Set-FileCard 'Dc' $script:CurInfo; Reset-Range 'Dc' }
    }
}

# Ліміт в МБ з вибору (або зі свого поля). $null = своє число не годиться
function Get-GuiDcMB {
    $i = Get-OptionIndex 'DcLimit'
    $list = @(20, 50, 500, 10)
    if ($i -ge 0 -and $i -le 3) { return [double]$list[$i] }
    $mb = 0.0
    $t = "$($script:Ui.DcMB.Text)".Trim().Replace(',', '.')
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, $Inv, [ref]$mb) -and $mb -ge 1 -and $mb -le 100000) { return $mb }
    return $null
}

# Живий рядок плану під вибором + блок «вийде кашею»
function Update-GuiDcPlan {
    $u = $script:Ui
    if ($script:DcBusy -or -not $u.ContainsKey('DcPlan')) { return }
    $script:DcBusy = $true
    try {
        $u.DcCustomRow.Visibility = if ((Get-OptionIndex 'DcLimit') -eq 4) { 'Visible' } else { 'Collapsed' }
        $u.DcWarnBox.Visibility = 'Collapsed'
        $u.DcGoText.Text = 'Стиснути'
        $wasOn = $script:DcWarnOn
        $script:DcWarnOn = $false
        $info = $script:CurInfo
        if (-not $info) { $u.DcPlan.Text = ''; return }
        $rg = Get-GuiRange 'Dc' $info
        if ($rg.Error) { $u.DcPlan.Text = 'Виправ відрізок — тоді покажу, яка вийде якість.'; $u.DcPlan.Foreground = '#8B8B97'; return }
        if ($null -eq $rg.Len) { $u.DcPlan.Text = 'Не можу визначити тривалість — вкажи кінець вручну.'; $u.DcPlan.Foreground = '#FFD58A'; return }
        $mb = Get-GuiDcMB
        if ($null -eq $mb) { $u.DcPlan.Text = 'Введи свій розмір у МБ: число від 1, наприклад 25.'; $u.DcPlan.Foreground = '#FFD58A'; return }
        $job = Get-DiscordJob $info $rg $mb
        $plan = $job.Plan
        $fps = $plan.Fps
        if (-not $plan.FpsCut) { $f = Get-Fps $info.V; if ($f) { $fps = [int][math]::Round($f.Val) } }
        $vk = [int]$plan.VK
        if ($vk -ge 3000) { $q = 'хороша якість'; $col = '#7FE8B8' }
        elseif ($vk -ge 1500) { $q = 'нормальна якість'; $col = '#7FE8B8' }
        elseif ($vk -ge 700) { $q = 'так собі, але ок'; $col = '#FFD58A' }
        else { $q = 'дуже погана якість'; $col = '#FFB4B4' }
        $u.DcPlan.Text = 'Вийде ~{0}p · {1} к/с · {2} кбіт/с — {3}' -f $plan.H, $fps, $vk, $q
        $u.DcPlan.Foreground = $col
        if ($plan.VK -lt 700) {
            $lenT = Format-Short $rg.Len
            if ($plan.VK -lt 150) { $u.DcWarnText.Text = ('{0} в {1} МБ одним файлом не влізе взагалі.' -f $lenT, (Num $mb)) }
            else { $u.DcWarnText.Text = ('{0} в {1} МБ влізе тільки в дуже поганій якості (~{2}p, {3} кбіт/с — мило й квадратики).' -f $lenT, (Num $mb), $plan.H, $vk) }
            $c0 = $u.DcFit.Children[0].Content.Children
            $c0[0].Text = 'Порізати на {0}' -f (Plural $job.Need 'частину' 'частини' 'частин')
            $c0[1].Text = 'Кожна частина ~{0} і влазить у {1} МБ у нормальній якості (720p). Рекомендую.' -f (Format-Short $job.PartLen), (Num $mb)
            $one = $u.DcFit.Children[1]
            if ($plan.VK -ge 150) { $one.Visibility = 'Visible' }
            else { $one.Visibility = 'Collapsed'; $u.DcFit.Children[0].IsChecked = $true }
            $u.DcWarnBox.Visibility = 'Visible'
            if (-not $wasOn) { $u.DcWarnBox.BringIntoView() }
            $script:DcWarnOn = $true
            if ((Get-OptionIndex 'DcFit') -eq 0) { $u.DcGoText.Text = 'Порізати на {0}' -f (Plural $job.Need 'частину' 'частини' 'частин') }
        }
    } finally { $script:DcBusy = $false }
}

function Open-GuiDc {
    $info = Get-GuiInputInfo
    if (-not $info) { return }
    if ($script:DcFile -ne $info.Path) { Reset-Range 'Dc'; $script:DcFile = $info.Path }
    Set-FileCard 'Dc' $info
    Update-RangeHint 'Dc'
    Update-GuiDcPlan
    Show-Screen 'ScrDc' 'Стиснути під Discord'
    $script:Ui.DcStart.Focus() | Out-Null
}

function Start-GuiDc {
    $info = $script:CurInfo
    if (-not $info) { return }
    $rg = Get-GuiRange 'Dc' $info
    if ($rg.Error) { Show-GuiError $rg.Error; return }
    if ($null -eq $rg.Len) { Show-GuiError 'Не можу визначити тривалість — вкажи кінець вручну.'; return }
    $mb = Get-GuiDcMB
    if ($null -eq $mb) { Show-GuiError 'Свій розмір: введи число від 1, наприклад 25.'; return }
    $job = Get-DiscordJob $info $rg $mb
    $script:DcLast = @{ Info = $info; Rg = $rg; Job = $job }
    if ($job.Plan.VK -lt 700 -and (Get-OptionIndex 'DcFit') -eq 0) { Start-GuiDcParts; return }
    Start-GuiJob 'Стиснення під Discord' {
        param($P)
        $res = Invoke-DiscordSingle $P.Info $P.Job
        New-DiscordOneResult $res $P.Job
    } @{ Info = $info; Job = $job } {
        param($res)
        $d = $script:DcLast
        if ($res.NeedSplit -and $res.Files) {
            $script:DcLast.Out = "$($res.Files[0].Path)"
            Show-GuiResult $res -AgainText 'Стиснути ще раз' -AgainAction { Open-GuiDc } `
                -ExtraText ('Порізати на {0}' -f (Plural $d.Job.Need 'частину' 'частини' 'частин')) `
                -ExtraAction { Remove-FileSafe $script:DcLast.Out; Start-GuiDcParts }
        } else {
            Show-GuiResult $res -AgainText 'Стиснути ще раз' -AgainAction { Open-GuiDc }
        }
    }
}

# Нарізка на частини (з екрана вибору і з кнопки після «не влізло»); дані беремо з $script:DcLast
function Start-GuiDcParts {
    $d = $script:DcLast
    if (-not $d) { return }
    Start-GuiJob 'Стиснення під Discord' {
        param($P)
        $s = Invoke-DiscordSplit $P.Info $P.Rg $P.Job.Limit $P.Job.MB $P.Job.Need
        New-DiscordPartsResult $s $P.Job.MB
    } @{ Info = $d.Info; Rg = $d.Rg; Job = $d.Job } {
        param($res)
        Show-GuiResult $res -AgainText 'Стиснути ще раз' -AgainAction { Open-GuiDc }
    }
}

# ---------- вікно ----------
function Get-ScrMixXaml {
    $x = @'
<Grid x:Name="ScrMix" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBlock Text="У багатьох плеєрах і в Discord грає тільки перша аудіодоріжка. Тут усі доріжки зливаються в одну: так чутно і гру, і мікрофон." FontSize="13" Foreground="#A1A1AD" TextWrapping="Wrap" Margin="0,0,0,10" LineHeight="18"/>
  <ContentControl Grid.Row="1">%CARD%</ContentControl>
  <Grid Grid.Row="2" Margin="0,12,0,0">
    <Grid x:Name="MixTrackBox">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
      <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
        <TextBlock Text="Гучність доріжок" FontSize="14" FontWeight="SemiBold"/>
        <TextBlock Text="  ·  100% = як в оригіналі, 0% = вимкнути" FontSize="12" Foreground="#8B8B97" VerticalAlignment="Center"/>
      </StackPanel>
      <Border Grid.Row="1" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12">
        <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
          <StackPanel x:Name="MixTracks" Margin="16,6,16,6"/>
        </ScrollViewer>
      </Border>
    </Grid>
    <Border x:Name="MixNone" Visibility="Collapsed" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12" Padding="20" VerticalAlignment="Top">
      <TextBlock x:Name="MixNoneText" FontSize="14" Foreground="#FFD27A" TextWrapping="Wrap"/>
    </Border>
  </Grid>
  <ContentControl x:Name="MixKeepBox" Grid.Row="3" Margin="0,10,0,0">%KEEP%</ContentControl>
  <StackPanel Grid.Row="4" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
    <Button x:Name="MixCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
    <Button x:Name="MixGo" Style="{StaticResource Primary}">
      <StackPanel Orientation="Horizontal">%ICON%<TextBlock Text="Змішати" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </StackPanel>
</Grid>
'@
    $keep = New-OptionsXaml 'MixKeep' @(
        @('Тільки змішана доріжка', 'Одна доріжка з усім звуком — найкраще для Discord, YouTube і телефону.'),
        @('Змішана + оригінали окремо', 'Перша доріжка — змішана, а за нею оригінальні. Якщо потім захочеш перезмішати по-іншому.')
    )
    $mixIcon = ($script:GuiActions | Where-Object { $_.Act -eq 'mix' }).Icon
    return $x.Replace('%CARD%', (New-FileCardXaml 'Mix')).Replace('%KEEP%', $keep).
        Replace('%ICON%', (Get-IconXaml $mixIcon 18 '#0B0B0F' 2))
}

function Initialize-ScrMix {
    Register-FileCard 'Mix' { Update-MixTracks }
    $script:Ui.MixCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.MixGo.Add_Click({ Invoke-Safe { Start-GuiMix } })
    $script:ScreenDrop['ScrMix'] = {
        param($files)
        if (Set-GuiFile $files[0]) { Update-MixTracks }
    }
}

function Open-GuiMix {
    $info = Get-GuiInputInfo
    if (-not $info) { return }
    Update-MixTracks
    Show-Screen 'ScrMix' 'Змішати звук'
}

function Start-GuiMix {
    $info = $script:CurInfo
    if (-not $info -or $info.Audio.Count -lt 2) { Show-GuiError 'Тут нема чого змішувати: потрібно хоча б дві аудіодоріжки.'; return }
    $weights = @()
    foreach ($sl in $script:MixSliders) { $weights += ([math]::Round($sl.Value) / 100.0) }
    if ($weights.Count -ne $info.Audio.Count) { Show-GuiError 'Список доріжок не збігається з файлом. Відкрий екран ще раз.'; return }
    if (-not ($weights | Where-Object { $_ -gt 0 })) { Show-GuiError 'Усі доріжки вимкнені (0%). Залиш хоча б одну.'; return }
    $keep = ((Get-OptionIndex 'MixKeep') -eq 1)
    $job = Get-MixJob $info $weights $keep
    Start-GuiJob 'Змішування звуку' {
        param($P)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-MixJob $P.Job
        New-JobResult $r $P.Job.Out $sw
    } @{ Job = $job } {
        param($res)
        Show-GuiResult $res -AgainText 'Змішати ще раз' -AgainAction { Open-GuiMix }
    }
}

# ---------- вікно: екран «Склеїти відео» ----------
function Get-ScrCatXaml {
    $x = @'
<Grid x:Name="ScrCat" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*" MinHeight="110"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <Grid Margin="0,0,0,10">
    <TextBlock x:Name="CatCount" FontSize="14" FontWeight="SemiBold" Foreground="#C9C9D2" VerticalAlignment="Center"/>
    <Button x:Name="CatAdd" Style="{StaticResource Btn}" HorizontalAlignment="Right" ToolTip="Відкриється вікно — можна виділити кілька файлів одразу (Ctrl або Shift). Або просто перетягни їх у це вікно.">
      <StackPanel Orientation="Horizontal">%PLUS%<TextBlock Text="Додати…" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </Grid>
  <Grid Grid.Row="1">
    <ScrollViewer x:Name="CatScroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel x:Name="CatList" Margin="0,0,6,0"/>
    </ScrollViewer>
    <Border x:Name="CatEmpty" CornerRadius="12" BorderBrush="#3A3A46" BorderThickness="1.5" Background="#1F1F26" Visibility="Collapsed">
      <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center">
        <TextBlock Text="Додай відео (можна кілька одразу)" FontSize="15" FontWeight="SemiBold" HorizontalAlignment="Center"/>
        <TextBlock Text="Натисни «Додати…» або перетягни файли в це вікно." FontSize="13" Foreground="#A1A1AD" HorizontalAlignment="Center" Margin="0,4,0,0"/>
      </StackPanel>
    </Border>
  </Grid>
  <StackPanel x:Name="CatCompat" Grid.Row="2" Margin="0,12,0,0">
    <StackPanel x:Name="CatOkBox" Orientation="Horizontal" Margin="0,0,0,6">
      %CHECK%<TextBlock x:Name="CatOkText" Text="Файли однакові — можна склеїти миттєво, без втрати якості" FontSize="14" Foreground="#3DDC97" Margin="8,0,0,0" VerticalAlignment="Center"/>
    </StackPanel>
    <ContentControl x:Name="CatModeBox" Margin="0,2,0,0">%MODE%</ContentControl>
    <Border x:Name="CatIssueBox" Background="#1FFFB547" CornerRadius="10" Padding="14,10" Visibility="Collapsed">
      <StackPanel>
        <TextBlock Text="Файли різні, тому без перекодування склеїти не вийде:" FontSize="14" FontWeight="SemiBold" Foreground="#FFB547"/>
        <ScrollViewer MaxHeight="62" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,6,0,0">
          <StackPanel x:Name="CatIssues"/>
        </ScrollViewer>
        <TextBlock Text="Усі відео підженуться під перше: роздільність, FPS і звук. Це займе якийсь час." FontSize="13" Foreground="#A1A1AD" TextWrapping="Wrap" Margin="0,6,0,0"/>
      </StackPanel>
    </Border>
  </StackPanel>
  <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
    <Button x:Name="CatCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
    <Button x:Name="CatGo" Style="{StaticResource Primary}">
      <StackPanel Orientation="Horizontal">%ICON%<TextBlock x:Name="CatGoText" Text="Склеїти" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </StackPanel>
</Grid>
'@
    $mode = New-OptionsXaml 'CatMode' @(
        @('Швидко, без перекодування (рекомендую)', 'Склеює за секунди і без втрати якості — файли просто стають один за одним.'),
        @('З перекодуванням', 'Довше, але надійніше. Якщо у швидкому варіанті на стику фриз, зелені квадрати чи звук зʼїжджає.')
    )
    $catIcon = ($script:GuiActions | Where-Object { $_.Act -eq 'cat' }).Icon
    return $x.Replace('%MODE%', $mode).Replace('%ICON%', (Get-IconXaml $catIcon 18 '#0B0B0F' 2)).
        Replace('%PLUS%', (Get-IconXaml 'M12 5 V19 M5 12 H19' 16 '#F2F2F5' 2)).
        Replace('%CHECK%', (Get-IconXaml $script:Icons.Check 18 '#3DDC97' 2))
}

function Initialize-ScrCat {
    $script:CatList = New-Object System.Collections.ArrayList
    Set-OptionIndex 'CatMode' 0
    $script:Ui.CatCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.CatGo.Add_Click({ Invoke-Safe { Start-GuiCat } })
    $script:Ui.CatAdd.Add_Click({
        Invoke-Safe { Add-GuiCatFiles @(Select-GuiFiles -Multi) }
    })
    $script:ScreenDrop['ScrCat'] = { param($files) Add-GuiCatFiles @($files) }
}

# Додати файли в кінець списку. Без відео — не додаємо, кажемо про це
function Add-GuiCatFiles([string[]]$Files) {
    $bad = @()
    foreach ($f in $Files) {
        $x = Get-Info $f
        if ($x -and $x.V) { [void]$script:CatList.Add($x) } else { $bad += [IO.Path]::GetFileName($f) }
    }
    Update-GuiCatView
    if ($bad.Count -eq 1) { Show-GuiError ("Це не схоже на відео: {0}" -f $bad[0]) }
    elseif ($bad.Count -gt 1) { Show-GuiError ("Це не схоже на відео, пропустив: {0}" -f ($bad -join ', ')) }
    else { $script:Ui.ErrBar.Visibility = 'Collapsed' }
}

# Зсунути файл у списку (-1 вгору, +1 вниз) або прибрати (0)
function Move-GuiCatItem([int]$Index, [int]$Dir) {
    $l = $script:CatList
    if ($Index -lt 0 -or $Index -ge $l.Count) { return }
    if ($Dir -eq 0) { $l.RemoveAt($Index) }
    else {
        $to = $Index + $Dir
        if ($to -lt 0 -or $to -ge $l.Count) { return }
        $tmp = $l[$Index]; $l[$Index] = $l[$to]; $l[$to] = $tmp
    }
    Update-GuiCatView
}

function New-GuiCatRow($info, [int]$Index, [int]$Count) {
    $x = @'
<Border Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="10" Padding="12,6" Margin="0,0,0,6">
  <Grid>
    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <Border Width="28" Height="28" CornerRadius="14" Background="#1F4CC2FF" VerticalAlignment="Center">
      <TextBlock x:Name="RowNum" FontSize="13" FontWeight="SemiBold" Foreground="#4CC2FF" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Border>
    <StackPanel Grid.Column="1" Margin="12,0,10,0" VerticalAlignment="Center">
      <TextBlock x:Name="RowName" FontSize="14" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
      <TextBlock x:Name="RowInfo" FontSize="12" Foreground="#A1A1AD" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
    </StackPanel>
    <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
      <Button x:Name="RowUp" Style="{DynamicResource IconBtn}" ToolTip="Підняти вище">%UP%</Button>
      <Button x:Name="RowDown" Style="{DynamicResource IconBtn}" ToolTip="Опустити нижче">%DOWN%</Button>
      <Button x:Name="RowDel" Style="{DynamicResource IconBtn}" ToolTip="Прибрати зі списку">%DEL%</Button>
    </StackPanel>
  </Grid>
</Border>
'@
    $x = $x.Replace('%UP%', (Get-IconXaml 'M6 15 L12 9 L18 15' 16 '#C9C9D2' 2)).
        Replace('%DOWN%', (Get-IconXaml 'M6 9 L12 15 L18 9' 16 '#C9C9D2' 2)).
        Replace('%DEL%', (Get-IconXaml $script:Icons.Close 14 '#C9C9D2' 2))
    $row = New-UiElement $x
    $row.FindName('RowNum').Text = "$($Index + 1)"
    $row.FindName('RowName').Text = $info.Name
    $row.FindName('RowName').ToolTip = $info.Path
    $row.FindName('RowInfo').Text = Get-InfoLine $info
    $up = $row.FindName('RowUp'); $dn = $row.FindName('RowDown'); $del = $row.FindName('RowDel')
    $up.Tag = $Index; $dn.Tag = $Index; $del.Tag = $Index
    if ($Index -le 0) { $up.IsEnabled = $false; $up.Opacity = 0.3 }
    if ($Index -ge $Count - 1) { $dn.IsEnabled = $false; $dn.Opacity = 0.3 }
    $up.Add_Click({ param($s, $e) Invoke-Safe { Move-GuiCatItem ([int]$s.Tag) -1 } })
    $dn.Add_Click({ param($s, $e) Invoke-Safe { Move-GuiCatItem ([int]$s.Tag) 1 } })
    $del.Add_Click({ param($s, $e) Invoke-Safe { Move-GuiCatItem ([int]$s.Tag) 0 } })
    return $row
}

# Перемалювати список і блок сумісності
function Update-GuiCatView {
    $u = $script:Ui
    $l = @($script:CatList)
    $n = $l.Count
    $u.CatList.Children.Clear()
    for ($i = 0; $i -lt $n; $i++) { [void]$u.CatList.Children.Add((New-GuiCatRow $l[$i] $i $n)) }
    $u.CatEmpty.Visibility = if ($n -eq 0) { 'Visible' } else { 'Collapsed' }
    $u.CatScroll.Visibility = if ($n -eq 0) { 'Collapsed' } else { 'Visible' }
    $u.CatCount.Text = if ($n -eq 0) { 'Файли для склеювання' } else { 'Файли по порядку · ' + (Plural $n 'файл' 'файли' 'файлів') }

    $u.CatGo.IsEnabled = ($n -ge 2)
    $u.CatGoText.Text = if ($n -ge 2) { 'Склеїти (' + (Plural $n 'файл' 'файли' 'файлів') + ')' } else { 'Склеїти' }

    $u.CatIssues.Children.Clear()
    if ($n -lt 2) {
        $u.CatOkBox.Visibility = 'Collapsed'; $u.CatModeBox.Visibility = 'Collapsed'; $u.CatIssueBox.Visibility = 'Collapsed'
        $u.CatCompat.Visibility = 'Collapsed'
        if ($n -eq 1) { $u.CatCount.Text = 'Файли по порядку · 1 файл — додай ще хоча б одне відео' }
        return
    }
    $u.CatCompat.Visibility = 'Visible'
    $issues = @(Get-CompatIssues $l)
    if ($issues.Count -eq 0) {
        $u.CatOkText.Text = 'Файли однакові — можна склеїти миттєво, без втрати якості'
        $u.CatOkBox.Visibility = 'Visible'; $u.CatModeBox.Visibility = 'Visible'; $u.CatIssueBox.Visibility = 'Collapsed'
    } else {
        foreach ($s in $issues) { [void]$u.CatIssues.Children.Add((New-TextBlock ('•  ' + $s) 13 '#FFD592' -Wrap)) }
        $u.CatOkBox.Visibility = 'Collapsed'; $u.CatModeBox.Visibility = 'Collapsed'; $u.CatIssueBox.Visibility = 'Visible'
    }
}

function Open-GuiCat {
    $script:CatList.Clear()
    $pend = @()
    if ($script:PendingFiles.Count) { $pend = @($script:PendingFiles); $script:PendingFiles = @() }
    Set-OptionIndex 'CatMode' 0
    Show-Screen 'ScrCat' 'Склеїти відео'
    if ($pend.Count) { Add-GuiCatFiles $pend }
    else {
        if ($script:CurInfo -and $script:CurInfo.V -and [IO.File]::Exists($script:CurInfo.Path)) { [void]$script:CatList.Add($script:CurInfo) }
        Update-GuiCatView
    }
}

function Start-GuiCat {
    $l = @($script:CatList)
    if ($l.Count -lt 2) { Show-GuiError 'Потрібно хоча б 2 відео — додай ще.'; return }
    foreach ($x in $l) { if (-not $x.V) { Show-GuiError "У файлі $($x.Name) нема відео — склеювати нема що."; return } }
    $issues = @(Get-CompatIssues $l)
    $re = if ($issues.Count -gt 0) { $true } else { ((Get-OptionIndex 'CatMode') -eq 1) }
    $job = Get-ConcatJob $l $re
    Start-GuiJob 'Склеювання' {
        param($P)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-ConcatJob $P.Job
        $res = New-JobResult $r $P.Job.Out $sw
        if ($res.Status -eq 'ok') {
            $how = if ($P.Job.Reencode) { 'з перекодуванням' } else { 'без перекодування' }
            $res.Rows = @($res.Rows) + @(, @('Склеєно', ('{0}, {1}' -f (Plural $P.Job.Count 'файл' 'файли' 'файлів'), $how)))
        }
        $res
    } @{ Job = $job } {
        param($res)
        Show-GuiResult $res -AgainText 'Склеїти ще' -AgainAction { Open-GuiCat }
    }
}

# ======================= ЕКРАН: GIF =======================
function Get-ScrGifXaml {
    $x = @'
<Grid x:Name="ScrGif" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
    <StackPanel>
      %CARD%
      <ContentControl Margin="0,16,0,0">%RANGE%</ContentControl>
      <ContentControl Margin="0,16,0,0">%QUALITY%</ContentControl>
      <StackPanel Margin="0,8,0,0">
        <Border x:Name="GifWarnBox" Visibility="Collapsed" Padding="14,8" Background="#26FFC247" BorderBrush="#66FFC247" BorderThickness="1" CornerRadius="10">
          <TextBlock x:Name="GifWarn" FontSize="13" Foreground="#FFD27A" TextWrapping="Wrap"/>
        </Border>
        <TextBlock x:Name="GifTip" Text="Для гіфки краще до 10 секунд — тоді файл невеликий і швидко вантажиться." FontSize="12" Foreground="#8B8B97" TextWrapping="Wrap" Margin="2,2,0,0"/>
      </StackPanel>
    </StackPanel>
  </ScrollViewer>
  <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
    <Button x:Name="GifCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
    <Button x:Name="GifGo" Style="{StaticResource Primary}">
      <StackPanel Orientation="Horizontal">%ICON%<TextBlock Text="Зробити GIF" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </StackPanel>
</Grid>
'@
    $quality = New-OptionsXaml 'GifQuality' @(
        @('Легка — 480px, 12 к/с', 'Найменший файл. Для мемів і реакцій у чаті, але деталі трохи розмиті.'),
        @('Нормальна — 640px, 15 к/с (рекомендую)', 'Золота середина між якістю і розміром.'),
        @('Чітка — 960px, 24 к/с', 'Плавна й детальна, але важить у кілька разів більше. Тільки для коротких моментів.')
    ) 3
    $gifIcon = ($script:GuiActions | Where-Object { $_.Act -eq 'gif' }).Icon
    return $x.Replace('%CARD%', (New-FileCardXaml 'Gif')).Replace('%RANGE%', (New-RangeXaml 'Gif')).Replace('%QUALITY%', $quality).
        Replace('%ICON%', (Get-IconXaml $gifIcon 18 '#0B0B0F' 2))
}

function Initialize-ScrGif {
    Register-FileCard 'Gif' { Set-FileCard 'Gif' $script:CurInfo; Reset-Range 'Gif' }
    Register-Range 'Gif'
    Set-OptionIndex 'GifQuality' 1
    # жива підказка про довжину: викликається при кожній зміні «з … по …»
    $script:RangeChanged['Gif'] = {
        param($r)
        $w = $null
        if (-not $r.Error) { $w = Get-GifWarning $r.Len }
        if ($w) {
            $script:Ui.GifWarn.Text = $w
            $script:Ui.GifWarnBox.Visibility = 'Visible'
            $script:Ui.GifTip.Visibility = 'Collapsed'
        } else {
            $script:Ui.GifWarnBox.Visibility = 'Collapsed'
            $script:Ui.GifTip.Visibility = 'Visible'
        }
    }
    $script:Ui.GifCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.GifGo.Add_Click({ Invoke-Safe { Start-GuiGif } })
    $script:ScreenDrop['ScrGif'] = {
        param($files)
        if (Set-GuiFile $files[0]) { Set-FileCard 'Gif' $script:CurInfo; Reset-Range 'Gif' }
    }
}

function Open-GuiGif {
    $info = Get-GuiInputInfo
    if (-not $info) { return }
    if (-not $info.V) { Show-GuiError 'Не вдалося прочитати відео з цього файлу.'; return }
    if ($script:GifFile -ne $info.Path) { Reset-Range 'Gif'; $script:GifFile = $info.Path }
    Set-FileCard 'Gif' $info
    Update-RangeHint 'Gif'
    Show-Screen 'ScrGif' 'Зробити GIF'
    $script:Ui.GifStart.Focus() | Out-Null
}

function Start-GuiGif {
    $info = $script:CurInfo
    if (-not $info -or -not $info.V) { Show-GuiError 'Не вдалося прочитати відео з цього файлу.'; return }
    $rg = Get-GuiRange 'Gif' $info
    if ($rg.Error) { Show-GuiError $rg.Error; return }
    if (-not $rg.Len) { Show-GuiError 'Не можу визначити тривалість відео — вкажи кінець вручну.'; return }
    $q = Get-OptionIndex 'GifQuality'
    if ($q -lt 0) { $q = 1 }
    $job = Get-GifJob $info $rg.Start $rg.End $rg.Len $q
    Start-GuiJob 'Зробити GIF' {
        param($P)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-GifJob $P.Job
        New-JobResult $r $P.Job.Out $sw
    } @{ Job = $job } {
        param($res)
        Show-GuiResult $res -AgainText 'Зробити ще одну гіфку' -AgainAction { Open-GuiGif }
    }
}

# Результат для вікна (Show-GuiResult). Викликається у фоновому потоці
function Get-HevcGuiResult($results, [double]$Elapsed) {
    $sum = Get-HevcSummary $results
    $files = @()
    $log = @()
    foreach ($it in $sum.Items) {
        if ($it.Ok) {
            $note = if ($it.Smaller) { ([string][char]0x2212) + "$($it.Pct)%" } else { "+$($it.Pct)% — більший, лиши оригінал" }
            $files += , @{ Path = $it.Out; Size = $it.After; Note = $note; Good = [bool]$it.Smaller }
        } elseif ($it.Cancelled) {
            $files += , @{ Path = $it.Src; Note = 'зупинено'; Good = $false }
        } else {
            $files += , @{ Path = $it.Src; Note = 'помилка'; Good = $false }
            $log += ('{0}: {1}' -f $it.Name, $it.Err)
        }
    }
    $rows = @()
    if ($sum.OkCount -gt 0) {
        $rows += , @('Разом', ('{0} → {1}, звільниться {2}' -f (Format-Size $sum.Before), (Format-Size $sum.After), (Format-Size $sum.Saved)))
        $rows += , @('Кодував', $sum.Enc)
    }
    $rows += , @('Зайняло', (Format-Elapsed $Elapsed))
    $status = 'ok'
    if ($sum.Stopped) { $status = 'cancelled' }
    elseif ($sum.OkCount -eq 0) { $status = 'error' }
    elseif ($sum.Failed -gt 0) { $status = 'warn' }
    $res = @{ Status = $status; Files = $files; Rows = $rows; Log = $log }
    if ($sum.LastOut) { $res.Folder = $sum.LastOut }
    if ($status -eq 'error') { $res.Sub = 'Жоден файл не вдалося стиснути. Останні рядки логу:' }
    elseif ($status -eq 'warn') { $res.Warn = 'Частину файлів стиснути не вдалося — деталі в логу нижче.' }
    if ($sum.OkCount -gt 0) { $res.Message = 'Оригінали я не чіпав — переглянь нові файли і видали старі сам, якщо все ок.' }
    return $res
}

# ---------- вікно ----------
function Get-ScrHevcXaml {
    $x = @'
<Grid x:Name="ScrHevc" Visibility="Collapsed">
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <StackPanel>
    <TextBlock TextWrapping="Wrap" FontSize="13" Foreground="#C9C9D2" LineHeight="18"
               Text="H.265 (HEVC) — новіший формат стиснення відео. Картинка та сама, а файл важить у 2–3 рази менше. Зручно, щоб записи не забивали диск."/>
    <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#8B8B97" LineHeight="17" Margin="0,4,0,0"
               Text="Мінус: старі телефони й деякі програми його не відкриють, а Discord у браузері може не показати відео. Для пересилання краще «Стиснути під Discord»."/>
  </StackPanel>
  <Border Grid.Row="1" Margin="0,14,0,0" Background="#24242C" BorderBrush="#2E2E38" BorderThickness="1" CornerRadius="12">
    <Grid>
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <Grid Margin="16,10,12,6">
        <TextBlock Text="Файли" FontSize="14" FontWeight="SemiBold" VerticalAlignment="Center"/>
        <Button x:Name="HevcAdd" Style="{StaticResource Btn}" Content="Додати…" HorizontalAlignment="Right" ToolTip="Можна виділити кілька відео одразу (Ctrl або Shift). Або просто перетягни їх у вікно."/>
      </Grid>
      <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <StackPanel x:Name="HevcList" Margin="12,0,8,0"/>
      </ScrollViewer>
      <Border Grid.Row="2" BorderBrush="#2E2E38" BorderThickness="0,1,0,0" Padding="16,7">
        <TextBlock x:Name="HevcTotal" FontSize="13" Foreground="#A1A1AD"/>
      </Border>
    </Grid>
  </Border>
  <ContentControl Grid.Row="2" Margin="0,14,0,0">%QUALITY%</ContentControl>
  <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
    <Button x:Name="HevcCancel" Style="{StaticResource BtnL}" Content="Скасувати" Margin="0,0,10,0"/>
    <Button x:Name="HevcGo" Style="{StaticResource Primary}">
      <StackPanel Orientation="Horizontal">%ICON%<TextBlock x:Name="HevcGoText" Text="Стиснути" Margin="8,0,0,0" VerticalAlignment="Center"/></StackPanel>
    </Button>
  </StackPanel>
</Grid>
'@
    $q = New-OptionsXaml 'HevcQ' @(
        @('Висока якість (рекомендую)', 'На око не відрізнити від оригіналу. Файл зазвичай у 2–3 рази менший.'),
        @('Менший розмір', 'Ще легший файл, але в динамічних сценах (вибухи, різкі повороти камери) може трохи милити.')
    )
    $icon = ($script:GuiActions | Where-Object { $_.Act -eq 'h265' }).Icon
    return $x.Replace('%QUALITY%', $q).Replace('%ICON%', (Get-IconXaml $icon 18 '#0B0B0F' 2))
}

function Initialize-ScrHevc {
    Set-OptionIndex 'HevcQ' 0
    $script:Ui.HevcCancel.Add_Click({ Invoke-Safe { Show-Home } })
    $script:Ui.HevcGo.Add_Click({ Invoke-Safe { Start-GuiHevc } })
    $script:Ui.HevcAdd.Add_Click({
        Invoke-Safe {
            $f = @(Select-GuiFiles -Multi)
            if ($f.Count -gt 0) { Add-HevcFiles $f }
        }
    })
    $script:ScreenDrop['ScrHevc'] = { param($files) Add-HevcFiles $files }
}

function Open-GuiH265 {
    $paths = @()
    if ($script:PendingFiles.Count) { $paths = @($script:PendingFiles); $script:PendingFiles = @() }
    elseif ($script:CurInfo -and [IO.File]::Exists($script:CurInfo.Path)) { $paths = @($script:CurInfo.Path) }
    else {
        $paths = @(Select-GuiFiles -Multi)
        if ($paths.Count -eq 0) { return }
    }
    $script:HevcInfos = @()
    Update-HevcList
    Show-Screen 'ScrHevc' 'Стиснути в H.265'
    Add-HevcFiles $paths
}

function Start-GuiHevc {
    $infos = @(@($script:HevcInfos) | Where-Object { [IO.File]::Exists($_.Path) })
    if ($infos.Count -eq 0) { Show-GuiError 'Додай хоча б одне відео: натисни «Додати…» або перетягни файли у вікно.'; return }
    $q = 24; if ((Get-OptionIndex 'HevcQ') -eq 1) { $q = 28 }
    Start-GuiJob 'Стиснення в H.265' {
        param($P)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $results = @(Invoke-HevcBatch $P.Infos $P.Quality)
        Get-HevcGuiResult $results $sw.Elapsed.TotalSeconds
    } @{ Infos = $infos; Quality = $q } {
        param($res)
        Show-GuiResult $res -AgainText 'Стиснути ще файли' -AgainAction { Open-GuiH265 }
    }
}

# ======================= ВІКНО: ЗБИРАННЯ =======================
function Set-DarkTitleBar($win) {
    try {
        Initialize-Native
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper($win)).Handle
        $on = 1
        if ([VT.Native]::DwmSetWindowAttribute($hwnd, 20, [ref]$on, 4) -ne 0) {
            [void][VT.Native]::DwmSetWindowAttribute($hwnd, 19, [ref]$on, 4)   # старі збірки Windows 10
        }
        $cap = 0x001B1616   # #16161B у форматі 0x00BBGGRR
        [void][VT.Native]::DwmSetWindowAttribute($hwnd, 35, [ref]$cap, 4)
        $brd = 0x00382E2E   # #2E2E38
        [void][VT.Native]::DwmSetWindowAttribute($hwnd, 34, [ref]$brd, 4)
    } catch {}
}

function New-AppIcon {
    $dv = New-Object Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $acc = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0x4C, 0xC2, 0xFF))
    $dark = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0x0B, 0x0B, 0x0F))
    $dc.DrawRoundedRectangle($acc, $null, (New-Object Windows.Rect(2, 8, 60, 48)), 10, 10)
    $dc.DrawGeometry($dark, $null, [Windows.Media.Geometry]::Parse('M25 20 L45 32 L25 44 Z'))
    $dc.Close()
    $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap(64, 64, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($dv)
    return $bmp
}

function Get-GuiXaml {
    $screens = foreach ($c in @(Get-Command 'Get-Scr*Xaml' -CommandType Function | Sort-Object Name)) { & $c.Name }
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Video Tool" Width="960" Height="640" MinWidth="820" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#1B1B21" Foreground="#F2F2F5"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="14" AllowDrop="True" UseLayoutRounding="True">
  <Window.Resources>
%RES%
  </Window.Resources>
  <Grid Background="#1B1B21">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- Верхня смуга -->
    <Border Background="#16161B" BorderBrush="#26262E" BorderThickness="0,0,0,1">
      <Grid Height="44" Margin="8,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Border Margin="8,0,10,0" VerticalAlignment="Center">%APP%</Border>
          <TextBlock Text="Video Tool" FontSize="13" FontWeight="SemiBold" VerticalAlignment="Center"/>
          <Border Margin="10,0,0,0" Padding="7,1,7,2" BorderBrush="#34343F" BorderThickness="1" CornerRadius="6" VerticalAlignment="Center">
            <TextBlock Text="v%VER%" FontSize="11" Foreground="#A1A1AD"/>
          </Border>
          <Border x:Name="UpdBadge" Visibility="Collapsed" Margin="8,0,0,0" Padding="8,1,8,2" Background="#1A3DDC97" CornerRadius="6" VerticalAlignment="Center">
            <TextBlock x:Name="UpdText" FontSize="11" Foreground="#7FE8B8"/>
          </Border>
        </StackPanel>
        <Button x:Name="BtnAbout" Style="{StaticResource IconBtn}" ToolTip="Про програму" HorizontalAlignment="Right" VerticalAlignment="Center">%INFO%</Button>
      </Grid>
    </Border>

    <!-- Помилка -->
    <Border x:Name="ErrBar" Grid.Row="1" Visibility="Collapsed" Margin="32,16,32,0" Padding="14,10" Background="#2A1F22" BorderBrush="#6B3A3A" BorderThickness="1" CornerRadius="8">
      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBlock x:Name="ErrText" Foreground="#FFB4B4" TextWrapping="Wrap" VerticalAlignment="Center" FontSize="13"/>
        <Button x:Name="BtnErrClose" Grid.Column="1" Style="{StaticResource IconBtn}" Width="30" Height="28" Margin="8,0,0,0" ToolTip="Сховати">%CLOSER%</Button>
      </Grid>
    </Border>

    <Grid Grid.Row="2" Margin="32,22,32,20">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
      <StackPanel x:Name="ScreenHead" Orientation="Horizontal" Visibility="Collapsed" Margin="0,0,0,18">
        <Button x:Name="BtnBack" Style="{StaticResource BackBtn}" ToolTip="Назад (Esc)">%BACK%</Button>
        <TextBlock x:Name="ScreenTitle" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="24" FontWeight="SemiBold" VerticalAlignment="Center" Margin="12,0,0,2"/>
      </StackPanel>
      <Grid Grid.Row="1">
%SCREENS%
      </Grid>
    </Grid>

    <!-- Рядок стану -->
    <Border Grid.Row="3" BorderBrush="#26262E" BorderThickness="0,1,0,0" Height="36">
      <Grid Margin="20,0">
        <TextBlock x:Name="StatusText" FontSize="12" Foreground="#8B8B97" VerticalAlignment="Center"/>
        <TextBlock Text="by dasventur &amp; Claude" FontSize="12" Foreground="#8B8B97" VerticalAlignment="Center" HorizontalAlignment="Right"/>
      </Grid>
    </Border>
  </Grid>
</Window>
'@
    $x = $x.Replace('%RES%', (Get-GuiResources)).Replace('%SCREENS%', ($screens -join "`n")).Replace('%VER%', $Version)
    $x = $x.Replace('%APP%', (Get-IconXaml $script:Icons.App 16 '#4CC2FF' 2)).Replace('%INFO%', (Get-IconXaml $script:Icons.Info 16 '#C9C9D2' 2))
    $x = $x.Replace('%CLOSER%', (Get-IconXaml $script:Icons.Close 14 '#FFB4B4' 2)).Replace('%BACK%', (Get-IconXaml $script:Icons.Back 18 '#C9C9D2' 2))
    return $x
}

# Повертає $false, якщо вікно не вдалося створити (тоді запускаємо консольну версію)
function Start-Gui([string[]]$Dropped) {
    try {
        if (-not (Test-Wpf)) { return $false }
        $xaml = Get-GuiXaml
        $win = [Windows.Markup.XamlReader]::Parse($xaml)
    } catch {
        $script:GuiLoadError = $_.Exception.Message
        return $false
    }
    $script:Win = $win
    $script:InitDrop = @($Dropped | Where-Object { $_ })
    foreach ($m in [regex]::Matches($xaml, 'x:Name="(\w+)"')) {
        $n = $m.Groups[1].Value
        $el = $win.FindName($n)
        if ($el) { $script:Ui[$n] = $el }
    }
    $script:ScreenNames = @(Get-Command 'Get-Scr*Xaml' -CommandType Function | ForEach-Object { 'Scr' + ($_.Name -replace '^Get-Scr|Xaml$', '') })
    $script:BaseTitle = "Video Tool v$Version · by dasventur & Claude"
    $win.Title = $script:BaseTitle
    try { $win.Icon = New-AppIcon } catch {}
    $win.Add_SourceInitialized({ Set-DarkTitleBar $script:Win })

    if ($env:VT_UPDATED) {
        $script:Ui.UpdText.Text = "Оновлено: $($env:VT_UPDATED -replace '->', '→')"
        $script:Ui.UpdBadge.Visibility = 'Visible'
        $env:VT_UPDATED = $null
    }

    $script:Ui.BtnAbout.Add_Click({ Invoke-Safe { Invoke-GuiAction 'about' } })
    $script:Ui.BtnErrClose.Add_Click({ $script:Ui.ErrBar.Visibility = 'Collapsed' })
    $script:Ui.BtnBack.Add_Click({ Invoke-Safe { Invoke-GuiBack } })

    # підписати події кожного екрана
    foreach ($c in @(Get-Command 'Initialize-Scr*' -CommandType Function)) { & $c.Name }

    # перетягування файлів у вікно
    $win.Add_DragOver({
        param($s, $e)
        if ($script:Job -or $script:Bridge -or -not $e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { $e.Effects = 'None' }
        else { $e.Effects = 'Copy'; if ($script:Screen -eq 'ScrHome') { Set-DropHighlight $true } }
        $e.Handled = $true
    })
    $win.Add_DragLeave({ Set-DropHighlight $false })
    $win.Add_Drop({
        param($s, $e)
        Set-DropHighlight $false
        Invoke-Safe { Invoke-GuiDrop (Get-DroppedFiles $e) }
    })

    # Esc: зупинити кодування або повернутись назад
    $win.Add_PreviewKeyDown({
        param($s, $e)
        if ($e.Key -ne 'Escape') { return }
        $e.Handled = $true
        Invoke-Safe {
            if ($script:Job) { Stop-GuiJob }
            elseif ($script:Screen -ne 'ScrHome' -and $script:Screen -ne 'ScrConsole') { Invoke-GuiBack }
        }
    })

    # закриття під час кодування: спитати, зупинити ffmpeg і прибрати недороблений файл
    $win.Add_Closing({
        param($s, $e)
        if (-not $script:Job) { return }
        $a = [Windows.MessageBox]::Show($script:Win, 'Кодування ще йде. Зупинити й закрити?', 'Video Tool', 'YesNo', 'Question')
        if ($a -ne 'Yes') { $e.Cancel = $true; return }
        $script:Job.Sync.Cancel = $true
        $t = [Diagnostics.Stopwatch]::StartNew()
        while (-not $script:Job.Handle.IsCompleted -and $t.ElapsedMilliseconds -lt 8000) { Start-Sleep -Milliseconds 50 }
        Receive-GuiJob -Force
    })

    # таймер: прогрес кодування, перевірка відеокарти, консоль, що працює окремо
    $script:Timer = New-Object Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(100)
    $script:Timer.Add_Tick({
        Invoke-Safe {
            Receive-GuiJob
            Receive-EncoderProbe
            Receive-GuiConsole
        }
    })

    $win.Add_ContentRendered({
        Invoke-Safe {
            # файли, перетягнуті на ярлик / .bat
            $d = $script:InitDrop
            if ($d.Count -eq 1) { [void](Set-GuiFile $d[0]) }
            elseif ($d.Count -ge 2) { $script:PendingFiles = $d; Invoke-GuiAction 'cat' }
            Start-EncoderProbe
            $script:Timer.Start()
        }
    })

    Update-GuiStatus
    Show-Home
    try { [void]$win.ShowDialog() }
    finally {
        try { $script:Timer.Stop() } catch {}
    }
    return $true
}

# ======================= СТАРТ =======================
$script:GuiChild = ($env:VT_GUI_CHILD -eq '1')
$env:VT_GUI_CHILD = $null
$script:OneAction = "$env:VT_ACTION"
$env:VT_ACTION = $null
$ffmpeg = Find-Tool 'ffmpeg'
$ffprobe = Find-Tool 'ffprobe'
if (-not $ffmpeg -or -not $ffprobe) {
    if ($script:GuiChild) {
        # прихований процес нічого не спитає — ставимо ffmpeg у звичайній консолі
        [void](Start-Self @{ VT_GUI_CHILD = $null; VT_CONSOLE = $null })
        exit 0
    }
    Install-FFmpeg
    $ffmpeg = Find-Tool 'ffmpeg'
    $ffprobe = Find-Tool 'ffprobe'
    if (-not $ffmpeg -or -not $ffprobe) { Fail 'ffmpeg так і не знайшовся.' }
}

# Звичайний запуск: якщо вікно можливе — перезапускаємо себе прихованим (без консолі).
# Консоль чекає, поки вікно справді зʼявиться, і тоді закривається — щоб не було паузи, коли не видно нічого.
# Якщо прихований процес помер, так і не показавши вікно, — працюємо далі тут, у консолі.
if (-not $script:GuiChild -and -not $env:VT_CONSOLE -and -not $script:OneAction -and (Test-Wpf)) {
    $guiErrFile = Join-Path $TmpDir 'vt_gui_error.txt'
    Remove-FileSafe $guiErrFile
    $gp = Start-Self @{ VT_GUI_CHILD = '1' } -Hidden
    if ($gp) {
        Write-Host '  Відкриваю вікно...' -ForegroundColor DarkGray
        $waitSw = [Diagnostics.Stopwatch]::StartNew()
        while ($waitSw.Elapsed.TotalSeconds -lt 30) {
            $gp.Refresh()
            if ($gp.HasExited -or $gp.MainWindowHandle -ne [IntPtr]::Zero) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not $gp.HasExited) { exit 0 }
        $env:VT_GUI_ERROR = 'прихований процес завершився'
        if ([IO.File]::Exists($guiErrFile)) {
            try { $env:VT_GUI_ERROR = [IO.File]::ReadAllText($guiErrFile, [Text.Encoding]::UTF8).Trim() } catch {}
            Remove-FileSafe $guiErrFile
        }
    }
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
    @{ Act = 'about'; Item = 'Про програму|Версія, ffmpeg, яким кодувальником працює і що нового.' },
    @{ Act = 'exit';  Item = 'Вихід|Закрити програму.' }
)
$mainItems = @($main | ForEach-Object { $_.Item })

# Вікно: прихований процес відкриває його, звичайний запуск — перезапускає себе прихованим
if ($script:GuiChild) {
    if (Start-Gui $droppedNow) { exit 0 }
    # вікно не відкрилось: пишемо причину — консоль, яка нас запустила, її покаже й продовжить сама
    try {
        [void][IO.Directory]::CreateDirectory($TmpDir)
        [IO.File]::WriteAllText((Join-Path $TmpDir 'vt_gui_error.txt'), "$($script:GuiLoadError)", (New-Object Text.UTF8Encoding($false)))
    } catch {}
    exit 98
}
$env:VT_CONSOLE = $null

# Одна дія в окремій консолі (поки її нема у вікні)
if ($script:OneAction) {
    if ($droppedNow.Count -ge 2) { $script:Dropped = $droppedNow }
    elseif ($droppedNow.Count -eq 1) { $script:CurrentFile = $droppedNow[0]; $script:FreshDrop = $true; $script:Dropped = $droppedNow }
    switch ($script:OneAction) {
        'cut'   { Do-Cut }
        'dc'    { Do-Discord }
        'mix'   { Do-Mix }
        'cat'   { Do-Concat }
        'gif'   { Do-Gif }
        'h265'  { Do-H265 }
        'about' { Show-About }
    }
    if ($env:VT_RESULT -and $script:CurrentFile) {
        try { [IO.File]::WriteAllText($env:VT_RESULT, $script:CurrentFile, (New-Object Text.UTF8Encoding($false))) } catch {}
    }
    exit 0
}


$mainSel = 0
if ($droppedNow.Count -ge 2) { $script:Dropped = $droppedNow; $mainSel = 3 }
elseif ($droppedNow.Count -eq 1) { $script:CurrentFile = $droppedNow[0]; $script:FreshDrop = $true; $script:Dropped = $droppedNow }

while ($true) {
    $script:Section = ''
    Show-Header ''
    if ($env:VT_UPDATED) {
        Write-Host "  Оновлено: $($env:VT_UPDATED)" -ForegroundColor Green
        $env:VT_UPDATED = $null
    }
    if ($env:VT_GUI_ERROR) {
        Write-Host "  Вікно не відкрилось, тому працюю в консолі. ($($env:VT_GUI_ERROR))" -ForegroundColor Yellow
        $env:VT_GUI_ERROR = $null
    }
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
