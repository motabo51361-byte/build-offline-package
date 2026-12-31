#requires -Version 5.1
<#
.SYNOPSIS
Build an Azure Translator en/zh-Hant disconnected package on Windows.
.DESCRIPTION
Run from a trusted local directory. A failed build prints its resume ID.
-Resume verifies checkpoints. It does not extend the model download deadline.
.EXAMPLE
.\build-offline-package.ps1
.EXAMPLE
.\build-offline-package.ps1 -Resume 20260508_150000_1a2b3c4d
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = (Get-Location).Path,
    [ValidatePattern('^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$')]
    [string]$ImageTag = 'latest',
    [switch]$UseLocalImage,
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}$')]
    [string]$Resume,
    [switch]$RefreshModels,
    [string]$Endpoint,
    [SecureString]$TranslatorKey,
    [ValidateRange(1,8)][int]$MaxAttempts = 3,
    [ValidateRange(1,900)][int]$RetryDelaySeconds = 60,
    [ValidateRange(1,65536)][int]$MinFreeGB = 10,
    [ValidateRange(65,1440)][int]$DownloadWatchdogMinutes = 90,
    [ValidateRange(30,3600)][int]$ReadyTimeoutSeconds = 300
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$started = Get-Date
$version = '2.0.0'
$service = 'azure-ai-translator'
$repository = 'mcr.microsoft.com/azure-cognitive-services/translator/text-translation'
$tarName = 'oci-azure-translator-text-translation.tar'
$yamlName = 'run-disconnected-container-docker-compose.yaml'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$buildId = $Resume
if (!$buildId) { $buildId = (Get-Date -Format 'yyyyMMdd_HHmmss_') + [guid]::NewGuid().ToString('N').Substring(0,8) }
$project = 'tr' + $buildId.ToLowerInvariant()
$logPath = $null
$lock = $null
$success = $false
$canResume = $false

function Write-Status([string]$Message) {
    $line = ('[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message)
    Write-Host $line
    if ($logPath) { [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, $utf8) }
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
    $temp = "$Path.tmp"
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Data -Depth 6), $utf8)
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, "$Path.previous") }
    else { [IO.File]::Move($temp, $Path) }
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
    param([string[]]$Arguments, [switch]$Download, [switch]$QuietFailure)
    $pi = New-Object Diagnostics.ProcessStartInfo
    $pi.FileName = $dockerExe
    $pi.WorkingDirectory = $payload
    $pi.UseShellExecute = $false
    $pi.CreateNoWindow = $true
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
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $next = 30
        while (!$proc.WaitForExit(500)) {
            # Bound a stuck Compose client. This cannot change the service's model deadline.
            if ($Download -and $clock.Elapsed.TotalMinutes -ge $DownloadWatchdogMinutes) {
                return [pscustomobject]@{ Code=124; Out=''; Text='Download watchdog timed out' }
            }
            if ($Download -and $clock.Elapsed.TotalSeconds -ge $next) {
                Write-Status ('  Attempt {0}: {1:N1} MiB on disk, {2:N0} s elapsed.' -f $attempt, ((Get-TreeBytes $modelsDir)/1MB), $clock.Elapsed.TotalSeconds)
                $next += 30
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
    if ($delay -gt 3600) { throw "Retry interval $delay s exceeds one hour. Resume after that interval." }
    Write-Status "  Temporary failure. Retry in $delay s."
    Start-Sleep -Seconds $delay
    return $true
}

function Assert-Endpoint {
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
    $source = "$repository`:$Tag"
    if (!$UseLocalImage) {
        for ($i=1; $i -le $MaxAttempts; $i++) {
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

function Test-ImageTar([string]$Path, [string]$Tag) {
    $entries = @(Invoke-Tar @('-tf',$Path))
    if ($entries -notcontains 'manifest.json') { throw 'Missing Docker image manifest.' }
    $manifest = ((Invoke-Tar @('-xOf',$Path,'manifest.json')) -join '') | ConvertFrom-Json
    $tags = @($manifest | ForEach-Object { $_.RepoTags })
    if ($tags -notcontains $Tag -and $tags -notcontains "docker.io/library/$Tag") {
        throw "Docker archive does not contain $Tag."
    }
}

function Set-BuildImage {
    $record = Join-Path $runDir 'image.json'
    if (Test-Path -LiteralPath $record) {
        $saved = Read-Record $record
        if ($saved.Id -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Invalid image checkpoint.' }
        $id = $saved.Id
    } else {
        $id = Get-SourceImage $sourceTag
        $saved = [pscustomobject]@{Id=$id; Sha256=''}
        Write-Record $record $saved
    }
    $script:image = 'translator-offline:' + $id.Substring(7,12)
    $cached = $saved.Sha256 -and [IO.File]::Exists($imageTar) -and (Get-Sha $imageTar) -ceq $saved.Sha256
    $existing = Get-ImageId $image
    if ($existing -and $existing -ne $id) { throw "Local tag conflict: $image" }
    if (!$existing) {
        if ($cached) {
            Write-Status '  Restoring the pinned image from the verified TAR.'
            $null = Invoke-Docker @('load','-i',$imageTar)
        } else {
            if (!(Get-ImageId $id) -and (Get-SourceImage $sourceTag) -ne $id) {
                throw 'The original image is unavailable. Start a new build to use a different image.'
            }
            $null = Invoke-Docker @('tag',$id,$image)
        }
    }
    if ((Get-ImageId $image) -ne $id) { throw 'Image ID mismatch.' }
    Write-Status "STEP 2  Verify Docker archive for $image"
    if (!$cached) {
        $partial = "$imageTar.partial"
        if ([IO.File]::Exists($partial)) { Remove-Item -LiteralPath $partial -Force }
        $null = Invoke-Docker @('save','-o',$partial,$image)
        Test-ImageTar $partial $image
        $saved.Sha256 = Get-Sha $partial
        Move-Item -LiteralPath $partial -Destination $imageTar -Force
        Write-Record $record $saved
    } else {
        Test-ImageTar $imageTar $image
        Write-Status '  Image TAR checksum verified. Skipping docker save.'
    }
    $script:imageHash = $saved.Sha256
    $script:imageId = $id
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
      Languages: zh-Hant,en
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
'@ -replace '__IMAGE__', $image
}

function Get-RuntimeYaml($Settings, [switch]$TestMode) {
    $nameLine = '    container_name: azure-ai-translator'
    $restart = 'always'
    $binding = '5000:5000'
    if ($TestMode) {
        $nameLine = ''
        $restart = 'no'
        $binding = '127.0.0.1::5000'
    }
    return @"
networks:
  adi-network:
    driver: bridge
services:
  azure-ai-translator:
$nameLine
    image: $image
    pull_policy: never
    restart: "$restart"
    environment:
      EULA: accept
      Languages: zh-Hant,en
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
      HotfixReloadEnabled: "true"
    volumes:
      - ./azure-ai-translator/models:/usr/local/models
      - ./azure-ai-translator/logs:/logs
      - ./azure-ai-translator/output:/output
      - ./azure-ai-translator/license:/license
      - ./azure-ai-translator/hotfix:/hotfix
      - ./compose_config/dotnet_translate/TranslateFiles:/user/local/customhotfix
    ports:
      - "$binding"
    networks:
      - adi-network
"@
}

function Get-ComposeArgs([string]$Name, [string]$File) {
    return @('compose','-p',$Name,'--project-directory',$payload,'-f',$File)
}

function Stop-Project([string[]]$Prefix) {
    $result = Invoke-Docker ($Prefix + @('down','--timeout','15')) -QuietFailure
    if ($result.Code) {
        throw "Cleanup failed for project $($Prefix[2]). Check Docker, remove the build containers and resume. A stopped downloader may still contain the API key."
    }
}

function Read-Settings([string]$Text) {
    # Accept a docker run line, or two separate -e lines with quoted values and comma spacing.
    $clean = $Text -replace '\x1b\[[0-9;]*[a-zA-Z]', ''
    $token = '/?usr/local/models/[a-zA-Z0-9_./+-]+'
    $m = [regex]::Matches($clean, "(?im)\bMODELS\s*=\s*['`"]?($token(?:\s*,\s*$token)*)(?=['`"\s]|$)")
    $c = [regex]::Matches($clean, "(?im)\bTRANSLATORSYSTEMCONFIG\s*=\s*['`"]?($token)(?=['`"\s]|$)")
    if (!$m.Count -or !$c.Count) { throw 'No usable MODELS / TRANSLATORSYSTEMCONFIG in the current download output.' }
    $list = @($m[$m.Count-1].Groups[1].Value -split '\s*,\s*' | ForEach-Object { '/' + $_.TrimStart('/') })
    return [pscustomobject]@{
        Models=($list -join ',')
        Config=('/' + $c[$c.Count-1].Groups[1].Value.TrimStart('/'))
    }
}

function Assert-ModelFiles($Settings) {
    if (!$Settings.Models -or !$Settings.Config) { throw 'Missing model settings.' }
    foreach ($item in @(($Settings.Models -split ',') + @($Settings.Config))) {
        if ($item -cnotmatch '^/usr/local/models/[a-zA-Z0-9_./+-]+$' -or $item -match '/\.{1,2}(/|$)|//') {
            throw 'Unexpected model path. Refusing to publish.'
        }
        $local = Join-Path $modelsDir $item.Substring('/usr/local/models/'.Length).TrimEnd('/')
        if ($item -ne $Settings.Config -and ![IO.Directory]::Exists($local)) {
            throw "Missing model directory $item."
        }
        if (![IO.File]::Exists($local) -and ![IO.Directory]::Exists($local)) { throw "Missing configuration $item." }
        $entry = Get-Item -LiteralPath $local -Force
        if (!$entry.PSIsContainer -and !$entry.Length) { throw "Empty configuration $item." }
        if ($entry.PSIsContainer -and !(Get-ChildItem -LiteralPath $local -File -Recurse -Force | Where-Object { $_.Length -gt 0 } | Select-Object -First 1)) {
            throw "Empty model or configuration $item."
        }
    }
    if (!(Get-ChildItem -LiteralPath $licenseDir -File -Recurse -Force | Where-Object { $_.Length -gt 0 } | Select-Object -First 1)) {
        throw 'The downloaded license is missing or empty.'
    }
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

function Get-Models {
    $record = Join-Path $runDir 'models.json'
    $prefix = Get-ComposeArgs "$project-dl" $downloadYaml
    [IO.File]::WriteAllText($downloadYaml, (Get-DownloadYaml), $utf8)
    if (!$RefreshModels -and [IO.File]::Exists($record)) {
        $saved = Read-Record $record
        if ($saved.Id -ne $imageId) { throw 'Model checkpoint belongs to a different image.' }
        Assert-ModelFiles $saved.Settings
        if ((@(Get-ModelInventory) -join "`n") -cne ($saved.Files -join "`n")) {
            throw 'Model or license content changed. Use -RefreshModels to download again.'
        }
        Write-Status '  Verified model and license hashes. No new download or key needed.'
        return $saved
    }
    if ([IO.File]::Exists($record)) { Remove-Item -LiteralPath $record -Force }
    for ($attempt=1; $attempt -le $MaxAttempts; $attempt++) {
        Assert-Free ($MinFreeGB * 1GB)
        if ([IO.Directory]::Exists($dataDir)) {
            $previous = Join-Path $runDir ('incomplete-' + [guid]::NewGuid().ToString('N').Substring(0,8))
            [IO.Directory]::Move($dataDir, $previous)
            Write-Status "  Previous files isolated in $previous"
        }
        foreach ($folder in @('models','license','logs','output','hotfix')) { New-Folder (Join-Path $dataDir $folder) }
        Write-Status "  Downloading en and zh-Hant, attempt $attempt/$MaxAttempts."
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-Docker ($prefix + @('up','--exit-code-from',$service,'--pull','never','--force-recreate')) -Download -QuietFailure
        } finally {
            Stop-Project $prefix
        }
        $reason = Get-Failure $r.Text $r.Code
        $detail = $reason
        if ($r.Text -match '(?i)context deadline exceeded') { $detail = 'model request timeout (context deadline exceeded)' }
        if ($r.Code -eq 124) { $detail = 'outer download watchdog timed out' }
        Write-Status ('  Attempt {0} finished: {1}, exit {2}, {3:N0} s, {4:N1} MiB.' -f $attempt, $detail, $r.Code, $timer.Elapsed.TotalSeconds, ((Get-TreeBytes $modelsDir)/1MB))
        if ($reason -ne 'ok') {
            if (Wait-Retry $reason $r.Text $attempt) { continue }
            throw "Model download failed ($detail). Check connectivity, authorization and disk space."
        }
        $settings = Read-Settings $r.Text
        $r = $null
        Assert-ModelFiles $settings
        $saved = [pscustomobject]@{ Id=$imageId; Settings=$settings; Files=@(Get-ModelInventory) }
        Write-Record $record $saved
        return $saved
    }
    throw 'Download did not complete.'
}

function Invoke-LocalHttp([string]$Uri, [string]$Body, [int]$TimeoutMs) {
    $req = [Net.HttpWebRequest]::Create($Uri)
    $req.Proxy = $null
    $req.AllowAutoRedirect = $false
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    if ($Body) {
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $bytes = $utf8.GetBytes($Body)
        $req.ContentLength = $bytes.Length
        $stream = $req.GetRequestStream()
        try { $stream.Write($bytes,0,$bytes.Length) } finally { $stream.Dispose() }
    }
    try { $resp = $req.GetResponse() }
    catch [Net.WebException] {
        if ($_.Exception.Response) { $_.Exception.Response.Close() }
        throw
    }
    try {
        if ([int]$resp.StatusCode -ne 200) { throw 'Unexpected local HTTP response.' }
        $reader = [IO.StreamReader]::new($resp.GetResponseStream(),$utf8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $resp.Close() }
}

function Test-Translation([string]$Base, [string]$From, [string]$To, [string]$Sample) {
    $body = ConvertTo-Json -InputObject @(@{Text=$Sample}) -Compress
    $url = "$Base/translate?api-version=3.0&from=$From&to=$To"
    $result = @(Invoke-LocalHttp $url $body 60000 | ConvertFrom-Json)
    $match = @($result[0].translations | Where-Object {
        $_.to -eq $To -and ![string]::IsNullOrWhiteSpace($_.text) -and $_.text.Trim() -ne $Sample
    })
    if (!$match.Count) { throw "Translation check failed: $From -> $To." }
    Write-Status "  Translation passed: $From -> $To."
}

function Test-Offline($Settings) {
    [IO.File]::WriteAllText($runtimeYaml, (Get-RuntimeYaml $Settings), $utf8)
    [IO.File]::WriteAllText($testYaml, (Get-RuntimeYaml $Settings -TestMode), $utf8)
    $prefix = Get-ComposeArgs "$project-test" $testYaml
    $runtimePrefix = Get-ComposeArgs "$project-check" $runtimeYaml
    $null = Invoke-Docker ($runtimePrefix + @('config','--quiet'))
    if ((Get-ImageId $image) -ne $imageId) { throw 'Image changed during build.' }
    try {
        $null = Invoke-Docker ($prefix + @('up','-d','--pull','never','--force-recreate'))
        $binding = (Invoke-Docker ($prefix + @('port',$service,'5000'))).Out
        if ($binding -notmatch '^127\.0\.0\.1:(\d{1,5})$') { throw 'Unexpected test port binding.' }
        $base = "http://127.0.0.1:$($Matches[1])"
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            try { $null = Invoke-LocalHttp "$base/ready" '' 3000; break }
            catch {
                if ($wait.Elapsed.TotalSeconds -ge $ReadyTimeoutSeconds) { throw 'Offline readiness timed out. Check the license, model files and Docker memory allocation.' }
                Start-Sleep -Seconds 3
            }
        }
        Test-Translation $base 'en' 'zh-Hant' 'Good morning, how are you today?'
        $sample = '"\u65e9\u5b89\uff0c\u4eca\u5929\u904e\u5f97\u597d\u55ce\uff1f"' | ConvertFrom-Json
        Test-Translation $base 'zh-Hant' 'en' $sample
    } finally { Stop-Project $prefix }
}

function Publish-Package($Checkpoint) {
    $members = @("archive/$tarName","archive/$yamlName",'azure-ai-translator/models','azure-ai-translator/license','compose_config/dotnet_translate/TranslateFiles')
    $expected = @($Checkpoint.Files) + @("$imageHash  archive/$tarName", "$(Get-Sha $runtimeYaml)  archive/$yamlName")
    $expected = @($expected | Sort-Object)
    $packageName = "package-azure-ai-translator-container-$buildId.tar.gz"
    $destination = Join-Path $archiveDir $packageName
    $tempFile = Join-Path $runDir 'package.partial'
    $verify = Join-Path $runDir 'verify'
    # The temporary archive and verification copy live on the same disk as the payload.
    if ([IO.Directory]::Exists($verify)) { Remove-WorkFolder $verify }
    if ([IO.File]::Exists($tempFile)) { Remove-Item -LiteralPath $tempFile -Force }
    Assert-Free ([long](2.05 * (Get-TreeBytes $payload)) + 256MB)
    New-Folder $verify
    Invoke-Tar (@('-czf',$tempFile,'-C',$payload) + $members)
    Write-Status '  Checking full extraction and comparing SHA256 for every file.'
    Invoke-Tar @('-xzf',$tempFile,'-C',$verify)
    $actual = @(Get-Inventory $verify @('.') | Sort-Object)
    if (($actual -join "`n") -cne ($expected -join "`n") -or
        ![IO.Directory]::Exists((Join-Path $verify $members[-1]))) {
        throw 'Archive contents differ from verified input.'
    }
    $digest = Get-Sha $tempFile
    $sum = Join-Path $archiveDir 'SHA256SUMS.txt'
    $tempSum = Join-Path $runDir 'checksums.tmp'
    [IO.File]::WriteAllText($tempSum, "$digest  $packageName" + [char]10, $utf8)
    if ([IO.File]::Exists($destination)) { throw 'Package name already exists. The existing package was not overwritten.' }
    [IO.File]::Move($tempFile, $destination)
    try {
        if ([IO.File]::Exists($sum)) { [IO.File]::Replace($tempSum,$sum,(Join-Path $runDir 'prior-checksums.txt')) }
        else { [IO.File]::Move($tempSum,$sum) }
    } catch {
        [IO.File]::Move($destination, $tempFile)
        throw
    }
    Write-Status "  Package: $destination"
    Write-Status "  SHA256:  $digest"
}

# Only directories belonging to this exact build may be recursively removed.
function Remove-WorkFolder([string]$Path) {
    $target = [IO.Path]::GetFullPath($Path)
    $allowed = [IO.Path]::GetFullPath((Join-Path $workRoot $buildId))
    if ($target -notin @($allowed,(Join-Path $allowed 'verify')) -or
        ![IO.File]::Exists((Join-Path $allowed 'build.json'))) { throw 'Refusing cleanup outside the build workspace.' }
    if ((Get-Item -Force -LiteralPath $target).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing linked directory.' }
    if (Get-ChildItem -Force -LiteralPath $target -Recurse -Attributes ReparsePoint | Select-Object -First 1) {
        throw 'Linked items found. Automatic cleanup skipped.'
    }
    Remove-Item -LiteralPath $target -Recurse -Force
}

try {
    if ($RefreshModels -and !$Resume) { throw '-RefreshModels requires -Resume <build-id>.' }
    if ($Resume -and $PSBoundParameters.ContainsKey('ImageTag')) { throw 'A resumed build uses the recorded image. Omit -ImageTag.' }
    $root = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BuildRoot))
    if ($root -notmatch '^[a-zA-Z]:\\') { throw 'Use a local Windows drive for -BuildRoot.' }
    New-Folder $root
    $workRoot = Join-Path $root '.translator-v2'
    $archiveDir = Join-Path $root 'archive'
    New-Folder $workRoot
    New-Folder $archiveDir
    $lock = [IO.File]::Open((Join-Path $workRoot 'builder.lock'), 'OpenOrCreate','ReadWrite','None')
    $runDir = Join-Path $workRoot $buildId
    $marker = Join-Path $runDir 'build.json'
    if ($Resume) {
        if (![IO.File]::Exists($marker)) { throw 'Build ID not found in this build root.' }
        $meta = Read-Record $marker
        if ($meta.Version -ne $version -or $meta.BuildId -ne $buildId -or
            $meta.SourceTag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$') { throw 'Incompatible build checkpoint.' }
        $sourceTag = $meta.SourceTag
        New-Folder $runDir
        if (Get-ChildItem -LiteralPath $runDir -Recurse -Force -Attributes ReparsePoint | Select-Object -First 1) {
            throw 'Linked files in build directory. Refusing to resume.'
        }
    } else {
        if (Test-Path -LiteralPath $runDir) { throw 'Build ID already exists.' }
        New-Folder $runDir
        $sourceTag = $ImageTag
        Write-Record $marker @{Version=$version; BuildId=$buildId; SourceTag=$sourceTag}
    }
    $canResume = $true
    $logPath = Join-Path $archiveDir "log-download-models_$buildId.log"
    $payload = Join-Path $runDir 'package'
    $images = Join-Path $payload 'archive'
    $dataDir = Join-Path $payload 'azure-ai-translator'
    $modelsDir = Join-Path $dataDir 'models'
    $licenseDir = Join-Path $dataDir 'license'
    $imageTar = Join-Path $images $tarName
    $runtimeYaml = Join-Path $images $yamlName
    $downloadYaml = Join-Path $runDir 'download.yaml'
    $testYaml = Join-Path $runDir 'test.yaml'
    New-Folder $payload
    New-Folder $images
    New-Folder (Join-Path $payload 'compose_config/dotnet_translate/TranslateFiles')
    Write-Status "Translator Offline Package Builder v$version  |  Build $buildId"
    Write-Status 'STEP 0  Check Docker Engine, Compose, tar and available disk space'
    $dockerExe = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
    $tarExe = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
    $os = (Invoke-Docker @('info','--format','{{.OSType}}')).Out
    if ($os -ne 'linux') { throw 'Switch Docker Desktop to Linux containers.' }
    $null = Invoke-Docker @('compose','version')
    # Recover interrupted Compose projects even if the network or disk checks fail next.
    if ($Resume) {
        if ([IO.File]::Exists($downloadYaml)) { Stop-Project (Get-ComposeArgs "$project-dl" $downloadYaml) }
        if ([IO.File]::Exists($testYaml)) { Stop-Project (Get-ComposeArgs "$project-test" $testYaml) }
    }
    Assert-Free ($MinFreeGB * 1GB)
    Invoke-Tar @('--version') | Out-Null
    if ($RefreshModels -or ![IO.File]::Exists((Join-Path $runDir 'models.json'))) { Assert-Endpoint }
    Write-Status 'STEP 1  Resolve and pin the image'
    Set-BuildImage
    Write-Status 'STEP 3  Download models and license, or reuse a verified checkpoint'
    $checkpoint = Get-Models
    Write-Status 'STEP 4  Verify required files and runtime configuration'
    Assert-ModelFiles $checkpoint.Settings
    Write-Status "  MODELS=$($checkpoint.Settings.Models)"
    Write-Status "  TRANSLATORSYSTEMCONFIG=$($checkpoint.Settings.Config)"
    Write-Status 'STEP 5  Start a local disconnected configuration and test both directions'
    Test-Offline $checkpoint.Settings
    Write-Status 'STEP 6  Build, extract and verify the delivery archive'
    Publish-Package $checkpoint
    $success = $true
} catch {
    $message = $_.Exception.Message
    Write-Host "ERROR: $message" -ForegroundColor Red
    if ($logPath) {
        try { [IO.File]::AppendAllText($logPath, "FAILED: $message" + [Environment]::NewLine, $utf8) } catch {}
    }
    if ($canResume) {
        Write-Host "Workspace retained. Use -Resume $buildId with the same -BuildRoot."
        Write-Host 'Use -RefreshModels with -Resume only if a fresh model download is needed.'
    }
} finally {
    try {
        if ($success) {
            Write-Status 'STEP 7  Remove this build workspace. Keep cached Docker images.'
            Remove-WorkFolder $runDir
        }
    } catch { Write-Warning "Package verified. Cleanup incomplete: $($_.Exception.Message)" }
    finally { if ($null -ne $lock) { $lock.Dispose() } }
    Write-Host ('Elapsed: {0:N0} seconds' -f ((Get-Date) - $started).TotalSeconds)
}
if (!$success) { exit 1 }
Write-Host 'SUCCESS: package and SHA256SUMS.txt are ready.'
