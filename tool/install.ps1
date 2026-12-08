param([string]$Version)

$ErrorActionPreference = 'Stop'
if (-not [Environment]::Is64BitOperatingSystem -or
    ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -and
     $env:PROCESSOR_ARCHITEW6432 -ne 'AMD64')) {
    throw 'The Windows release targets x64.'
}

$repository = 'https://github.com/mylxsw/flutter-agent-harness'
$release = "$repository/releases/latest/download"
if ($Version) {
    if ($Version -cnotmatch '\Av[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?\z') {
        throw 'Expected a release tag such as v0.5.0.'
    }
    $release = "$repository/releases/download/$Version"
}

$asset = 'harness-windows-x64.zip'
$bin = $env:HARNESS_INSTALL_DIR
if (-not $bin) { $bin = Join-Path $env:LOCALAPPDATA 'Programs\harness' }
$temp = Join-Path ([IO.Path]::GetTempPath()) ("harness-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $temp
$staged = $null
try {
    $manifest = Join-Path $temp 'SHA256SUMS'
    $archive = Join-Path $temp $asset
    Invoke-WebRequest -UseBasicParsing "$release/SHA256SUMS" -OutFile $manifest
    Invoke-WebRequest -UseBasicParsing "$release/$asset" -OutFile $archive
    $entries = @(Select-String -LiteralPath $manifest -Pattern '^([a-f0-9]{64})  harness-windows-x64\.zip$')
    if ($entries.Count -ne 1 -or
        $entries[0].Matches[0].Groups[1].Value -ne (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash) {
        throw "Invalid or mismatched checksum for $asset."
    }

    Expand-Archive -LiteralPath $archive -DestinationPath $temp
    $binary = Join-Path $temp 'harness.exe'
    & $binary --version
    if ($LASTEXITCODE -ne 0) { throw 'Standalone binary smoke test failed.' }
    $null = New-Item -ItemType Directory -Force -Path $bin
    $destination = Join-Path $bin 'harness.exe'
    if (Test-Path -LiteralPath $destination -PathType Container) {
        throw 'Cannot install over a directory named harness.exe.'
    }
    $staged = Join-Path $bin (".harness-" + [guid]::NewGuid() + ".exe")
    Copy-Item -LiteralPath $binary -Destination $staged
    Move-Item -LiteralPath $staged -Destination $destination -Force
    Write-Output "Installed $destination. Add $bin to PATH if needed."
} finally {
    if ($staged -and (Test-Path -LiteralPath $staged)) {
        Remove-Item -LiteralPath $staged -Force
    }
    Remove-Item -LiteralPath $temp -Recurse -Force
}
