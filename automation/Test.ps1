$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Common.ps1"
. "$PSScriptRoot/../installer/Install.ps1"
$checks = 0
function Assert-Equal($Actual, $Expected, [string] $Message) {
    if ($Actual -cne $Expected) { throw "$Message`: expected [$Expected], got [$Actual]" }
    $script:checks++
}
function Assert-Throws([scriptblock] $Action, [string] $Message) {
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    if (-not $threw) { throw "Expected rejection: $Message" }
    $script:checks++
}

$scripts = @('automation', 'installer') | ForEach-Object {
    Get-ChildItem (Join-Path (Split-Path $PSScriptRoot) $_) -Filter '*.ps1' -File -Recurse |
        Where-Object Extension -eq '.ps1'
}
# Windows PowerShell's file filter can also match .ps1xml; scan only our scripts.
foreach ($path in $scripts) {
    if ([IO.File]::ReadAllText($path.FullName) -match '[^\x00-\x7F]') {
        $bytes = [IO.File]::ReadAllBytes($path.FullName)
        Assert-Equal ([BitConverter]::ToString($bytes, 0, 3)) 'EF-BB-BF' "UTF-8 BOM required by Windows PowerShell 5.1: $($path.Name)"
    }
    $tokens = $null; $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($path.FullName, [ref] $tokens, [ref] $errors)
    if ($errors) { throw "$($path.Name): $errors" }
    $checks++
}
foreach ($url in @('https://aka.ms/vc14/vc_redist.x64.exe', 'https://builds.dotnet.microsoft.com/dotnet/file.exe', 'https://dotnetcli.blob.core.windows.net/dotnet/release-metadata/releases-index.json')) {
    Assert-MicrosoftUrl $url
    $checks++
}
foreach ($url in @('http://download.microsoft.com/file.exe', 'https://microsoft.com.attacker.invalid/file.exe', 'https://user:pass@download.microsoft.com/file.exe', 'file:///tmp/file.exe', 'https://unrelated.blob.core.windows.net/file.exe')) {
    Assert-Throws { Assert-MicrosoftUrl $url } $url
}
Assert-Equal (Get-DownloadLink '<a href="https://download.microsoft.com/a/vstor_redist.exe">x</a>' 'vstor_redist.exe') 'https://download.microsoft.com/a/vstor_redist.exe' 'Download Center parsing'
Assert-Throws { Get-DownloadLink '<html>Unavailable</html>' 'vstor_redist.exe' } 'missing Microsoft download'
Assert-Throws { Get-DownloadLink 'https://download.microsoft.com/a/file.exe https://download.microsoft.com/b/file.exe' 'file.exe' } 'ambiguous Microsoft download'

$index = '{"releases-index":[
 {"channel-version":"5.0","latest-release":"5.0.17","support-phase":"eol"},
 {"channel-version":"6.0","latest-release":"6.0.36","support-phase":"eol"},
 {"channel-version":"7.0","latest-release":"7.0.20","support-phase":"eol"},
 {"channel-version":"9.0","latest-release":"9.0.20","support-phase":"maintenance"},
 {"channel-version":"10.0","latest-release":"10.0.12","support-phase":"active"},
 {"channel-version":"11.0","latest-release":"11.0.0-rc.1","support-phase":"go-live"},
 {"channel-version":"12.0","latest-release":"12.0.0","support-phase":"active"}
]}' | ConvertFrom-Json
Assert-Equal ((Get-DotNetChannels $index | ForEach-Object { $_.'channel-version' }) -join ',') '6.0,7.0,9.0,10.0,12.0' 'Keep legacy and discover future stable .NET, exclude preview'
Assert-Throws { Get-DotNetChannels ('{"releases-index":[]}' | ConvertFrom-Json) } 'empty channel metadata'
$futureReleases = '{"releases":[{"windowsdesktop":{"version":"12.0.0"}},{"windowsdesktop":{"version":"12.0.0-rc.1"}},{"windowsdesktop":{"version":"10.0.12"}}]}' | ConvertFrom-Json
Assert-Equal (Get-PreviousDesktopRelease $futureReleases ([version]'12.0.0')) $null 'A first stable branch needs fresh-install tests without a nonexistent previous patch'
Assert-Equal (Get-PreviousDesktopRelease $futureReleases ([version]'12.0.1')).windowsdesktop.version '12.0.0' 'The next patch must upgrade from the first stable release'
Assert-Throws { Get-PreviousDesktopRelease ('{"releases":[]}' | ConvertFrom-Json) ([version]'12.0.1') } 'Missing history for an existing branch must not silently skip upgrade coverage'

$publishedSources = @(
    [pscustomobject]@{ id = 'vc14-x64'; version = '14.51.36247.0'; policy = 'microsoft-current' },
    [pscustomobject]@{ id = 'vstor'; version = '10.0.60917.00'; policy = 'microsoft-current' },
    [pscustomobject]@{ id = 'windowsdesktop-8.0-x64'; version = '8.0.31'; policy = 'microsoft-current' },
    [pscustomobject]@{ id = 'vc2005-x86'; version = '6.00.2900.2180 (xpsp_sp2_rtm.040803-2158)'; policy = 'pinned-legacy-monitor' }
)
function New-CurrentSources([string] $Vc14 = '14.52.1.0', [string] $Desktop = '8.0.32') {
    @(
        [ordered]@{ id = 'vc14-x64'; version = $Vc14; policy = 'microsoft-current' },
        [ordered]@{ id = 'vstor'; version = '10.0.60917.00'; policy = 'microsoft-current' },
        [ordered]@{ id = 'windowsdesktop-8.0-x64'; version = $Desktop; policy = 'microsoft-current' },
        [ordered]@{ id = 'windowsdesktop-11.0-x64'; version = '11.0.0'; policy = 'microsoft-current' }
    )
}
Assert-NoSourceRegression $publishedSources (New-CurrentSources)
$checks++
Assert-NoSourceRegression $publishedSources (New-CurrentSources '14.51.36247.0' '8.0.31')
$checks++
Assert-NoSourceRegression @() (New-CurrentSources)
$checks++
Assert-Throws { Assert-NoSourceRegression $publishedSources (New-CurrentSources '14.50.35719.0') } 'Microsoft serving an older VC++ than the published one stops the build'
Assert-Throws { Assert-NoSourceRegression $publishedSources (New-CurrentSources '14.52.1.0' '8.0.30') } 'An older Desktop Runtime patch stops the build'
Assert-Throws { Assert-NoSourceRegression $publishedSources (New-CurrentSources '' '8.0.32') } 'A current source without a version stops the build'
Assert-Throws { Assert-NoSourceRegression $publishedSources @(New-CurrentSources | Where-Object { $_.id -ne 'windowsdesktop-8.0-x64' }) } 'A published .NET branch must not silently disappear from the set'
Assert-NoSourceRegression $publishedSources @(New-CurrentSources | Where-Object { $_.id -ne 'vc2005-x86' })
$checks++

# Reproduce the December rollback without contacting Microsoft. Keep the doubles
# local so the rest of the suite still uses the real download and signature code.
& {
    $previous = @(foreach ($arch in 'x86', 'x64') {
        [pscustomobject]@{ id = "vc14-$arch"; version = '14.52.37029.0'; policy = 'microsoft-current'
            url = "https://download.visualstudio.microsoft.com/VC_redist.$arch.exe"
            sha256 = $(if ($arch -eq 'x86') { 'a' * 64 } else { 'b' * 64 }) }
    })
    function New-VcPair($X86, $X64) {
        [ordered]@{ id = 'vc14-x86'; version = $X86; url = 'current-x86'; sha256 = 'c' * 64 }
        [ordered]@{ id = 'vc14-x64'; version = $X64; url = 'current-x64'; sha256 = 'd' * 64 }
    }
    $fetched = @{}
    $signed = @{}
    function Save-Download($Url, $Path, [switch] $Microsoft, $Sha256) {
        $source = $previous | Where-Object url -eq $Url
        if (-not $Microsoft -or $Sha256 -ne $source.sha256 -or [IO.Path]::GetFileName($Path) -ne "$($source.id).exe") { throw 'Unpinned or misdirected download' }
        $fetched[$Path] = $Url
        $Url
    }
    function Assert-MicrosoftSignature($Path) { $signed[$Path] = $true }
    function Get-InstallerVersion($Path) { '14.52.37029.0' }
    $pair = @(New-VcPair '14.52.37025.0' '14.52.37025.0')
    Resolve-Vc14Sources $previous $pair $PSScriptRoot
    Assert-NoSourceRegression $previous $pair
    foreach ($item in $previous) {
        $selected = $pair | Where-Object id -eq $item.id
        $path = Join-Path $PSScriptRoot "$($item.id).exe"
        Assert-Equal $fetched[$path] $item.url 'Restore each architecture from its published Microsoft URL'
        Assert-Equal $signed[$path] $true 'Check the restored signature'
        Assert-Equal $selected.sha256 $item.sha256 'Fingerprint uses the restored bytes'
        Assert-Equal $selected.url $item.url 'Manifest records the actual source'
        Assert-Equal $selected.version $item.version 'Manifest records the restored version'
    }
    $mixed = @(New-VcPair '14.52.37030.0' '14.52.37029.0')
    Resolve-Vc14Sources $previous $mixed $PSScriptRoot
    Assert-Equal ($mixed.version -join ',') '14.52.37029.0,14.52.37029.0' 'Avoid a mixed release during a staggered rollout'
    Assert-Throws { Resolve-Vc14Sources @() @(New-VcPair '14.52.37030.0' '14.52.37029.0') $PSScriptRoot } 'No published pair for a split rollout'
    $fetched.Clear()
    foreach ($version in '14.52.37029.0', '14.52.37030.0') {
        $pair = @(New-VcPair $version $version)
        Resolve-Vc14Sources @() $pair $PSScriptRoot
        Resolve-Vc14Sources $previous $pair $PSScriptRoot
        Assert-Equal $pair[0].url 'current-x86' 'Keep matching or newer releases from the permanent links'
    }
    Assert-Equal $fetched.Count 0 'Do not fetch the previous version unnecessarily'
    $pair = @(New-VcPair '14.52.37025.0' '14.52.37025.0')
    Assert-Throws { Resolve-Vc14Sources @($previous[0]) $pair $PSScriptRoot } 'Incomplete fallback pair'
    $previous[0].sha256 = ''
    Assert-Throws { Resolve-Vc14Sources $previous $pair $PSScriptRoot } 'No unpinned fallback'
    $previous[0].sha256 = 'a' * 64
    function Get-InstallerVersion($Path) { '14.52.37025.0' }
    Assert-Throws { Resolve-Vc14Sources $previous $pair $PSScriptRoot } 'Restored file must have the published version'
} 6>$null

$staleNow = [datetime]'2026-10-05'
Assert-Equal (Get-StaleSourceMessage 'vc14-x64' '14.51' $staleNow.AddDays(-270) $staleNow 270) $null 'A release within the allowed age is current'
Assert-Equal ((Get-StaleSourceMessage 'vc14-x64' '14.51.36247.0' $staleNow.AddDays(-271) $staleNow 270) -like 'vc14-x64 14.51.36247.0 was signed 2026-01-07, 271 days ago*') $true 'An unchanged permanent link is reported with its version and age'
Assert-Throws { Get-SignatureTime "$PSScriptRoot/Common.ps1" } 'A file without an embedded signature has no signing time'
if ($PSVersionTable.PSEdition -eq 'Core' -and $IsWindows) {
    $signed = Get-SignatureTime (Get-Process -Id $PID).Path
    Assert-Equal ($signed -gt [datetime]'2020-01-01' -and $signed -lt [DateTime]::UtcNow) $true 'Read the signing time of a real Microsoft executable'
}

Assert-Equal (Get-PackageAction ([version]'14.51.1') $null 'install' $false) 'install' 'missing runtime'
Assert-Equal (Get-PackageAction ([version]'14.51.1') ([version]'14.44.1') 'install' $false) 'install' 'older runtime'
foreach ($mode in @('install', 'update', 'repair')) {
    Assert-Equal (Get-PackageAction ([version]'14.51.1') ([version]'14.52.1') $mode $true) 'skip' "Never downgrade in $mode mode"
}
Assert-Equal (Get-PackageAction ([version]'14.51.1') $null 'update' $false) 'skip' 'update must not add missing runtime'
Assert-Equal (Get-PackageAction ([version]'14.51.1') ([version]'14.51.1') 'install' $true) 'skip' 'repeat installation'
Assert-Equal (Get-PackageAction ([version]'14.51.1') ([version]'14.51.1') 'repair' $true) 'repair' 'repair registered package'
Assert-Equal (Get-PackageAction ([version]'14.51.1') ([version]'14.51.1') 'repair' $false) 'skip' 'do not repair a different product with this MSI'
Assert-Equal (Get-PackageAction ([version]'10.0.40219.473') ([version]'10.0.40219.325') 'install' $true) 'install' 'VC2010 DLL patch update despite identical MSI metadata'
# Every mode against every detected state: absent, incomplete, older, equal, newer.
$lifecycleStates = @($null, [version]'0.0', [version]'8.0.30', [version]'8.0.31', [version]'8.0.32')
$lifecycleExpected = @{
    install = 'install,install,install,skip,skip'
    update = 'skip,install,install,skip,skip'
    repair = 'install,install,install,repair,skip'
}
foreach ($mode in $lifecycleExpected.Keys) {
    $actions = foreach ($state in $lifecycleStates) { Get-PackageAction ([version]'8.0.31') $state $mode $true }
    Assert-Equal ($actions -join ',') $lifecycleExpected[$mode] "Lifecycle decisions in $mode mode"
}
$newerReason = Get-SkipReason ([version]'8.0.31') ([version]'8.0.32') 'install'
$equalReason = Get-SkipReason ([version]'8.0.31') ([version]'8.0.31') 'install'
$absentReason = Get-SkipReason ([version]'8.0.31') $null 'update'
Assert-Equal (@($newerReason, $equalReason, $absentReason | Select-Object -Unique).Count) 3 'Each skip cause has its own explanation'
foreach ($mode in @('update', 'repair')) {
    Assert-Equal (Get-SkipReason ([version]'8.0.31') ([version]'8.0.32') $mode) $newerReason "A newer version is reported as newer in $mode mode"
}
Assert-Equal (Get-SkipReason ([version]'8.0.31') ([version]'8.0.31') 'update') $equalReason 'An equal version in update mode is not reported as absent'
$stateFixture = @(
    [pscustomobject]@{ id = 'a86'; type = 'msi'; family = '2012'; version = '11.0.61135' },
    [pscustomobject]@{ id = 'a64'; type = 'msi'; family = '2012'; version = '11.0.61135' },
    [pscustomobject]@{ id = 'n8'; type = 'windowsdesktop'; channel = '8.0'; version = '8.0.31' }
)
$absentState = (Get-SelectionState $stateFixture @{})['vc2012']
$currentState = (Get-SelectionState $stateFixture @{ a86 = [version]'11.0.61135'; a64 = [version]'11.0.61200' })['vc2012']
$updateState = (Get-SelectionState $stateFixture @{ a86 = [version]'11.0.61135'; a64 = [version]'11.0.61030' })['vc2012']
Assert-Equal (@($absentState, $currentState, $updateState | Select-Object -Unique).Count) 3 'The selection window distinguishes absent, current and outdated components'
Assert-Equal (Get-SelectionState $stateFixture @{ a86 = [version]'11.0.61135' })['vc2012'] $updateState 'A missing architecture of an installed family is an available update'
Assert-Equal (Get-SelectionState $stateFixture @{ n8 = [version]'0.0' })['dotnet-8.0'] $updateState 'An incomplete Desktop Runtime is an available update'
Assert-Equal (Get-SelectionState $stateFixture @{ n8 = [version]'8.0.31' })['vc2012'] $absentState 'Each component reports its own state'
$componentFixture = @('2005', '2008', '2010', '2012', '2013', '2026', 'vbc', 'vstor' | ForEach-Object { [pscustomobject]@{ type = 'msi'; family = $_ } })
$componentFixture += [pscustomobject]@{ type = 'windowsdesktop'; family = 'windowsdesktop'; channel = '10.0' }
$componentIds = @($componentFixture | ForEach-Object { Get-ComponentId $_ })
Assert-Equal ($componentIds -join ',') 'vc2005,vc2008,vc2010,vc2012,vc2013,vc14,vbc,vstor,dotnet-10.0' 'Documented component identifiers'
Assert-Equal (@($componentIds | ForEach-Object { Get-ComponentLabel $_ } | Where-Object { $_ } | Select-Object -Unique).Count) $componentIds.Count 'Every component has its own label in the selection window'
$patchEngine = New-Object psobject
$patchEngine | Add-Member ScriptMethod Patches { param($code) @('known-obsolete-patch', 'unrelated-patch') }
$patchedPackage = [pscustomobject]@{ productCode = 'product'; supersededPatches = @('known-obsolete-patch', 'absent-patch') }
Assert-Equal (@(Get-SupersededMsiPatches $patchEngine $patchedPackage) -join ',') 'known-obsolete-patch' 'Only remove a registered, explicitly superseded patch; preserve all others'
Assert-Equal @(Get-SupersededMsiPatches $patchEngine ([pscustomobject]@{})).Count 0 'Other MSI packages must keep every patch'
$patchedPackage.supersededPatches = @('absent-patch')
Assert-Equal @(Get-SupersededMsiPatches $patchEngine $patchedPackage).Count 0 'Do not attempt to remove an absent patch'
$patchEngine | Add-Member ScriptMethod Patches { param($code) } -Force
Assert-Equal @(Get-SupersededMsiPatches $patchEngine $patchedPackage).Count 0 'An unpatched product has no obsolete patches'
$patchEngine | Add-Member ScriptMethod Patches { param($code) @('known-obsolete-patch', 'unrelated-patch') } -Force
Assert-Equal (@(Get-SupersededMsiPatches $patchEngine ([pscustomobject]@{ productCode = 'product' }) -All) -join ',') 'known-obsolete-patch,unrelated-patch' 'The recovery after an unconfirmed upgrade retires every remaining patch'

# Obsolete Microsoft bundles: only a Visual C++ bundle whose every package was
# replaced by a newer installed product of this set may be removed.
$vcProducts = @{ '{MIN}' = [version]'14.51.36247'; '{ADD}' = [version]'14.51.36247'; '{VC13}' = [version]'12.0.40664' }
$vcProviders = @(
    [pscustomobject]@{ key = 'Minimum,v14'; product = '{min}'; dependents = @('{OLD14}', '{APP}', 'VisualStudio') },
    [pscustomobject]@{ key = 'Additional,v14'; product = '{ADD}'; dependents = @('{OLD14}') },
    [pscustomobject]@{ key = 'VC,redist.x64,amd64,14.44,bundle'; product = '{OLD14}'; dependents = @('{OLD14}') },
    [pscustomobject]@{ key = 'Minimum,v12'; product = '{VC13}'; dependents = @('{SAME13}') },
    [pscustomobject]@{ key = 'Foreign'; product = '{FOREIGN}'; dependents = @('{MIXED}') },
    [pscustomobject]@{ key = 'Minimum,v14'; product = '{MIN}'; dependents = @('{MIXED}') }
)
function New-BundleFixture([string] $Id, [string] $Name, [string] $Version, [string] $Publisher = 'Microsoft Corporation', [string] $CachePath = 'C:\cache\setup.exe') {
    [pscustomobject]@{ id = $Id; name = $Name; publisher = $Publisher; version = $Version; cachePath = $CachePath; providerKey = 'VC,redist.x64,amd64,14.44,bundle' }
}
$vcBundles = @(
    (New-BundleFixture '{OLD14}' 'Microsoft Visual C++ 2015-2022 Redistributable (x64) - 14.44.35211' '14.44.35211.0'),
    (New-BundleFixture '{SAME13}' 'Microsoft Visual C++ 2013 Redistributable (x64) - 12.0.40664' '12.0.40664.0'),
    (New-BundleFixture '{APP}' 'Some Application' '1.0.0.0' 'Some Vendor'),
    (New-BundleFixture '{MIXED}' 'Microsoft Visual C++ 2015-2022 Redistributable (x86) - 14.40.33810' '14.40.33810.0'),
    (New-BundleFixture '{UNUSED}' 'Microsoft Visual C++ 2012 Redistributable (x86) - 11.0.61030' '11.0.61030.0')
)
Assert-Equal ((Select-ObsoleteBundles $vcBundles $vcProviders $vcProducts | ForEach-Object id) -join ',') '{OLD14}' 'Remove only the replaced Visual C++ bundle; keep an equal one, another application, a bundle with a foreign package and one without packages'
$appAsRedist = New-BundleFixture '{APP}' 'Microsoft Visual C++ 2015-2022 Redistributable (x64) - 1.0' '1.0.0.0' 'Some Vendor'
Assert-Equal @(Select-ObsoleteBundles @($appAsRedist) $vcProviders $vcProducts).Count 0 'A bundle of another publisher is never removed'
$appNamed = New-BundleFixture '{APP}' 'Microsoft Visual Studio Tools' '1.0.0.0'
Assert-Equal @(Select-ObsoleteBundles @($appNamed) $vcProviders $vcProducts).Count 0 'Another Microsoft product that depends on the runtime is never removed'
$partial = @{ '{MIN}' = [version]'14.51.36247'; '{ADD}' = [version]'14.44.35211' }
Assert-Equal @(Select-ObsoleteBundles $vcBundles $vcProviders $partial).Count 0 'Keep a bundle while one of its own packages is still installed'
Assert-Equal @(Select-ObsoleteBundles $vcBundles $vcProviders @{ '{MIN}' = [version]'14.51.36247' }).Count 0 'Keep a bundle whose other package was not selected'
Assert-Equal @(Select-ObsoleteBundles @((New-BundleFixture '{OLD14}' $vcBundles[0].name 'unknown')) $vcProviders $vcProducts).Count 0 'A bundle without a readable version is kept'
Assert-Equal @(Select-ObsoleteBundles @() @() @{}).Count 0 'A clean system has nothing to remove'
Assert-Equal ((Get-FullVersion ([version]'12.0.40664')) -eq (Get-FullVersion ([version]'12.0.40664.0'))) $true 'MSI and bundle versions of the same release are equal'

# A repair must rewrite an installed file whose version matches but whose
# contents differ; missing and intact files follow the ordinary rules.
$damageRoot = Join-Path ([IO.Path]::GetTempPath()) ('runtime-damage-test-' + [guid]::NewGuid().ToString('N'))
try {
    $binary = [psobject].Assembly.Location
    foreach ($directory in @('2026/x64/System64', '2026/x86/System', 'system32', 'syswow64')) { $null = New-Item -ItemType Directory (Join-Path $damageRoot $directory) }
    Copy-Item $binary (Join-Path $damageRoot '2026/x64/System64/runtime.dll')
    Copy-Item $binary (Join-Path $damageRoot '2026/x86/System/runtime.dll')
    $damageFiles = @('2026/x64/System64/runtime.dll', '2026/x86/System/runtime.dll', '2026/x64/package.msi' | ForEach-Object {
        [pscustomobject]@{ path = $_; sha256 = (Get-Sha256 $binary) }
    })
    $damageFolders = @{ System64 = (Join-Path $damageRoot 'system32'); System = (Join-Path $damageRoot 'syswow64') }
    $damagePackage = [pscustomobject]@{ path = '2026/x64/package.msi' }
    Assert-Equal (Test-DamagedRuntimeFile $damagePackage $damageFiles $damageRoot $damageFolders) $false 'A missing file is restored by the ordinary repair'
    Copy-Item $binary (Join-Path $damageRoot 'system32/runtime.dll')
    Assert-Equal (Test-DamagedRuntimeFile $damagePackage $damageFiles $damageRoot $damageFolders) $false 'An intact file needs no forced rewrite'
    $bytes = [IO.File]::ReadAllBytes($binary)
    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0xFF
    [IO.File]::WriteAllBytes((Join-Path $damageRoot 'syswow64/runtime.dll'), $bytes)
    Assert-Equal (Test-DamagedRuntimeFile $damagePackage $damageFiles $damageRoot $damageFolders) $false 'Damage of the other architecture does not affect this package'
    Assert-Equal (Test-DamagedRuntimeFile ([pscustomobject]@{ path = '2026/x86/package.msi' }) $damageFiles $damageRoot $damageFolders) $true 'Detect a damaged file of the same version'
    [IO.File]::WriteAllBytes((Join-Path $damageRoot 'system32/runtime.dll'), [byte[]] @(1, 2, 3))
    Assert-Equal (Test-DamagedRuntimeFile $damagePackage $damageFiles $damageRoot $damageFolders) $false 'A file of another version is left to the version rules'
} finally { Remove-Item $damageRoot -Recurse -Force }
Assert-Equal (@('planned-install', 'planned-update', 'skipped' | ForEach-Object { Get-ResultLabel $_ } | Select-Object -Unique).Count) 3 'The check window names each planned action'
$selectionFixture = @(
    [pscustomobject]@{ id = 'vc14-x86'; type = 'msi'; family = '2026' },
    [pscustomobject]@{ id = 'vc14-x64'; type = 'msi'; family = '2026' },
    [pscustomobject]@{ id = 'vc2005-x86'; type = 'msi'; family = '2005' },
    [pscustomobject]@{ id = 'net8'; type = 'windowsdesktop'; channel = '8.0' },
    [pscustomobject]@{ id = 'net12'; type = 'windowsdesktop'; channel = '12.0' }
)
Assert-Equal ((Select-Components $selectionFixture 'vc14, dotnet-8.0' | ForEach-Object id) -join ',') 'vc14-x86,vc14-x64,net8' 'Select only requested families and both architectures'
Assert-Equal ((Select-Components $selectionFixture 'dotnet-12.0' | ForEach-Object id) -join ',') 'net12' 'Select a future stable Desktop branch'
Assert-Equal @(Select-Components $selectionFixture 'VC14,vc14').Count 2 'Duplicate and case-insensitive selection'
Assert-Throws { Select-Components $selectionFixture '' } 'empty component selection'
Assert-Throws { Select-Components $selectionFixture 'vc14,unknown' } 'unknown component selection must fail before any installation'
$temp = [IO.Path]::GetTempPath()
$reportDirectory = Join-Path $temp ('runtime-report-test-' + [guid]::NewGuid().ToString('N'))
try {
    $result = New-InstallationResult ([pscustomobject]@{ id = '2010-x86'; name = 'Visual C++ 2010'; arch = 'x86'; version = '10.0.40219.473' })
    $result.before = '10.0.40219.325'; $result.after = '10.0.40219.473'; $result.status = 'updated'; $result.exitCode = 3010
    $pending = New-InstallationResult ([pscustomobject]@{ id = 'pending'; name = 'Unprocessed package'; arch = 'x64'; version = '1.0' })
    Save-InstallationReport @($result, $pending) $reportDirectory $true 'A later package failed' @('Microsoft Visual C++ 2012 Redistributable (x86) - 11.0.61030')
    $report = Get-Content (Join-Path $reportDirectory 'report.json') -Raw | ConvertFrom-Json
    Assert-Equal $report.success $false 'An incomplete installation must not be reported as successful'
    Assert-Equal $report.rebootRequired $true 'Preserve a reboot request when a later package fails'
    Assert-Equal $report.packages[0].before '10.0.40219.325' 'Preserve original installed version in report'
    Assert-Equal $report.packages[0].after '10.0.40219.473' 'Preserve confirmed resulting version in report'
    Assert-Equal $report.packages[1].status 'not-run' 'Do not claim installation of unprocessed packages'
    Assert-Equal $report.packages[0].exitCode 3010 'Preserve the native installer exit code'
    Assert-Equal ($report.removedBundles -join ',') 'Microsoft Visual C++ 2012 Redistributable (x86) - 11.0.61030' 'Report every removed Microsoft bundle record'
    Assert-Equal ((Get-Content (Join-Path $reportDirectory 'report.txt') -Raw).Contains('11.0.61030')) $true 'Readable report names the removed bundle record'
    Save-InstallationReport @($result) $reportDirectory $false ''
    Assert-Equal @((Get-Content (Join-Path $reportDirectory 'report.json') -Raw | ConvertFrom-Json).removedBundles).Count 0 'An ordinary run removes no bundle records'
    Assert-Equal ((Get-Content (Join-Path $reportDirectory 'report.txt') -Raw).Contains('10.0.40219.473')) $true 'Readable report retains the complete patch version'
    Complete-InstallationResult $result ([version]'10.0.40219.325') ([version]'10.0.40219.325') 'install' 'test.log'
    Assert-Equal $result.status 'pending-reboot' 'A deferred replacement is pending rather than confirmed or failed'
    Assert-Equal $result.after '10.0.40219.325' 'Do not claim the new DLL version before reboot'
    Complete-InstallationResult $result $null ([version]'10.0.40219.325') 'install' 'test.log'
    Assert-Equal $result.after '' 'Do not invent a version when replacement is pending'
    $result.exitCode = 0
    Assert-Throws { Complete-InstallationResult $result ([version]'10.0.40219.325') ([version]'10.0.40219.325') 'install' 'test.log' } 'Without a reboot request, an unconfirmed update is an error'
    Complete-InstallationResult $result ([version]'10.0.40219.473') ([version]'10.0.40219.325') 'install' 'test.log'
    Assert-Equal $result.status 'updated' 'Confirm a completed DLL patch update'
    $result.exitCode = 3010
    Complete-InstallationResult $result ([version]'10.0.40219.473') ([version]'10.0.40219.473') 'repair' 'test.log'
    Assert-Equal $result.status 'repaired' 'A confirmed repair can still request a reboot'
    $fresh = New-InstallationResult ([pscustomobject]@{ id = 'fresh'; name = 'Fresh package'; arch = 'x64'; version = '8.0.31' })
    Assert-Throws { Complete-InstallationResult $fresh $null $null 'install' 'test.log' } 'A package that never started must not be reported as pending a reboot'
    $fresh.exitCode = 0
    Complete-InstallationResult $fresh ([version]'8.0.31') $null 'install' 'test.log'
    Assert-Equal $fresh.status 'installed' 'A previously absent package is installed, not updated'
    Complete-InstallationResult $fresh ([version]'8.0.32') ([version]'0.0') 'install' 'test.log'
    Assert-Equal "$($fresh.status) $($fresh.after)" 'updated 8.0.32' 'Completing an incomplete set is an update and keeps a newer detected version'
} finally { Remove-Item $reportDirectory -Recurse -Force }
Assert-Throws { Get-PayloadPath $temp '../outside.exe' } 'path traversal'
Assert-Throws { Get-PayloadPath $temp ([IO.Path]::GetFullPath($temp)) } 'absolute payload path'
Assert-Equal (Get-PayloadPath $temp 'payload/file.msi') ([IO.Path]::GetFullPath((Join-Path $temp 'payload/file.msi'))) 'safe payload path'
# Automation methods can return DBNull rather than PowerShell's null. These
# return values must not contaminate the single string read from an MSI table.
$record = New-Object psobject
$record | Add-Member ScriptMethod StringData { param($index) '8.0.61186' }
$view = New-Object psobject -Property @{ Record = $record }
$view | Add-Member ScriptMethod Execute { [DBNull]::Value }
$view | Add-Member ScriptMethod Close { [DBNull]::Value }
$view | Add-Member ScriptMethod Fetch { $this.Record }
$database = New-Object psobject -Property @{ View = $view }
$database | Add-Member ScriptMethod OpenView { param($query) $this.View }
Assert-Equal (Get-MsiProperty $database 'ProductVersion') '8.0.61186' 'MSI property must be a scalar string'

$candidate = [pscustomobject]@{ expired = $false; workflow_run = [pscustomobject]@{
    head_branch = 'feature/legacy-windows'; head_sha = 'abc'; repository_id = 1; head_repository_id = 1
} }
Assert-Equal (Test-VerifiedArtifact $candidate 'abc') $true 'Promote the exact tested commit'
Assert-Equal (Test-VerifiedArtifact $candidate 'def') $false 'Do not reuse a different feature commit'
$candidate.workflow_run.head_repository_id = 2
Assert-Equal (Test-VerifiedArtifact $candidate 'abc') $false 'Reject artifacts from forks'
$candidate.workflow_run.head_repository_id = 1
$candidate.workflow_run.head_branch = 'master'
Assert-Equal (Test-VerifiedArtifact $candidate 'def') $true 'Keep verified master builds with the same fingerprint'
$candidate.expired = $true
Assert-Equal (Test-VerifiedArtifact $candidate 'def') $false 'Ignore expired artifacts'

$releaseDirectory = Join-Path $temp ('runtime-release-test-' + [guid]::NewGuid().ToString('N'))
$savedTestRun = $env:VERIFIED_RUN_ID
try {
    $null = New-Item -ItemType Directory $releaseDirectory
    $env:VERIFIED_RUN_ID = '123456'
    $releaseFixture = @{
        fingerprint = ('a' * 64); builtAt = '2026-01-02T03:04:05Z'
        sources = @(@{ id = 'vc14-x64'; version = '14.51.36247.0' })
        packages = @(@{ type = 'windowsdesktop'; arch = 'x64'; version = '8.0.31' })
    }
    $releaseFixture | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $releaseDirectory 'manifest.json') -Encoding UTF8
    $notes = & "$PSScriptRoot/Release.ps1" -Directory $releaseDirectory -Preview
    Assert-Equal $notes.tag 'runtimes-aaaaaaaaaaaa' 'Release identity follows the verified fingerprint'
    Assert-Equal $notes.title 'v2026.01.02-03.04' 'Release name is the UTC build date and time'
    Assert-Equal $notes.body.Contains('14.51.36247.0') $true 'Release lists the actual VC++ version'
    Assert-Equal $notes.body.Contains('8.0.31') $true 'Release lists the actual Desktop version'
    Assert-Equal $notes.body.Contains('/actions/runs/123456)') $true 'Release links to the verified run'
    Assert-Equal $notes.body.Contains('`/ai /gm2`') $true 'Release preserves the silent-install command'
    $releaseFixture.legacy = @{ base = @() }
    $releaseFixture | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $releaseDirectory 'manifest.json') -Encoding UTF8
    Assert-Throws { & "$PSScriptRoot/Release.ps1" -Directory $releaseDirectory -Preview } 'Reject an unqualified universal candidate'
    $releaseFixture.legacy = @{
        base = @(1..15)
        bundles = @(@{ arch = 'x86'; version = '14.44.35211' }, @{ arch = 'x64'; version = '14.44.35211' })
        validated = @{ '7601' = @('vc14','vstor','dotnet-6.0'); '9200' = @('vc14'); '9600' = @('vc14','vstor','dotnet-6.0') }
    }
    $releaseFixture | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $releaseDirectory 'manifest.json') -Encoding UTF8
    $notes = & "$PSScriptRoot/Release.ps1" -Directory $releaseDirectory -Preview
    Assert-Equal $notes.body.Contains('Windows 7 SP1') $true 'Describe the legacy operating systems'
    Assert-Equal $notes.body.Contains('14.44.35211') $true 'Distinguish the legacy VC++ version'
    $releaseFixture.legacy.validated['7601'] = @()
    $releaseFixture | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $releaseDirectory 'manifest.json') -Encoding UTF8
    Assert-Throws { & "$PSScriptRoot/Release.ps1" -Directory $releaseDirectory -Preview } 'Reject the early Windows 7 trial'
    $releaseFixture.Remove('legacy')
    $releaseFixture.fingerprint = 'invalid'
    $releaseFixture | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $releaseDirectory 'manifest.json') -Encoding UTF8
    Assert-Throws { & "$PSScriptRoot/Release.ps1" -Directory $releaseDirectory -Preview } 'Reject an invalid release identity'
} finally {
    $env:VERIFIED_RUN_ID = $savedTestRun
    Remove-Item $releaseDirectory -Recurse -Force
}
$checks += & "$PSScriptRoot/Test-Release.ps1"
if ([Environment]::OSVersion.Platform -eq 'Win32NT') {
    $engine = New-Object -ComObject WindowsInstaller.Installer
    try {
        $absent = [pscustomobject]@{ type = 'msi'; upgradeCode = [guid]::NewGuid().ToString('B'); productCode = [guid]::NewGuid().ToString('B') }
        Assert-Equal (Get-InstalledVersion $engine $absent) $null 'Empty Windows Installer COM collection'
    } finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($engine) }
    $fixture = Join-Path $temp ('runtime-package-code-' + [guid]::NewGuid().ToString('N') + '.msi')
    $engine = New-Object -ComObject WindowsInstaller.Installer
    $database = $null; $summary = $null
    try {
        $database = $engine.OpenDatabase($fixture, 3)
        $null = $database.Commit()
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($database)
        $database = $null
        $first = Reset-MsiPackageCode $fixture
        $second = Reset-MsiPackageCode $fixture
        Assert-Equal ($first -ne $second) $true 'Each repack gets a distinct package identity'
        Assert-Equal $second $second.ToUpperInvariant() 'MSI package GUID uses uppercase letters'
        $null = [guid]::Parse($second)
        $summary = $engine.SummaryInformation($fixture, 0)
        Assert-Equal $summary.Property(9) $second 'Package identity is persisted in the MSI summary stream'
    } finally {
        if ($summary) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary) }
        if ($database) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($database) }
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($engine)
        Remove-Item $fixture -ErrorAction SilentlyContinue
    }
}
Write-Host "$checks checks passed."
