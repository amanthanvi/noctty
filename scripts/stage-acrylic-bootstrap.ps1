[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet("x64", "arm64")][string]$Architecture,
    [Parameter(Mandatory = $true)][string]$Destination,
    [Parameter(Mandatory = $true)][string]$CacheRoot
)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$pin = Get-Content -Raw (Join-Path $PSScriptRoot "..\dist\windows\acrylic-bootstrap.json") | ConvertFrom-Json
function Assert-Hash([string]$Path, [string]$Expected) {
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() -ne $Expected) {
        throw "Acrylic bootstrap SHA256 mismatch."
    }
}
[IO.Directory]::CreateDirectory($CacheRoot) | Out-Null
$package = Join-Path $CacheRoot "$($pin.package).$($pin.version).nupkg"
if (-not (Test-Path -LiteralPath $package)) {
    $download = Join-Path $CacheRoot ([Guid]::NewGuid().ToString() + ".download")
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $pin.url -OutFile $download
        Assert-Hash $download $pin.sha256
        try {
            [IO.File]::Move($download, $package)
        } catch [IO.IOException] {
            if (-not (Test-Path -LiteralPath $package)) { throw }
            Assert-Hash $package $pin.sha256
        }
    } finally {
        Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
    }
}
Assert-Hash $package $pin.sha256
$entryPin = $pin.bootstrap.$Architecture
$archive = [IO.Compression.ZipFile]::OpenRead($package)
[IO.Directory]::CreateDirectory($Destination) | Out-Null
$temporary = Join-Path $Destination ([Guid]::NewGuid().ToString() + ".bootstrap")
try {
    $entry = $archive.GetEntry($entryPin.entry)
    if (-not $entry) { throw "Acrylic bootstrap entry missing." }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $temporary)
    Assert-Hash $temporary $entryPin.sha256
    Copy-Item -LiteralPath $temporary -Destination (Join-Path $Destination "Microsoft.WindowsAppRuntime.Bootstrap.dll") -Force
} finally {
    $archive.Dispose()
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
}
