<# :
@echo off
:: ====================================================
::  VIDEO TOOL — запускач
::  by dasventur & Claude · https://github.com/DasVentur/easyvideotool
::
::  Сама програма тут не лежить: при кожному запуску запускач бере
::  свіжу версію з GitHub, а без інтернету — останню збережену.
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
:: якщо PowerShell впав і сам не показав помилку — не закриваємо вікно
if %errorlevel% neq 0 if %errorlevel% neq 99 (
    echo.
    echo [X] Скрипт завершився з помилкою, код %errorlevel%
    pause
)
exit /b
#>

# Рядок нижче потрібен лише для того, щоб стара v2.1 прийняла цей файл як оновлення
# (вона перевіряє, що в ньому є «$Version =»). Сам запускач його не використовує.
# $Version = 'launcher'

# Змінні запускача з префіксом __vt, щоб не перетнутися зі змінними програми
$__vtUrl   = 'https://raw.githubusercontent.com/DasVentur/easyvideotool/main/VideoTool.ps1'
$__vtDir   = Join-Path $env:LOCALAPPDATA 'dasventur'
$__vtCache = Join-Path $__vtDir 'VideoTool.ps1'
$__vtUtf8  = New-Object Text.UTF8Encoding($true)
$__vtCode  = $null
$__vtOld   = $null
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}
$Host.UI.RawUI.WindowTitle = 'Video Tool'

if ([IO.File]::Exists($__vtCache)) {
    try { $__vtOld = [IO.File]::ReadAllText($__vtCache, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) } catch {}
}

# 1) Пробуємо взяти свіжу версію з GitHub (максимум ~6 секунд)
Write-Host '  Video Tool: перевіряю оновлення...' -ForegroundColor DarkGray
try {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
    $ProgressPreference = 'SilentlyContinue'
    $__vtResp = Invoke-WebRequest -Uri $__vtUrl -UseBasicParsing -TimeoutSec 6 -UserAgent 'video-tool-dasventur'
    $__vtNew = [Text.Encoding]::UTF8.GetString($__vtResp.RawContentStream.ToArray()).TrimStart([char]0xFEFF)
    # перевірка: це справді Video Tool і в ньому нема синтаксичних помилок —
    # інакше лишаємо стару версію, щоб зламаний коміт нікому нічого не поламав
    $__vtErr = $null
    [void][Management.Automation.Language.Parser]::ParseInput($__vtNew, [ref]$null, [ref]$__vtErr)
    if ($__vtNew -match '\$Version\s*=' -and @($__vtErr).Count -eq 0) {
        $__vtCode = $__vtNew
        if ($__vtNew -ne $__vtOld) {
            [void][IO.Directory]::CreateDirectory($__vtDir)
            [IO.File]::WriteAllText($__vtCache, $__vtNew.Replace("`r`n", "`n").Replace("`n", "`r`n"), $__vtUtf8)
            $__vtVerNew = if ($__vtNew -match "\`$Version\s*=\s*'([^']+)'") { $matches[1] } else { '?' }
            if ($__vtOld) {
                $__vtVerOld = if ($__vtOld -match "\`$Version\s*=\s*'([^']+)'") { $matches[1] } else { '?' }
                if ($__vtVerOld -ne $__vtVerNew) { $env:VT_UPDATED = "v$__vtVerOld -> v$__vtVerNew" }
            }
        }
    }
} catch {}

# 2) Немає інтернету або GitHub віддав щось не те — запускаємо збережену копію
if (-not $__vtCode -and $__vtOld) {
    $__vtCode = $__vtOld
    Write-Host '  Не вдалося перевірити оновлення — запускаю збережену версію.' -ForegroundColor DarkYellow
    Start-Sleep -Milliseconds 700
}
if (-not $__vtCode) {
    Write-Host "`n[X] Не вдалося скачати Video Tool з GitHub, а збереженої копії ще нема." -ForegroundColor Red
    Write-Host '    Перевір інтернет і запусти ще раз.' -ForegroundColor Red
    Read-Host "`nНатисни Enter, щоб закрити" | Out-Null
    exit 99
}

# 3) Запускаємо програму
iex $__vtCode
