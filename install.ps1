# =====================================================================
#  Video Tool — встановлення однією командою (у PowerShell):
#
#     irm https://raw.githubusercontent.com/DasVentur/easyvideotool/main/install.ps1 | iex
#
#  Кладе запускач у %LOCALAPPDATA%\dasventur, робить ярлики на робочому столі,
#  у меню «Пуск» і в «Надіслати» (правий клік по відео) і запускає програму.
#  by dasventur & Claude
# =====================================================================
# усе в окремому блоці, щоб не лишати змінних і налаштувань у твоєму PowerShell
& {
    $ErrorActionPreference = 'Stop'
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
    $ProgressPreference = 'SilentlyContinue'

    $vtDir = Join-Path $env:LOCALAPPDATA 'dasventur'
    $vtBat = Join-Path $vtDir 'VideoTool.bat'
    $vtUrl = 'https://raw.githubusercontent.com/DasVentur/easyvideotool/main/VideoTool.bat'

    Write-Host ''
    Write-Host '  Video Tool — встановлення' -ForegroundColor Cyan
    Write-Host '  by dasventur & Claude' -ForegroundColor DarkGray
    Write-Host ''

    try {
        [void][IO.Directory]::CreateDirectory($vtDir)
        Write-Host '  Качаю запускач з GitHub...' -ForegroundColor DarkGray
        $resp = Invoke-WebRequest -Uri $vtUrl -UseBasicParsing -TimeoutSec 20 -UserAgent 'video-tool-dasventur'
        $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()).TrimStart([char]0xFEFF)
        if (-not $text.StartsWith('<# :')) { throw 'скачаний файл не схожий на запускач Video Tool' }
        # батнику потрібні CRLF і UTF-8 без BOM
        [IO.File]::WriteAllText($vtBat, $text.Replace("`r`n", "`n").Replace("`n", "`r`n"), (New-Object Text.UTF8Encoding($false)))
    } catch {
        Write-Host "  [X] Не вийшло скачати: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    # Ярлики: робочий стіл, меню «Пуск», «Надіслати»
    $shell = New-Object -ComObject WScript.Shell
    $places = @(
        @{ Dir = [Environment]::GetFolderPath('Desktop'); What = 'на робочому столі' },
        @{ Dir = [Environment]::GetFolderPath('Programs'); What = 'у меню «Пуск»' },
        @{ Dir = [Environment]::GetFolderPath('SendTo'); What = 'у «Надіслати» (правий клік по відео)' }
    )
    foreach ($pl in $places) {
        try {
            if (-not $pl.Dir) { continue }
            $lnk = $shell.CreateShortcut((Join-Path $pl.Dir 'Video Tool.lnk'))
            $lnk.TargetPath = $vtBat
            $lnk.WorkingDirectory = $vtDir
            $lnk.Description = 'Video Tool — обрізка, Discord, звук, склеювання, GIF'
            $lnk.Save()
            Write-Host "  [OK] Ярлик $($pl.What)" -ForegroundColor Green
        } catch {
            Write-Host "  [!] Не вдалося зробити ярлик $($pl.What)" -ForegroundColor Yellow
        }
    }

    Write-Host ''
    Write-Host '  Готово! Програма оновлюється сама при кожному запуску.' -ForegroundColor Green
    Write-Host '  Відео можна перетягувати прямо на ярлик.' -ForegroundColor DarkGray
    Write-Host ''
    Start-Process -FilePath $vtBat
}
