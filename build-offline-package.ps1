#requires -Version 5.1
<#
.SYNOPSIS
Build or recover an Azure AI Translator offline package on Windows.
.DESCRIPTION
-RecoverLocal reads an existing v2 build and uses a separate local-<id> directory.
-Resume is also local-only. Neither mode uses keys, endpoint checks or pull.
Missing, ambiguous or changed input stops the build and preserves the workspace.
New builds prompt for languages, endpoint and key. English is always included.
After verification, save package-info-<Build ID>.txt with the image, models and
license dates and remaining calendar days in archive. Only then clean up the unused
Docker image and this build's original and local working directories only.
Packages, checksums and logs stay in archive. -UseLocalImage keeps the source tag.
.PARAMETER Languages
Comma-separated Translator language codes or a string array. Pass this parameter
to skip the language menu. Recovery always uses the original build languages.
.EXAMPLE
.\build-offline-package.ps1
Start a new build in the current directory. Press Enter for en and zh-Hant.
.EXAMPLE
.\build-offline-package.ps1 -Languages 'zh-Hant,ja,ko'
Build with English, Traditional Chinese, Japanese and Korean.
.EXAMPLE
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -RecoverLocal 20260508_150000_1a2b3c4d
Verify an existing download without contacting Azure.
#>
[CmdletBinding(DefaultParameterSetName='New')]
param(
    [string]$BuildRoot = (Get-Location).Path,
    [Parameter(ParameterSetName='Local')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}$')]
    [string]$RecoverLocal,
    [Parameter(ParameterSetName='ResumeLocal')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}$')]
    [string]$Resume,
    [Parameter(ParameterSetName='New')]
    [ValidatePattern('^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$')]
    [string]$ImageTag = 'latest',
    [Parameter(ParameterSetName='New')]
    [ValidateNotNullOrEmpty()][string[]]$Languages,
    [Parameter(ParameterSetName='New')]
    [switch]$UseLocalImage,
    [Parameter(ParameterSetName='New')]
    [string]$Endpoint,
    [Parameter(ParameterSetName='New')]
    [SecureString]$TranslatorKey,
    [Parameter(ParameterSetName='New')]
    [ValidateRange(1,8)][int]$MaxAttempts = 3,
    [Parameter(ParameterSetName='New')]
    [ValidateRange(1,900)][int]$RetryDelaySeconds = 60,
    [ValidateRange(1,65536)][int]$MinFreeGB = 10,
    [Parameter(ParameterSetName='New')]
    [ValidateRange(65,1440)][int]$DownloadWatchdogMinutes = 90,
    [ValidateRange(30,3600)][int]$ReadyTimeoutSeconds = 300
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$version = '2.0.6'
$service = 'azure-ai-translator'
$repository = 'mcr.microsoft.com/azure-cognitive-services/translator/text-translation'
$tarName = 'oci-azure-translator-text-translation.tar'
$yamlName = 'run-disconnected-container-docker-compose.yaml'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$buildId = $RecoverLocal
if ($Resume) { $buildId = $Resume }
$online = $PSCmdlet.ParameterSetName -eq 'New'
if ($online) { $buildId = (Get-Date -Format 'yyyyMMdd_HHmmss_') + [guid]::NewGuid().ToString('N').Substring(0,8) }
$project = 'tr' + $buildId.ToLowerInvariant()
$logPath = $null
$lock = $null
$published = @{Package=$null; Checksum=$null; Report=$null}
$success = $false
$localOnly = !$online
$buildLanguages = @('en','zh-Hant')

# Detailed timestamped records stay in the log. Only short state changes go to the console.
$ui = @{
    Live=$false; Width=0; Step=0; Name=''; Timer=$null; Detail=''
    BuildTimer=[Diagnostics.Stopwatch]::StartNew()
    DownloadExit=$null; ValidFrom=''; Expiry=''; LicenseDays=$null; Archive=''; Sum=''; Digest=''; Report=''
}
try { $ui.Live = $Host.Name -eq 'ConsoleHost' -and ![Console]::IsOutputRedirected -and [Console]::WindowWidth -ge 72 } catch {}

function Write-Status([string]$Message) {
    if ($logPath) {
        $line = ('[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message)
        [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, $utf8)
    }
}

function Format-Elapsed([timespan]$Span) {
    return ('{0:00}:{1:00}:{2:00}' -f [math]::Floor($Span.TotalHours),$Span.Minutes,$Span.Seconds)
}

function Clear-ActivityLine {
    if ($ui.Width -gt 0) {
        Write-Host ("`r" + (' ' * $ui.Width) + "`r") -NoNewline
        $ui.Width = 0
    }
}

function Write-BuildBadge([string]$Label,[string]$Text,[string]$Color,[switch]$Live) {
    $badge = ' {0,-5} ' -f $Label
    if ($Live) {
        if (!$ui.Live) { return }
        # Do not wrap or clear earlier output, even when the console is resized.
        try { $limit = [Console]::WindowWidth - $badge.Length - 2 } catch { $limit = 0 }
        if ($limit -lt 40) { return }
        if ($Text.Length -gt $limit) { $Text = $Text.Substring(0,$limit - 3) + '...' }
        $padded = [math]::Min($limit,[math]::Max($ui.Width - $badge.Length - 1,$Text.Length))
        $Text = $Text.PadRight($padded)
        $ui.Width = $badge.Length + 1 + $Text.Length
        Write-Host "`r" -NoNewline
    } else { Clear-ActivityLine }
    if ($ui.Live -and !$env:NO_COLOR) {
        Write-Host $badge -BackgroundColor $Color -ForegroundColor White -NoNewline
        Write-Host " $Text" -NoNewline:$Live
    } else { Write-Host ("[{0,-5}] {1}" -f $Label,$Text) -NoNewline:$Live }
}

function Show-Activity([string]$Detail) {
    if ($PSBoundParameters.ContainsKey('Detail')) { $ui.Detail = $Detail }
    if (!$ui.Live -or !$ui.Timer) { return }
    $text = '{0}/6 {1} {2}  {3}' -f $ui.Step,$ui.Name,(Format-Elapsed $ui.Timer.Elapsed),$ui.Detail
    Write-BuildBadge 'RUN' $text DarkCyan -Live
}

function Start-BuildStep([int]$Number,[string]$Name,[string]$Detail='') {
    $ui.Step = $Number
    $ui.Name = $Name
    $ui.Timer = [Diagnostics.Stopwatch]::StartNew()
    Write-Status "STEP $Number  $Name  $Detail"
    if ($ui.Live) { Show-Activity $Detail }
    elseif ($Number -eq 3 -and $online) { Write-BuildBadge 'RUN' '3/6  Downloading models and license' DarkCyan }
}

function Complete-BuildStep([string]$Detail='', [string]$State='OK') {
    $duration = Format-Elapsed $ui.Timer.Elapsed
    $color = switch ($State) { 'FAIL' {'DarkRed'} 'CHECK' {'DarkYellow'} 'LOCAL' {'DarkBlue'} default {'DarkGreen'} }
    $text = '{0}/6  {1,-17} {2}  {3}' -f $ui.Step,$ui.Name,$duration,$Detail
    $ui.Timer = $null
    Write-BuildBadge $State $text.TrimEnd() $color
    if ($State -ne 'FAIL') { Write-Status "STEP $($ui.Step)  $State  $duration  $Detail" }
}

function Format-DownloadStatus($Meter,[int]$Files) {
    $saved = if ($Files -eq 1) { '1 file saved' } else { "$Files files saved" }
    if ($null -eq $Meter -or $null -eq $Meter.ReceivedBytes) {
        return "$saved  |  RX unavailable"
    }
    $rx = if ($Meter.ReceivedBytes -lt 1MB) {
        '{0:N0} KiB' -f ($Meter.ReceivedBytes/1KB)
    } else { '{0:N1} MiB' -f ($Meter.ReceivedBytes/1MB) }
    $rate = if ($null -eq $Meter.BytesPerSecond) { 'sampling' }
            elseif (!$Meter.BytesPerSecond) { 'idle' }
            elseif ($Meter.BytesPerSecond -lt 1MB) { '{0:N0} KiB/s' -f ($Meter.BytesPerSecond/1KB) }
            else { '{0:N2} MiB/s' -f ($Meter.BytesPerSecond/1MB) }
    return "RX $rx  $rate  $saved"
}

function Get-ModelFileCount([string]$Directory) {
    return @(Get-ChildItem -LiteralPath $Directory -Recurse -File -Filter '*.tgz.encrypted' -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 0 }).Count
}

function Get-LicenseDays([string]$Expiry, [DateTimeOffset]$Now = [DateTimeOffset]::Now) {
    # Calendar days, evaluated once for the console, log and report. Use the
    # date at the license offset when supplied, otherwise estimate locally.
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $zone = 'local ' + $Now.ToString('zzz', $culture)
    $estimated = $true
    $display = 'Not reported'
    if ($Expiry -cmatch '^(?<date>[0-9]{4}-[0-9]{2}-[0-9]{2})(?: [0-9]{2}:[0-9]{2}:[0-9]{2})?(?: (?<zone>Z|UTC|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)))?\z') {
        $day = $Matches.date
        $offset = $Matches.zone
        if ($offset) {
            $estimated = $false
            if ($offset -in 'Z','UTC') {
                $Now = $Now.ToUniversalTime()
                $zone = 'UTC'
            } else {
                $delta = [TimeSpan]::ParseExact($offset.Substring(1), 'hh\:mm', $culture)
                if ($offset[0] -eq '-') { $delta = $delta.Negate() }
                $Now = $Now.ToOffset($delta)
                $zone = $offset
            }
        }
        $expiryDay = [datetime]::MinValue
        if ([datetime]::TryParseExact($day, 'yyyy-MM-dd', $culture, [Globalization.DateTimeStyles]::None, [ref]$expiryDay)) {
            $days = ($expiryDay.Date - $Now.Date).Days
            $display = [string][math]::Max(0, $days)
            if ($estimated) { $display += ' (estimated)' }
            if ($days -eq 0) { $display += ' (expiry date today)' }
            if ($days -lt 0) { $display += ' (past expiry date)' }
        }
    }
    $date = $Now.ToString('yyyy-MM-dd', $culture)
    return [pscustomobject]@{ Display=$display; Date=$date; AsOf="$date ($zone)" }
}

function Show-LicenseInfo([string]$Text) {
    $ui.ValidFrom = Get-LicenseDate $Text -Start
    $ui.Expiry = Get-LicenseExpiry $Text
    if ($ui.Expiry) {
        $label = "Expires $($ui.Expiry)"
        if ($ui.Expiry.Length -eq 19) { $label += ' (time zone not reported)' }
        Write-BuildBadge 'LIC' $label DarkBlue
    } else {
        $label = 'Expiry unavailable in container log'
        Write-BuildBadge 'LIC' $label DarkYellow
    }
    Write-Status "  License: $label"
    $ui.LicenseDays = Get-LicenseDays $ui.Expiry
    $remaining = "Days remaining $($ui.LicenseDays.Display) | As of $($ui.LicenseDays.AsOf)"
    Write-BuildBadge 'LIC' $remaining DarkBlue
    Write-Status "  License: $remaining"
}

function Get-LicenseDate([string]$Text, [switch]$Start) {
    # Use only explicit validity messages. A file date or a successful test is not
    # the license start date. Slash dates follow the container's US format.
    $range = '(?im)\blicense (?:is )?valid from ([^\r\n]{1,48}?) (?:to|through|until) '
    $Text = $Text -replace $range, ('License valid from $1' + [Environment]::NewLine + 'License valid until ')
    $prefix = if ($Start) { 'valid from|start date|effective from' }
              else { 'will expire after|expires(?: on| at| after)?|valid until|expiration date|expiry date' }
    $pattern = '(?im)\blicense (?:is )?(?:' + $prefix + ')[ \t]*[:=]?[ \t]+' +
        '(?<stamp>(?:[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}|[0-9]{4}-[0-9]{2}-[0-9]{2})(?:[ T][0-9]{1,2}:[0-9]{2}:[0-9]{2})?)' +
        '(?:\.[0-9]{1,7})?(?<meridiem> (?:AM|PM))?' +
        '(?:[ \t]*(?<zone>Z|UTC|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)))?\.?[ \t]*\r?$'
    $hits = [regex]::Matches($Text,$pattern)
    if (!$hits.Count) { return '' }
    $fields = $hits[$hits.Count-1].Groups
    $stamp = ($fields['stamp'].Value -replace 'T',' ') + $fields['meridiem'].Value
    $formats = [string[]]@('M/d/yyyy H:mm:ss','M/d/yyyy h:mm:ss tt','yyyy-MM-dd HH:mm:ss','M/d/yyyy','yyyy-MM-dd')
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $date = [datetime]::MinValue
    if (![datetime]::TryParseExact($stamp,$formats,$culture,[Globalization.DateTimeStyles]::None,[ref]$date)) { return '' }
    $format = if ($stamp.Contains(':')) { 'yyyy-MM-dd HH:mm:ss' } else { 'yyyy-MM-dd' }
    $result = $date.ToString($format,$culture)
    if ($fields['zone'].Success) { $result += ' ' + $fields['zone'].Value.ToUpperInvariant() }
    return $result
}

function Get-LicenseExpiry([string]$Text) {
    return Get-LicenseDate $Text
}

# Observe only the downloader's Linux RX counters, including protocol overhead.
# Do not use these bytes as the size of a model or an estimate of completion.
function New-DownloadMeter([string]$DockerExe, [string]$Project, [string]$Service) {
    if ($Project -cnotmatch '^[a-z0-9][a-z0-9_.-]*$' -or $Service -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$') { return }
    [pscustomobject]@{
        Exe=$DockerExe; Project=$Project; Service=$Service; ContainerId=''
        Clock=[Diagnostics.Stopwatch]::StartNew(); Next=0; Started=0; SampleAt=0
        Process=$null; Output=$null; Errors=$null; ReceivedBytes=$null; BytesPerSecond=$null
    }
}

function Stop-DownloadMeter($Meter) {
    if (!$Meter -or !$Meter.Process) { return }
    # This process is only the short-lived local ps/exec probe, never Compose.
    try { if (!$Meter.Process.HasExited) { $Meter.Process.Kill() } } catch {}
    try { $Meter.Process.Dispose() } catch {}
    $Meter.Process = $Meter.Output = $Meter.Errors = $null
}

function Update-DownloadMeter($Meter) {
    if (!$Meter) { return }
    $now = $Meter.Clock.Elapsed.TotalSeconds
    try {
        if (!$Meter.Process) {
            if ($now -lt $Meter.Next) { return }
            $info = New-Object Diagnostics.ProcessStartInfo
            $info.FileName = $Meter.Exe
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardOutput = $info.RedirectStandardError = $true
            $info.EnvironmentVariables.Remove('TRANSLATOR_KEY')
            $info.EnvironmentVariables.Remove('TRANSLATOR_ENDPOINT_URI')
            if ($Meter.ContainerId) {
                $info.Arguments = "exec $($Meter.ContainerId) cat /proc/net/dev"
            } else {
                $info.Arguments = "ps -q --no-trunc --filter label=com.docker.compose.project=$($Meter.Project) --filter label=com.docker.compose.service=$($Meter.Service)"
            }
            $Meter.Process = [Diagnostics.Process]::Start($info)
            $Meter.Started = $now
            $Meter.Output = $Meter.Process.StandardOutput.ReadToEndAsync()
            $Meter.Errors = $Meter.Process.StandardError.ReadToEndAsync()
            return
        }
        # Never wait on the child or either pipe inside the download watchdog.
        if (!$Meter.Process.HasExited -or !$Meter.Output.IsCompleted -or !$Meter.Errors.IsCompleted) {
            if ($now - $Meter.Started -lt 5) { return }
            throw 'Probe timeout'
        }
        if ($Meter.Process.ExitCode -ne 0) { throw 'Probe failed' }
        $data = $Meter.Output.GetAwaiter().GetResult().Trim()
        Stop-DownloadMeter $Meter
        if (!$Meter.ContainerId) {
            if (!$data) { $Meter.Next = $now + 2; return }
            if ($data -cnotmatch '^[0-9a-f]{64}$') { throw 'Expected exactly one running downloader' }
            $Meter.ContainerId = $data
            return
        }
        $rx = $null
        foreach ($row in [regex]::Matches($data,'(?m)^[ \t]*([^:\s]+):[ \t]*(\d+)(?:[ \t]+\d+){15}[ \t]*\r?$')) {
            if ($row.Groups[1].Value -ne 'lo') { $rx += [long]$row.Groups[2].Value }
        }
        if ($null -eq $rx) { throw 'No RX counters' }
        $dt = $now - $Meter.SampleAt
        $Meter.BytesPerSecond = $null
        if ($null -ne $Meter.ReceivedBytes -and $rx -ge $Meter.ReceivedBytes -and $dt -gt 0) {
            $Meter.BytesPerSecond = ($rx - $Meter.ReceivedBytes) / $dt
        }
        $Meter.ReceivedBytes = $rx
        $Meter.SampleAt = $now
        $Meter.Next = $now + 4
    } catch {
        Stop-DownloadMeter $Meter
        $Meter.ContainerId = ''
        $Meter.ReceivedBytes = $Meter.BytesPerSecond = $null
        $Meter.Next = $now + 12
    }
}

function New-Folder([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    if ((Get-Item -Force -LiteralPath $Path).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing linked directory: $Path"
    }
}

function Assert-Free([long]$Required) {
    $free = ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root))).AvailableFreeSpace
    if ($free -lt $Required) {
        throw ('Disk space: {0:N1} GiB available, {1:N1} GiB requested.' -f ($free/1GB), ($Required/1GB))
    }
}

function Get-TreeBytes([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return 0L }
    return [long](Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
}

function Write-Record([string]$Path, $Data) {
    $temp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ("record-" + [guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Data -Depth 6), $utf8)
    [IO.File]::Move($temp, $Path)
}

function Read-Record([string]$Path) {
    return ([IO.File]::ReadAllText($Path, $utf8) | ConvertFrom-Json)
}

function Get-Sha([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Never send a key on the command line, write a .env file, or log raw Docker output.
# Both pipes must be drained concurrently even while a large model is downloading.
function Invoke-Docker {
    param([string[]]$Arguments, [switch]$Download, [switch]$QuietFailure, [string]$InputText)
    if ($localOnly -and ($Download -or $Arguments[0] -notin @('info','image','load','compose','exec','logs','inspect','ps'))) {
        throw 'Docker operation blocked in local mode.'
    }
    $pi = New-Object Diagnostics.ProcessStartInfo
    $pi.FileName = $dockerExe
    $pi.WorkingDirectory = $payload
    $pi.UseShellExecute = $false
    $pi.CreateNoWindow = $true
    $pi.RedirectStandardInput = [bool]$InputText
    $pi.RedirectStandardOutput = $true
    $pi.RedirectStandardError = $true
    $pi.StandardOutputEncoding = $utf8
    $pi.StandardErrorEncoding = $utf8
    $pi.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '["\r\n]' -or $_.EndsWith('\')) { throw 'Unsafe Docker argument.' }
        '"' + $_ + '"'
    }) -join ' '
    foreach ($name in @('COMPOSE_ENV_FILES','COMPOSE_FILE','COMPOSE_PROFILES','TRANSLATOR_KEY','TRANSLATOR_ENDPOINT_URI')) {
        $pi.EnvironmentVariables.Remove($name)
    }
    $pi.EnvironmentVariables['COMPOSE_DISABLE_ENV_FILE'] = '1'
    $pi.EnvironmentVariables['COMPOSE_ANSI'] = 'never'
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $pi
    $running = $false
    $meter = $null
    try {
        if ($Download) {
            $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($script:TranslatorKey)
            try { $pi.EnvironmentVariables['TRANSLATOR_KEY'] = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
            $pi.EnvironmentVariables['TRANSLATOR_ENDPOINT_URI'] = $script:Endpoint
        }
        $running = $proc.Start()
        $pi.EnvironmentVariables.Remove('TRANSLATOR_KEY')
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if ($InputText) {
            $bytes = [Text.Encoding]::ASCII.GetBytes($InputText.Replace("`r","") + "`n")
            $proc.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
            $proc.StandardInput.Close()
        }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $refreshAt = 0
        if ($Download) {
            $meter = New-DownloadMeter $dockerExe "$project-dl" $service
            $diskAt = 0
            $logAt = 30
            $fileCount = 0
        }
        while (!$proc.WaitForExit(500)) {
            $elapsed = $clock.Elapsed.TotalSeconds
            if ($Download -and $clock.Elapsed.TotalMinutes -ge $DownloadWatchdogMinutes) {
                return [pscustomobject]@{ Code=124; Out=''; Text='Download watchdog timed out' }
            }
            if ($Download) {
                Update-DownloadMeter $meter
                if ($elapsed -ge $diskAt) {
                    $fileCount = Get-ModelFileCount $modelsDir
                    $diskAt = $elapsed + 4
                }
                $detail = Format-DownloadStatus $meter $fileCount
                if ($elapsed -ge $logAt) {
                    $disk = Get-TreeBytes $modelsDir
                    $size = if ($disk -ge 1MB) { '{0:N1} MiB on disk' -f ($disk/1MB) } else { 'Awaiting first model file' }
                    Write-Status ("  {0}  {1}  {2}" -f (Format-Elapsed $clock.Elapsed),$detail,$size)
                    $logAt += 30
                }
            }
            if ($elapsed -ge $refreshAt) {
                if ($Download) { Show-Activity $detail } else { Show-Activity }
                $refreshAt = $elapsed + 1
            }
        }
        $outText = $stdout.GetAwaiter().GetResult()
        $errText = $stderr.GetAwaiter().GetResult()
        $code = $proc.ExitCode
        if ($code -ne 0 -and !$QuietFailure) {
            throw "docker $($Arguments[0]) failed (exit $code). Check Docker Desktop, Compose and available space."
        }
        return [pscustomobject]@{ Code=$code; Out=$outText.Trim(); Text=($outText + [Environment]::NewLine + $errText) }
    } finally {
        $pi.EnvironmentVariables.Remove('TRANSLATOR_KEY')
        if ($meter) { Stop-DownloadMeter $meter }
        if ($running -and !$proc.HasExited) { $proc.Kill() }
        $proc.Dispose()
    }
}

function Invoke-Tar([string[]]$Options) {
    & $tarExe @Options
    if ($LASTEXITCODE -ne 0) { throw "tar $($Options[0]) failed (exit $LASTEXITCODE)." }
}

function Get-Failure([string]$Text, [int]$Code) {
    # Match a status field, never a bare number from progress or timestamps.
    $http = '(?im)\b(?:HTTP(?:/\d(?:\.\d)?)?(?:\s+error)?|status(?:\s*code)?|response\s+code|server returned)\s*[:=]?\s*'
    if ($Text -match '(?i)no space left|not enough space|disk full|disk quota exceeded|ENOSPC') { return 'disk' }
    if ($Text -match ($http + '(401|403)\b') -or
        $Text -match '(?i)unauthorized|forbidden|ContainerUseUnauthorized|invalid (api[ -]?key|subscription key)|\bMismatch\b|OutOfQuota|access denied|authentication failed|denied:') { return 'authorization' }
    if ($Text -match ($http + '(408|429|500|502|503|504)\b') -or
        $Text -match '(?i)context deadline exceeded|timed out|i/o timeout|connection (reset|refused|aborted)|unexpected EOF|temporary failure|TLS handshake timeout|too many requests|BillingEndpointBusy|CouldNotConnect|service unavailable|bad gateway|gateway timeout') { return 'transient' }
    if ($Code -ne 0 -or $Text -match '(?im)\[ERROR\]|\[FATAL\]|failed to download|exited with code [1-9]') { return 'other' }
    return 'ok'
}

function Wait-Retry([string]$Reason, [string]$Text, [int]$Number) {
    if ($Reason -ne 'transient' -or $Number -ge $MaxAttempts) { return $false }
    $delay = [int]($RetryDelaySeconds * [Math]::Pow(2, $Number - 1))
    if ($Text -match '(?im)Retry-After\s*[:=]\s*([^\r\n]+)') {
        $value = $Matches[1].Trim()
        $date = [DateTimeOffset]::MinValue
        if ($value -match '^(\d{1,9})\b') { $delay = [Math]::Max($delay, [int]$Matches[1]) }
        elseif ([DateTimeOffset]::TryParse($value, [ref]$date)) {
            $delay = [Math]::Max($delay, [int][Math]::Ceiling(($date - [DateTimeOffset]::UtcNow).TotalSeconds))
        }
    }
    if ($delay -gt 3600) { throw "Image retry interval $delay s exceeds one hour. Wait before starting a new download." }
    Show-Activity "Retry in $delay s"
    Write-Status "  Temporary failure. Retry in $delay s."
    Start-Sleep -Seconds $delay
    return $true
}

function Assert-Endpoint {
    if ($localOnly) { throw 'Endpoint access disabled.' }
    if (!$script:Endpoint) { $script:Endpoint = (Read-Host 'TRANSLATOR_ENDPOINT_URI (https://...)').Trim() }
    $uri = $null
    if (![uri]::TryCreate($script:Endpoint, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        throw 'Supply the HTTPS Translator endpoint without credentials, query or fragment.'
    }
    $request = [Net.HttpWebRequest]::Create($uri)
    $request.Method = 'HEAD'
    $request.Timeout = 10000
    $request.AllowAutoRedirect = $false
    $response = $null
    try { $response = $request.GetResponse() }
    catch [Net.WebException] {
        $response = $_.Exception.Response
        if (!$response) { throw 'Endpoint unreachable. Check DNS, proxy and TLS.' }
    }
    try { Write-Status "  Endpoint reachable (HTTP $([int]$response.StatusCode)). Key not checked yet." }
    finally { $response.Close() }
    if (!$script:TranslatorKey) { $script:TranslatorKey = Read-Host 'TRANSLATOR_KEY' -AsSecureString }
    if (!$script:TranslatorKey.Length) { throw 'Empty Translator key.' }
}

function Get-ImageId([string]$Name) {
    $r = Invoke-Docker @('image','inspect','--format','{{.Id}}',$Name) -QuietFailure
    if ($r.Code -eq 0 -and $r.Out -cmatch '^sha256:[0-9a-f]{64}$') { return $r.Out }
    return ''
}

function Get-SourceImage([string]$Tag) {
    if ($localOnly) { throw 'Image pull disabled.' }
    $source = "$repository`:$Tag"
    if (!$UseLocalImage) {
        for ($i=1; $i -le $MaxAttempts; $i++) {
            Show-Activity "Pulling image ($i/$MaxAttempts)"
            Write-Status "  Pull $source ($i/$MaxAttempts)"
            $r = Invoke-Docker @('pull',$source) -QuietFailure
            if (!$r.Code) { break }
            $reason = Get-Failure $r.Text $r.Code
            if (!(Wait-Retry $reason $r.Text $i)) { throw "Image pull failed ($reason, exit $($r.Code))." }
        }
    }
    $id = Get-ImageId $source
    if (!$id) { throw "Cannot find local image $source." }
    return $id
}

function Get-ReportVersion($Value) {
    # Allow short version identifiers only. Never include raw labels or manifests.
    if (($Value -is [string] -or $Value -is [int] -or $Value -is [long]) -and
        [string]$Value -cmatch '^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}\z') { return [string]$Value }
    return 'Not reported'
}

function Get-ImageReportInfo([string]$Path, $Entries, [string]$Tag) {
    $info = @{ Build='Not reported'; Version='Not reported'; Platform='Not reported' }
    # Read only the config referenced by the selected image in the verified TAR.
    $matching = @($Entries | Where-Object { $Tag -cin $_.RepoTags -or "docker.io/library/$Tag" -cin $_.RepoTags })
    if ($matching.Count -ne 1) { return $info }
    $member = $matching[0].Config
    if ($member -isnot [string] -or $member -cnotmatch '^(blobs/sha256/[a-f0-9]{64}|[a-f0-9]{64}\.json)\z') {
        return $info
    }
    try {
        $config = ((Invoke-Tar @('-xOf',$Path,$member)) -join '') | ConvertFrom-Json
        $labels = $config.config.Labels
        $info.Build = Get-ReportVersion $labels.'com.visualstudio.machinetranslation.image.build.buildnumber'
        $info.Version = Get-ReportVersion $labels.'org.opencontainers.image.version'
        if ($config.os -cmatch '^[a-z0-9]{1,20}\z' -and $config.architecture -cmatch '^[a-z0-9_]{1,20}\z') {
            $info.Platform = "$($config.os)/$($config.architecture)"
        }
    } catch {
        Write-Status '  Image version labels unavailable. The verified image ID is recorded.'
    }
    return $info
}

function Test-ImageTar([string]$Path, [string]$Tag, [switch]$ReadBuildInfo) {
    $entries = @(Invoke-Tar @('-tf',$Path))
    if ($entries -notcontains 'manifest.json') { throw 'Missing Docker image manifest.' }
    $manifest = ((Invoke-Tar @('-xOf',$Path,'manifest.json')) -join '') | ConvertFrom-Json
    $tags = @($manifest | ForEach-Object { $_.RepoTags })
    if ($tags -notcontains $Tag -and $tags -notcontains "docker.io/library/$Tag") {
        throw "Docker archive does not contain $Tag."
    }
    if ($ReadBuildInfo) { return Get-ImageReportInfo $Path $manifest $Tag }
}

function Save-NewImage {
    if (!$online -or $localOnly) { throw 'Online build not requested.' }
    $id = Get-SourceImage $ImageTag
    $image = 'translator-offline:' + $id.Substring(7,12)
    $existing = Get-ImageId $image
    if ($existing -and $existing -cne $id) { throw 'Local tag conflict.' }
    if (!$existing) { $null = Invoke-Docker @('tag',$id,$image) }
    if ((Get-ImageId $image) -cne $id) { throw 'Image ID mismatch.' }
    Show-Activity 'Saving image TAR'
    $imageTar = Join-Path $payload "archive/$tarName"
    $null = Invoke-Docker @('save','-o',"$imageTar.partial",$image)
    Test-ImageTar "$imageTar.partial" $image
    [IO.File]::Move("$imageTar.partial",$imageTar)
    Write-Record (Join-Path $sourceDir 'image.json') @{Id=$id; Sha256=(Get-Sha $imageTar); SourcePulled=(!$UseLocalImage)}
}

function Start-NewDownload {
    if (!$online -or $localOnly) { throw 'Online build not requested.' }
    $modelsDir = Join-Path $payload 'azure-ai-translator/models'
    foreach ($folder in 'models','license','logs','output','hotfix') {
        New-Folder (Join-Path $payload "azure-ai-translator/$folder")
    }
    $downloadYaml = Join-Path $sourceDir 'download.yaml'
    $prefix = Get-ComposeArgs "$project-dl" $downloadYaml
    [IO.File]::WriteAllText($downloadYaml, (Get-DownloadYaml), $utf8)
    Write-Status '  Download models and license.'
    try {
        $r = Invoke-Docker ($prefix + @('up','--exit-code-from',$service,'--pull','never','--no-build')) -Download -QuietFailure
        $ui.DownloadExit = $r.Code
        $reason = Get-Failure $r.Text $r.Code
        # Preserve only fixed diagnostic fields, never raw process output or credentials.
        $signals = [ordered]@{
            Exit=$r.Code; Category=$reason
            ConfigPublished=($r.Text -match 'Published stable system config path')
            DownloadMode=($r.Text -match 'Running in download only mode')
            HostStarted=($r.Text -match 'dotnet starting')
            LicenseMessage=($r.Text -match 'license (file )?(downloaded|saved)|downloaded (the )?license')
            ErrorMarker=($r.Text -match '(?im)\[(error|fatal)\]|unhandled exception|failed to download')
        }
        Write-Record (Join-Path $sourceDir 'download-status.json') $signals
        Write-Status ("  Download diagnostics: " + ($signals | ConvertTo-Json -Compress))
        if ($reason -ne 'ok') {
            if ($r.Code -ne 255 -or $reason -ne 'other') {
                throw "Downloader exit $($r.Code) ($reason). Files retained. No automatic retry."
            }
            Write-Status '  Unclassified exit 255. Only complete files and a successful isolated test can qualify this build.'
        }
    } finally {
        Show-Activity 'Closing downloader'
        Stop-Project $prefix
    }
}

function Resolve-BuildLanguages([string[]]$Values) {
    # Translator requires English. Never interpolate unvalidated input into Compose or URLs.
    $codes = @('en')
    foreach ($value in $Values) {
        foreach ($raw in $value.Split(',')) {
            $token = $raw.Trim()
            if ($token -cnotmatch '^[a-zA-Z]{2,3}(?:-[a-zA-Z]{4})?(?:-(?:[a-zA-Z]{2}|[0-9]{3}))?$') {
                throw 'Use comma-separated Translator codes such as zh-Hant,ja,fr.'
            }
            $parts = $token.ToLowerInvariant().Split('-')
            for ($j=1; $j -lt $parts.Length; $j++) {
                $part = $parts[$j]
                if ($part.Length -eq 4) { $parts[$j] = $part.Substring(0,1).ToUpperInvariant() + $part.Substring(1) }
                else { $parts[$j] = $part.ToUpperInvariant() }
            }
            $code = $parts -join '-'
            if ($code -eq 'zh') { throw 'Use zh-Hant for Traditional Chinese or zh-Hans for Simplified Chinese.' }
            if ($code -notin $codes) { $codes += $code }
        }
    }
    if ($codes.Count -lt 2) { throw 'Select at least one language in addition to English.' }
    return $codes
}

function Read-BuildLanguages {
    $options = @('zh-Hant','zh-Hans','ja','ko','fr','de','es','vi','th','id')
    Write-BuildBadge 'LANG' 'Select languages  |  English (en) is always included' DarkCyan
    Write-Host '  1  Traditional Chinese   zh-Hant      6  German       de'
    Write-Host '  2  Simplified Chinese    zh-Hans      7  Spanish      es'
    Write-Host '  3  Japanese              ja           8  Vietnamese   vi'
    Write-Host '  4  Korean                ko           9  Thai         th'
    Write-Host '  5  French                fr          10  Indonesian   id'
    Write-Host '  Enter numbers or Translator codes, e.g. 1,3,4 or zh-Hant,ja,fr.'
    while ($true) {
        $answer = Read-Host '  Languages [Enter = en,zh-Hant]'
        if ($null -eq $answer) { throw 'Language input unavailable. Specify -Languages explicitly.' }
        if (!$answer.Trim()) { return @('en','zh-Hant') }
        try {
            $choices = foreach ($item in $answer -split ',') {
                $key = $item.Trim()
                if ($key -match '^(?:[1-9]|10)$') { $options[[int]$key - 1] } else { $key }
            }
            return Resolve-BuildLanguages $choices
        } catch { Write-BuildBadge 'INPUT' $_.Exception.Message DarkYellow }
    }
}

function Assert-TranslationRoutes($Routes,[string[]]$Codes) {
    # API language codes are different from the internal model directory names.
    $forward = @()
    $reverse = @()
    $all = @()
    foreach ($route in $Routes) {
        $from = $route.sourceLanguage
        $to = $route.targetLanguage
        $category = $route.category
        if (!$from -or !$to -or !$category) { throw 'Incomplete Translator route.' }
        $all += "$($from):$($to):$category"
        if ($category -ne 'generalnn') { continue }
        if ($from -eq 'en') { $forward += $to }
        if ($to -eq 'en') { $reverse += $from }
    }
    foreach ($code in $Codes) {
        if ($code -eq 'en') { continue }
        $aliases = switch ($code) {
            'zh-Hant' { 'zh-CHT','zh-Hant','zh-TW' }
            'zh-Hans' { 'zh-CHS','zh-Hans','zh-CN' }
            'pt'      { 'pt','pt-BR' }
            default   { $code }
        }
        if (!@($aliases | Where-Object { $_ -in $forward -and $_ -in $reverse }).Count) {
            throw "Missing translation routes for en <-> $code."
        }
    }
    if ('zh-Hant' -in $Codes) {
        foreach ($pair in 'zh-CHT-Hant:zh-CHT-Latn','zh-CHT-Latn:zh-CHT-Hant') {
            if ("$($pair):generalnn_translit" -notin $all) { throw 'Missing Traditional Chinese transliteration route.' }
        }
        if ($Codes.Count -eq 2 -and $all.Count -ne 4) { throw 'Expected four en/zh-Hant routes.' }
    }
}

function Get-DownloadYaml {
    return @'
services:
  azure-ai-translator:
    image: __IMAGE__
    pull_policy: never
    restart: "no"
    environment:
      EULA: accept
      apikey: "${TRANSLATOR_KEY:-}"
      billing: "${TRANSLATOR_ENDPOINT_URI:-}"
      Languages: "__LANGUAGES__"
      MODEL_PATH: /usr/local/models
      GENERATEHOTFIXTEMPLATE: "false"
      DOWNLOADLICENSE: "true"
      Mounts:License: /license
      Mounts:Output: /logs
      CATEGORIES: ""
      MODSENVIRONMENT: ""
      MODELS: ""
      TRANSLATORSYSTEMCONFIG: ""
      MODELS_UPDATED: "true"
    volumes:
      - ./azure-ai-translator/models:/usr/local/models
      - ./azure-ai-translator/logs:/logs
      - ./azure-ai-translator/output:/output
      - ./azure-ai-translator/license:/license
'@ -replace '__IMAGE__', $image -replace '__LANGUAGES__', ($buildLanguages -join ',')
}

function Get-RuntimeYaml($Settings, [switch]$TestMode) {
    $nameLine = '    container_name: azure-ai-translator'
    $restart = 'always'
    $network = @'
    ports:
      - "5000:5000"
'@
    if ($TestMode) {
        $nameLine = ''
        $restart = 'no'
        $network = '    network_mode: none'
    }
    return @"
services:
  azure-ai-translator:
$nameLine
    image: $image
    pull_policy: never
    restart: "$restart"
    environment:
      EULA: accept
      MODEL_PATH: /usr/local/models
      GENERATEHOTFIXTEMPLATE: "false"
      DOWNLOADLICENSE: "false"
      Mounts:License: /license
      MODELS: "$($Settings.Models)"
      TRANSLATORSYSTEMCONFIG: "$($Settings.Config)"
      Mounts:Output: /logs
      MODELS_UPDATED: "false"
      HotfixDataFolder: /user/local/customhotfix
      HotfixReloadInterval: "1"
      HotfixReloadEnabled: "false"
    volumes:
      - ./azure-ai-translator/models:/usr/local/models:ro
      - ./azure-ai-translator/logs:/logs
      - ./azure-ai-translator/output:/output
      - ./azure-ai-translator/license:/license:ro
      - ./azure-ai-translator/hotfix:/hotfix
      - ./compose_config/dotnet_translate/TranslateFiles:/user/local/customhotfix
$network
"@
}

function Get-ComposeArgs([string]$Name, [string]$File) {
    return @('compose','-p',$Name,'--project-directory',$payload,'-f',$File)
}

function Stop-Project([string[]]$Prefix) {
    $result = Invoke-Docker ($Prefix + @('down','--timeout','15')) -QuietFailure
    if ($result.Code) {
        throw "Cleanup failed for project $($Prefix[2]). Inspect this project before continuing. A stopped downloader may still contain the API key."
    }
}

function Assert-Plain([string]$Path, [switch]$Folder) {
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($item.PSIsContainer -ne $Folder.IsPresent)) {
        throw "Expected an ordinary file or directory: $Path"
    }
    if (!$Folder -and !$item.Length) { throw "Empty file: $Path" }
}

function Get-SourceModels([string]$Source) {
    $modelBase = 'azure-ai-translator/models'
    $dir = Join-Path $Source $modelBase
    $configDir = Join-Path $dir 'Config'
    foreach ($sub in 'azure-ai-translator','azure-ai-translator/license',$modelBase,"$modelBase/Config") {
        Assert-Plain (Join-Path $Source $sub) -Folder
    }
    $files = [ordered]@{}
    $lic = 'azure-ai-translator/license/license.dat'
    Assert-Plain (Join-Path $Source $lic)
    $files[$lic] = $lic
    # Never dereference a Windows/WSL link or execute the generated environment file.
    # Select the single unambiguous pair of regular UUID files. Rebuild aliases as copies.
    $uuid = '[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}'
    $candidates = @()
    $aliases = @{}
    foreach ($file in Get-ChildItem -LiteralPath $configDir -Force) {
        if ($file.Name -cin @('current','current.env') -and !$file.PSIsContainer) {
            $aliases[$file.Name] = $file
            continue
        }
        Assert-Plain $file.FullName
        if ($file.Name -cnotmatch "^$uuid$" -or $file.Length -gt 1MB) { throw 'Unexpected generated config file.' }
        $content = [IO.File]::ReadAllText($file.FullName, $utf8)
        if ($content -cmatch '(?m)^\s*(?:export\s+)?MODELS\s*=') { $candidates += $file }
        $key = "$modelBase/Config/$($file.Name)"
        $files[$key] = $key
    }
    if ($candidates.Count -ne 1 -or $files.Count -ne 3) { throw 'Missing or ambiguous generated configuration. Cannot recover safely.' }
    $envFile = $candidates[0]
    $lines = @([IO.File]::ReadAllLines($envFile.FullName, $utf8) | Where-Object { $_.Trim() })
    if ($lines.Count -ne 2 -or $lines[0] -cnotmatch '^\s*(?:export\s+)?MODELS\s*=\s*([/a-zA-Z0-9_, \t-]+)\s*$') {
        throw 'Invalid MODELS definition.'
    }
    $paths = @(($Matches[1].Trim() -replace ',\s*$','') -split '\s*,\s*')
    if ($lines[1] -cnotmatch "^\s*(?:export\s+)?TRANSLATORSYSTEMCONFIG\s*=\s*(/usr/local/models/Config/($uuid))\s*$") {
        throw 'Invalid TRANSLATORSYSTEMCONFIG definition.'
    }
    $config = $Matches[1]
    $configName = $Matches[2]
    if ($envFile.Name -ceq $configName -or !$files.Contains("$modelBase/Config/$configName")) { throw 'Referenced JSON config is missing.' }
    $routes = @(Read-Record (Join-Path $configDir $configName))
    Assert-TranslationRoutes $routes $buildLanguages
    $aliasNames = @{'current'=$configName; 'current.env'=$envFile.Name}
    foreach ($alias in $aliasNames.Keys) {
        $target = $aliasNames[$alias]
        $file = $aliases[$alias]
        if ($file -and !($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            if ((Get-Sha $file.FullName) -cne (Get-Sha (Join-Path $configDir $target))) { throw 'Conflicting stable configuration.' }
        }
        $files["$modelBase/Config/$alias"] = "$modelBase/Config/$target"
    }
    $pairs = @()
    $modelInfo = @()
    foreach ($path in $paths) {
        if ($path -cnotmatch '^/usr/local/models/([a-zA-Z0-9][a-zA-Z0-9_-]{1,127})/?$') {
            throw 'Invalid or unsupported model path.'
        }
        $name = $Matches[1]
        $folder = Join-Path $dir $name
        Assert-Plain $folder -Folder
        $manifests = @(Get-ChildItem -LiteralPath $folder -File -Force -Filter '*.manifest.json')
        if ($manifests.Count -ne 1) { throw "Expected one manifest for $name." }
        $manifestName = $manifests[0].Name
        if ($manifestName -cnotmatch '^([a-zA-Z0-9-]+)\.([a-zA-Z0-9-]+)\.([a-zA-Z0-9_-]+)\.manifest\.json$') {
            throw "Invalid manifest name for $name."
        }
        $parts = @($Matches[1],$Matches[2])
        $domain = $Matches[3]
        $pair = $parts -join '_'
        $prefix = [regex]::Escape("$($pair)_$($domain)_")
        if ($name -cnotmatch "^$prefix[0-9]{10}$" -or "$pair/$domain" -in $pairs) {
            throw "Invalid or duplicate model group $name."
        }
        $pairs += "$pair/$domain"
        foreach ($member in @($manifestName,"$name.tgz.encrypted")) {
            Assert-Plain (Join-Path $folder $member)
            $key = "$modelBase/$name/$member"
            $files[$key] = $key
        }
        $manifest = Read-Record (Join-Path $folder $manifestName)
        if ($manifest.SourceLanguage -cne $parts[0] -or $manifest.TargetLanguage -cne $parts[1] -or
            $manifest.Domain -cne $domain -or !@($manifest.FileInfo | Where-Object { $_.SizeInbytes -gt 0 -and $_.Name -like '*.bin' }).Count) {
            throw "Invalid manifest for $name."
        }
        $declared = Get-ReportVersion $manifest.ModelVersion
        if ($declared -eq 'Not reported') { $declared = Get-ReportVersion $manifest.Version }
        $modelInfo += [pscustomobject]@{
            From=$parts[0]; To=$parts[1]; Domain=$domain; Folder=$name
            Code=$name.Substring($name.Length - 10); Version=$declared
            TrainingBinaryVersion=(Get-ReportVersion $manifest.TrainingBinaryVersion)
            TrainingID=(Get-ReportVersion $manifest.TrainingID)
        }
    }
    # Check local model direction pairs without deriving a vendor model name from an API code.
    $toEnglish = @($pairs | Where-Object { $_ -match '^[a-zA-Z0-9-]+_enu/generalnn$' })
    if ($toEnglish.Count -lt ($buildLanguages.Count - 1)) { throw 'Missing English translation model groups.' }
    foreach ($item in $toEnglish) {
        $lang = $item.Split('_')[0]
        if ("enu_$lang/generalnn" -notin $pairs) { throw "No reverse model for $lang." }
    }
    if ('zh-Hant' -in $buildLanguages) {
        foreach ($required in 'cht_enu/generalnn','enu_cht/generalnn','cht_enu/generalnn_translit','enu_cht/generalnn_translit') {
            if ($required -cnotin $pairs) { throw "Missing Traditional Chinese model $required." }
        }
        if ($buildLanguages.Count -eq 2 -and $pairs.Count -ne 4) { throw 'Expected four en/zh-Hant model groups.' }
    }
    return [pscustomobject]@{
        Settings=[pscustomobject]@{Models=($paths -join ','); Config=$config}
        Map=$files
        ModelInfo=$modelInfo
    }
}

function Copy-Verified([string]$From,[string]$To,[string]$Digest) {
    if (!(Test-Path -LiteralPath $To)) {
        # A cancelled copy must not leave partial files in the package inventory.
        $tmp = Join-Path $runDir ([guid]::NewGuid().ToString('N') + '.partial')
        [IO.File]::Copy($From,$tmp,$false)
        if ((Get-Sha $tmp) -cne $Digest) { throw 'Staging copy verification failed.' }
        [IO.File]::Move($tmp,$To)
    } else {
        Assert-Plain $To
        if ((Get-Sha $To) -cne $Digest) { throw "Staged copy differs. Nothing overwritten: $To" }
    }
}

function Assert-SameFiles($Expected,$Actual) {
    if ((@($Expected | Sort-Object) -join "`n") -cne (@($Actual | Sort-Object) -join "`n")) {
        throw 'File inventory or SHA256 mismatch. No files will be refreshed.'
    }
}

function Stage-LocalFiles {
    $plan = Get-SourceModels $sourcePayload
    $files = @()
    foreach ($entry in $plan.Map.GetEnumerator()) {
        $from = Join-Path $sourcePayload $entry.Value
        $to = Join-Path $payload $entry.Key
        New-Folder ([IO.Path]::GetDirectoryName($to))
        $hash = Get-Sha $from
        Copy-Verified $from $to $hash
        $files += "$hash  $($entry.Key)"
    }
    $original = Join-Path $sourceDir 'models.json'
    if (Test-Path -LiteralPath $original) {
        Assert-Plain $original
        $previous = Read-Record $original
        if ($previous.Id -cne $imageId) { throw 'Existing checkpoint image differs.' }
        # Earlier builds may not include the two generated aliases.
        $legacy = @($files | Where-Object { $_ -cnotmatch '/Config/current(?:\.env)?$' -or
            [IO.File]::Exists((Join-Path $sourcePayload $_.Substring(66))) })
        Assert-SameFiles $previous.Files $legacy
    }
    if (Test-Path -LiteralPath $checkpointPath) {
        Assert-Plain $checkpointPath
        $saved = Read-Record $checkpointPath
        if (($saved.Languages -and ($saved.Languages -join ',') -cne ($buildLanguages -join ',')) -or
            $saved.Id -cne $imageId -or $saved.ImageSha256 -cne $imageHash -or
            $saved.Settings.Models -cne $plan.Settings.Models -or $saved.Settings.Config -cne $plan.Settings.Config) {
            throw 'Recovery checkpoint mismatch.'
        }
        Assert-SameFiles $saved.Files $files
        Write-Status '  Local checkpoint matches all input hashes. Rechecking runtime before packaging.'
    }
    Assert-SameFiles $files @(Get-ModelInventory)
    return [pscustomobject]@{ Id=$imageId; ImageSha256=$imageHash; Languages=@($buildLanguages); Settings=$plan.Settings; ModelInfo=$plan.ModelInfo; Files=@($files | Sort-Object) }
}

function Get-Inventory([string]$Directory, [string[]]$Members) {
    foreach ($member in $Members) {
        $path = Join-Path $Directory $member
        $items = @(Get-Item -LiteralPath $path -Force)
        if ($items[0].PSIsContainer) { $items += @(Get-ChildItem -LiteralPath $path -Recurse -Force) }
        foreach ($item in $items) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in package.' }
            if (!$item.PSIsContainer) {
                $relative = $item.FullName.Substring($Directory.Length + 1).Replace('\','/')
                "$(Get-Sha $item.FullName)  $relative"
            }
        }
    }
}

function Get-ModelInventory {
    return @(Get-Inventory $payload @('azure-ai-translator/models','azure-ai-translator/license') | Sort-Object)
}

function Invoke-Probe([string]$Path,[string]$Sample) {
    # The image ships bash/coreutils but no curl. HTTP/1.0 + close avoids chunk framing.
    # stdin is constant. Pass all variable input as argv, never interpolate shell code.
    $probe = @'
set -eu
export LC_ALL=C
exec 3<>/dev/tcp/127.0.0.1/5000
if [ "$2" = "-" ]; then
  printf 'GET %s HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n' "$1" >&3
else
  data=$(printf '%s' "$2" | base64 -d)
  printf 'POST %s HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %s\r\n\r\n%s' "$1" "${#data}" "$data" >&3
fi
cat <&3
'@
    $arg = '-'
    if ($Sample) {
        $json = ConvertTo-Json -InputObject @(@{Text=$Sample}) -Compress
        $arg = [Convert]::ToBase64String($utf8.GetBytes($json))
    }
    $r = Invoke-Docker @('exec','-i',$cid,'timeout','60','bash','-s','--',$Path,$arg) -QuietFailure -InputText $probe
    $parts = $r.Out -split '\r?\n\r?\n',2
    if ($r.Code -or $parts.Count -ne 2 -or $parts[0] -notmatch '^HTTP/1\.[01] 200\b') {
        throw "Isolated request failed: $Path"
    }
    return ($parts[1] | ConvertFrom-Json)
}

function Test-Translation([string]$From,[string]$To,[string]$Sample) {
    $result = @(Invoke-Probe "/translate?api-version=3.0&from=$From&to=$To" $Sample)
    $translated = @($result[0].translations | Where-Object {
        $_.to -eq $To -and ![string]::IsNullOrWhiteSpace($_.text) -and $_.text.Trim() -ne $Sample
    })
    if (!$translated.Count) { throw "Translation failed: $From -> $To." }
    Write-Status "  HTTP 200 translation $From -> $To : $($translated[0].text)"
    return $translated[0].text
}

function Test-Transliteration([string]$From,[string]$To,[string]$Sample) {
    $result = @(Invoke-Probe "/transliterate?api-version=3.0&language=zh-Hant&fromScript=$From&toScript=$To" $Sample)
    if ($result[0].script -ne $To -or [string]::IsNullOrWhiteSpace($result[0].text) -or $result[0].text.Trim() -eq $Sample) {
        throw "Transliteration failed: $From -> $To."
    }
    Write-Status "  HTTP 200 transliteration $From -> $To : $($result[0].text)"
}

function Test-Offline($Settings) {
    $unique = [guid]::NewGuid().ToString('N').Substring(0,10)
    $testYaml = Join-Path $runDir "test-$unique.yaml"
    $yaml = Get-RuntimeYaml $Settings
    if ([IO.File]::Exists($runtimeYaml)) {
        # Git checkouts can use either CRLF or LF. Preserve the original bytes on disk.
        $existingYaml = [IO.File]::ReadAllText($runtimeYaml,$utf8)
        if ($existingYaml.Replace("`r`n","`n") -cne $yaml.Replace("`r`n","`n")) {
            throw 'Runtime YAML differs. Existing file retained.'
        }
    } else { [IO.File]::WriteAllText($runtimeYaml,$yaml,$utf8) }
    [IO.File]::WriteAllText($testYaml,(Get-RuntimeYaml $Settings -TestMode),$utf8)
    $prefix = Get-ComposeArgs "$project-$unique" $testYaml
    $runtimePrefix = Get-ComposeArgs "$project-check" $runtimeYaml
    $null = Invoke-Docker ($runtimePrefix + @('config','--quiet'))
    if ((Get-ImageId $image) -cne $imageId) { throw 'Image changed during build.' }
    try {
        $null = Invoke-Docker ($prefix + @('up','-d','--pull','never','--no-build'))
        $cid = (Invoke-Docker ($prefix + @('ps','-aq',$service))).Out
        if ($cid -cnotmatch '^[0-9a-f]{12,64}$') { throw 'Expected one isolated test container.' }
        $identity = (Invoke-Docker @('inspect','--format','{{.Image}} {{.HostConfig.NetworkMode}}',$cid)).Out
        if ($identity -cne "$imageId none") { throw 'Test requires the pinned image and network_mode none.' }
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            Show-Activity 'Waiting for /ready'
            $state = (Invoke-Docker @('inspect','--format','{{.State.Status}} {{.State.ExitCode}}',$cid)).Out
            if ($state -ne 'running 0') { throw "Test container stopped ($state)." }
            try {
                if ((Invoke-Probe '/ready' '').ready -eq 'ready') { break }
            } catch { }
            if ($wait.Elapsed.TotalSeconds -ge $ReadyTimeoutSeconds) { throw 'Isolated readiness timed out.' }
            Start-Sleep -Seconds 3
        }
        Write-Status '  HTTP 200 /ready. Pinned image, no external network, model and license mounts read-only.'
        $logs = (Invoke-Docker @('logs',$cid) -QuietFailure).Text
        if ($logs -match 'Valid license file found') { Write-Status '  Valid license file found.' }
        Show-LicenseInfo $logs
        Show-Activity 'Testing translation and transliteration'
        if ($logs -match 'Starting model download') { throw 'Unexpected attempt to start a download.' }
        $ui.Checks = 1
        foreach ($code in $buildLanguages) {
            if ($code -eq 'en') { continue }
            Show-Activity "Testing en <-> $code"
            $sample = Test-Translation 'en' $code 'Good morning, how are you today?'
            $null = Test-Translation $code 'en' $sample
            $ui.Checks += 2
        }
        if ('zh-Hant' -in $buildLanguages) {
            Show-Activity 'Testing Traditional Chinese transliteration'
            Test-Transliteration 'Hant' 'Latn' ('"\u65e9\u5b89"' | ConvertFrom-Json)
            Test-Transliteration 'Latn' 'Hant' ('"Z\u01ceo \u0101n"' | ConvertFrom-Json)
            $ui.Checks += 2
        }
    } finally {
        Show-Activity 'Stopping isolated container'
        Stop-Project $prefix
    }
}

function Lock-PackageFiles([string]$Package, [string]$Checksum) {
    # Allow readers, but prevent replacement between final verification and cleanup.
    Assert-Plain $Package
    Assert-Plain $Checksum
    $published.Package = [IO.File]::OpenRead($Package)
    $published.Checksum = [IO.File]::OpenRead($Checksum)
}

function Test-PackageContents([string]$Archive, [string[]]$Expected) {
    $verify = Join-Path $runDir ('verify-' + [guid]::NewGuid().ToString('N'))
    New-Folder $verify
    Show-Activity 'Extracting and comparing SHA-256'
    Write-Status '  Checking full extraction and comparing SHA256 for every file.'
    Invoke-Tar @('-xzf',$Archive,'-C',$verify)
    Assert-SameFiles $Expected @(Get-Inventory $verify @('.'))
    Assert-Plain (Join-Path $verify 'compose_config/dotnet_translate/TranslateFiles') -Folder
}

function Publish-Package($Checkpoint) {
    $members = @("archive/$tarName","archive/$yamlName",'azure-ai-translator/models','azure-ai-translator/license','compose_config/dotnet_translate/TranslateFiles')
    $expected = @($Checkpoint.Files) + @("$imageHash  archive/$tarName", "$(Get-Sha $runtimeYaml)  archive/$yamlName")
    $packageName = "package-azure-ai-translator-container-$buildId.tar.gz"
    $destination = Join-Path $archiveDir $packageName
    $sum = Join-Path $archiveDir 'SHA256SUMS.txt'
    $specificSum = Join-Path $archiveDir "SHA256SUMS-$buildId.txt"
    if (Test-Path -LiteralPath $specificSum) {
        $sum = $specificSum
    } elseif (Test-Path -LiteralPath $sum) {
        Assert-Plain $sum
        if ([IO.File]::ReadAllText($sum) -notmatch ('^[a-f0-9]{64}  ' + [regex]::Escape($packageName) + '\r?\n?$')) {
            $sum = $specificSum
        }
    }
    $ui.Archive = $destination
    $ui.Sum = $sum
    if (Test-Path -LiteralPath $destination) {
        Show-Activity 'Verifying existing package'
        Lock-PackageFiles $destination $sum
        $digest = Get-Sha $destination
        if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName") { throw 'Existing package checksum mismatch.' }
        # A matching sidecar alone cannot prove that this package contains the
        # same image, models and license as the workspace we are about to remove.
        Assert-Free ((Get-TreeBytes $payload) + 256MB)
        Test-PackageContents $destination $expected
        $ui.Digest = $digest
        Write-Status "  Existing archive verified against $sum. No overwrite."
        return
    }
    if (Test-Path -LiteralPath $sum) { throw "Checksum file already exists: $sum" }
    $serial = [guid]::NewGuid().ToString('N')
    $tempFile = Join-Path $runDir "package-$serial.partial"
    Assert-Free ([long](2.05 * (Get-TreeBytes $payload)) + 256MB)
    Assert-SameFiles $expected @(Get-Inventory $payload $members)
    Show-Activity 'Compressing archive'
    Invoke-Tar (@('-czf',$tempFile,'--options','gzip:compression-level=1','-C',$payload) + $members)
    Test-PackageContents $tempFile $expected
    $digest = Get-Sha $tempFile
    $tempSum = Join-Path $runDir "checksums-$serial.tmp"
    [IO.File]::WriteAllText($tempSum, "$digest  $packageName" + [char]10, $utf8)
    [IO.File]::Move($tempFile,$destination)
    try { [IO.File]::Move($tempSum,$sum) } catch {
        [IO.File]::Move($destination,$tempFile)
        throw
    }
    Lock-PackageFiles $destination $sum
    if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName" -or (Get-Sha $destination) -cne $digest) {
        throw 'Published archive or checksum verification failed. Docker image retained.'
    }
    $ui.Digest = $digest
    Write-Status "  Package: $destination"
    Write-Status "  SHA256:  $digest"
    Write-Status "  Checksum file: $sum"
}

function Format-ReportDate([string]$Value) {
    if (!$Value) { return 'Not reported' }
    if ($Value.Length -eq 19) { return "$Value (time zone not reported)" }
    return $Value
}

function New-PackageReportText($Checkpoint, $ImageInfo) {
    $source = 'Not reported'
    if ($meta.SourceTag -is [string] -and $meta.SourceTag -cmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}\z') {
        $source = "$($repository):$($meta.SourceTag)"
    }
    $lines = @(
        'Azure AI Translator | Offline package'
        '====================================='
        "Build ID           $buildId"
        "Initial builder    v$($meta.Version)"
        "Report generator   v$version"
        "Languages          $($buildLanguages -join ', ')"
        "Package            $([IO.Path]::GetFileName($ui.Archive))"
        "Package SHA-256    $($ui.Digest)"
        ''
        '[License]'
        "Valid from         $(Format-ReportDate $ui.ValidFrom)"
        "Expires            $(Format-ReportDate $ui.Expiry)"
        "Days remaining     $($ui.LicenseDays.Display)"
        "As of              $($ui.LicenseDays.AsOf)"
        'Offline API test   Passed'
        'License dates come from the container log. Days remaining is a calendar-day snapshot.'
        ''
        '[Container image]'
        "Source             $source"
        "Image build        $($ImageInfo.Build)"
        if ($ImageInfo.Version -ne 'Not reported') { "OCI version        $($ImageInfo.Version)" }
        "Platform           $($ImageInfo.Platform)"
        "Offline tag        $image"
        "Image ID           $imageId"
        "Image TAR SHA-256  $imageHash"
        ''
        "[Models] $($Checkpoint.ModelInfo.Count)"
        foreach ($model in $Checkpoint.ModelInfo) {
            ''
            "$($model.From) -> $($model.To)  |  $($model.Domain)"
            "  Model folder       $($model.Folder)"
            "  Version code       $($model.Code)"
            if ($model.Version -ne 'Not reported') { "  Manifest version   $($model.Version)" }
            "  Training binary    $($model.TrainingBinaryVersion)"
            "  Training ID        $($model.TrainingID)"
        }
    )
    # Keep repeated reports stable within the same calendar day.
    return ($lines -join [Environment]::NewLine) + [Environment]::NewLine
}

function Publish-PackageReport($Checkpoint, $ImageInfo) {
    if (!$published.Package.CanRead -or !$published.Checksum.CanRead -or $ui.Digest -cnotmatch '^[0-9a-f]{64}\z') {
        throw 'Report requires a verified package and checksum.'
    }
    $text = New-PackageReportText $Checkpoint $ImageInfo
    $report = Join-Path $archiveDir "package-info-$buildId.txt"
    if (Test-Path -LiteralPath $report) {
        Assert-Plain $report
        $previous = [IO.File]::ReadAllText($report, $utf8)
        # Preserve earlier snapshots across calendar days and v2.0.5 recovery.
        $snapshot = '(?m)^(?:(?:Days remaining|As of) +[^\r\n]*|Report generator +v2\.0\.[56])\r?\n'
        if ($previous -cne $text -and ($previous -creplace $snapshot,'') -ceq ($text -creplace $snapshot,'')) {
            $report = Join-Path $archiveDir "package-info-$buildId-$($ui.LicenseDays.Date).txt"
        }
    }
    if (!(Test-Path -LiteralPath $report)) {
        $temp = Join-Path $runDir ('report-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::WriteAllText($temp, $text, $utf8)
        [IO.File]::Move($temp, $report)
    }
    Assert-Plain $report
    $published.Report = [IO.File]::OpenRead($report)
    if ([IO.File]::ReadAllText($report, $utf8) -cne $text) {
        throw "Package report conflict. Existing file retained: $report"
    }
    $ui.Report = $report
    Write-Status "  Package report: $report"
}

function Assert-CleanupDirectory([string]$Path) {
    # Also reject redirected ancestors above the build root.
    for ($dir = [IO.DirectoryInfo]::new($Path); $null -ne $dir; $dir = $dir.Parent) {
        if (!$dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Missing or linked cleanup directory: $($dir.FullName)"
        }
    }
}

function Get-WorkspaceRemovalPlan([string]$Path, [string[]]$AllowedLinks) {
    # Enumerate one level at a time. Never descend into a junction or symlink.
    Assert-CleanupDirectory $Path
    foreach ($entry in Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($entry.PSIsContainer -or $entry.FullName -cnotin $AllowedLinks) {
                throw "Unexpected link in build workspace: $($entry.FullName)"
            }
        } elseif ($entry.PSIsContainer) {
            Get-WorkspaceRemovalPlan $entry.FullName $AllowedLinks
            continue
        }
        if ($entry.Attributes -band [IO.FileAttributes]::ReadOnly) {
            throw "Read-only workspace file: $($entry.FullName)"
        }
        $entry
    }
    # Children precede their parent. Delete only empty directories.
    Get-Item -LiteralPath $Path -Force -ErrorAction Stop
}

function Open-BuildLock {
    $path = Join-Path $workRoot 'builder.lock'
    try { return [IO.File]::Open($path,'OpenOrCreate','ReadWrite','None') }
    catch [IO.DirectoryNotFoundException] {
        # Another successful build may have removed its empty root between
        # New-Folder and Open. Never retry a sharing violation or a recovery.
        if (!$online) { throw }
        New-Folder $workRoot
        return [IO.File]::Open($path,'OpenOrCreate','ReadWrite','None')
    }
}

function Remove-IdleWorkRoot {
    $expected = [IO.Path]::GetFullPath((Join-Path $root '.translator-v2'))
    $path = Join-Path $expected 'builder.lock'
    if (!$success -or !$lock.CanWrite -or $workRoot -cne $expected -or $lock.Name -ine $path) {
        throw 'Unexpected work directory or lock.'
    }
    # Enumerate all entries, including hidden ones, while still holding the lock.
    Assert-CleanupDirectory $expected
    $entries = [IO.DirectoryInfo]::new($expected).GetFileSystemInfos()
    if ($entries.Length -ne 1 -or $entries[0].FullName -cne $path) { return $false }
    $unsafe = [IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::ReadOnly
    if (($entries[0].Attributes -band $unsafe) -or $lock.Length -ne 0) {
        throw 'Expected an ordinary, empty builder.lock. Work directory retained.'
    }

    # On Windows another builder's exclusive handle blocks deletion. Never
    # retry deletion or recursively remove a directory that became busy.
    $lock.Dispose()
    Assert-CleanupDirectory $expected
    [IO.File]::Delete($path)
    [IO.Directory]::Delete($expected,$false)
    return $true
}

function Remove-VerifiedBuildWorkspace {
    if (!$success -or !$lock.CanWrite -or !$published.Package.CanRead -or !$published.Checksum.CanRead -or !$published.Report.CanRead -or
        $ui.Digest -cnotmatch '^[0-9a-f]{64}\z' -or
        $buildId -cnotmatch '^[0-9]{8}_[0-9]{6}_[a-f0-9]{8}\z') {
        throw 'Workspace cleanup requires a locked, verified build.'
    }
    $base = [IO.Path]::GetFullPath((Join-Path $root '.translator-v2'))
    $original = Join-Path $base $buildId
    $staging = Join-Path $base "local-$buildId"
    $output = [IO.Path]::GetFullPath((Join-Path $root 'archive'))
    $name = "package-azure-ai-translator-container-$buildId.tar.gz"
    if ($workRoot -cne $base -or $sourceDir -cne $original -or $runDir -cne $staging -or
        $published.Package.Name -ine $ui.Archive -or $published.Checksum.Name -ine $ui.Sum -or
        $published.Report.Name -notin @((Join-Path $output "package-info-$buildId.txt"),
            (Join-Path $output "package-info-$buildId-$($ui.LicenseDays.Date).txt")) -or
        $ui.Archive -cne (Join-Path $output $name) -or
        $ui.Sum -cnotin @((Join-Path $output 'SHA256SUMS.txt'), (Join-Path $output "SHA256SUMS-$buildId.txt"))) {
        throw 'Workspace or package path does not match this build.'
    }
    Assert-CleanupDirectory $original
    Assert-CleanupDirectory $output
    $record = Join-Path $original 'build.json'
    Assert-Plain $record
    if ((Read-Record $record).BuildId -cne $buildId) { throw 'Build marker changed before cleanup.' }

    # The downloader creates two Linux file links. Unlink only these names,
    # never follow them, and validate BOTH trees before deleting the first file.
    $configDir = Join-Path $original 'package\azure-ai-translator\models\Config'
    $links = @((Join-Path $configDir 'current'), (Join-Path $configDir 'current.env'))
    $plan = @(Get-WorkspaceRemovalPlan $staging @())
    $plan += @(Get-WorkspaceRemovalPlan $original $links)

    foreach ($entry in $plan) {
        $path = $entry.FullName
        Assert-CleanupDirectory ([IO.Path]::GetDirectoryName($path))
        if ($entry.PSIsContainer) {
            [IO.Directory]::Delete($path, $false)
        } else {
            [IO.File]::Delete($path)
        }
    }
    if ((Test-Path -LiteralPath $staging) -or (Test-Path -LiteralPath $original)) {
        throw 'Workspace directories still exist.'
    }
    return Remove-IdleWorkRoot
}

function Remove-VerifiedBuildImage {
    # Called only after the offline checks and successful package publication/verification.
    if (!$success -or $ui.Digest -cnotmatch '^[0-9a-f]{64}$' -or
        $imageId -cnotmatch '^sha256:[0-9a-f]{64}$' -or
        $image -cne ('translator-offline:' + $imageId.Substring(7,12))) {
        throw 'Image cleanup requires a verified package and pinned image.'
    }

    # Docker can untag a shared image even when it is in use. Check stopped containers too.
    $users = Invoke-Docker @('ps','-a','-q','--filter',"ancestor=$imageId") -QuietFailure
    if ($users.Code) { throw 'Could not check Docker container references. Cleanup skipped.' }
    if ($users.Out) {
        return @{Label='KEEP'; Message="A container still references $image or a descendant."}
    }

    # Remove only our exact tags. Never delete by ID or force deletion. Old checkpoints
    # cannot tell whether the source was supplied by the user, so keep its MCR tag.
    $refs = @($image)
    if ($savedImage.PSObject.Properties['SourcePulled'] -and
        $savedImage.SourcePulled -is [bool] -and $savedImage.SourcePulled -and
        $meta.SourceTag -is [string] -and $meta.SourceTag -cmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}\z') {
        $refs += "$($repository):$($meta.SourceTag)"
    }
    foreach ($ref in $refs) {
        # In particular, :latest may have been updated by a different build.
        $current = Get-ImageId $ref
        if ($current -cne $imageId) {
            if ($ref -ceq $image) { throw 'Build tag changed or unavailable. Cleanup skipped.' }
            Write-Status "  Skipped source tag $ref (absent, changed or unavailable)."
            continue
        }
        $rm = Invoke-Docker @('image','rm','--no-prune',$ref) -QuietFailure
        if ($rm.Code) { throw "Docker could not remove $ref (exit $($rm.Code)). No forced removal." }
        Write-Status "  Removed Docker tag $ref."
    }

    # Do not claim deletion just because a tag disappeared or Docker became unreachable.
    $remaining = Invoke-Docker @('image','ls','--all','--quiet','--no-trunc') -QuietFailure
    if ($remaining.Code) { throw 'Could not verify the final Docker image state.' }
    if ($imageId -cin ($remaining.Out -split '\s+')) {
        return @{Label='KEEP'; Message='Build tag removed. Image remains in Docker under another reference.'}
    }
    return @{Label='CLEAN'; Message="Removed Docker image $image."}
}

try {
    $mode = if ($online) { 'New build' } else { 'Local recovery' }
    Write-Host ''
    Write-BuildBadge 'BUILD' "Translator Offline Package   v$version   |   $mode" DarkBlue
    Write-Host "        $buildId"
    Write-Host ''
    if ($online) {
        if ($PSBoundParameters.ContainsKey('Languages')) {
            $buildLanguages = @(Resolve-BuildLanguages $Languages)
        } elseif (!$Endpoint -or !$TranslatorKey) {
            $buildLanguages = @(Read-BuildLanguages)
        }
    }
    Start-BuildStep 1 'Environment' 'Checking Docker and disk space'
    $root = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BuildRoot))
    if ($root -notmatch '^[a-zA-Z]:\\') { throw 'Use a local Windows drive.' }
    $workRoot = Join-Path $root '.translator-v2'
    $archiveDir = Join-Path $root 'archive'
    $sourceDir = Join-Path $workRoot $buildId
    $sourcePayload = Join-Path $sourceDir 'package'
    $marker = Join-Path $sourceDir 'build.json'
    if (!$online) {
        foreach ($dir in $root,$workRoot,$sourceDir,$sourcePayload) { Assert-Plain $dir -Folder }
    }
    foreach ($dir in $root,$workRoot,$archiveDir) { New-Folder $dir }
    $lock = Open-BuildLock
    $runDir = Join-Path $workRoot "local-$buildId"
    New-Folder $runDir
    if (Get-ChildItem -LiteralPath $runDir -Force -Recurse -Attributes ReparsePoint | Select-Object -First 1) {
        throw 'Unexpected links in local staging area.'
    }
    $logFile = Join-Path $archiveDir "log-local-$buildId.log"
    if (Test-Path -LiteralPath $logFile) { Assert-Plain $logFile }
    $logPath = $logFile
    Write-Status "Translator Offline Package Builder v$version  |  Build $buildId"
    Write-Status 'STEP 1  Environment'
    if ($online) {
        if (Test-Path -LiteralPath $sourceDir) { throw 'New build ID already exists.' }
        foreach ($dir in $sourceDir,$sourcePayload,(Join-Path $sourcePayload 'archive')) { New-Folder $dir }
        Write-Record $marker @{Version=$version; BuildId=$buildId; SourceTag=$ImageTag; Languages=@($buildLanguages)}
    }
    Assert-Plain $marker
    $meta = Read-Record $marker
    if ($meta.Version -notin @('2.0.0','2.0.1-local','2.0.1','2.0.2','2.0.3','2.0.4','2.0.5',$version) -or $meta.BuildId -cne $buildId) { throw 'Incompatible checkpoint.' }
    if ($null -ne $meta.PSObject.Properties['Languages']) {
        $buildLanguages = @(Resolve-BuildLanguages $meta.Languages)
    }
    $languageList = $buildLanguages -join ', '
    Write-Status "  Languages: $languageList"
    Write-BuildBadge 'LANG' $languageList DarkBlue
    Show-Activity 'Checking Docker and disk space'
    $payload = $sourcePayload
    $dockerExe = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
    $tarExe = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
    Assert-Free ($MinFreeGB * 1GB)
    if ((Invoke-Docker @('info','--format','{{.OSType}}')).Out -ne 'linux') { throw 'Linux containers required.' }
    $null = Invoke-Docker @('compose','version')
    if ($online) {
        Clear-ActivityLine
        Assert-Endpoint
    }
    Complete-BuildStep 'Docker, Compose, tar'
    Start-BuildStep 2 'Image & TAR' 'Checking image'
    if ($online) { Save-NewImage }
    Show-Activity 'Checking SHA-256'
    $imageRecord = Join-Path $sourceDir 'image.json'
    Assert-Plain $imageRecord
    $savedImage = Read-Record $imageRecord
    $imageId = $savedImage.Id
    $imageHash = $savedImage.Sha256
    if ($imageId -cnotmatch '^sha256:[0-9a-f]{64}$' -or $imageHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid image checkpoint.' }
    $image = 'translator-offline:' + $imageId.Substring(7,12)
    Assert-Plain (Join-Path $sourcePayload 'archive') -Folder
    $originalTar = Join-Path $sourcePayload "archive/$tarName"
    Assert-Plain $originalTar
    if ((Get-Sha $originalTar) -cne $imageHash) { throw 'Image TAR SHA256 mismatch.' }
    $imageInfo = Test-ImageTar $originalTar $image -ReadBuildInfo
    $existing = Get-ImageId $image
    if (!$existing) {
        Write-Status '  Restoring the pinned image from the local verified TAR.'
        $null = Invoke-Docker @('load','-i',$originalTar)
    }
    if ((Get-ImageId $image) -cne $imageId) { throw 'Local image ID mismatch. No pull allowed.' }
    Write-Status "  Image and TAR verified for $image."
    Complete-BuildStep $image
    Start-BuildStep 3 'Models' 'Preparing files'
    if ($online) {
        Start-NewDownload
        $count = Get-ModelFileCount (Join-Path $sourcePayload 'azure-ai-translator/models')
        if ($ui.DownloadExit -eq 255) {
            Complete-BuildStep "Exit 255, $count files found. Verifying offline." 'CHECK'
        } else { Complete-BuildStep "$count files found" }
    } else {
        Complete-BuildStep 'Using existing files' 'LOCAL'
    }
    $localOnly = $true
    Start-BuildStep 4 'File validation' 'Checking model files, config and license'
    $payload = Join-Path $runDir 'package'
    $runtimeYaml = Join-Path $payload "archive/$yamlName"
    $checkpointPath = Join-Path $runDir 'models.json'
    New-Folder $payload
    foreach ($sub in 'archive','azure-ai-translator/logs','azure-ai-translator/output','azure-ai-translator/hotfix','compose_config/dotnet_translate/TranslateFiles') {
        New-Folder (Join-Path $payload $sub)
    }
    Copy-Verified $originalTar (Join-Path $payload "archive/$tarName") $imageHash
    $checkpoint = Stage-LocalFiles
    Write-Status "  MODELS=$($checkpoint.Settings.Models)"
    Write-Status "  TRANSLATORSYSTEMCONFIG=$($checkpoint.Settings.Config)"
    $modelCount = ($checkpoint.Settings.Models -split ',').Count
    Complete-BuildStep "$modelCount models, config, license"
    Start-BuildStep 5 'Offline service' 'Starting isolated container'
    Test-Offline $checkpoint.Settings
    Assert-SameFiles $checkpoint.Files @(Get-ModelInventory)
    if (![IO.File]::Exists($checkpointPath)) {
        Write-Record $checkpointPath $checkpoint
        Write-Status '  Runtime verified. Local checkpoint committed.'
    }
    Complete-BuildStep "$($ui.Checks) checks passed, container removed"
    Start-BuildStep 6 'Package' 'Checking inputs'
    Publish-Package $checkpoint
    Show-Activity 'Writing package report'
    Publish-PackageReport $checkpoint $imageInfo
    Complete-BuildStep 'SHA-256 and report verified'
    Write-Status 'SUCCESS. Offline tests and package verification passed.'
    $success = $true
    # Cleanup is best effort: a Docker conflict cannot invalidate a verified package.
    try {
        $cleanup = Remove-VerifiedBuildImage
    } catch {
        $cleanup = @{Label='WARN'; Message="Package verified. Image cleanup incomplete: $($_.Exception.Message)"}
    }
    $color = switch ($cleanup.Label) { 'CLEAN' {'DarkGreen'} 'KEEP' {'DarkBlue'} default {'DarkYellow'} }
    Write-BuildBadge $cleanup.Label $cleanup.Message $color
    try { Write-Status "  $($cleanup.Label)  $($cleanup.Message)" } catch { Write-Warning 'Could not log the Docker cleanup result.' }
    # Docker uses the staged package as its working directory. Clean files last,
    # still holding builder.lock and only on the verified success path.
    try {
        $removedRoot = Remove-VerifiedBuildWorkspace
        $state = 'CLEAN'
        $detail = "Removed workspace for $buildId."
        if ($removedRoot) { $detail += ' Removed empty .translator-v2.' }
    } catch {
        $state = 'WARN'
        $detail = "Workspace cleanup incomplete for $buildId. $($_.Exception.Message)"
    }
    Write-BuildBadge $state $detail $(if ($state -eq 'CLEAN') { 'DarkGreen' } else { 'DarkYellow' })
    try { Write-Status "  $state  $detail" } catch { Write-Warning 'Could not log the workspace cleanup result.' }
    Write-Host ''
    Write-BuildBadge 'READY' ("Package verified in " + (Format-Elapsed $ui.BuildTimer.Elapsed)) DarkGreen
    Write-Host "  Package    $($ui.Archive)"
    Write-Host "  Checksums  $($ui.Sum)"
    Write-Host "  Report     $($ui.Report)"
    Write-Host "  SHA-256    $($ui.Digest)"
} catch {
    $message = $_.Exception.Message
    if ($ui.Timer) { Complete-BuildStep 'Stopped' 'FAIL' }
    Write-BuildBadge 'ERROR' $message DarkRed
    if ($logPath) {
        try { [IO.File]::AppendAllText($logPath, "FAILED: $message" + [Environment]::NewLine, $utf8) } catch {}
    }
    Write-Host "No automatic retry. Local-only recovery: -RecoverLocal $buildId with the same -BuildRoot."
} finally {
    if ($published.Report) { $published.Report.Dispose() }
    if ($published.Checksum) { $published.Checksum.Dispose() }
    if ($published.Package) { $published.Package.Dispose() }
    if ($null -ne $lock) { $lock.Dispose() }
    Clear-ActivityLine
    if ($logPath) { Write-Host "  Log        $logPath" }
    Write-Host ''
}
if (!$success) { exit 1 }
