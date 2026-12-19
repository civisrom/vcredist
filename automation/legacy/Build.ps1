# The signed, offline VC bundles carry their own architecture-specific KB2999226.
function Get-LegacySources([string] $Downloads) {
    $pair = @(Get-Content "$PSScriptRoot/vc14.json" -Raw | ConvertFrom-Json)
    if (($pair.arch -join ',') -ne 'x86,x64' -or $pair[0].version -ne $pair[1].version) { throw 'Invalid legacy VC++ pair.' }
    foreach ($source in $pair) {
        if ($source.id -ne "legacy-v14-$($source.arch)" -or $source.sha256 -notmatch '^[a-f0-9]{64}$') { throw 'Invalid legacy VC++ pin.' }
        $path = Join-Path $Downloads "$($source.id).exe"
        $null = Save-Download $source.url $path -Microsoft -Sha256 $source.sha256
        Assert-MicrosoftSignature $path
        if ((Get-InstallerVersion $path) -ne $source.version) { throw "Wrong version for $($source.id)" }
        $source
    }
}

function Add-LegacyPayload($Payload, $Downloads, $Packages, $Sources) {
    Move-Item "$Payload/Installer.cmd" "$Payload/Modern.cmd"
    Copy-Item "$PSScriptRoot/Installer.cmd" $Payload
    $null = New-Item -ItemType Directory "$Payload/legacy"
    $bundles = @(foreach ($source in $Sources) {
        $relative = "legacy/$($source.id).exe"
        Copy-Item "$Downloads/$($source.id).exe" "$Payload/$relative"
        # Both v14 generations use the same MSI upgrade codes. Check each
        # half of the bundle so a partial install cannot mask a newer MSI.
        $parts = @($Packages | Where-Object { $_.family -eq '2026' -and $_.arch -eq $source.arch })
        if ($parts.Count -ne 2) { throw 'Missing v14 family metadata.' }
        [ordered]@{
            id = $source.id; type = 'bundle'; arch = $source.arch; family = 'vc14'
            name = 'Microsoft Visual C++ 2015-2022'; path = $relative
            version = ([version]$source.version).ToString(3)
            upgradeCode = $parts[0].upgradeCode; additionalCode = $parts[1].upgradeCode
        }
    })
    $base = @($Packages | Where-Object { $_.family -in @('2005','2008','2010','2012','2013','vbc') })
    $vsto = @($Packages | Where-Object family -eq 'vstor')
    $net = @($Packages | Where-Object { $_.type -eq 'windowsdesktop' -and $_.channel -eq '6.0' })
    if ($base.Count -ne 15 -or $vsto.Count -ne 2 -or $net.Count -ne 2) { throw 'Incomplete legacy package set.' }
    [ordered]@{
        base = @($base.id)
        bundles = $bundles
        vsto = @($vsto.id)
        desktop = @($net.id)
        # The launcher also checks the installed OS prerequisites.
        validated = [ordered]@{
            '7601' = @('vc14','vstor','dotnet-6.0')
            '9200' = @('vc14')
            '9600' = @('vc14','vstor','dotnet-6.0')
        }
    }
}

function Get-NativeRows($Manifest) {
    # Only the build reads the JSON. No JSON, CLR or PowerShell dependency in the guest.
    $legacy = $Manifest.legacy
    $common = @($Manifest.packages | Where-Object { $_.id -in $legacy.base })
    $optional = @($Manifest.packages | Where-Object { $_.id -in ($legacy.vsto + $legacy.desktop) })
    'const Package packages[] = {'
    foreach ($p in ($common + $legacy.bundles + $optional)) {
        $component = switch ($p.family) {
            'windowsdesktop' { 'dotnet-6.0' }
            'vbc' { 'vbc' }
            'vstor' { 'vstor' }
            'vc14' { 'vc14' }
            default { "vc$($p.family)" }
        }
        $fields = @($p.id, $component, $p.name, $p.arch, $p.version, $p.path,
            $p['productCode'], $p['upgradeCode'], $p['additionalCode'], ($p['supersededPatches'] -join ''))
        $literals = $fields | ForEach-Object { 'L' + (ConvertTo-Json ([string]$_) -Compress) }
        '{' + ($literals -join ',') + '},'
    }
    '};'
    'const FileHash files[] = {'
    foreach ($file in $Manifest.files) {
        if ($file.path -match '[:\\"]|(^|/)\.\.(/|$)' -or $file.sha256 -notmatch '^[a-f0-9]{64}$') { throw 'Invalid payload metadata.' }
        '{"PATH",L"HASH"},'.Replace('"PATH"', ('L"' + $file.path + '"')).Replace('HASH', $file.sha256)
    }
    '};'
    'const Approval validated[] = {'
    foreach ($entry in $legacy.validated.GetEnumerator()) {
        foreach ($component in $entry.Value) {
            if ($component -notin @('vc14','vstor','dotnet-6.0')) { throw 'Invalid approval.' }
            '{' + $entry.Key + ',L"' + $component + '"},'
        }
    }
    '{0,L""}};'
}

function New-PlatformLauncher($Manifest, $Payload, $Work) {
    $vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { throw 'Visual Studio C++ x86 build tools are required.' }
    Get-NativeRows $Manifest | Set-Content "$Work/catalog.h" -Encoding utf8
    Push-Location $Work
    try {
        $env:VSCMD_SKIP_SENDTELEMETRY = '1'
        $compile = 'cl.exe /nologo /std:c++17 /MT /Os /W4 /WX /EHsc /utf-8 /DUNICODE /D_UNICODE'
        $commands = @(
            "call ""$vs\VC\Auxiliary\Build\vcvars32.bat"" >nul",
            "$compile ""$PSScriptRoot\Test.cpp"" /Fe:Test.exe",
            '.\Test.exe',
            "rc.exe /nologo /fo Platform.res ""$PSScriptRoot\Platform.rc""",
            "$compile /I. ""$PSScriptRoot\Platform.cpp"" Platform.res /Fe:payload\Platform.exe /link /SUBSYSTEM:WINDOWS,6.01 /DYNAMICBASE /NXCOMPAT msi.lib shell32.lib user32.lib advapi32.lib version.lib comctl32.lib",
            'dumpbin /nologo /dependents payload\Platform.exe > imports.txt'
        )
        & $env:ComSpec /d /c ($commands -join ' && ')
        if ($LASTEXITCODE -ne 0) { throw 'Native launcher build/test failed.' }
        if ((Get-Content imports.txt -Raw) -match '(?i)(vcruntime|msvcp\d|ucrtbase|api-ms-win-crt|mscoree)') { throw 'Non-static runtime dependency.' }
    } finally { Pop-Location }
    $Manifest.files += [ordered]@{ path = 'Platform.exe'; sha256 = Get-Sha256 "$Payload/Platform.exe" }
}
