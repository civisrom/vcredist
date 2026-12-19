param([string] $Directory = (Join-Path (Split-Path $PSScriptRoot) 'dist'), [switch] $Preview)
. "$PSScriptRoot/Common.ps1"
$manifest = Get-Content (Join-Path $Directory 'manifest.json') -Raw | ConvertFrom-Json
$platforms = 'Windows 10/11 x86/x64'
$compatibility = ''
if ($manifest.PSObject.Properties['legacy']) {
    $legacy = $manifest.legacy
    if ($legacy.base.Count -ne 15 -or ($legacy.bundles.arch -join ',') -ne 'x86,x64' -or
        $legacy.bundles[0].version -ne $legacy.bundles[1].version -or
        ($legacy.validated.'7601' -join ',') -ne 'vc14,vstor,dotnet-6.0' -or
        ($legacy.validated.'9200' -join ',') -ne 'vc14' -or
        ($legacy.validated.'9600' -join ',') -ne 'vc14,vstor,dotnet-6.0') {
        throw 'Incomplete legacy runtime set or unqualified platform policy.'
    }
    $platforms = 'Windows 7 SP1, 8, 8.1, 10 и 11'
    $compatibility = @"
На Windows 7 SP1, 8 и 8.1 автоматически выбираются VC++ 2005–2013 и VB/C. Для VC++ v14 используется отдельная версия $($legacy.bundles[0].version). На Windows 7 SP1 для её автоматического выбора нужен Universal CRT (KB2999226).

На Windows 7 SP1 и 8.1 доступны VSTO и .NET Desktop Runtime 6. Для VSTO нужен .NET Framework 4 Full. Для .NET 6 на Windows 7 SP1 нужны VC++ v14, Universal CRT и KB3063858 или более новое обновление с тем же API. Windows 7 SP1 проверена на x64 с библиотеками обеих разрядностей. Отдельная Windows 7 x86 не проверена.

"@
}
if ($manifest.fingerprint -notmatch '^[a-f0-9]{64}$') { throw 'Invalid release fingerprint.' }
$tag = 'runtimes-' + $manifest.fingerprint.Substring(0, 12)
# The build time in UTC: the same verified package keeps its name on a repeated run.
$title = 'v' + ([datetime] $manifest.builtAt).ToUniversalTime().ToString('yyyy.MM.dd-HH.mm', [Globalization.CultureInfo]::InvariantCulture)
$vc = ($manifest.sources | Where-Object id -eq 'vc14-x64').version
$net = ($manifest.packages | Where-Object { $_.type -eq 'windowsdesktop' -and $_.arch -eq 'x64' } | ForEach-Object version) -join ', '
$testRun = if ($env:VERIFIED_RUN_ID) { $env:VERIFIED_RUN_ID } else { $env:GITHUB_RUN_ID }
$body = @"
Офлайн-установщик библиотек для $platforms с выбором компонентов и итоговым отчётом.

$compatibility
На Windows 10/11 и современных Windows Server доступен полный набор.

- Visual C++ 2005–2013, актуальный v14 ($vc), VSTO и старые VB/C.
- .NET Windows Desktop Runtime ($net).
- Проверены установка, восстановление и удаление на Windows 10 22H2, Windows 11 25H2 и Windows Server 2022/2025. На клиентских Windows также проверены обновление, защита от понижения, интерфейс и повторный запуск после перезагрузки.

Для тихой установки подходящих компонентов используйте ``/ai /gm2``. Состав и SHA256 приложены к релизу.

[Инструкция](https://github.com/$env:GITHUB_REPOSITORY#readme) · [Проверки](https://github.com/$env:GITHUB_REPOSITORY/actions/runs/$testRun)
"@
if ($Preview) { [pscustomobject]@{ tag = $tag; title = $title; body = $body }; return }
if ($env:GITHUB_REF -ne 'refs/heads/master') { throw 'Releases are only published from master.' }
$files = @('Runtimes_AIO_x86_x64.exe', 'manifest.json', 'SHA256SUMS')
foreach ($file in $files) { if (-not (Test-Path (Join-Path $Directory $file))) { throw "Missing release asset: $file" } }
$expectedHash = ((Get-Content (Join-Path $Directory 'SHA256SUMS') -Raw).Trim() -split '\s+')[0]
if ((Get-Sha256 (Join-Path $Directory $files[0])) -ne $expectedHash) { throw 'Release installer SHA256 mismatch.' }

function Get-RepositoryRelease {
    # The REST tag endpoint returns published releases only. The CLI also finds drafts.
    $metadata = & gh release view $tag --json databaseId 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $releaseId = ($metadata | ConvertFrom-Json).databaseId
    $json = & gh api "repos/$env:GITHUB_REPOSITORY/releases/$releaseId"
    if ($LASTEXITCODE -ne 0) { throw 'Could not read release metadata.' }
    $json | ConvertFrom-Json
}
$existing = Get-RepositoryRelease
$releaseExists = $null -ne $existing
if ($releaseExists -and -not $existing.draft) {
    foreach ($file in $files) {
        if (@($existing.assets | Where-Object { $_.name -eq $file -and $_.state -eq 'uploaded' }).Count -ne 1) {
            throw "Published release is missing an asset: $file"
        }
    }
    $previous = Join-Path $env:RUNNER_TEMP ('release-' + [guid]::NewGuid().ToString('N'))
    Invoke-Checked 'gh' @('release', 'download', $tag, '--pattern', 'manifest.json', '--dir', $previous)
    $published = Get-Content (Join-Path $previous 'manifest.json') -Raw | ConvertFrom-Json
    if ($published.fingerprint -ne $manifest.fingerprint) { throw 'Release tag belongs to a different package.' }
    Write-Host "Release already published: $tag"
    return
}
$notes = Join-Path $env:RUNNER_TEMP 'runtime-release-notes.md'
$body | Set-Content $notes -Encoding utf8
if (-not $releaseExists) {
    Invoke-Checked 'gh' @('release', 'create', $tag, '--draft', '--target', $env:GITHUB_SHA, '--title', $title, '--notes-file', $notes)
} else {
    Invoke-Checked 'gh' @('release', 'edit', $tag, '--title', $title, '--notes-file', $notes)
}
Invoke-Checked 'gh' (@('release', 'upload', $tag, '--clobber') + @($files | ForEach-Object { Join-Path $Directory $_ }))
$release = Get-RepositoryRelease
if (-not $release) { throw 'Could not verify draft assets.' }
foreach ($file in $files) {
    $asset = @($release.assets | Where-Object { $_.name -eq $file -and $_.state -eq 'uploaded' })
    if ($asset.Count -ne 1 -or $asset[0].digest -ne ('sha256:' + (Get-Sha256 (Join-Path $Directory $file)))) {
        throw "Uploaded release asset hash mismatch: $file"
    }
}
Invoke-Checked 'gh' @('release', 'edit', $tag, '--draft=false', '--latest')
Write-Host "Published https://github.com/$env:GITHUB_REPOSITORY/releases/tag/$tag"
