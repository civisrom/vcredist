# Runs under stock Windows PowerShell 2.0, 3.0 and 4.0 on a disposable, offline guest.
param([switch] $AfterReboot)
$ErrorActionPreference = 'Stop'
$dvd = Split-Path -Parent $MyInvocation.MyCommand.Path
if ($env:COMPUTERNAME -ne 'RUNTIMEVM' -or (New-Object IO.DriveInfo($dvd)).DriveType -ne 'CDRom' -or
    -not (Test-Path "$dvd\platform.txt")) { throw 'Disposable DVD guest required.' }
$port = New-Object System.IO.Ports.SerialPort 'COM1',115200
$port.WriteTimeout = 10000
$port.Open()
function Send-Event([string] $Text) { $port.WriteLine("AIO $Text") }
Send-Event 'POWERSHELL'
$logs = "$env:ProgramData\civisrom\VisualCppRedist\logs"
$local = 'C:\RuntimeVM'
$stage = 'startup'
function Assert-Guest($Ok, $Name) {
    if (-not $Ok) { throw "assertion $Name" }
}

function Invoke-Package([string] $Name, [string] $Arguments, [switch] $Failure) {
    $script:stage = $Name
    Send-Event "BEGIN $Name"
    $old = @(Get-ChildItem -Path $logs -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    if ($Arguments.StartsWith('/')) {
        $file = "$dvd\Runtimes_AIO_x86_x64.exe"
    } else {
        $file = "$local\payload\Installer.cmd"
        $Arguments += ' -Quiet'
    }
    $p = Start-Process $file -ArgumentList $Arguments -PassThru -Wait
    $fresh = @(Get-ChildItem $logs | Where-Object { $old -notcontains $_.Name })
    Assert-Guest ($fresh.Count -eq 1) 'report-count'
    $report = $serializer.DeserializeObject([IO.File]::ReadAllText((Join-Path $fresh[0].FullName 'report.json')))
    if ($Failure) {
        Assert-Guest ($p.ExitCode -eq 1 -and !$report.success) 'failure-not-rejected'
        return
    }
    if (!$report.success -or @(0,3010) -notcontains $p.ExitCode) {
        foreach ($item in $report.packages) {
            if ($item.status -ne 'failed') { continue }
            Send-Event "ERROR $($item.id) $($item.exitCode)"
            # Distinguish patch removal from the MSI install. Keep paths and
            # arbitrary Windows Installer properties out of the serial log.
            foreach ($suffix in @('-patch.log','.log')) {
                $file = Join-Path $fresh[0].FullName ($item.id + $suffix)
                if (!(Test-Path $file)) { continue }
                Send-Event "LOG $($item.id)$suffix"
                Get-Content $file | ForEach-Object {
                    if ($_ -match 'Action ended [0-9:]+: (\w+)\. Return value ([23])\.') {
                        "ACTION $($Matches[1]) $($Matches[2])"
                    } elseif ($_ -match '(?:Error |Note: 1: )(\d{4})\b') {
                        "MSI $($Matches[1])"
                    }
                } | Select-Object -Last 8 | ForEach-Object { Send-Event $_ }
            }
        }
        throw "exit $($p.ExitCode)"
    }
    Assert-Guest ($report.build -eq $build) 'os-version'
    foreach ($item in $report.packages) {
        Assert-Guest ($arch -eq 'x64' -or $item.arch -eq 'x86') 'foreign-architecture'
        Assert-Guest ($item.id -notmatch '(^2026-|^windowsdesktop-(?!6\.0-))') 'modern-runtime'
    }
    Send-Event "OK $Name"
    return $report
}

function Assert-Status($Report, [string[]] $Allowed) {
    foreach ($package in $Report.packages) {
        if ($Allowed -notcontains $package.status) {
            Send-Event "ERROR $($package.id) $($package.status)"
            throw 'package-status'
        }
    }
}

try {
    $target = ([IO.File]::ReadAllText("$dvd\platform.txt")).Trim().Split(' ')
    $build = [int] $target[0]
    $arch = $target[1]
    $stage = 'os'
    $os = Get-WmiObject Win32_OperatingSystem -Property BuildNumber,ProductType,ServicePackMajorVersion,LastBootUpTime
    Send-Event 'OS'
    Assert-Guest ($os.BuildNumber -eq "$build" -and $os.ProductType -eq 1) 'wrong-guest'
    Assert-Guest (($env:PROCESSOR_ARCHITECTURE -eq 'AMD64') -eq ($arch -eq 'x64')) 'wrong-arch'
    Assert-Guest ($build -ne 7601 -or $os.ServicePackMajorVersion -eq 1) 'no-sp1'
    $null = [Reflection.Assembly]::LoadWithPartialName('System.Web.Extensions')
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $count = if ($arch -eq 'x64') { 15 } else { 8 }
    # Derive the expected count independently of the generated catalog.
    $platforms = if ($arch -eq 'x64') { 2 } else { 1 }
    if ($build -ge 9200) { $count += $platforms }
    if ($build -eq 9600) { $count += 1 + $platforms }
    if ($build -eq 7601) {
        # The explicit VC++ bundle can add KB2999226 to stock SP1 at reboot.
        $ucrt = (Test-Path "$env:windir\System32\ucrtbase.dll") -and
            ($arch -eq 'x86' -or (Test-Path "$env:windir\SysWOW64\ucrtbase.dll"))
        if ($ucrt) { $count += $platforms }
    }
    $state = 'C:\RuntimeVM-reboot.txt'
    if ($AfterReboot) {
        $stage = 'reboot'
        $saved = @(Get-Content $state)
        Assert-Guest ($saved.Count -ge 2 -and $saved[0] -ne $os.LastBootUpTime) 'no-reboot'
        $check = Invoke-Package 'after-reboot' '-Mode check'
        Assert-Guest ($check.packages.Count -eq $count) 'package-count'
        Assert-Status $check @('skipped')
        foreach ($component in $saved[1..($saved.Count - 1)]) {
            $check = Invoke-Package "verify-$component" "-Mode check -Components $component"
            Assert-Status $check @('skipped','not-selected')
            Assert-Guest (@($check.packages | Where-Object { $_.status -eq 'skipped' }).Count -gt 0) 'missing-trial'
        }
        Send-Event "PASS $build $arch reboot"
        return
    }
    Send-Event "CLEAN $build $arch"
    # The real SFX extracts to a fixed disk. A DVD source triggers different
    # Windows Installer media and source resolution during reinstall.
    $stage = 'stage-files'
    $null = New-Item -ItemType Directory -Path $local
    Copy-Item "$dvd\payload" -Destination $local -Recurse
    Copy-Item "$dvd\vc2010-*.exe" -Destination $local
    $empty = Invoke-Package 'clean-check' '-Mode check'
    Assert-Guest ($empty.packages.Count -eq $count) 'package-count'
    Assert-Status $empty @('planned-install','planned-update','skipped')
    $update = Invoke-Package 'update-only' '-Mode update'
    Assert-Status $update @('skipped','updated')
    Invoke-Package 'invalid' '-Components dotnet-10.0' -Failure
    $stage = 'old-vc2010'
    $old = @(Get-ChildItem "$local\vc2010-*.exe")
    Assert-Guest ($old.Count -eq $(if ($arch -eq 'x64') { 2 } else { 1 })) 'baseline-count'
    foreach ($file in $old) {
        $p = Start-Process $file.FullName -ArgumentList '/q /norestart' -Wait -PassThru
        Assert-Guest (@(0,3010) -contains $p.ExitCode) 'baseline-install'
    }
    $baseline = Invoke-Package 'baseline-check' '-Mode check -Components vc2010'
    $targets = @($baseline.packages | Where-Object { $_.id -like '2010-*' })
    Assert-Guest ($targets.Count -eq $old.Count) 'vc2010-count'
    foreach ($item in $targets) {
        Assert-Guest ($item.status -eq 'planned-update' -and $item.before -eq '10.0.40219.325') 'baseline-version'
    }
    $one = Invoke-Package 'selection-update' '-Mode update -Components vc2010'
    Assert-Status $one @('updated','not-selected')
    foreach ($item in $one.packages) {
        Assert-Guest (($item.status -ne 'not-selected') -eq ($item.id -like '2010-*')) 'selection'
        if ($item.status -eq 'updated') {
            Assert-Guest ($item.before -eq '10.0.40219.325' -and $item.after -eq '10.0.40219.473') 'patch-level'
        }
    }
    $full = Invoke-Package 'sfx' '/ai /gm2'
    Assert-Guest ($full.packages.Count -eq $count) 'package-count'
    Assert-Status $full @('installed','updated','skipped')
    $again = Invoke-Package 'repeat' '-Mode install'
    Assert-Status $again @('skipped')
    $repair = Invoke-Package 'repair' '-Mode repair'
    Assert-Status $repair @('repaired','skipped')
    Assert-Guest (@($repair.packages | Where-Object { $_.status -eq 'repaired' }).Count -gt 0) 'no-repair'

    $saved = @($os.LastBootUpTime, 'vc14')
    if ($build -eq 9600) { $saved += @('vstor','dotnet-6.0') }
    if ($build -eq 7601) {
        $trial = Invoke-Package 'trial-vc14' '-Components vc14'
        Assert-Status $trial @('installed','updated','skipped','not-selected','pending-reboot')
        Send-Event "TRIAL vc14 $arch"
    }
    # Windows Setup owns the reboot and resumes the next auditUser command.
    $stage = 'save-state'
    $saved | Set-Content $state
    Send-Event 'REBOOT'
} catch {
    $line = $_.InvocationInfo.ScriptLineNumber
    Send-Event "FAIL $stage line $line"
    exit 1
} finally { $port.Close() }
