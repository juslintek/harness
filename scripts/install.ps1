$ErrorActionPreference = "Stop"

$Repo = if ($env:HARNESS_REPO) { $env:HARNESS_REPO } else { "juslintek/harness" }
$Version = if ($env:HARNESS_VERSION) { $env:HARNESS_VERSION } else { "latest" }
$InstallDir = if ($env:HARNESS_INSTALL_DIR) { $env:HARNESS_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "Harness\bin" }
$ShareDir = if ($env:HARNESS_SHARE_DIR) { $env:HARNESS_SHARE_DIR } else { Join-Path $env:LOCALAPPDATA "Harness\share\harness" }
$InstallService = $env:HARNESS_INSTALL_SERVICE -eq "1" -or ($args -contains "-InstallService")

$Arch = if ([Environment]::Is64BitOperatingSystem) { "x64" } else { throw "Unsupported Windows architecture (64-bit required)." }
$Asset = "harness-windows-$Arch.zip"
$BaseUrl = if ($env:HARNESS_BASE_URL) {
  $env:HARNESS_BASE_URL.TrimEnd("/")
} elseif ($Version -eq "latest") {
  "https://github.com/$Repo/releases/latest/download"
} else {
  "https://github.com/$Repo/releases/download/$Version"
}

$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("harness-install-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null

try {
  $ArchivePath = Join-Path $TmpDir $Asset
  $ShaPath = "$ArchivePath.sha256"
  Write-Host "Downloading $Asset ($Version)..."
  Invoke-WebRequest -Uri "$BaseUrl/$Asset" -OutFile $ArchivePath -UseBasicParsing
  Invoke-WebRequest -Uri "$BaseUrl/$Asset.sha256" -OutFile $ShaPath -UseBasicParsing

  Write-Host "Verifying checksum..."
  $Expected = ((Get-Content $ShaPath -Raw).Trim() -split "\s+")[0].ToLowerInvariant()
  $Actual = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($Expected -ne $Actual) {
    throw "SHA-256 checksum mismatch: expected $Expected, got $Actual"
  }

  $ExtractDir = Join-Path $TmpDir "extract"
  Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

  New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
  $BinDest = Join-Path $InstallDir "harness.exe"
  Copy-Item -Path (Join-Path $ExtractDir "harness.exe") -Destination $BinDest -Force

  foreach ($Dir in @("ui", "adapters")) {
    $Src = Join-Path $ExtractDir $Dir
    if (Test-Path $Src) {
      New-Item -ItemType Directory -Force -Path $ShareDir | Out-Null
      $Dest = Join-Path $ShareDir $Dir
      if (Test-Path $Dest) { Remove-Item -Recurse -Force $Dest }
      Copy-Item -Path $Src -Destination $Dest -Recurse -Force
    }
  }

  $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
  if ($UserPath -notlike "*$InstallDir*") {
    [Environment]::SetEnvironmentVariable("Path", ($UserPath.TrimEnd(";") + ";" + $InstallDir).TrimStart(";"), "User")
  }

  Write-Host "Installed harness to $BinDest"
  Write-Host "Windows hosts run the Harness control plane natively; use WSL2 or paired macOS/Linux peers for srt-sandboxed agent runs."

  if ($InstallService) {
    & $BinDest service install --share-dir $ShareDir
  } else {
    Write-Host "Run 'harness.exe serve' to start, or 'harness.exe service install' to register as a Windows service."
  }
} finally {
  if (Test-Path $TmpDir) { Remove-Item -Recurse -Force $TmpDir }
}
