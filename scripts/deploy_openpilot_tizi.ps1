[CmdletBinding()]
param(
  [string]$InstallerRepo = "https://github.com/Madcow333/openpilot.git",
  [string]$InstallerBranch = "OpenPilotNew",
  [string]$InstallerRemote = "installer",
  [string]$AdbPath = "",
  [string]$DevicePath = "/data/openpilot",
  [string]$BackupPath = "/data/openpilot.backup.previous",
  [string]$ContinuePath = "/data/continue.sh",
  [string]$DeviceScriptPath = "/data/install-openpilot-branch.sh",
  [switch]$SkipPush,
  [switch]$ForcePush,
  [switch]$SkipDeviceInstall,
  [switch]$CheckAdbOnly,
  [switch]$SkipReboot,
  [switch]$AllowAnyBase,
  [int]$AdbCommandTimeoutSeconds = 90,
  [int]$AdbPushTimeoutSeconds = 600,
  [int]$AdbInstallTimeoutSeconds = 900,
  [int]$AdbRestartTimeoutSeconds = 60,
  [int]$AdbProbeTimeoutSeconds = 15
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Get-InstallerInfo {
  param(
    [Parameter(Mandatory = $true)]
    [string]$RepoUrl,
    [Parameter(Mandatory = $true)]
    [string]$BranchName
  )

  if ($RepoUrl -match 'github\.com[:/](?<owner>[^/]+)/(?<repo>[^/.]+)(?:\.git)?/?$') {
    $owner = $Matches.owner
    $repo = $Matches.repo
  } else {
    throw "Installer repo must be a GitHub URL like https://github.com/<owner>/openpilot.git"
  }

  if ($repo -ne "openpilot") {
    Write-Warning "Installer repo name is '$repo'. Custom software installs usually expect an 'openpilot' repo."
  }

  return [pscustomobject]@{
    Owner = $owner
    Repo = $repo
    CustomSoftware = "$owner/$BranchName"
  }
}

function Write-Step {
  param([string]$Message)
  Write-Host ""
  Write-Host "==> $Message" -ForegroundColor Cyan
}

function Invoke-Git {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments
  )

  & git @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE"
  }
}

function Get-GitOutput {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments
  )

  $output = & git @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE"
  }
  return ($output | Out-String).Trim()
}

function ConvertTo-ProcessArgument {
  param([AllowNull()][string]$Argument)

  if ($null -eq $Argument -or $Argument -eq "") {
    return '""'
  }
  if ($Argument -notmatch '[\s"]') {
    return $Argument
  }

  $result = New-Object System.Text.StringBuilder
  [void]$result.Append('"')
  $backslashes = 0
  foreach ($char in $Argument.ToCharArray()) {
    if ($char -eq '\') {
      $backslashes += 1
      continue
    }
    if ($char -eq '"') {
      if ($backslashes -gt 0) {
        [void]$result.Append(('\' * ($backslashes * 2)))
      }
      [void]$result.Append('\"')
      $backslashes = 0
      continue
    }
    if ($backslashes -gt 0) {
      [void]$result.Append(('\' * $backslashes))
      $backslashes = 0
    }
    [void]$result.Append($char)
  }
  if ($backslashes -gt 0) {
    [void]$result.Append(('\' * ($backslashes * 2)))
  }
  [void]$result.Append('"')
  return $result.ToString()
}

function Join-ProcessArguments {
  param([string[]]$Arguments)
  return (($Arguments | ForEach-Object { ConvertTo-ProcessArgument -Argument $_ }) -join " ")
}

function Invoke-AdbProcess {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [int]$TimeoutSeconds = $AdbCommandTimeoutSeconds
  )

  $startInfo = New-Object System.Diagnostics.ProcessStartInfo
  $startInfo.FileName = $AdbPath
  $startInfo.Arguments = Join-ProcessArguments -Arguments $Arguments
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.RedirectStandardError = $true
  $process = New-Object System.Diagnostics.Process
  $process.StartInfo = $startInfo
  $timeoutMilliseconds = [Math]::Max(1, $TimeoutSeconds) * 1000

  try {
    [void]$process.Start()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($timeoutMilliseconds)) {
      try {
        $process.Kill()
      } catch {
      }
      throw "adb $($Arguments -join ' ') timed out after $TimeoutSeconds second(s)"
    }

    $stdoutText = $stdoutTask.Result
    $stderrText = $stderrTask.Result
    if ($process.ExitCode -ne 0) {
      $details = (($stdoutText, $stderrText) | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() }) -join "`n"
      if ($details) {
        throw "adb $($Arguments -join ' ') failed with exit code $($process.ExitCode): $details"
      }
      throw "adb $($Arguments -join ' ') failed with exit code $($process.ExitCode)"
    }

    return [pscustomobject]@{
      Stdout = $stdoutText
      Stderr = $stderrText
    }
  } finally {
    $process.Dispose()
  }
}

function Invoke-Adb {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [int]$TimeoutSeconds = $AdbCommandTimeoutSeconds
  )

  $result = Invoke-AdbProcess -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
  if ($result.Stdout -and $result.Stdout.Trim()) {
    Write-Host $result.Stdout.TrimEnd()
  }
  if ($result.Stderr -and $result.Stderr.Trim()) {
    Write-Host $result.Stderr.TrimEnd()
  }
}

function Get-AdbOutput {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [int]$TimeoutSeconds = $AdbCommandTimeoutSeconds
  )

  $result = Invoke-AdbProcess -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
  return $result.Stdout.Trim()
}

function Request-DeviceReboot {
  $rebootAttempts = @(
    @{ Label = "device shell reboot"; Args = @("shell", "reboot") },
    @{ Label = "device powerctl reboot"; Args = @("shell", "setprop", "sys.powerctl", "reboot") },
    @{ Label = "adb reboot"; Args = @("reboot") }
  )

  foreach ($attempt in $rebootAttempts) {
    try {
      Write-Host "Using reboot method: $($attempt.Label)"
      Invoke-Adb -Arguments $attempt.Args -TimeoutSeconds $AdbRestartTimeoutSeconds
      return
    } catch {
      Write-Warning "$($attempt.Label) failed: $($_.Exception.Message)"
    }
  }

  throw "Unable to request a device reboot over adb"
}

function Wait-ForAdbDevice {
  param([int]$TimeoutSeconds = 90)

  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  $resetAttempted = $false
  while ((Get-Date) -lt $deadline) {
    try {
      $devices = Get-AdbOutput -Arguments @("devices") -TimeoutSeconds $AdbProbeTimeoutSeconds
      $onlineDevices = @(
        $devices -split "\r?\n" |
          Where-Object { $_ -match "^\S+\s+device$" }
      )
      if ($onlineDevices.Count -gt 0) {
        if (Get-Command Reset-AdbDaemon -ErrorAction SilentlyContinue) {
          Reset-AdbDaemon -AdbPath $AdbPath
        }
        return
      }
    } catch {
      if (-not $resetAttempted -and (Get-Command Reset-AdbDaemon -ErrorAction SilentlyContinue)) {
        $resetAttempted = $true
        try { Reset-AdbDaemon -AdbPath $AdbPath } catch { }
      }
    }

    Start-Sleep -Seconds 2
  }

  throw "Timed out waiting for an adb device after $TimeoutSeconds second(s)."
}

function Wait-ForDeviceReady {
  param([int]$TimeoutSeconds = 360)

  Wait-ForAdbDevice -TimeoutSeconds $TimeoutSeconds

  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5

    foreach ($bootProbe in @(
      @{ Args = @("shell", "getprop", "sys.boot_completed"); ReadyValue = "1" },
      @{ Args = @("shell", "getprop", "dev.bootcomplete"); ReadyValue = "1" },
      @{ Args = @("shell", "getprop", "service.bootanim.exit"); ReadyValue = "1" }
    )) {
      try {
        $probeValue = (Get-AdbOutput -Arguments $bootProbe.Args -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
        if ($probeValue -eq $bootProbe.ReadyValue) {
          return
        }
      } catch {
      }
    }

    try {
      $gitHead = (Get-AdbOutput -Arguments @("shell", "git", "-c", "safe.directory=$DevicePath", "-C", $DevicePath, "rev-parse", "--short", "HEAD") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
      if ($gitHead) {
        return
      }
    } catch {
    }

    try {
      $launchScriptReady = (Get-AdbOutput -Arguments @("shell", "sh", "-c", "test -x $DevicePath/launch_openpilot.sh && echo ready") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
      if ($launchScriptReady -eq "ready") {
        return
      }
    } catch {
    }
  }

  throw @"
Timed out waiting for the device to come back online after reboot.

Some comma units can boot into a USB recovery/adb mode when the data cable stays connected during restart.
If that happens, disconnect the USB data cable, boot the comma on power only, then reconnect data after the normal boot screen appears.
"@
}

function Invoke-DeviceShellScript {
  param(
    [Parameter(Mandatory = $true)][string]$ScriptText,
    [string]$RemotePath = "/data/fork-manager-device-script.sh"
  )
  $localPath = Join-Path ([IO.Path]::GetTempPath()) ("fork-manager-device-script-" + [guid]::NewGuid().ToString("N") + ".sh")
  try {
    [IO.File]::WriteAllText($localPath, $ScriptText.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
    Invoke-Adb -Arguments @("push", $localPath, $RemotePath) -TimeoutSeconds $AdbPushTimeoutSeconds
    Invoke-Adb -Arguments @("shell", "sh", $RemotePath) -TimeoutSeconds $AdbRestartTimeoutSeconds
  } finally {
    Remove-Item -LiteralPath $localPath -Force -ErrorAction SilentlyContinue
  }
}

function Start-InstalledSoftware {
  $deviceStartScript = @'
set -e
pkill -9 -f '[l]aunch_chffrplus.sh|system/manager/[m]anager.py|\./[m]anager.py|system\.updated\.[u]pdated|selfdrive\.pandad\.[p]andad|\./[p]andad|selfdrive\.[u]i\.ui|openpilot\.selfdrive\.[u]i\.ui|system/ui/[t]ext.py|[s]pinner.py|[b]uild.py|[s]tarpilot\.|[s]unnylink|the_[p]ond|[d]evice_syncd|[m]apd_wrapper|[s]tarpilot_process|[g]alaxy|system\.[h]ardware|[c]amerad|[m]odeld' || true
sleep 1
rm -f /dev/shm/msgq_*
rm -f /tmp/fork-switch-launch.log
if systemctl list-unit-files comma.service >/dev/null 2>&1; then
  systemctl restart comma.service || systemctl start comma.service || true
  sleep 2
  if systemctl is-active --quiet comma.service; then
    exit 0
  fi
fi
sudo -u comma bash -lc 'cd __DEVICE_PATH__ && nohup ./launch_openpilot.sh >/tmp/fork-switch-launch.log 2>&1 &'
'@

  $deviceStartScript = $deviceStartScript.Replace("__DEVICE_PATH__", $DevicePath)
  Invoke-DeviceShellScript -ScriptText $deviceStartScript -RemotePath "/data/fork-manager-start-software.sh"
}

function Wait-ForSoftwareReady {
  param([int]$TimeoutSeconds = 180, [int]$HoldSeconds = 60)

  return Wait-ForkManagerSustainedHealth -GetProcessList {
    Get-AdbOutput -Arguments @("shell", "ps", "-ww", "-eo", "args") -TimeoutSeconds $AdbProbeTimeoutSeconds
  } -Patterns @{
    manager = "(?m)^python3 \./manager\.py\r?$"
    ui = "(?m)^(openpilot\.)?selfdrive\.ui\.ui\r?$"
    pandad = "(?m)^((openpilot\.)?selfdrive\.pandad\.pandad|\./pandad)\r?$"
  } -ErrorPattern "(?m)^(openpilot\.)?system\.ui\.text\r?$" -StartupTimeoutSeconds $TimeoutSeconds -HoldSeconds $HoldSeconds
}

function Get-DevicePandaCounts {
  $probe = @'
import sys
sys.path.insert(0, "/data/openpilot")
from panda import Panda, PandaDFU
print(f"{len(Panda.list())},{len(PandaDFU.list())}")
'@

  $localProbePath = Join-Path ([System.IO.Path]::GetTempPath()) ("panda-visibility-" + [guid]::NewGuid().ToString("N") + ".py")
  $remoteProbePath = "/data/panda-visibility-$([guid]::NewGuid().ToString('N')).py"

  try {
    [System.IO.File]::WriteAllText($localProbePath, $probe, [System.Text.UTF8Encoding]::new($false))
    Invoke-Adb -Arguments @("push", $localProbePath, $remoteProbePath) -TimeoutSeconds $AdbPushTimeoutSeconds
    $output = Get-AdbOutput -Arguments @("shell", "sh", "-c", "cd /data/openpilot && PYTHONPATH=/data/openpilot /usr/local/venv/bin/python3 $remoteProbePath") -TimeoutSeconds $AdbCommandTimeoutSeconds
  } finally {
    Remove-Item -LiteralPath $localProbePath -Force -ErrorAction SilentlyContinue
    try {
      Invoke-Adb -Arguments @("shell", "rm", "-f", $remoteProbePath) -TimeoutSeconds $AdbProbeTimeoutSeconds
    } catch {
    }
  }

  $parts = (($output | Out-String).Trim()) -split ","
  if ($parts.Count -ne 2) {
    throw "Unexpected panda visibility probe output: $output"
  }

  return @{
    PandaCount = [int]$parts[0]
    DfuCount = [int]$parts[1]
  }
}

if (-not $AdbPath -or -not (Test-Path -LiteralPath $AdbPath)) {
  $adbCandidates = @(
    (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "tools\platform-tools\adb.exe"),
    "C:\platform-tools\adb.exe"
  )
  foreach ($candidate in $adbCandidates) {
    if ($candidate -and (Test-Path -LiteralPath $candidate)) {
      $AdbPath = (Resolve-Path -LiteralPath $candidate).Path
      break
    }
  }
  if (-not $AdbPath -or -not (Test-Path -LiteralPath $AdbPath)) {
    $adbCommand = Get-Command adb -ErrorAction SilentlyContinue
    if ($adbCommand) {
      $AdbPath = $adbCommand.Source
    }
  }
}
if (-not $AdbPath -or -not (Test-Path -LiteralPath $AdbPath)) {
  throw "ADB not found. Pass -AdbPath, run Fork_Manager.bat setup adb, or put adb.exe on PATH."
}

$forkManagerScripts = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "scripts"
$adbSessionHelper = Join-Path $forkManagerScripts "adb_session.ps1"
$blobHooks = Join-Path $forkManagerScripts "device_blob_hooks.ps1"
if (-not (Test-Path -LiteralPath $blobHooks)) {
  throw "Required Fork Manager helper is missing: $blobHooks"
}
. $blobHooks
Assert-ForkManagerHelpersPresent
if (Test-Path -LiteralPath $adbSessionHelper) {
  . $adbSessionHelper
  # Shared adb_session.ps1 overwrites Invoke-Adb with a different signature that
  # requires -AdbPath. Re-bind this script's bounded wrappers.
  function Invoke-Adb {
    param(
      [Parameter(Mandatory = $true)]
      [string[]]$Arguments,
      [int]$TimeoutSeconds = $AdbCommandTimeoutSeconds
    )

    $result = Invoke-AdbProcess -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    if ($result.Stdout -and $result.Stdout.Trim()) {
      Write-Host $result.Stdout.TrimEnd()
    }
    if ($result.Stderr -and $result.Stderr.Trim()) {
      Write-Host $result.Stderr.TrimEnd()
    }
  }

  function Get-AdbOutput {
    param(
      [Parameter(Mandatory = $true)]
      [string[]]$Arguments,
      [int]$TimeoutSeconds = $AdbCommandTimeoutSeconds
    )

    $result = Invoke-AdbProcess -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    return $result.Stdout.Trim()
  }
} else {
  Write-Warning "Shared ADB session helper missing: $adbSessionHelper"
}

if ($CheckAdbOnly) {
  Write-Step "Checking adb connection"
  if (Get-Command Ensure-AdbSession -ErrorAction SilentlyContinue) {
    $null = Ensure-AdbSession -AdbPath $AdbPath -ProbeShell
  }
  $devices = Get-AdbOutput -Arguments @("devices") -TimeoutSeconds $AdbProbeTimeoutSeconds
  $onlineDevices = @(
    $devices -split "\r?\n" |
      Where-Object { $_ -match "^\S+\s+device$" } |
      ForEach-Object { ($_ -split "\s+")[0] }
  )
  if ($onlineDevices.Count -eq 0) {
    throw "No adb device detected"
  }
  if ($onlineDevices.Count -gt 1 -and -not $env:ANDROID_SERIAL) {
    throw "Multiple adb devices detected ($($onlineDevices -join ', ')). Set ANDROID_SERIAL or disconnect the extra devices."
  }

  $deviceSerial = if ($env:ANDROID_SERIAL) { $env:ANDROID_SERIAL } else { $onlineDevices[0] }
  Write-Host "ADB device: $deviceSerial"

  try {
    $safeDirectory = "safe.directory=$DevicePath"
    $deviceBranch = (Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "branch", "--show-current") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
    $deviceCommit = (Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "rev-parse", "--short", "HEAD") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
    Write-Host "Device branch: $deviceBranch"
    Write-Host "Device commit: $deviceCommit"
  } catch {
    Write-Warning "ADB is connected, but $DevicePath could not be inspected: $($_.Exception.Message)"
  }

  if (Get-Command Finalize-AdbSession -ErrorAction SilentlyContinue) {
    Finalize-AdbSession -AdbPath $AdbPath
  }
  exit 0
}

$installerInfo = Get-InstallerInfo -RepoUrl $InstallerRepo -BranchName $InstallerBranch
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $scriptDir
Set-Location -LiteralPath $repoRoot

Write-Step "Checking repository state"
$insideRepo = Get-GitOutput -Arguments @("rev-parse", "--is-inside-work-tree")
if ($insideRepo -ne "true") {
  throw "$repoRoot is not a git repository"
}

$headCommit = Get-GitOutput -Arguments @("rev-parse", "HEAD")
$headCommitShort = Get-GitOutput -Arguments @("rev-parse", "--short", "HEAD")
$currentBranch = Get-GitOutput -Arguments @("branch", "--show-current")
$statusShort = Get-GitOutput -Arguments @("status", "--short")

if ($statusShort) {
  Write-Warning "Working tree is not clean. This script deploys committed HEAD only; uncommitted changes will not be included."
}

$remotes = @((Get-GitOutput -Arguments @("remote")) -split "\r?\n" | Where-Object { $_ })
if ($InstallerRemote -notin $remotes) {
  Write-Step "Adding installer remote $InstallerRemote"
  Invoke-Git -Arguments @("remote", "add", $InstallerRemote, $InstallerRepo)
} else {
  Write-Step "Refreshing installer remote $InstallerRemote"
  Invoke-Git -Arguments @("remote", "set-url", $InstallerRemote, $InstallerRepo)
}

if (-not $SkipPush) {
  $hasInstallerBranch = $false
  $lsRemote = & git ls-remote --heads $InstallerRemote "refs/heads/$InstallerBranch"
  if ($LASTEXITCODE -ne 0) {
    throw "git ls-remote --heads $InstallerRemote refs/heads/$InstallerBranch failed with exit code $LASTEXITCODE"
  }
  if (($lsRemote | Out-String).Trim()) {
    Write-Step "Fetching installer branch metadata"
    Invoke-Git -Arguments @("fetch", "--no-tags", $InstallerRemote, "+refs/heads/${InstallerBranch}:refs/remotes/${InstallerRemote}/${InstallerBranch}")
    $hasInstallerBranch = $true
  }

  if (-not ($AllowAnyBase -or $ForcePush) -and $hasInstallerBranch) {
    $mergeBaseOk = & git merge-base --is-ancestor "refs/remotes/$InstallerRemote/$InstallerBranch" "HEAD"
    if ($LASTEXITCODE -ne 0) {
      throw @"
HEAD is not based on $InstallerRemote/$InstallerBranch.

This device flow expects a TIZI-safe branch derived from $InstallerRemote/$InstallerBranch.
Check out the installer branch first, or rerun with -AllowAnyBase (or -ForcePush) if you really want to override that guard.
"@
    }
  }

  Write-Step "Pushing $headCommitShort to $InstallerRemote/$InstallerBranch"
  $pushArgs = @("push", $InstallerRemote, "HEAD:refs/heads/$InstallerBranch")
  if ($ForcePush) {
    $pushArgs += "--force-with-lease"
  }
  Invoke-Git -Arguments $pushArgs
} else {
  Write-Step "Skipping git push"
}

if ($SkipDeviceInstall) {
  Write-Step "Skipping device install"
  Write-Host "Installer target: $InstallerRepo branch $InstallerBranch"
  Write-Host "Custom software string: $($installerInfo.CustomSoftware)"
  exit 0
}

if (Get-Command Invoke-ForkManagerHostBlobFetch -ErrorAction SilentlyContinue) {
  Invoke-ForkManagerHostBlobFetch -RepoPath (Get-Location).Path
}

Write-Step "Checking adb connection"
if (Get-Command Ensure-AdbSession -ErrorAction SilentlyContinue) {
  $null = Ensure-AdbSession -AdbPath $AdbPath -ProbeShell
}
$devices = Get-AdbOutput -Arguments @("devices") -TimeoutSeconds $AdbProbeTimeoutSeconds
$onlineDevices = @(
  $devices -split "\r?\n" |
    Where-Object { $_ -match "^\S+\s+device$" }
)
if ($onlineDevices.Count -eq 0) {
  throw "No adb device detected"
}

$payloadDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpilot-payload-" + [guid]::NewGuid().ToString("N"))
$DevicePayload = "/data/fork-manager-payload"
$stagingPath = "/data/fork-manager-staging"
Invoke-ForkManagerPreparePayload -ForkKey "openpilot" -RepoPath (Get-Location).Path -Ref $headCommit -OutputDir $payloadDir

$isOffroad = (Get-AdbOutput -Arguments @("exec-out", "cat", "/data/params/d/IsOffroad") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
if ($isOffroad -ne "1") {
  throw "Turn the vehicle ignition fully off before installing. IsOffroad=$isOffroad."
}
$installedAgnosVersion = (Get-AdbOutput -Arguments @("shell", "cat", "/VERSION") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
$hardware = (Get-AdbOutput -Arguments @("shell", "cat", "/sys/firmware/devicetree/base/model") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim().Trim([char]0).Trim().ToLower()
$hardware = ($hardware -replace "comma\s+", "").Trim()
Invoke-ForkManagerCheckCombo -ForkKey "openpilot" -Hardware $hardware -Agnos $installedAgnosVersion

Write-Step "Pushing verified payload and shared install helpers"
Invoke-Adb -Arguments @("shell", "mkdir", "-p", $DevicePayload) -TimeoutSeconds $AdbProbeTimeoutSeconds
Invoke-Adb -Arguments @("push", (Get-ForkManagerDeviceHelperPath -Name "device_install_common.sh"), "/data/device_install_common.sh") -TimeoutSeconds $AdbPushTimeoutSeconds
Invoke-Adb -Arguments @("push", (Get-ForkManagerDeviceHelperPath -Name "device_install_agnos_sync.sh"), "/data/device_install_agnos_sync.sh") -TimeoutSeconds $AdbPushTimeoutSeconds
Invoke-Adb -Arguments @("push", (Get-ForkManagerDeviceHelperPath -Name "fetch_device_blobs.sh"), "/data/fetch_device_blobs.sh") -TimeoutSeconds $AdbPushTimeoutSeconds
Invoke-Adb -Arguments @("push", (Join-Path $payloadDir "source.bundle"), "$DevicePayload/source.bundle") -TimeoutSeconds $AdbPushTimeoutSeconds
Invoke-Adb -Arguments @("push", (Join-Path $payloadDir "artifacts.tar"), "$DevicePayload/artifacts.tar") -TimeoutSeconds $AdbPushTimeoutSeconds
Invoke-Adb -Arguments @("push", (Join-Path $payloadDir "install_manifest.json"), "$DevicePayload/install_manifest.json") -TimeoutSeconds $AdbPushTimeoutSeconds

$deviceInstallCommand = @("shell", "env") + @(
  "FORK_KEY=openpilot",
  "DEVICE_PATH=$DevicePath",
  "BACKUP_PATH=$BackupPath",
  "STAGING_PATH=$stagingPath",
  "CONTINUE_PATH=$ContinuePath",
  "BUNDLE_PATH=$DevicePayload/source.bundle",
  "ARTIFACTS_TAR=$DevicePayload/artifacts.tar",
  "MANIFEST_PATH=$DevicePayload/install_manifest.json",
  "INSTALLER_BRANCH=$InstallerBranch"
) + @("sh", "/data/device_install_common.sh")
Write-Step "Staging payload without disrupting the live installation"
Invoke-Adb -Arguments ($deviceInstallCommand + @("stage")) -TimeoutSeconds $AdbInstallTimeoutSeconds
$isOffroad = (Get-AdbOutput -Arguments @("exec-out", "cat", "/data/params/d/IsOffroad") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
if ($isOffroad -ne "1") { throw "Vehicle is no longer offroad; activation blocked." }

$installStatus = "staged"
$safeDirectory = "safe.directory=$DevicePath"
try {
  Write-Step "Activating staged installation"
  Invoke-Adb -Arguments ($deviceInstallCommand + @("activate")) -TimeoutSeconds $AdbInstallTimeoutSeconds
  $installStatus = "activated"
  $got = (Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "rev-parse", "HEAD") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
  if ($got -ne $headCommit) { throw "Device commit $got != $headCommit" }
  if ($SkipReboot) {
    Write-Host "Status: staged; runtime unverified (SkipReboot)."
    $installStatus = "staged; runtime unverified"
  } else {
    if (Get-Command Start-InstalledSoftware -ErrorAction SilentlyContinue) { Start-InstalledSoftware }
    if (-not (Wait-ForSoftwareReady)) {
      throw "openpilot failed sustained offroad health."
    }
    $installStatus = "healthy"
  }
} catch {
  $activationError = $_.Exception.Message
  Write-Warning "Activation/health failed; rolling back. $activationError"
  try {
    Invoke-Adb -Arguments ($deviceInstallCommand + @("rollback")) -TimeoutSeconds $AdbInstallTimeoutSeconds
    if (-not $SkipReboot) {
      Start-InstalledSoftware
      $installStatus = "rolled back and restarted"
    } else {
      $installStatus = "rolled back"
    }
  } catch { $installStatus = "recovery required" }
  throw "Install did not complete ($installStatus). $activationError"
}
Write-Step "Verifying deployed branch"
$deviceBranch = (Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "branch", "--show-current") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
$deviceCommit = (Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "rev-parse", "--short", "HEAD") -TimeoutSeconds $AdbProbeTimeoutSeconds).Trim()
$deviceRemote = Get-AdbOutput -Arguments @("shell", "git", "-c", $safeDirectory, "-C", $DevicePath, "remote", "-v") -TimeoutSeconds $AdbProbeTimeoutSeconds
$pandaStatus = Get-DevicePandaCounts

if (($pandaStatus.PandaCount + $pandaStatus.DfuCount) -eq 0) {
  Write-Warning @"
OpenPilot is installed, but the device currently sees no panda hardware.

If the comma is booted only from USB power, or the harness/vehicle ignition is off, the UI can show "update required"
until the panda is visible again. Boot the comma on normal car/harness power, then reconnect USB data after the normal boot
screen appears if needed.
"@
}

Write-Host ""
Write-Host "Deploy complete." -ForegroundColor Green
Write-Host "Local branch:   $currentBranch"
Write-Host "Local commit:   $headCommitShort"
Write-Host "Device branch:  $deviceBranch"
Write-Host "Device commit:  $deviceCommit"
Write-Host "Visible pandas: $($pandaStatus.PandaCount)"
Write-Host "DFU pandas:     $($pandaStatus.DfuCount)"
Write-Host "Installer repo: $InstallerRepo"
Write-Host "Remote state:"
Write-Host $deviceRemote
Write-Host ""
Write-Host "Future custom software string: $($installerInfo.CustomSoftware)"

if (Get-Command Finalize-AdbSession -ErrorAction SilentlyContinue) {
  # Best-effort on success path; early failures before ADB may skip this.
  Finalize-AdbSession -AdbPath $AdbPath
}
