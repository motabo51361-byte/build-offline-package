#requires -Version 5.1
<#
.SYNOPSIS
Build or recover an Azure AI Translator en/zh-Hant offline package on Windows.
.DESCRIPTION
-RecoverLocal reads an existing v2 build and uses a separate local-<id> directory.
-Resume is also local-only. Neither mode uses keys, endpoint checks or pull.
Missing, ambiguous or changed input stops the build. The original workspace is retained.
An online build requires a new ID and explicit -AllowDownload. No automatic model retries.
.EXAMPLE
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -RecoverLocal 20260508_150000_1a2b3c4d
.EXAMPLE
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -AllowDownload
Start a new build that downloads the image, models and license.
#>
[CmdletBinding(DefaultParameterSetName='Local')]
param(
    [string]$BuildRoot = (Get-Location).Path,
    [Parameter(ParameterSetName='Local')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}$')]
    [string]$RecoverLocal,
    [Parameter(ParameterSetName='ResumeLocal')]
    [ValidatePattern('^\d{8}_\d{6}_[a-f0-9]{8}$')]
    [string]$Resume,
    [Parameter(ParameterSetName='New')]
    [switch]$AllowDownload,
    [Parameter(ParameterSetName='New')]
    [ValidatePattern('^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$')]
    [string]$ImageTag = 'latest',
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
$started = Get-Date
$version = '2.0.1'
$service = 'azure-ai-translator'
$repository = 'mcr.microsoft.com/azure-cognitive-services/translator/text-translation'
$tarName = 'oci-azure-translator-text-translation.tar'
$yamlName = 'run-disconnected-container-docker-compose.yaml'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$buildId = $RecoverLocal
if ($Resume) { $buildId = $Resume }
$online = !$buildId -and $AllowDownload.IsPresent
if (!$buildId -and !$online) { throw 'No action taken. Specify -RecoverLocal <build-id>. Downloads are disabled by default.' }
if (!$buildId) { $buildId = (Get-Date -Format 'yyyyMMdd_HHmmss_') + [guid]::NewGuid().ToString('N').Substring(0,8) }
$project = 'tr' + $buildId.ToLowerInvariant()
$logPath = $null
$lock = $null
$success = $false
$localOnly = !$online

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
    if ($localOnly -and ($Download -or $Arguments[0] -notin @('info','image','load','compose','exec','logs','inspect'))) {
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
    if ($delay -gt 3600) { throw "Image retry interval $delay s exceeds one hour. Wait before starting a new download." }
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

function Start-NewDownload {
    # Only explicit new builds reach this function. Never move, refresh or retry existing models.
    if (!$online -or $localOnly) { throw 'Online build not requested.' }
    Assert-Endpoint
    $id = Get-SourceImage $ImageTag
    $image = 'translator-offline:' + $id.Substring(7,12)
    $existing = Get-ImageId $image
    if ($existing -and $existing -cne $id) { throw 'Local tag conflict.' }
    if (!$existing) { $null = Invoke-Docker @('tag',$id,$image) }
    if ((Get-ImageId $image) -cne $id) { throw 'Image ID mismatch.' }
    $imageTar = Join-Path $payload "archive/$tarName"
    $null = Invoke-Docker @('save','-o',"$imageTar.partial",$image)
    Test-ImageTar "$imageTar.partial" $image
    [IO.File]::Move("$imageTar.partial",$imageTar)
    Write-Record (Join-Path $sourceDir 'image.json') @{Id=$id; Sha256=(Get-Sha $imageTar)}
    $modelsDir = Join-Path $payload 'azure-ai-translator/models'
    foreach ($folder in 'models','license','logs','output','hotfix') {
        New-Folder (Join-Path $payload "azure-ai-translator/$folder")
    }
    $downloadYaml = Join-Path $sourceDir 'download.yaml'
    $prefix = Get-ComposeArgs "$project-dl" $downloadYaml
    [IO.File]::WriteAllText($downloadYaml, (Get-DownloadYaml), $utf8)
    $attempt = 1
    Write-Status 'STEP 3  One authorized model and license download.'
    try {
        $r = Invoke-Docker ($prefix + @('up','--exit-code-from',$service,'--pull','never','--no-build')) -Download -QuietFailure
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
    } finally { Stop-Project $prefix }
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
    if ($lines.Count -ne 2 -or $lines[0] -cnotmatch '^\s*(?:export\s+)?MODELS\s*=\s*([/a-z0-9_, \t]+)\s*$') {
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
    $required = @('zh-CHT:en:generalnn','en:zh-CHT:generalnn','zh-CHT-Hant:zh-CHT-Latn:generalnn_translit','zh-CHT-Latn:zh-CHT-Hant:generalnn_translit')
    $actual = @($routes | ForEach-Object { "$($_.sourceLanguage):$($_.targetLanguage):$($_.category)" })
    if ($actual.Count -ne 4 -or (Compare-Object $required $actual -CaseSensitive)) { throw 'Translator routes do not cover both directions and both transliterations.' }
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
    foreach ($path in $paths) {
        if ($path -cnotmatch '^/usr/local/models/((cht_enu|enu_cht)_(generalnn(?:_translit)?)_[0-9]{10})/?$') {
            throw 'Invalid or unsupported model path.'
        }
        $name = $Matches[1]
        $pair = $Matches[2]
        $domain = $Matches[3]
        $pairs += "$pair/$domain"
        $folder = Join-Path $dir $name
        Assert-Plain $folder -Folder
        $parts = $pair.Split('_')
        $manifestName = "$($parts[0]).$($parts[1]).$domain.manifest.json"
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
    }
    if ($pairs.Count -ne 4 -or @($pairs | Sort-Object -Unique).Count -ne 4) { throw 'Need four distinct en/zh-Hant model groups.' }
    return [pscustomobject]@{
        Settings=[pscustomobject]@{Models=($paths -join ','); Config=$config}
        Map=$files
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
        if ($saved.Id -cne $imageId -or $saved.ImageSha256 -cne $imageHash -or
            $saved.Settings.Models -cne $plan.Settings.Models -or $saved.Settings.Config -cne $plan.Settings.Config) {
            throw 'Recovery checkpoint mismatch.'
        }
        Assert-SameFiles $saved.Files $files
        Write-Status '  Local checkpoint matches all input hashes. Rechecking runtime before packaging.'
    }
    Assert-SameFiles $files @(Get-ModelInventory)
    return [pscustomobject]@{ Id=$imageId; ImageSha256=$imageHash; Settings=$plan.Settings; Files=@($files | Sort-Object) }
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
        if ($logs -match 'Starting model download') { throw 'Unexpected attempt to start a download.' }
        Test-Translation 'en' 'zh-Hant' 'Good morning, how are you today?'
        Test-Translation 'zh-Hant' 'en' ('"\u65e9\u5b89\uff0c\u4eca\u5929\u904e\u5f97\u597d\u55ce\uff1f"' | ConvertFrom-Json)
        Test-Transliteration 'Hant' 'Latn' ('"\u65e9\u5b89"' | ConvertFrom-Json)
        Test-Transliteration 'Latn' 'Hant' ('"Z\u01ceo \u0101n"' | ConvertFrom-Json)
    } finally { Stop-Project $prefix }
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
    if (Test-Path -LiteralPath $destination) {
        Assert-Plain $destination
        Assert-Plain $sum
        $digest = Get-Sha $destination
        if ([IO.File]::ReadAllText($sum).Trim() -cne "$digest  $packageName") { throw 'Existing package checksum mismatch.' }
        Write-Status "  Existing archive verified against $sum. No overwrite."
        return
    }
    if (Test-Path -LiteralPath $sum) { throw "Checksum file already exists: $sum" }
    $serial = [guid]::NewGuid().ToString('N')
    $tempFile = Join-Path $runDir "package-$serial.partial"
    $verify = Join-Path $runDir "verify-$serial"
    Assert-Free ([long](2.05 * (Get-TreeBytes $payload)) + 256MB)
    Assert-SameFiles $expected @(Get-Inventory $payload $members)
    New-Folder $verify
    Invoke-Tar (@('-czf',$tempFile,'--options','gzip:compression-level=1','-C',$payload) + $members)
    Write-Status '  Checking full extraction and comparing SHA256 for every file.'
    Invoke-Tar @('-xzf',$tempFile,'-C',$verify)
    Assert-SameFiles $expected @(Get-Inventory $verify @('.'))
    if (![IO.Directory]::Exists((Join-Path $verify $members[-1]))) { throw 'Missing custom hotfix directory.' }
    $digest = Get-Sha $tempFile
    $tempSum = Join-Path $runDir "checksums-$serial.tmp"
    [IO.File]::WriteAllText($tempSum, "$digest  $packageName" + [char]10, $utf8)
    [IO.File]::Move($tempFile,$destination)
    try { [IO.File]::Move($tempSum,$sum) } catch {
        [IO.File]::Move($destination,$tempFile)
        throw
    }
    Write-Status "  Package: $destination"
    Write-Status "  SHA256:  $digest"
    Write-Status "  Checksum file: $sum"
}

try {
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
    $lock = [IO.File]::Open((Join-Path $workRoot 'builder.lock'),'OpenOrCreate','ReadWrite','None')
    $runDir = Join-Path $workRoot "local-$buildId"
    New-Folder $runDir
    if (Get-ChildItem -LiteralPath $runDir -Force -Recurse -Attributes ReparsePoint | Select-Object -First 1) {
        throw 'Unexpected links in local staging area.'
    }
    $logPath = Join-Path $archiveDir "log-local-$buildId.log"
    if (Test-Path -LiteralPath $logPath) { Assert-Plain $logPath }
    Write-Status "Translator Offline Package Builder v$version  |  Build $buildId"
    if ($online) {
        if (Test-Path -LiteralPath $sourceDir) { throw 'New build ID already exists.' }
        foreach ($dir in $sourceDir,$sourcePayload,(Join-Path $sourcePayload 'archive')) { New-Folder $dir }
        Write-Record $marker @{Version=$version; BuildId=$buildId; SourceTag=$ImageTag}
    }
    Assert-Plain $marker
    $meta = Read-Record $marker
    if ($meta.Version -notin @('2.0.0','2.0.1-local',$version) -or $meta.BuildId -cne $buildId) { throw 'Incompatible checkpoint.' }
    $payload = $sourcePayload
    $dockerExe = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
    $tarExe = (Get-Command tar.exe -CommandType Application | Select-Object -First 1).Source
    Assert-Free ($MinFreeGB * 1GB)
    if ((Invoke-Docker @('info','--format','{{.OSType}}')).Out -ne 'linux') { throw 'Linux containers required.' }
    $null = Invoke-Docker @('compose','version')
    if ($online) { Start-NewDownload }
    $localOnly = $true
    Write-Status 'STEP 1-2  Local-only verification. No endpoint, pull, license or model download.'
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
    Test-ImageTar $originalTar $image
    $existing = Get-ImageId $image
    if (!$existing) {
        Write-Status '  Restoring the pinned image from the local verified TAR.'
        $null = Invoke-Docker @('load','-i',$originalTar)
    }
    if ((Get-ImageId $image) -cne $imageId) { throw 'Local image ID mismatch. No pull allowed.' }
    Write-Status "  Image and TAR verified for $image."
    $payload = Join-Path $runDir 'package'
    $runtimeYaml = Join-Path $payload "archive/$yamlName"
    $checkpointPath = Join-Path $runDir 'models.json'
    New-Folder $payload
    foreach ($sub in 'archive','azure-ai-translator/logs','azure-ai-translator/output','azure-ai-translator/hotfix','compose_config/dotnet_translate/TranslateFiles') {
        New-Folder (Join-Path $payload $sub)
    }
    Copy-Verified $originalTar (Join-Path $payload "archive/$tarName") $imageHash
    Write-Status 'STEP 3-4  Verify the local manifests, encrypted models, license and generated config.'
    $checkpoint = Stage-LocalFiles
    Write-Status "  MODELS=$($checkpoint.Settings.Models)"
    Write-Status "  TRANSLATORSYSTEMCONFIG=$($checkpoint.Settings.Config)"
    Write-Status 'STEP 5  Test isolated container with translation and transliteration in both directions.'
    Test-Offline $checkpoint.Settings
    Assert-SameFiles $checkpoint.Files @(Get-ModelInventory)
    if (![IO.File]::Exists($checkpointPath)) {
        Write-Record $checkpointPath $checkpoint
        Write-Status '  Runtime verified. Local checkpoint committed.'
    }
    Write-Status 'STEP 6  Build, extract and verify delivery archive.'
    Publish-Package $checkpoint
    $success = $true
    Write-Status 'SUCCESS. Original download and local verification workspace retained.'
} catch {
    $message = $_.Exception.Message
    Write-Host "ERROR: $message" -ForegroundColor Red
    if ($logPath) {
        try { [IO.File]::AppendAllText($logPath, "FAILED: $message" + [Environment]::NewLine, $utf8) } catch {}
    }
    Write-Host "No automatic retry. Local-only recovery: -RecoverLocal $buildId with the same -BuildRoot."
} finally {
    if ($null -ne $lock) { $lock.Dispose() }
    Write-Host ('Elapsed: {0:N0} seconds' -f ((Get-Date) - $started).TotalSeconds)
}
if (!$success) { exit 1 }
