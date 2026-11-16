$ErrorActionPreference = 'Stop'

$node = Get-Command node -ErrorAction SilentlyContinue
$nodePath = if ($node) { $node.Source } else { $null }
if (-not $nodePath) {
    $commonNodePath = Join-Path $env:ProgramFiles 'nodejs\node.exe'
    if (Test-Path $commonNodePath) { $nodePath = $commonNodePath }
}
if (-not $nodePath) {
    throw 'Node.js was not found. Install Node.js, open a new PowerShell window, and try again.'
}

$pyLauncher = Get-Command py -ErrorAction SilentlyContinue
if (-not $pyLauncher) {
    throw 'Python 3 is required for Telegram VoIP. Install Python 3.10 or newer, then run this script again.'
}

$venvPath = Join-Path $PSScriptRoot '.venv-telegram'
$pythonPath = Join-Path $venvPath 'Scripts\python.exe'
if (-not (Test-Path $pythonPath)) {
    Write-Host 'Creating a private Python environment for Telegram VoIP...'
    & $pyLauncher.Source -3 -m venv $venvPath
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the Python environment. Install Python 3.10 or newer.' }
}

Write-Host 'Installing the Telegram MTProto and VoIP packages...'
& $pythonPath -m pip install -r (Join-Path $PSScriptRoot 'requirements-telegram-call.txt')
if ($LASTEXITCODE -ne 0) { throw 'Could not install Telegram call dependencies.' }

$apiId = (Read-Host 'Telegram API ID from https://my.telegram.org/apps').Trim()
$secureApiHash = Read-Host 'Telegram API hash (hidden input)' -AsSecureString
$hashPointer = [IntPtr]::Zero
$apiHash = $null
try {
    $hashPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureApiHash)
    $apiHash = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($hashPointer)
}
finally {
    if ($hashPointer -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($hashPointer)
    }
    $secureApiHash.Dispose()
}

$recipient = (Read-Host 'Recipient Telegram username (for example @somni_contact)') -replace '^@', ''
if ($apiId -notmatch '^\d+$') { throw 'Telegram API ID must contain digits only.' }
if ($apiHash -notmatch '^[0-9a-fA-F]{32}$') { throw 'Telegram API hash must contain 32 hexadecimal characters.' }
if ($recipient -notmatch '^[A-Za-z][A-Za-z0-9_]{4,31}$') { throw 'Recipient must be a valid Telegram username.' }

$alertPath = Join-Path $PSScriptRoot 'somnisync_emergency.wav'
try {
    Add-Type -AssemblyName System.Speech
    $audioBits = [System.Speech.AudioFormat.AudioBitsPerSample]::Sixteen
    $audioChannel = [System.Speech.AudioFormat.AudioChannel]::Mono
    $audioFormat = [System.Speech.AudioFormat.SpeechAudioFormatInfo]::new(48000, $audioBits, $audioChannel)
    $synth = [System.Speech.Synthesis.SpeechSynthesizer]::new()
    $synth.SetOutputToWaveFile($alertPath, $audioFormat)
    $vietnameseVoice = $synth.GetInstalledVoices() |
        Where-Object { $_.VoiceInfo.Culture.Name -like 'vi*' } |
        Select-Object -First 1
    if ($vietnameseVoice) {
        $synth.SelectVoice($vietnameseVoice.VoiceInfo.Name)
        $synth.Speak('Cảnh báo khẩn cấp. SomniSync phát hiện nhịp tim bất thường. Vui lòng kiểm tra ngay.')
    }
    else {
        $synth.Speak('SomniSync emergency alert. An abnormal heart rate was detected. Please check now.')
    }
    $synth.Dispose()
}
catch {
    throw "Could not create the emergency voice prompt using Windows speech: $($_.Exception.Message)"
}

$env:TELEGRAM_API_ID = $apiId
$env:TELEGRAM_API_HASH = $apiHash
$env:TELEGRAM_CALL_TO = "@$recipient"
$apiHash = $null

$serverScript = Join-Path $PSScriptRoot 'somnisync_sim.js'
$pidFile = Join-Path $PSScriptRoot '.somnisync_server.pid'
$serverStdout = Join-Path $PSScriptRoot 'somnisync_server.log'
$serverStderr = Join-Path $PSScriptRoot 'somnisync_server_error.log'
$serverProcess = $null
$launchComplete = $false
try {
    Write-Host ''
    Write-Host 'Sign in to a regular Telegram user account. A bot account cannot place calls.'
    Write-Host 'Telegram will send a login code to the user account.'
    Write-Host 'Enter the code and any 2-step verification password only in this PowerShell window.'
    & $pythonPath (Join-Path $PSScriptRoot 'telegram_voice_call.py') --login
    if ($LASTEXITCODE -ne 0) { throw 'Telegram user sign-in did not complete.' }

    $existingListener = Get-NetTCPConnection -State Listen -LocalPort 3000 -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($existingListener) {
        if (-not (Test-Path -LiteralPath $pidFile)) {
            throw 'Port 3000 is already in use by an untracked process; it was not stopped.'
        }

        $oldPid = 0
        $oldPidText = (Get-Content -LiteralPath $pidFile -Raw).Trim()
        if (-not [int]::TryParse($oldPidText, [ref]$oldPid)) {
            throw 'The recorded SomniSync server PID is invalid; it was not stopped.'
        }

        $serverScriptFull = [IO.Path]::GetFullPath($serverScript)
        $oldProcess = Get-CimInstance Win32_Process -Filter "ProcessId = $oldPid" -ErrorAction SilentlyContinue
        if (-not $oldProcess -or ([string]$oldProcess.CommandLine).IndexOf($serverScriptFull, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            throw 'The recorded PID does not belong to SomniSync; it was not stopped.'
        }

        Stop-Process -Id $oldPid -Force
        $portReleased = $false
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $remainingListener = Get-NetTCPConnection -State Listen -LocalPort 3000 -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if (-not $remainingListener) {
                $portReleased = $true
                break
            }
            Start-Sleep -Milliseconds 250
        }
        if (-not $portReleased) { throw 'The old SomniSync server did not release port 3000.' }
        Remove-Item -LiteralPath $pidFile -Force
    }

    Write-Host ''
    Write-Host 'Starting the SomniSync dashboard and Telegram call backend in the background.'
    $serverProcess = Start-Process -FilePath $nodePath `
        -ArgumentList ('"' + $serverScript + '"') `
        -WorkingDirectory $PSScriptRoot `
        -WindowStyle Hidden `
        -RedirectStandardOutput $serverStdout `
        -RedirectStandardError $serverStderr `
        -PassThru
    $serverReady = $false
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if ($serverProcess.HasExited) { break }
        try {
            $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3000/' -UseBasicParsing -TimeoutSec 1
            $serverReady = $true
            break
        }
        catch {
            Start-Sleep -Milliseconds 500
        }
    }
    if (-not $serverReady) {
        throw "SomniSync dashboard did not start on port 3000. Check $serverStderr for details."
    }

    Set-Content -LiteralPath $pidFile -Value $serverProcess.Id -Encoding ascii
    Start-Process 'http://127.0.0.1:3000/'
    Write-Host 'The dashboard is ready. Select Telegram call in its presenter panel to enable real calls.'
    Write-Host 'The recipient must use Telegram; this cannot dial a regular phone number.'
    Write-Host 'Select Telegram call, then use Call Telegram now or Trigger alert in the dashboard.'
    Write-Host 'Trigger alert starts the Telegram call after the 15-second countdown in Live mode.'
    Write-Host 'This PowerShell window can now be closed. Stop later with .\stop_somnisync_live.ps1.'
    $launchComplete = $true
}
catch {
    if (-not $launchComplete -and $serverProcess -and -not $serverProcess.HasExited) {
        Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if (-not $launchComplete -and (Test-Path -LiteralPath $pidFile)) {
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }
    throw
}
finally {
    Remove-Item Env:TELEGRAM_API_ID -ErrorAction SilentlyContinue
    Remove-Item Env:TELEGRAM_API_HASH -ErrorAction SilentlyContinue
    Remove-Item Env:TELEGRAM_CALL_TO -ErrorAction SilentlyContinue
    Remove-Item Env:TELEGRAM_TOKEN -ErrorAction SilentlyContinue
    Remove-Item Env:TELEGRAM_CHAT_ID -ErrorAction SilentlyContinue
}
