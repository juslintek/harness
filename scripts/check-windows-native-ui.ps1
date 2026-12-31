param(
  [Parameter(Mandatory = $true)][string]$PackageRunId,
  [Parameter(Mandatory = $true)][string]$PackageSourceSha,
  [Parameter(Mandatory = $true)][string]$ArtifactDigest,
  [Parameter(Mandatory = $true)][string]$PackageSource
)

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = 'Stop'
$stage = 'input validation'
$outputRoot = Join-Path $env:GITHUB_WORKSPACE 'proof-output'
$scratchRoot = Join-Path $env:RUNNER_TEMP ("native-ui-proof-" + [guid]::NewGuid().ToString('N'))
$privateRoot = Join-Path $scratchRoot 'profile'
$fixtureHome = Join-Path $scratchRoot 'fixture'
$packageRoot = Join-Path $scratchRoot 'package'
$windowPath = Join-Path $outputRoot 'windows-window.png'
$actionsPath = Join-Path $outputRoot 'actions.jsonl'
$metadataPath = Join-Path $outputRoot 'metadata.json'
$fixtureProcess = $null
$appProcess = $null
$fixtureOtp = $null
$fixtureEvents = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$fixtureOutput = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.RegularExpressions;
public static class NativeFixtureOutput {
  private static readonly ConcurrentDictionary<int, ConcurrentQueue<string>> Queues = new ConcurrentDictionary<int, ConcurrentQueue<string>>();
  private static readonly ConcurrentDictionary<int, bool> RelationOnly = new ConcurrentDictionary<int, bool>();
  public static readonly DataReceivedEventHandler Handler = (sender, args) => {
    if (args.Data != null) {
      var process = sender as Process;
      ConcurrentQueue<string> queue;
      bool relationOnly;
      if (process != null && Queues.TryGetValue(process.Id, out queue) &&
          (!RelationOnly.TryGetValue(process.Id, out relationOnly) || !relationOnly ||
          (args.Data.Length <= 64 && Regex.IsMatch(args.Data, "^\\{\"root\":[0-9]+,\"reply\":[0-9]+\\}$")))) queue.Enqueue(args.Data);
    }
  };
  public static readonly DataReceivedEventHandler DiscardHandler = (sender, args) => { };
  public static ConcurrentQueue<string> Register(Process process, bool relationOnly) {
    var queue = new ConcurrentQueue<string>();
    Queues[process.Id] = queue;
    RelationOnly[process.Id] = relationOnly;
    return queue;
  }
  public static void Remove(Process process) {
    ConcurrentQueue<string> queue;
    bool relationOnly;
    Queues.TryRemove(process.Id, out queue);
    RelationOnly.TryRemove(process.Id, out relationOnly);
  }
}
'@
$proofActions = [System.Collections.Generic.List[object]]::new()
$metadata = [ordered]@{
  workflowRunId = $env:GITHUB_RUN_ID
  packageRunId = $PackageRunId
  packageSourceSha = $PackageSourceSha
  artifactDigest = $ArtifactDigest
  runnerImage = $env:ImageOS
  runnerImageVersion = $env:ImageVersion
  stage = $stage
}
New-Item -ItemType Directory -Force -Path $outputRoot | Out-Null

function Save-Evidence {
  $metadata.stage = $script:stage
  $metadata | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $metadataPath -Encoding UTF8
  $proofActions | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 } | Set-Content -LiteralPath $actionsPath -Encoding UTF8
}

function Add-Action([string]$Name, [string]$State, [System.Collections.IDictionary]$Details = @{}) {
  $proofActions.Add([ordered]@{ action = $Name; state = $State; details = $Details })
  Save-Evidence
}

function Wait-Until([scriptblock]$Condition, [string]$Failure, [int]$Seconds = 15) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  while ([DateTime]::UtcNow -lt $deadline) {
    try {
      $value = & $Condition
      if ($value) { return $value }
    } catch {
      $cause = $_.Exception.GetBaseException()
      if ($cause -isnot [System.Windows.Automation.ElementNotAvailableException] -and
          $cause -isnot [System.Runtime.InteropServices.COMException]) { throw }
    }
    Start-Sleep -Milliseconds 100
  }
  throw $Failure
}

function New-IsolatedProcess([string]$FileName, [string]$Arguments, [string]$WorkingDirectory, [hashtable]$Environment, [bool]$CaptureOutput) {
  $startInfo = New-Object System.Diagnostics.ProcessStartInfo
  $startInfo.FileName = $FileName
  $startInfo.Arguments = $Arguments
  $startInfo.WorkingDirectory = $WorkingDirectory
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  $startInfo.RedirectStandardInput = $CaptureOutput
  $startInfo.RedirectStandardOutput = $CaptureOutput
  $startInfo.RedirectStandardError = $CaptureOutput
  $startInfo.EnvironmentVariables.Clear()
  foreach ($name in @('PATH', 'SystemRoot', 'WINDIR', 'COMSPEC', 'SYSTEMDRIVE', 'TEMP', 'TMP', 'PROGRAMDATA', 'HOMEDRIVE', 'HOMEPATH')) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if (-not [string]::IsNullOrWhiteSpace($value)) { $startInfo.EnvironmentVariables[$name] = $value }
  }
  foreach ($name in $Environment.Keys) { $startInfo.EnvironmentVariables[$name] = [string]$Environment[$name] }
  $process = New-Object System.Diagnostics.Process
  $process.StartInfo = $startInfo
  if ($CaptureOutput) {
    $process.add_OutputDataReceived([NativeFixtureOutput]::Handler)
    $process.add_ErrorDataReceived([NativeFixtureOutput]::DiscardHandler)
  }
  return $process
}

function ConvertTo-WindowsCommandLineArgument([string]$Argument) {
  $quoted = New-Object System.Text.StringBuilder
  [void]$quoted.Append('"')
  $backslashes = 0
  foreach ($character in $Argument.ToCharArray()) {
    if ($character -eq [char]92) {
      $backslashes++
    } elseif ($character -eq [char]34) {
      [void]$quoted.Append(('\' * (2 * $backslashes + 1)))
      [void]$quoted.Append('"')
      $backslashes = 0
    } else {
      if ($backslashes -gt 0) { [void]$quoted.Append(('\' * $backslashes)) }
      [void]$quoted.Append($character)
      $backslashes = 0
    }
  }
  if ($backslashes -gt 0) { [void]$quoted.Append(('\' * (2 * $backslashes))) }
  [void]$quoted.Append('"')
  return $quoted.ToString()
}

function Invoke-PrivateProcess([string]$FileName, [string[]]$Arguments, [string]$WorkingDirectory, [hashtable]$Environment, [int]$TimeoutSeconds, [bool]$RelationOnly = $false) {
  $commandLineArguments = @($Arguments | ForEach-Object { ConvertTo-WindowsCommandLineArgument $_ })
  $process = New-IsolatedProcess $FileName ([string]::Join(' ', $commandLineArguments)) $WorkingDirectory $Environment $true
  try {
    if (-not $process.Start()) { throw 'Private child process did not start.' }
    $queue = [NativeFixtureOutput]::Register($process, $RelationOnly)
    $process.StandardInput.Close()
    $process.BeginOutputReadLine()
    $process.BeginErrorReadLine()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
      $process.Kill()
      $process.WaitForExit(5000) | Out-Null
      throw 'Private child process exceeded its deadline.'
    }
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw 'Private child process returned a nonzero exit code.' }
    $lines = [System.Collections.Generic.List[string]]::new()
    $line = $null
    while ($queue.TryDequeue([ref]$line)) { $lines.Add($line); $line = $null }
    $capturedLines = $lines.ToArray()
    $lines.Clear()
    return ,$capturedLines
  } finally { [NativeFixtureOutput]::Remove($process); $process.Dispose() }
}

function Take-FixtureEvent([string]$Type, [string]$Body = $null, [int]$Seconds = 15) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  while ([DateTime]::UtcNow -lt $deadline) {
    $line = $null
    while ($script:fixtureOutput.TryDequeue([ref]$line)) {
      try {
        $fixtureEvent = $line | ConvertFrom-Json -ErrorAction Stop
        if ($fixtureEvent.type -eq 'email' -and $fixtureEvent.email -eq 'owner@desktop-check.example' -and $fixtureEvent.code) {
          $script:fixtureOtp = [string]$fixtureEvent.code
          $script:fixtureEvents.Enqueue([pscustomobject]@{ type = 'email-code-ready' })
        } elseif ($fixtureEvent.type -eq 'ready') {
          $script:fixtureEvents.Enqueue([pscustomobject]@{ type = 'ready'; port = [int]$fixtureEvent.port; ownerTaskTitle = [string]$fixtureEvent.ownerTaskTitle; ownerTaskNumber = [int]$fixtureEvent.ownerTaskNumber; ownerProjectId = [string]$fixtureEvent.ownerProjectId })
        } elseif ($fixtureEvent.type -eq 'chat-post-served') {
          $script:fixtureEvents.Enqueue([pscustomobject]@{ type = 'chat-post-served'; status = [int]$fixtureEvent.status; body = [string]$fixtureEvent.body; id = [string]$fixtureEvent.id; threadRootId = [string]$fixtureEvent.threadRootId })
        }
      } catch {
        $script:fixtureEvents.Enqueue([pscustomobject]@{ type = 'invalid-fixture-event' })
      } finally { $fixtureEvent = $null; $line = $null }
    }
    $event = $null
    while ($script:fixtureEvents.TryDequeue([ref]$event)) {
      if ($event.type -eq 'invalid-fixture-event') { throw 'Fixture output did not match the expected JSON protocol.' }
      if ($event.type -eq $Type -and ([string]::IsNullOrEmpty($Body) -or $event.body -eq $Body)) { return $event }
    }
    Start-Sleep -Milliseconds 100
  }
  throw "Timed out waiting for fixture state '$Type'."
}

function Get-Element([System.Windows.Automation.AutomationElement]$Root, [string]$Name, [int]$Seconds = 15, [switch]$Editable) {
  return Wait-Until {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::NameProperty, $Name)
    if ($Editable) {
      foreach ($candidate in $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)) {
        $pattern = $null
        if ($candidate.Current.IsEnabled -and $candidate.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { return $candidate }
      }
      return $false
    }
    return $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
  } "UI Automation control '$Name' did not appear." $Seconds
}

function Set-ControlValue([System.Windows.Automation.AutomationElement]$Control, [string]$Value) {
  $pattern = $null
  if (-not $Control.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
    throw "UI Automation control '$($Control.Current.Name)' has no ValuePattern."
  }
  ([System.Windows.Automation.ValuePattern]$pattern).SetValue($Value)
}

function Invoke-Control([System.Windows.Automation.AutomationElement]$Control) {
  $pattern = $null
  if (-not $Control.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
    throw "UI Automation control '$($Control.Current.Name)' has no InvokePattern."
  }
  ([System.Windows.Automation.InvokePattern]$pattern).Invoke()
}

function Select-ComboItem([System.Windows.Automation.AutomationElement]$Root, [string]$ComboName, [string]$ItemName) {
  $expand = Wait-Until {
    $named = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $ComboName)
    foreach ($candidate in $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $named)) {
      $pattern = $null
      if ($candidate.Current.IsEnabled -and $candidate.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pattern)) {
        return $pattern
      }
    }
    return $false
  } "UI Automation control '$ComboName' did not appear." 20
  ([System.Windows.Automation.ExpandCollapsePattern]$expand).Expand()
  $item = Wait-Until {
    $condition = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $ItemName)
    foreach ($candidate in $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)) {
      $row = $candidate
      while ($null -ne $row -and $row.Current.ProcessId -eq $Root.Current.ProcessId) {
        $selection = $null
        if ($row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) { return $row }
        $row = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($row)
      }
    }
    return $false
  } "UI Automation selection item '$ItemName' did not appear." 15
  $selection = $null
  if (-not $item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
    throw "UI Automation item '$ItemName' has no SelectionItemPattern."
  }
  ([System.Windows.Automation.SelectionItemPattern]$selection).Select()
}

function Ensure-Visible([System.Windows.Automation.AutomationElement]$Control) {
  if (-not $Control.Current.IsOffscreen) { return }
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $parent = $walker.GetParent($Control)
  while ($null -ne $parent) {
    $scroll = $null
    if ($parent.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll)) {
      $pattern = [System.Windows.Automation.ScrollPattern]$scroll
      for ($attempt = 0; $attempt -lt 12 -and $Control.Current.IsOffscreen; $attempt++) {
        $pattern.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount, [System.Windows.Automation.ScrollAmount]::LargeIncrement)
      }
      if (-not $Control.Current.IsOffscreen) { return }
    }
    $parent = $walker.GetParent($parent)
  }
  throw "UI Automation control '$($Control.Current.Name)' could not be brought into view."
}

try {
  if ($PackageRunId -notmatch '^[1-9][0-9]{0,18}$' -or
      $PackageSourceSha -notmatch '^[0-9a-fA-F]{40}$' -or
      $ArtifactDigest -notmatch '^sha256:[0-9a-fA-F]{64}$') { throw 'Input metadata is invalid.' }
  if (-not (Test-Path -LiteralPath (Join-Path $PackageSource 'desktop/dotnet/Harness.Desktop.Check/workspace-fixture.ts'))) {
    throw 'The exact package-source fixture checkout is missing.'
  }
  New-Item -ItemType Directory -Force -Path $outputRoot, $scratchRoot, $privateRoot, $fixtureHome, $packageRoot | Out-Null
  foreach ($evidencePath in @($actionsPath, $metadataPath, $windowPath)) {
    if (Test-Path -LiteralPath $evidencePath) { Remove-Item -LiteralPath $evidencePath -Force }
  }
  Save-Evidence

  $stage = 'package provenance and download'
  $headers = @{ Authorization = "Bearer $env:GITHUB_TOKEN"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
  $apiRoot = $env:GITHUB_API_URL.TrimEnd('/')
  $repo = $env:GITHUB_REPOSITORY
  $run = Invoke-RestMethod -Headers $headers -Uri "$apiRoot/repos/$repo/actions/runs/$PackageRunId"
  if ($run.head_repository.full_name -ne $repo -or $run.head_sha -ne $PackageSourceSha.ToLowerInvariant() -or
      $run.conclusion -ne 'success' -or $run.path -ne '.github/workflows/native-packages.yml') {
    throw 'Package run provenance does not match the requested successful native package run.'
  }
  $jobs = Invoke-RestMethod -Headers $headers -Uri "$apiRoot/repos/$repo/actions/runs/$PackageRunId/jobs?per_page=100"
  $windowsJob = @($jobs.jobs | Where-Object { $_.name -eq 'desktop-windows' -and $_.conclusion -eq 'success' })
  if ($windowsJob.Count -ne 1) { throw 'The successful desktop-windows package job is missing or ambiguous.' }
  $checkedOutSourceSha = (& git -C $PackageSource rev-parse HEAD).Trim()
  if ($LASTEXITCODE -ne 0 -or $checkedOutSourceSha -ne $PackageSourceSha.ToLowerInvariant()) {
    throw 'The fixture source checkout does not match the requested package source SHA.'
  }
  $artifacts = Invoke-RestMethod -Headers $headers -Uri "$apiRoot/repos/$repo/actions/runs/$PackageRunId/artifacts?per_page=100"
  $artifact = @($artifacts.artifacts | Where-Object { $_.name -eq 'harness-windows-x64-unsigned' -and -not $_.expired })
  if ($artifact.Count -ne 1 -or $artifact[0].digest -ne $ArtifactDigest.ToLowerInvariant()) {
    throw 'Unsigned Windows artifact metadata does not match the requested digest.'
  }
  $outerZip = Join-Path $scratchRoot 'artifact-bundle.zip'
  Invoke-WebRequest -Headers $headers -Uri "$apiRoot/repos/$repo/actions/artifacts/$($artifact[0].id)/zip" -OutFile $outerZip
  $outerHash = (Get-FileHash -LiteralPath $outerZip -Algorithm SHA256).Hash.ToLowerInvariant()
  if ("sha256:$outerHash" -ne $ArtifactDigest.ToLowerInvariant()) { throw 'Downloaded artifact bundle digest mismatch.' }
  $outerRoot = Join-Path $scratchRoot 'artifact'
  Expand-Archive -LiteralPath $outerZip -DestinationPath $outerRoot -Force
  $packageZip = Join-Path $outerRoot 'harness-windows-x64-unsigned.zip'
  $checksumPath = "$packageZip.sha256"
  if (-not (Test-Path -LiteralPath $packageZip) -or -not (Test-Path -LiteralPath $checksumPath)) {
    throw 'Unsigned package or checksum file is missing from the artifact.'
  }
  $checksumText = (Get-Content -LiteralPath $checksumPath -Raw).Trim()
  if ($checksumText -notmatch '^([a-fA-F0-9]{64})\s+\*?harness-windows-x64-unsigned\.zip$') {
    throw 'Unsigned package checksum file has an invalid format.'
  }
  $packageHash = (Get-FileHash -LiteralPath $packageZip -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($packageHash -ne $Matches[1].ToLowerInvariant()) { throw 'Unsigned package checksum mismatch.' }
  Expand-Archive -LiteralPath $packageZip -DestinationPath $packageRoot -Force
  $appExe = Join-Path $packageRoot 'Harness.Desktop.exe'
  if (-not (Test-Path -LiteralPath $appExe)) { throw 'The unchanged packaged executable is missing.' }
  $metadata.packageArtifactId = $artifact[0].id
  $metadata.packageArtifactName = $artifact[0].name
  $metadata.packageArtifactBundleSha256 = $outerHash
  $metadata.packageSha256 = $packageHash
  $metadata.executableSha256 = (Get-FileHash -LiteralPath $appExe -Algorithm SHA256).Hash.ToLowerInvariant()
  $metadata.packageJobId = $windowsJob[0].id
  Add-Action 'package-provenance' 'verified' @{ runId = $PackageRunId; sourceSha = $PackageSourceSha.ToLowerInvariant(); artifactDigest = $outerHash; packageSha256 = $packageHash }
  Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue

  $stage = 'trusted fixture dependency restore'
  $bun = (Get-Command bun -ErrorAction Stop).Source
  $restoreEnvironment = @{
    HOME = $privateRoot; USERPROFILE = $privateRoot; TEMP = $scratchRoot; TMP = $scratchRoot
    APPDATA = (Join-Path $privateRoot 'AppData/Roaming'); LOCALAPPDATA = (Join-Path $privateRoot 'AppData/Local')
    HARNESS_HOME = (Join-Path $privateRoot 'harness'); DOTNET_CLI_HOME = (Join-Path $privateRoot '.dotnet')
  }
  foreach ($path in @($restoreEnvironment.APPDATA, $restoreEnvironment.LOCALAPPDATA, $restoreEnvironment.HARNESS_HOME, $restoreEnvironment.DOTNET_CLI_HOME)) { New-Item -ItemType Directory -Force -Path $path | Out-Null }
  $null = Invoke-PrivateProcess $bun @('install', '--frozen-lockfile', '--ignore-scripts') (Join-Path $PackageSource 'code') $restoreEnvironment 240

  $stage = 'native desktop capability'
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NativeUiProof {
  [StructLayout(LayoutKind.Sequential)] public struct UserObjectFlags { public int Inherit; public int Reserved; public int Flags; }
  [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left; public int Top; public int Right; public int Bottom; }
  [DllImport("user32.dll")] public static extern IntPtr GetProcessWindowStation();
  [DllImport("user32.dll", EntryPoint="GetUserObjectInformationW", SetLastError=true)] public static extern bool GetUserObjectInformation(IntPtr handle, int index, ref UserObjectFlags flags, int length, out uint needed);
  [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool CloseDesktop(IntPtr desktop);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool ShowWindowAsync(IntPtr window, int command);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetForegroundWindow(IntPtr window);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", SetLastError=true)] public static extern bool GetClientRect(IntPtr window, out Rect rect);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool ClientToScreen(IntPtr window, ref System.Drawing.Point point);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
}
'@ -ReferencedAssemblies 'System.Drawing'
  function Get-OwnedScreenCapture([IntPtr]$WindowHandle) {
    [NativeUiProof]::ShowWindowAsync($WindowHandle, 9) | Out-Null
    [NativeUiProof]::SetForegroundWindow($WindowHandle) | Out-Null
    Start-Sleep -Milliseconds 250
    if ([NativeUiProof]::GetForegroundWindow() -ne $WindowHandle) { throw 'The owned application window could not be proven foreground for screen capture.' }
    $windowRect = New-Object NativeUiProof+Rect
    $client = New-Object NativeUiProof+Rect
    if (-not [NativeUiProof]::GetWindowRect($WindowHandle, [ref]$windowRect) -or -not [NativeUiProof]::GetClientRect($WindowHandle, [ref]$client)) { throw 'The owned application client area could not be read for screen capture.' }
    $origin = [System.Drawing.Point]::new($client.Left, $client.Top)
    if (-not [NativeUiProof]::ClientToScreen($WindowHandle, [ref]$origin)) { throw 'The owned application client origin could not be read for screen capture.' }
    $clientWidth = $client.Right - $client.Left
    $clientHeight = $client.Bottom - $client.Top
    if ($clientWidth -lt 400 -or $clientHeight -lt 300) { throw 'The owned application client area is too small for screen capture.' }
    $captureBitmap = New-Object System.Drawing.Bitmap($clientWidth, $clientHeight)
    $captureGraphics = [System.Drawing.Graphics]::FromImage($captureBitmap)
    try {
      if ([NativeUiProof]::GetForegroundWindow() -ne $WindowHandle) { throw 'foreground ownership changed' }
      $captureGraphics.CopyFromScreen($origin.X, $origin.Y, 0, 0, $captureBitmap.Size)
    }
    catch { $captureBitmap.Dispose(); throw 'The owned application client area could not be screen captured.' }
    finally { $captureGraphics.Dispose() }
    return [pscustomobject]@{ Bitmap = $captureBitmap; Width = $clientWidth; Height = $clientHeight }
  }
  $station = [NativeUiProof]::GetProcessWindowStation()
  $flags = New-Object NativeUiProof+UserObjectFlags
  $needed = 0
  $flagsRead = [NativeUiProof]::GetUserObjectInformation($station, 1, [ref]$flags, [Runtime.InteropServices.Marshal]::SizeOf($flags), [ref]$needed)
  $inputDesktop = [NativeUiProof]::OpenInputDesktop(0, $false, 0x0001)
  $desktopAvailable = $inputDesktop -ne [IntPtr]::Zero
  if ($desktopAvailable) { [NativeUiProof]::CloseDesktop($inputDesktop) | Out-Null }
  $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
  $metadata.nativeCapability = [ordered]@{
    sessionId = $sessionId
    visibleWindowStation = [bool]($flagsRead -and (($flags.Flags -band 1) -ne 0))
    inputDesktopAvailable = $desktopAvailable
    windowStationFlags = if ($flagsRead) { $flags.Flags } else { $null }
  }
  Save-Evidence
  if ($sessionId -eq 0 -or -not $metadata.nativeCapability.visibleWindowStation -or -not $desktopAvailable) {
    throw 'Runner has no visible interactive desktop; no GUI fallback is permitted.'
  }
  $appSource = Get-Content -LiteralPath (Join-Path $PackageSource 'desktop/dotnet/Harness.Desktop/App.cs') -Raw
  $sdkConfig = Get-Content -LiteralPath (Join-Path $PackageSource 'desktop/dotnet/global.json') -Raw | ConvertFrom-Json
  if ($appSource -notmatch '\[STAThread\]' -or $appSource -notmatch '\.UsePlatformDetect\(\)' -or $sdkConfig.sdk.version -ne '10.0.403') {
    throw 'Package-source application entry configuration does not match the native runtime requirement.'
  }
  $metadata.appEntryConfiguration = [ordered]@{ staThread = $true; platformDetect = $true; sdk = $sdkConfig.sdk.version }
  Save-Evidence

  $stage = 'real workspace fixture startup'
  $fixturePath = Join-Path $PackageSource 'desktop/dotnet/Harness.Desktop.Check/workspace-fixture.ts'
  $fixtureEnvironment = @{
    HARNESS_DESKTOP_FIXTURE_HOME = $fixtureHome
    TEMP = $scratchRoot
    TMP = $scratchRoot
    HARNESS_HOME = (Join-Path $privateRoot 'harness')
    HOME = $privateRoot
    USERPROFILE = $privateRoot
    DOTNET_CLI_HOME = (Join-Path $privateRoot '.dotnet')
    APPDATA = (Join-Path $privateRoot 'AppData/Roaming')
    LOCALAPPDATA = (Join-Path $privateRoot 'AppData/Local')
    XDG_CONFIG_HOME = (Join-Path $privateRoot '.config')
    XDG_DATA_HOME = (Join-Path $privateRoot '.local/share')
    XDG_CACHE_HOME = (Join-Path $privateRoot '.cache')
  }
  foreach ($path in @($fixtureEnvironment.HARNESS_HOME, $fixtureEnvironment.DOTNET_CLI_HOME, $fixtureEnvironment.APPDATA, $fixtureEnvironment.LOCALAPPDATA,
      $fixtureEnvironment.XDG_CONFIG_HOME, $fixtureEnvironment.XDG_DATA_HOME, $fixtureEnvironment.XDG_CACHE_HOME)) {
    New-Item -ItemType Directory -Force -Path $path | Out-Null
  }
  $fixtureProcess = New-IsolatedProcess $bun ('run "' + $fixturePath + '"') (Join-Path $PackageSource 'code') $fixtureEnvironment $true
  if (-not $fixtureProcess.Start()) { throw 'Fixture process did not start.' }
  $fixtureOutput = [NativeFixtureOutput]::Register($fixtureProcess, $false)
  $fixtureProcess.BeginOutputReadLine()
  $fixtureProcess.BeginErrorReadLine()
  $ready = Take-FixtureEvent 'ready' $null 30
  $fixtureOrigin = "http://localhost:$($ready.port)"
  $metadata.fixtureOrigin = $fixtureOrigin
  $metadata.fixtureSourceSha = $PackageSourceSha.ToLowerInvariant()
  Add-Action 'fixture-startup' 'verified' @{ ownerEmail = 'owner@desktop-check.example'; fixturePort = $ready.port }

  $stage = 'packaged application window startup'
  $appEnvironment = @{
    HARNESS_HOME = $fixtureEnvironment.HARNESS_HOME
    TEMP = $scratchRoot
    TMP = $scratchRoot
    HOME = $privateRoot
    USERPROFILE = $privateRoot
    DOTNET_CLI_HOME = $fixtureEnvironment.DOTNET_CLI_HOME
    APPDATA = $fixtureEnvironment.APPDATA
    LOCALAPPDATA = $fixtureEnvironment.LOCALAPPDATA
    XDG_CONFIG_HOME = $fixtureEnvironment.XDG_CONFIG_HOME
    XDG_DATA_HOME = $fixtureEnvironment.XDG_DATA_HOME
    XDG_CACHE_HOME = $fixtureEnvironment.XDG_CACHE_HOME
  }
  $appProcess = New-IsolatedProcess $appExe '' $packageRoot $appEnvironment $false
  if (-not $appProcess.Start()) { throw 'Packaged application did not start.' }
  $metadata.appProcessId = $appProcess.Id
  $metadata.appSessionId = $appProcess.SessionId
  if ($appProcess.SessionId -ne $sessionId) { throw 'Packaged application did not start in the probed desktop session.' }
  $desktopRoot = [System.Windows.Automation.AutomationElement]::RootElement
  $mainWindow = Wait-Until {
    $windows = $desktopRoot.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($candidate in $windows) {
      if ($candidate.Current.ProcessId -eq $appProcess.Id -and $candidate.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window) {
        return $candidate
      }
    }
    return $false
  } 'The packaged process never created a native top-level window.' 20
  if ($mainWindow.Current.IsOffscreen -or $mainWindow.Current.Name -ne 'Harness') { throw 'The packaged native window is hidden or has an unexpected title.' }
  $metadata.mainWindowTitle = $mainWindow.Current.Name
  $metadata.mainWindowHandle = $mainWindow.Current.NativeWindowHandle
  Add-Action 'native-window' 'verified' @{ processId = $appProcess.Id; title = $mainWindow.Current.Name; sessionId = $appProcess.SessionId }

  $stage = 'server address input'
  $serverAddress = Get-Element $mainWindow 'Server address' -Editable
  Set-ControlValue $serverAddress 'http://localhost:1'
  $stage = 'unreachable local-origin connection'
  Invoke-Control (Get-Element $mainWindow 'Connect')
  $stage = 'unreachable local-origin error'
  $null = Wait-Until {
    $textControls = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)
    foreach ($control in $mainWindow.FindAll([System.Windows.Automation.TreeScope]::Descendants, $textControls)) {
      if ($control.Current.IsOffscreen) { continue }
      if ($control.Current.Name -like 'Could not reach the backend: *') { return $true }
      $errorPattern = $null
      if ($control.Current.Name -eq 'Error' -and $control.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$errorPattern)) {
        $text = ([System.Windows.Automation.TextPattern]$errorPattern).DocumentRange.GetText(1000)
        if ($text -like 'Could not reach the backend: *') { return $true }
      }
    }
    return $false
  } 'The unreachable-origin error control contained no readable error text.' 25
  Add-Action 'unreachable-origin' 'verified' @{ origin = 'http://localhost:1'; errorControlVisible = $true }

  $stage = 'fixture connection and sign-in'
  Set-ControlValue (Get-Element $mainWindow 'Server address' -Editable) $fixtureOrigin
  Invoke-Control (Get-Element $mainWindow 'Connect')
  $emailField = Get-Element $mainWindow 'Email address' -Editable -Seconds 20
  Set-ControlValue $emailField 'owner@desktop-check.example'
  Invoke-Control (Get-Element $mainWindow 'Request email code')
  $null = Take-FixtureEvent 'email-code-ready' $null 15
  if ([string]::IsNullOrWhiteSpace($fixtureOtp)) { throw 'Fixture email code was not delivered to the private control pipe.' }
  Set-ControlValue (Get-Element $mainWindow 'Verification code' -Editable) $fixtureOtp
  $fixtureOtp = $null
  Invoke-Control (Get-Element $mainWindow 'Verify and sign in')
  Wait-Until { $null -ne $mainWindow.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Organisation'))) } 'The authenticated workspace did not appear.' 20
  $fixtureOtp = $null
  Add-Action 'email-code-sign-in' 'verified' @{ email = 'owner@desktop-check.example'; fixtureCodeNotRecorded = $true }

  $stage = 'organisation, project, and board rows'
  Select-ComboItem $mainWindow 'Organisation' 'Owner'
  $stage = 'project selection'
  Select-ComboItem $mainWindow 'Project' 'Owner project (OWN)'
  $stage = 'board rows'
  $taskElement = Wait-Until {
    $label = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::NameProperty, "Task $($ready.ownerTaskNumber): $($ready.ownerTaskTitle)")
    $text = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::NameProperty, "#$($ready.ownerTaskNumber)  $($ready.ownerTaskTitle)")
    return $mainWindow.FindFirst([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.OrCondition]::new($label, $text))
  } 'The seeded task number and title did not appear on the board.' 20
  Add-Action 'workspace-selection' 'verified' @{ organisation = 'Owner'; project = 'Owner project (OWN)'; taskRow = $taskElement.Current.Name }

  $stage = 'chat message and thread reply'
  $channel = Get-Element $mainWindow 'Chat channel' 20
  Ensure-Visible $channel
  $messageBody = 'native-ui-proof-' + [guid]::NewGuid().ToString('N')
  $replyBody = $messageBody + '-reply'
  $composer = Get-Element $mainWindow 'Message composer' -Editable
  Ensure-Visible $composer
  Set-ControlValue $composer $messageBody
  Invoke-Control (Get-Element $mainWindow 'Send')
  $rootPost = Take-FixtureEvent 'chat-post-served' $messageBody 15
  if ($rootPost.status -ne 201 -or [string]::IsNullOrWhiteSpace($rootPost.id) -or -not [string]::IsNullOrWhiteSpace($rootPost.threadRootId)) {
    throw 'The chat root message did not receive a valid HTTP 201 response.'
  }
  $stage = 'open posted chat thread'
  $replyButton = Get-Element $mainWindow 'Reply (0)' 15
  Ensure-Visible $replyButton
  Invoke-Control $replyButton
  $stage = 'post thread reply'
  $null = Get-Element $mainWindow ("Thread: $messageBody") 15
  $composer = Get-Element $mainWindow 'Message composer' -Editable
  Ensure-Visible $composer
  Set-ControlValue $composer $replyBody
  Invoke-Control (Get-Element $mainWindow 'Send')
  $replyPost = Take-FixtureEvent 'chat-post-served' $replyBody 15
  if ($replyPost.status -ne 201 -or [string]::IsNullOrWhiteSpace($replyPost.id) -or $replyPost.threadRootId -ne $rootPost.id) {
    throw 'The thread reply did not receive HTTP 201 with the original root id.'
  }
  if ($rootPost.id -notmatch '^[A-Za-z0-9_-]{1,128}$' -or $replyPost.id -notmatch '^[A-Za-z0-9_-]{1,128}$') { throw 'Fixture message identifiers did not match the expected format.' }
  $fixtureDatabase = ($fixtureHome -replace '\\', '/') + '/harness.db'
  $fixtureDatabaseJson = ConvertTo-Json -InputObject $fixtureDatabase -Compress
  $rootIdJson = ConvertTo-Json -InputObject $rootPost.id -Compress
  $replyIdJson = ConvertTo-Json -InputObject $replyPost.id -Compress
  $dbQuery = "import { openDb } from './src/server/db/db.ts'; const db = openDb($fixtureDatabaseJson); const row = db.query('SELECT (SELECT COUNT(*) FROM messages WHERE id = ? AND thread_root_id IS NULL) AS root, (SELECT COUNT(*) FROM messages WHERE id = ? AND thread_root_id = ?) AS reply').get($rootIdJson, $replyIdJson, $rootIdJson); console.log(JSON.stringify({ root: row.root, reply: row.reply })); db.close();"
  $dbLines = Invoke-PrivateProcess $bun @('-e', $dbQuery) (Join-Path $PackageSource 'code') $fixtureEnvironment 30 $true
  $dbJson = @($dbLines | Where-Object { $_ -match '^\{"root":[0-9]+,"reply":[0-9]+\}$' })
  if ($dbJson.Count -ne 1) { throw 'The fixture database relation query returned no valid relation JSON.' }
  $dbProof = $dbJson[0] | ConvertFrom-Json
  $dbLines = $null; $dbJson = $null
  if ($dbProof.root -ne 1 -or $dbProof.reply -ne 1) { throw 'The fixture database did not persist the root and thread relation.' }
  Add-Action 'chat-root-and-thread-reply' 'verified' @{ rootHttpStatus = $rootPost.status; replyHttpStatus = $replyPost.status; rootId = $rootPost.id; replyId = $replyPost.id; threadRootId = $replyPost.threadRootId; sqliteRelation = $true }

  $stage = 'native window capture'
  Ensure-Visible (Get-Element $mainWindow 'Chat channel')
  $visibleComposer = Get-Element $mainWindow 'Message composer' -Editable
  Ensure-Visible $visibleComposer
  if ($visibleComposer.Current.IsOffscreen) { throw 'The final native screenshot would not show the Chat controls.' }
  $windowHandle = [IntPtr]$mainWindow.Current.NativeWindowHandle
  $rect = New-Object NativeUiProof+Rect
  $clientRect = New-Object NativeUiProof+Rect
  if (-not [NativeUiProof]::GetWindowRect($windowHandle, [ref]$rect) -or -not [NativeUiProof]::GetClientRect($windowHandle, [ref]$clientRect)) { throw 'The native window client rectangle could not be read.' }
  $clientOrigin = [System.Drawing.Point]::new($clientRect.Left, $clientRect.Top)
  if (-not [NativeUiProof]::ClientToScreen($windowHandle, [ref]$clientOrigin)) { throw 'The native client origin could not be read.' }
  $width = $rect.Right - $rect.Left
  $height = $rect.Bottom - $rect.Top
  $clientWidth = $clientRect.Right - $clientRect.Left
  $clientHeight = $clientRect.Bottom - $clientRect.Top
  $clientX = $clientOrigin.X - $rect.Left
  $clientY = $clientOrigin.Y - $rect.Top
  if ($clientWidth -lt 400 -or $clientHeight -lt 300 -or $mainWindow.Current.IsOffscreen) { throw 'The native window is not a visible usable size.' }
  $bitmap = New-Object System.Drawing.Bitmap($width, $height)
  $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
  $dc = $graphics.GetHdc()
  $captured = [NativeUiProof]::PrintWindow([IntPtr]$mainWindow.Current.NativeWindowHandle, $dc, 2)
  $graphics.ReleaseHdc($dc)
  $graphics.Dispose()
  if ($captured) {
    $clientBitmap = $bitmap.Clone([System.Drawing.Rectangle]::new($clientX, $clientY, $clientWidth, $clientHeight), [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $bitmap.Dispose()
    $bitmap = $clientBitmap
  } else {
    $bitmap.Dispose()
    $screenCapture = Get-OwnedScreenCapture $windowHandle
    $bitmap = $screenCapture.Bitmap
    $clientWidth = $screenCapture.Width
    $clientHeight = $screenCapture.Height
  }
  $captureMethod = if ($captured) { 'PrintWindow' } else { 'CopyFromScreen' }
  $pixels = [System.Collections.Generic.HashSet[int]]::new()
  for ($y = 2; $y -lt ($clientHeight - 2); $y += [Math]::Max(1, [int]($clientHeight / 24))) {
    for ($x = 2; $x -lt ($clientWidth - 2); $x += [Math]::Max(1, [int]($clientWidth / 32))) {
      $color = $bitmap.GetPixel($x, $y)
      $pixels.Add(($color.ToArgb() -band 0x00ffffff)) | Out-Null
    }
  }
  if ($pixels.Count -lt 12 -and $captured) {
    $bitmap.Dispose()
    $screenCapture = Get-OwnedScreenCapture $windowHandle
    $bitmap = $screenCapture.Bitmap
    $clientWidth = $screenCapture.Width
    $clientHeight = $screenCapture.Height
    $captureMethod = 'CopyFromScreen'
    $pixels.Clear()
    for ($y = 2; $y -lt ($clientHeight - 2); $y += [Math]::Max(1, [int]($clientHeight / 24))) {
      for ($x = 2; $x -lt ($clientWidth - 2); $x += [Math]::Max(1, [int]($clientWidth / 32))) {
        $color = $bitmap.GetPixel($x, $y)
        $pixels.Add(($color.ToArgb() -band 0x00ffffff)) | Out-Null
      }
    }
  }
  if ($pixels.Count -lt 12) { $bitmap.Dispose(); throw 'The native window capture contains insufficient visible UI pixels.' }
  $bitmap.Save($windowPath, [System.Drawing.Imaging.ImageFormat]::Png)
  $bitmap.Dispose()
  $metadata.screenshot = [ordered]@{ width = $clientWidth; height = $clientHeight; captureMethod = $captureMethod; distinctSampledPixels = $pixels.Count; sha256 = (Get-FileHash -LiteralPath $windowPath -Algorithm SHA256).Hash.ToLowerInvariant() }
  Add-Action 'native-window-capture' 'verified' $metadata.screenshot
  $stage = 'complete'
  Add-Action 'overall' 'passed' @{ host = $env:ImageOS; sessionId = $sessionId; rendering = 'packaged Avalonia Win32 window'; captureMethod = $captureMethod }
} catch {
  $metadata.failure = [string]$stage
  $metadata.failureLine = $_.InvocationInfo.ScriptLineNumber
  $exception = $_.Exception
  $metadata.failureCause = $exception.GetBaseException().GetType().FullName
  $failureCode = switch -Regex ($exception.Message) {
    '^UI Automation control .+ did not appear\.$' { 'uia-control-missing'; break }
    '^UI Automation (control|item) .+ has no (ValuePattern|InvokePattern|SelectionItemPattern)\.$' { 'uia-required-pattern-missing'; break }
    '^UI Automation control .+ could not be brought into view\.$' { 'uia-control-not-visible'; break }
    '^The (unreachable-origin error control|chat root message|thread reply|fixture database relation query|fixture email code|owned application window|native window capture).+$' { 'proof-assertion-failed'; break }
    '^Timed out waiting for fixture state .+\.$' { 'fixture-event-timeout'; break }
    default {
      switch ($exception.GetType().FullName) {
        'System.Management.Automation.PSInvalidOperationException' { 'powershell-runtime-failure'; break }
        'System.Windows.Automation.AutomationException' { 'uia-provider-failure'; break }
        'System.TimeoutException' { 'operation-timeout'; break }
        default { 'proof-assertion-or-unexpected-failure' }
      }
    }
  }
  $metadata.failureReason = [ordered]@{
    code = $failureCode
    exceptionType = $_.Exception.GetType().FullName
    hresult = ('0x{0:X8}' -f $_.Exception.HResult)
    message = 'Sanitized failure classification; exception payload omitted.'
  }
  Save-Evidence
  [Console]::Error.WriteLine("Windows native UI proof failed at stage '$stage' ($($metadata.failureReason.code), $($metadata.failureReason.exceptionType), $($metadata.failureReason.hresult)).")
  exit 1
} finally {
  if ($null -ne $appProcess) {
    try { if (-not $appProcess.HasExited) { $appProcess.Kill(); $appProcess.WaitForExit(5000) | Out-Null } }
    catch { Write-Warning 'The owned application process was already unavailable during cleanup.' }
    $appProcess.Dispose()
  }
  if ($null -ne $fixtureProcess) {
    try {
      if (-not $fixtureProcess.HasExited) {
        $fixtureProcess.StandardInput.WriteLine('{"action":"stop"}')
        $fixtureProcess.StandardInput.Flush()
        if (-not $fixtureProcess.WaitForExit(5000)) { $fixtureProcess.Kill(); $fixtureProcess.WaitForExit(5000) | Out-Null }
      }
    } catch {
      Write-Warning 'The owned fixture process needed forced cleanup.'
      try { $fixtureProcess.Kill() } catch { Write-Warning 'The owned fixture process could not be stopped during cleanup.' }
    }
    $fixtureOtp = $null
    $pendingFixtureLine = $null
    while ($null -ne $fixtureOutput -and $fixtureOutput.TryDequeue([ref]$pendingFixtureLine)) { $pendingFixtureLine = $null }
    [NativeFixtureOutput]::Remove($fixtureProcess)
    $fixtureProcess.Dispose()
  }
  if (Test-Path -LiteralPath $scratchRoot) {
    try { Remove-Item -LiteralPath $scratchRoot -Recurse -Force }
    catch { Write-Warning 'The owned private proof directory could not be fully removed during cleanup.' }
  }
}
