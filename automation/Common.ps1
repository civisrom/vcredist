Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-Sha256([string] $Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# The API query already pins the full build fingerprint. Only master can
# reuse it across commits. A staged build must follow the exact commit.
function Test-VerifiedArtifact($Artifact, [string] $Commit) {
    if ($Artifact.expired -or !$Artifact.workflow_run) { return $false }
    $run = $Artifact.workflow_run
    $run.head_repository_id -eq $run.repository_id -and
        ($run.head_branch -eq 'master' -or ($run.head_branch -eq 'feature/legacy-windows' -and $run.head_sha -eq $Commit))
}

function Assert-MicrosoftUrl([string] $Url) {
    $uri = [uri] $Url
    if ($uri.Scheme -ne 'https' -or $uri.UserInfo -or
        $uri.Host -notmatch '^(aka\.ms|dotnetcli\.blob\.core\.windows\.net|([a-z0-9-]+\.)*microsoft\.com|([a-z0-9-]+\.)*windowsupdate\.com)$') {
        throw "Not an HTTPS Microsoft source: $Url"
    }
}

function Get-DotNetChannels($Index) {
    $channels = @($Index.'releases-index' | Where-Object {
        $_.'support-phase' -in @('active', 'maintenance', 'eol') -and
        $_.'channel-version' -match '^\d+\.\d+$' -and
        [version] $_.'channel-version' -ge [version] '6.0' -and
        $_.'latest-release' -match '^\d+\.\d+\.\d+$'
    } | Sort-Object { [version] $_.'channel-version' })
    if (-not $channels.Count) { throw 'No stable .NET channels from 6.0 in Microsoft metadata' }
    $channels
}

function Get-PreviousDesktopRelease($Metadata, [version] $Version) {
    $channel = "$($Version.Major).$($Version.Minor)."
    $previous = $Metadata.releases | Where-Object {
        $_.PSObject.Properties['windowsdesktop'] -and $_.windowsdesktop.version -match '^\d+\.\d+\.\d+$' -and
        $_.windowsdesktop.version.StartsWith($channel) -and [version] $_.windowsdesktop.version -lt $Version
    } | Sort-Object { [version] $_.windowsdesktop.version } -Descending | Select-Object -First 1
    if (-not $previous -and $Version.Build -ne 0) { throw "No previous stable Desktop patch for $Version in Microsoft metadata." }
    $previous
}

# A published source must not disappear or return to an older version: the
# monthly build would otherwise publish a silently reduced or rolled back set.
function Assert-NoSourceRegression([object[]] $Previous, [object[]] $Current) {
    foreach ($old in $Previous | Where-Object policy -eq 'microsoft-current') {
        $new = @($Current | Where-Object id -eq $old.id)
        if ($new.Count -ne 1) { throw "Microsoft source disappeared since the published release: $($old.id)" }
        $before = $null; $after = $null
        if (-not [version]::TryParse(("$($old.version)" -replace '[^\d.].*$'), [ref] $before)) { continue }
        if (-not [version]::TryParse(("$($new[0].version)" -replace '[^\d.].*$'), [ref] $after)) { throw "No version for $($old.id); the published release has $before" }
        if ($after -lt $before) { throw "Microsoft returned $($old.id) $after, older than the published $before" }
    }
}

function Get-InstallerVersion([string] $Path) {
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path).FileVersion
    if ($version -notmatch '\d+\.\d+\.\d+(?:\.\d+)?') { throw "No file version: $Path" }
    $Matches[0]
}

# Microsoft can roll back both permanent links or update them at different times.
# Use the last published pair together, including its bytes in the build identity.
function Resolve-Vc14Sources([object[]] $Previous, [object[]] $Current, [string] $Downloads) {
    $pair = @($Current | Where-Object id -like 'vc14-*' | Sort-Object { $_.id })
    $prior = @($Previous | Where-Object id -like 'vc14-*' | Sort-Object { $_.id })
    if ($pair.Count -ne 2 -or $pair[0].id -ne 'vc14-x64' -or $pair[1].id -ne 'vc14-x86') { throw 'Expected VC++ v14 x64 and x86.' }
    $matched = $pair[0].version -eq $pair[1].version
    if (-not $prior.Count) {
        if (-not $matched) { throw "Microsoft serves different VC++ v14 versions for x86 and x64: $($pair.version -join ', ')" }
        return
    }
    if ($prior.Count -ne 2 -or $prior[0].id -ne $pair[0].id -or $prior[1].id -ne $pair[1].id -or
        $prior[0].version -ne $prior[1].version -or $prior[0].version -notmatch '^14\.\d+\.\d+(?:\.\d+)?$') {
        throw 'Invalid published VC++ v14 pair.'
    }
    if ($matched -and [version] $pair[0].version -ge [version] $prior[0].version) { return }

    Write-Host "::warning::Microsoft serves VC++ v14 x86 $($pair[1].version), x64 $($pair[0].version). Restoring published pair $($prior[0].version)."
    foreach ($source in $pair) {
        $old = $prior | Where-Object id -eq $source.id
        if ($old.policy -ne 'microsoft-current' -or $old.sha256 -notmatch '^[a-f0-9]{64}$') { throw "Invalid published source: $($old.id)" }
        $path = Join-Path $Downloads "$($source.id).exe"
        $resolved = Save-Download $old.url $path -Microsoft -Sha256 $old.sha256
        Assert-MicrosoftSignature $path
        $version = Get-InstallerVersion $path
        if ($version -ne $old.version) { throw "Unexpected version for $($old.id): $version instead of $($old.version)" }
        $source.url = $resolved
        $source.sha256 = $old.sha256
        $source.version = $version
        Write-Host "$($source.id): $version, SHA256 $($source.sha256)"
    }
}

# Check every redirect, not only the first and last host. A single network
# failure must not cost a whole month until the next scheduled build.
function Save-Download([string] $Url, [string] $Path, [switch] $Microsoft, [string] $Sha256) {
    $source = $Url
    for ($attempt = 1; ; $attempt++) {
        $Url = $source
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromMinutes(5)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('civisrom-vcredist/1.0')
        try {
            for ($redirect = 0; $redirect -le 10; $redirect++) {
                if ($Microsoft) { Assert-MicrosoftUrl $Url }
                $response = $client.GetAsync($Url).GetAwaiter().GetResult()
                try {
                    $status = [int] $response.StatusCode
                    if ($status -in @(301, 302, 303, 307, 308)) {
                        $Url = [uri]::new([uri] $Url, $response.Headers.Location).AbsoluteUri
                        continue
                    }
                    $null = $response.EnsureSuccessStatusCode()
                    [IO.File]::WriteAllBytes($Path, $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
                    if ($Sha256 -and (Get-Sha256 $Path) -ne $Sha256) { throw "SHA256 mismatch: $Path" }
                    return $Url
                } finally { $response.Dispose() }
            }
            throw "Too many redirects: $Url"
        } catch [System.Net.Http.HttpRequestException], [System.Threading.Tasks.TaskCanceledException], [System.IO.IOException] {
            if ($attempt -ge 3) { throw }
            Write-Host "Download attempt $attempt failed, retrying: $source ($($_.Exception.Message))"
            Start-Sleep -Seconds (15 * $attempt)
        } finally { $client.Dispose(); $handler.Dispose() }
    }
}

function Get-DownloadLink([string] $Html, [string] $FileName) {
    $links = @([regex]::Matches($Html, 'https://download\.microsoft\.com/[^\s"<>]+') |
        ForEach-Object { [Net.WebUtility]::HtmlDecode($_.Value) } |
        Where-Object { [IO.Path]::GetFileName(([uri] $_).AbsolutePath) -ieq $FileName } |
        Sort-Object -Unique)
    if ($links.Count -ne 1) { throw "Expected one Microsoft download for $FileName, found $($links.Count)" }
    $links[0]
}

function Assert-MicrosoftSignature([string] $Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
        throw "Invalid Microsoft Authenticode signature: $Path ($($signature.Status))"
    }
}

# When Microsoft signed the file: the timestamp inside its embedded signature.
# Server dates are unusable: the same release shows months of difference.
function Get-SignatureTime([string] $Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $header = [BitConverter]::ToInt32($bytes, 0x3C)
    $directories = $header + 24 + $(if ([BitConverter]::ToUInt16($bytes, $header + 24) -eq 0x20b) { 112 } else { 96 })
    $offset = [BitConverter]::ToInt32($bytes, $directories + 32)
    $size = [BitConverter]::ToInt32($bytes, $directories + 36)
    if ($offset -le 0 -or $size -le 8) { throw "No embedded signature: $Path" }
    $signature = [byte[]]::new([BitConverter]::ToInt32($bytes, $offset) - 8)
    [Array]::Copy($bytes, $offset + 8, $signature, 0, $signature.Length)
    $cms = [System.Security.Cryptography.Pkcs.SignedCms]::new()
    $cms.Decode($signature)
    $signer = $cms.SignerInfos[0]
    foreach ($attribute in $signer.UnsignedAttributes) {
        if ($attribute.Oid.Value -ne '1.3.6.1.4.1.311.3.3.1') { continue }
        $token = $null; $consumed = 0
        if ([System.Security.Cryptography.Pkcs.Rfc3161TimestampToken]::TryDecode($attribute.Values[0].RawData, [ref] $token, [ref] $consumed)) {
            return $token.TokenInfo.Timestamp.UtcDateTime
        }
    }
    foreach ($counter in $signer.CounterSignerInfos) {
        foreach ($attribute in $counter.SignedAttributes) {
            if ($attribute.Oid.Value -eq '1.2.840.113549.1.9.5') {
                return ([System.Security.Cryptography.Pkcs.Pkcs9SigningTime] $attribute.Values[0]).SigningTime.ToUniversalTime()
            }
        }
    }
    throw "No signature timestamp: $Path"
}

# A permanent link that Microsoft stopped updating keeps passing every check.
function Get-StaleSourceMessage([string] $Id, [string] $Version, [datetime] $Signed, [datetime] $Now, [int] $Days = 183) {
    $age = [int] ($Now - $Signed).TotalDays
    if ($age -gt $Days) {
        "$Id $Version was signed $($Signed.ToString('yyyy-MM-dd')), $age days ago. Check whether Microsoft moved the current release to another link."
    }
}

function Invoke-Checked([string] $File, [string[]] $Arguments) {
    & $File @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$File exited with $LASTEXITCODE" }
}

function Get-MsiProperty([object] $Database, [string] $Name) {
    if ($Name -notmatch '^[A-Za-z]+$') { throw 'Invalid MSI property name' }
    $view = $Database.OpenView("SELECT ``Value`` FROM ``Property`` WHERE ``Property``='$Name'")
    try {
        $null = $view.Execute()
        $record = $view.Fetch()
        if (-not $record) { throw "Missing MSI property: $Name" }
        [string] $record.StringData(1)
    } finally { $null = $view.Close() }
}

function Get-MsiMetadata([string] $Path) {
    $engine = New-Object -ComObject WindowsInstaller.Installer
    $database = $engine.OpenDatabase($Path, 0)
    try {
        $metadata = [ordered]@{
            productCode = Get-MsiProperty $database 'ProductCode'
            upgradeCode = Get-MsiProperty $database 'UpgradeCode'
            version = Get-MsiProperty $database 'ProductVersion'
            name = Get-MsiProperty $database 'ProductName'
        }
        $null = [guid]::Parse($metadata.productCode)
        $null = [guid]::Parse($metadata.upgradeCode)
        $null = [version]::Parse($metadata.version)
        $metadata
    } finally {
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($database)
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($engine)
    }
}

function Reset-MsiPackageCode([string] $Path) {
    $engine = New-Object -ComObject WindowsInstaller.Installer
    $summary = $null
    try {
        $summary = $engine.SummaryInformation($Path, 1)
        $code = [guid]::NewGuid().ToString('B').ToUpperInvariant()
        $null = $summary.GetType().InvokeMember('Property', [Reflection.BindingFlags]::SetProperty, $null, $summary, @(9, $code))
        $null = $summary.Persist()
        $code
    } finally {
        if ($summary) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary) }
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($engine)
    }
}
