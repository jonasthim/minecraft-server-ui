# Run as Administrator. A dedicated unprivileged service account is required.
# Supply a PSCredential created interactively with Get-Credential; no passwords
# are embedded in command lines, application config, or generated script files.
#
# Lifecycle verbs (default -Action Install keeps the original first-install
# behaviour and parameters):
#   Install   -Binary <exe> -Credential <cred> [-DataDir] [-UpdaterBinary]
#   Upgrade   -Binary <exe> [-UpdaterBinary <exe>]   stop, replace, health-check, roll back on failure
#   Check                                            read-only report; non-zero exit on any failure
#   Uninstall [-RemoveData -ConfirmRemoveData]       remove services and executables; data kept by default
#   Recover   [-Binary <exe>] [-Credential <cred>]   restore executable and/or service, then health-check
# The manager owns backups. Take a manager backup before Upgrade; this script
# never reads, rewrites or rewinds data directory contents except -RemoveData.
param(
 [string]$Binary = '',
 [System.Management.Automation.PSCredential]$Credential,
 [string]$DataDir = 'C:\ProgramData\MinecraftUI',
 [string]$UpdaterBinary = '',
 [ValidateSet('Install','Upgrade','Check','Uninstall','Recover')][string]$Action = 'Install',
 [switch]$RemoveData,
 [switch]$ConfirmRemoveData,
 [ValidateRange(10,600)][int]$HealthTimeoutSeconds = 90
)
$ErrorActionPreference = 'Stop'
$target = 'C:\Program Files\MinecraftUI'
$canonicalData = 'C:\ProgramData\MinecraftUI'
$updaterState = 'C:\ProgramData\MinecraftUIUpdate'
$serviceName = 'MinecraftUI'
$updaterService = 'MinecraftUIUpdater'
$probeService = 'MinecraftUIUpdateProbe'
$serviceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\MinecraftUI'
$managerExe = Join-Path $target 'minecraft-ui.exe'
$updaterExe = Join-Path $target 'selfupdate.exe'
$expectedPath = '"' + $managerExe + '" serve'
# The native self-updater owns minecraft-ui.exe.previous/.next as its own
# activation scratch and refuses activation while they exist. Installer
# rollback copies therefore use distinct names.
$rollbackSuffix = '.install-previous'
$stagingSuffix = '.install-next'
function Test-AbsolutePath([string]$Value) {
 # PowerShell single quotes preserve regex backslashes. A separator class
 # needs \\ to represent a literal backslash; \/ alone matches only slash.
 $drive = '^[A-Za-z]:[\\/][^<>:"|?*\x00-\x1F]*\z'
 # Require both UNC server/share components; reject device namespaces and
 # invalid Windows filename characters rather than accepting a root prefix.
 $unc = '^\\\\(?!\.{1,2}[\\/])[^\\/:*?"<>|\x00-\x1F]+[\\/](?!\.{1,2}(?:[\\/]|\z))[^\\/:*?"<>|\x00-\x1F]+(?:[\\/][^<>:"|?*\x00-\x1F]*)?\z'
 return ($Value -match $drive -or $Value -match $unc)
}
# Pure helper: map the service MINECRAFT_UI_ADDR value to a loopback-reachable
# health URL, or $null when the value is not a plain host:port.
function Resolve-HealthUrl([string]$Address) {
 if ($Address -notmatch '^(?<host>\[[0-9A-Fa-f:.]{2,45}\]|[A-Za-z0-9.\-]{0,253}):(?<port>[0-9]{1,5})\z') { return $null }
 $port = [int]$Matches['port']
 if ($port -lt 1 -or $port -gt 65535) { return $null }
 $hostPart = $Matches['host']
 if ($hostPart -eq '' -or $hostPart -eq '0.0.0.0') { $hostPart = '127.0.0.1' }
 if ($hostPart -eq '[::]') { $hostPart = '[::1]' }
 return ('http://' + $hostPart + ':' + $port + '/healthz')
}
# Pure helper: an x64 PE image that is a regular file, not a reparse point.
function Test-PeExecutable([string]$Path) {
 try {
  $item = Get-Item -LiteralPath $Path -Force
  if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
  $stream = [IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
  try {
   if ($stream.Length -lt 512) { return $false }
   $reader = New-Object IO.BinaryReader($stream)
   if ($reader.ReadUInt16() -ne 0x5A4D) { return $false }
   $stream.Position = 0x3C
   $offset = $reader.ReadInt32()
   if ($offset -lt 64 -or $offset -gt ($stream.Length - 24)) { return $false }
   $stream.Position = $offset
   if ($reader.ReadUInt32() -ne 0x00004550) { return $false }
   return ($reader.ReadUInt16() -eq 0x8664)
  } finally { $stream.Dispose() }
 } catch { return $false }
}
# Runs '<exe> version' with a bound and returns the reported version or $null.
function Get-BinaryVersion([string]$Path, [string]$Product) {
 if (-not (Test-PeExecutable $Path)) { return $null }
 $info = New-Object Diagnostics.ProcessStartInfo
 $info.FileName = $Path
 $info.Arguments = 'version'
 $info.UseShellExecute = $false
 $info.CreateNoWindow = $true
 $info.RedirectStandardOutput = $true
 $info.RedirectStandardError = $true
 try {
  $process = [Diagnostics.Process]::Start($info)
 } catch { return $null }
 try {
  $stdout = $process.StandardOutput.ReadToEndAsync()
  $null = $process.StandardError.ReadToEndAsync()
  if (-not $process.WaitForExit(15000)) { try { $process.Kill() } catch {} ; return $null }
  $process.WaitForExit()
  if ($process.ExitCode -ne 0) { return $null }
  $text = $stdout.Result.Trim()
  if ($text -cmatch ('^' + [regex]::Escape($Product) + ' ([A-Za-z0-9.+\-]{1,64})\z')) { return $Matches[1] }
  return $null
 } finally { $process.Dispose() }
}
function Get-ServiceEnvironment {
 $result = @{ DataDir = $null; Address = '127.0.0.1:8080'; Valid = $false }
 try { $values = @((Get-ItemProperty -LiteralPath $serviceKey -Name Environment -ErrorAction Stop).Environment) } catch { return $result }
 foreach ($value in $values) {
  if ($value -like 'MINECRAFT_UI_DATA_DIR=*') { $result.DataDir = $value.Substring(22) }
  elseif ($value -like 'MINECRAFT_UI_ADDR=*') { $result.Address = $value.Substring(18) }
 }
 $result.Valid = ($null -ne $result.DataDir -and (Test-AbsolutePath $result.DataDir) -and $null -ne (Resolve-HealthUrl $result.Address))
 return $result
}
function Test-Health([string]$Url) {
 try {
  $response = Invoke-RestMethod -Uri $Url -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
  return ($response.status -eq 'ok')
 } catch { return $false }
}
function Wait-Health([string]$Url, [int]$Seconds) {
 $clock = [Diagnostics.Stopwatch]::StartNew()
 while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
  if (Test-Health $Url) { return $true }
  $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
  # A manager that already exited cannot become healthy; do not wait it out.
  if ($clock.Elapsed.TotalSeconds -gt 10 -and $service -and $service.Status -eq 'Stopped') { return $false }
  Start-Sleep -Seconds 2
 }
 return $false
}
function Stop-ManagedService([string]$Name, [int]$Seconds = 180) {
 $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
 if (-not $service) { return }
 try {
  if ($service.Status -ne 'Stopped' -and $service.Status -ne 'StopPending') { $service.Stop() }
  # Native shutdown drains HTTP and waits for every managed JVM (up to 110 s).
  $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds($Seconds))
 } catch {
  throw ("Service $Name did not reach Stopped within $Seconds seconds.")
 } finally { $service.Dispose() }
}
function Get-InstalledProcesses {
 $prefix = $target + '\'
 return @(Get-CimInstance Win32_Process -Filter "Name LIKE '%.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) })
}
function Wait-InstalledProcessesExit([int]$Seconds = 120) {
 $clock = [Diagnostics.Stopwatch]::StartNew()
 while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
  if ((Get-InstalledProcesses).Count -eq 0) { return $true }
  Start-Sleep -Seconds 2
 }
 return ((Get-InstalledProcesses).Count -eq 0)
}
function Get-Sha256([string]$Path) { return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash }
# Executables inherit the protected Program Files ACL (service account RX
# only) and are owned by Administrators, matching first install.
function Set-ExecutableSecurity([string]$Path) {
 & icacls.exe $Path '/reset' | Out-Null
 if ($LASTEXITCODE -ne 0) { throw "Executable ACL reset failed for $Path." }
 & icacls.exe $Path '/setowner' 'BUILTIN\Administrators' | Out-Null
 if ($LASTEXITCODE -ne 0) { throw "Executable ownership failed for $Path." }
}
# Stage inside the target directory, verify, then rename over the destination.
function Install-ExecutableFile([string]$Source, [string]$Destination) {
 $staging = $Destination + $stagingSuffix
 if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Force }
 $expected = Get-Sha256 $Source
 Copy-Item -LiteralPath $Source -Destination $staging
 if ((Get-Sha256 $staging) -ne $expected) { Remove-Item -LiteralPath $staging -Force; throw "Staged copy of $Destination failed verification." }
 Set-ExecutableSecurity $staging
 Move-Item -LiteralPath $staging -Destination $Destination -Force
 if ((Get-Sha256 $Destination) -ne $expected) { throw "Replaced $Destination failed verification." }
}
function Get-SidOf($Identity) {
 try { return $Identity.Translate([Security.Principal.SecurityIdentifier]).Value } catch { return [string]$Identity }
}
# Visit the root and every entry below it without following reparse points.
# Each directory's attribute is re-read immediately before it is enumerated.
# Reparse entries are passed to $OnLink (never enumerated or modified through);
# everything else to $OnEntry. Returns nothing.
function Invoke-TreeNoFollow([string]$Root, [scriptblock]$OnEntry, [scriptblock]$OnLink) {
 $stack = New-Object 'System.Collections.Generic.Stack[string]'
 $stack.Push([IO.Path]::GetFullPath($Root))
 while ($stack.Count -gt 0) {
  $dir = $stack.Pop()
  $attributes = [IO.File]::GetAttributes($dir)
  if ($attributes -band [IO.FileAttributes]::ReparsePoint) { & $OnLink $dir $true; continue }
  & $OnEntry $dir $true
  foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
   $attributes = [IO.File]::GetAttributes($entry)
   $isDir = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
   if ($attributes -band [IO.FileAttributes]::ReparsePoint) { & $OnLink $entry $isDir }
   elseif ($isDir) { $stack.Push($entry) }
   else { & $OnEntry $entry $false }
  }
 }
}
# Remove explicit ACEs of every SID outside $Allowed and move ownership held by
# such a SID to $OwnerSid, on every entry of the tree, without following links.
# icacls runs per entry with /L (act on the entry itself) and without /T, so it
# can never traverse a junction. Returns the number of links left untouched.
function Repair-TreeAccess([string]$Root, [string[]]$Allowed, [string]$OwnerSid) {
 $script:repairLinks = 0
 $script:repairAllowed = $Allowed
 $script:repairOwner = $OwnerSid
 Invoke-TreeNoFollow $Root {
  param($Path, $IsDir)
  $acl = $null
  try { $acl = Get-Acl -LiteralPath $Path } catch {}
  if (-not $acl) {
   # Unreadable DACL: take ownership first (icacls enables the privilege).
   & icacls.exe $Path '/setowner' ('*' + $script:repairOwner) '/C' '/L' | Out-Null
   if ($LASTEXITCODE -ne 0) { throw "Could not take ownership of $Path." }
   $acl = Get-Acl -LiteralPath $Path
  }
  $owner = $null
  try { $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value } catch {}
  if ($owner -notin $script:repairAllowed) {
   & icacls.exe $Path '/setowner' ('*' + $script:repairOwner) '/C' '/L' | Out-Null
   if ($LASTEXITCODE -ne 0) { throw "Could not reset ownership of $Path." }
  }
  $stale = @()
  foreach ($rule in $acl.Access) {
   if ($rule.IsInherited) { continue }
   $sid = Get-SidOf $rule.IdentityReference
   if ($sid -notin $script:repairAllowed -and $sid -match '^S-1-[0-9-]+\z' -and $sid -notin $stale) { $stale += $sid }
  }
  foreach ($sid in $stale) {
   & icacls.exe $Path '/remove' ('*' + $sid) '/C' '/L' | Out-Null
   if ($LASTEXITCODE -ne 0) { throw "Could not remove stale ACE $sid from $Path." }
  }
 } {
  param($Path, $IsDir)
  $script:repairLinks++
 }
 return $script:repairLinks
}
# SIDs that must never be terminated or stripped as a "service account": the
# invoking administrator and direct members of local Administrators.
function Get-ProtectedSids {
 $sids = @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
 try { $sids += @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { if ($_.SID) { $_.SID.Value } }) } catch {}
 return $sids
}
# Step 2 of every repair: protected DACL holding only Administrators and
# SYSTEM, owner Administrators, before any recursive walk.
function Lock-RootToAdministrators([string]$Root) {
 if ([IO.File]::GetAttributes($Root) -band [IO.FileAttributes]::ReparsePoint) { throw "$Root is a reparse point; refusing to change security through it." }
 & icacls.exe $Root '/setowner' '*S-1-5-32-544' '/L' | Out-Null
 if ($LASTEXITCODE -ne 0) { throw "Could not set Administrators ownership on $Root." }
 & icacls.exe $Root '/inheritance:r' '/grant:r' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '/L' | Out-Null
 if ($LASTEXITCODE -ne 0) { throw "Could not lock $Root to Administrators." }
 $others = @()
 foreach ($rule in (Get-Acl -LiteralPath $Root).Access) {
  $sid = Get-SidOf $rule.IdentityReference
  if ($sid -notin @('S-1-5-18','S-1-5-32-544') -and $sid -match '^S-1-[0-9-]+\z' -and $sid -notin $others) { $others += $sid }
 }
 foreach ($sid in $others) {
  & icacls.exe $Root '/remove' ('*' + $sid) '/L' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not remove $sid from $Root." }
 }
}
# Read-only survey of a tree that never follows reparse points: the reparse
# entries found (the root included), and the SIDs owning or holding an explicit
# ACE on any other entry. Without -Strict an unreadable directory or ACL is
# counted and skipped; with -Strict it throws.
function Get-TreeSurvey([string]$Root, [switch]$Strict) {
 $links = New-Object 'System.Collections.Generic.List[string]'
 $sids = New-Object 'System.Collections.Generic.HashSet[string]'
 $unreadable = 0
 $addSids = {
  param($Path)
  try { $acl = Get-Acl -LiteralPath $Path } catch { if ($Strict) { throw "Could not read the ACL of $Path." }; return 1 }
  try { $null = $sids.Add($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) } catch {}
  foreach ($rule in $acl.Access) { if (-not $rule.IsInherited) { $null = $sids.Add((Get-SidOf $rule.IdentityReference)) } }
  return 0
 }
 $stack = New-Object 'System.Collections.Generic.Stack[string]'
 $stack.Push([IO.Path]::GetFullPath($Root))
 while ($stack.Count -gt 0) {
  $dir = $stack.Pop()
  if ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint) { $links.Add($dir); continue }
  $unreadable += (& $addSids $dir)
  try { $children = @([IO.Directory]::EnumerateFileSystemEntries($dir)) }
  catch { if ($Strict) { throw "Could not enumerate $dir." }; $unreadable++; continue }
  foreach ($entry in $children) {
   $attributes = [IO.File]::GetAttributes($entry)
   if ($attributes -band [IO.FileAttributes]::ReparsePoint) { $links.Add($entry) }
   elseif ($attributes -band [IO.FileAttributes]::Directory) { $stack.Push($entry) }
   else { $unreadable += (& $addSids $entry) }
  }
 }
 return [pscustomobject]@{ Links = $links.ToArray(); Sids = @($sids); Unreadable = $unreadable }
}
# Reparse points (junctions, symbolic links, mount points) anywhere in a data
# or updater-state tree are a hard failure: the installer never follows,
# modifies or trusts them. Refuses before any security change; returns the
# survey (its SIDs feed the process termination of step 1).
function Assert-TreeHasNoReparsePoints([string]$Root) {
 $survey = Get-TreeSurvey $Root
 if ($survey.Links.Count -gt 0) {
  throw ("$Root contains $($survey.Links.Count) junction/symbolic link/mount point(s), first $($survey.Links[0]). Remove them (as links) and re-run; its security was not changed.")
 }
 return $survey
}
# Non-administrator account SIDs from a survey: candidates for termination.
function Select-ForeignAccountSids([string[]]$Sids, [string[]]$Protected) {
 return @($Sids | Where-Object { $_ -match '^S-1-5-21-' -and $_ -notin $Protected } | Select-Object -Unique)
}
# Shared by Install, Recover and Uninstall -RemoveData. Returns $null when
# $Path may become (or be deleted as) the manager data directory, otherwise the
# reason. Refused: non-absolute paths, drive and share roots, 8.3 short names
# (they defeat the comparisons below), the Windows, Program Files,
# ProgramData and Users directories, anything inside Windows or Program Files,
# the install or updater-state directory or anything inside them, an ancestor
# of any of those, any existing ancestor that is a reparse point, and an
# existing non-empty directory that is neither the canonical data directory nor
# contains manager.db.
function Get-DataPathRefusal([string]$Path) {
 if (-not (Test-AbsolutePath $Path)) { return 'is not an absolute path' }
 $full = [IO.Path]::GetFullPath($Path).TrimEnd('\','/')
 if ($full.Length -le 3 -or $full -match '^\\\\[^\\]+\\[^\\]+\z') { return 'is a drive or share root' }
 if ($full -match '~[0-9]') { return 'contains an 8.3 short name; use the long path' }
 $systemDrive = if ($env:SystemDrive) { $env:SystemDrive } else { 'C:' }
 $noDescendants = @($env:SystemRoot,$env:ProgramFiles,${env:ProgramFiles(x86)},$env:ProgramW6432,$target,$updaterState)
 foreach ($system in @($noDescendants + @($env:ProgramData,(Join-Path $systemDrive 'Users')))) {
  if (-not $system) { continue }
  $protected = [IO.Path]::GetFullPath($system).TrimEnd('\')
  if ($full -ieq $protected -or $protected.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return "is or contains $protected" }
  if ($system -in $noDescendants -and $full.StartsWith($protected + '\', [StringComparison]::OrdinalIgnoreCase)) { return "is inside $protected" }
 }
 # A junction above the data directory would redirect every later operation.
 $ancestor = $full
 while ($ancestor) {
  if (Test-Path -LiteralPath $ancestor) {
   if ([IO.File]::GetAttributes($ancestor) -band [IO.FileAttributes]::ReparsePoint) { return "has a reparse point at $ancestor" }
  }
  $ancestor = [IO.Path]::GetDirectoryName($ancestor)
 }
 if (Test-Path -LiteralPath $full) {
  if (-not (Test-Path -LiteralPath $full -PathType Container)) { return 'exists and is not a directory' }
  $empty = @([IO.Directory]::EnumerateFileSystemEntries($full) | Select-Object -First 1).Count -eq 0
  $managed = ($full -ieq $canonicalData) -or (Test-Path -LiteralPath (Join-Path $full 'manager.db')) -or $empty
  if (-not $managed) { return 'is an existing non-empty directory that is not the canonical data directory and holds no manager.db' }
 }
 return $null
}
function Assert-DataPathAllowed([string]$Path) {
 $reason = Get-DataPathRefusal $Path
 if ($reason) { throw "Refusing data directory ${Path}: it $reason. Nothing was changed." }
}
# Repair ordering, shared by Install, Recover and Uninstall -RemoveData:
#  0. (Install/Recover) any reparse point in the data tree refuses before any
#     change; one appearing during the walk is a hard failure too;
#  1. services stopped (caller) and every process of the old and new service
#     account SIDs, and of any account owning or holding an explicit ACE in
#     the data tree, terminated;
#  2. root locked to Administrators/SYSTEM (owner Administrators);
#  3. per-entry walk that never follows reparse points (re-checked before each
#     enumeration) removes stale explicit ACEs and stale ownership;
#  4. only then the current account is granted on the root, reaching children
#     through inheritance alone, never per entry;
#  5. (Install/Recover) foreign processes terminated again and the whole data
#     tree verified: no reparse point, no foreign owner or explicit ACE.
# With no process running as either account and the root locked first, no
# unprivileged principal can modify or swap entries while the path-based
# per-entry icacls (/L, never /T) runs, so a handle-based rewrite is not
# needed. Out of scope: another administrator starting a process as the
# account (for example a scheduled task) during the walk.
function Set-InstallAcls([string]$AccountName, [string]$Data) {
 $accountSid = ([Security.Principal.NTAccount]::new($AccountName)).Translate([Security.Principal.SecurityIdentifier]).Value
 $protected = Get-ProtectedSids
 if ($accountSid -in $protected) { throw 'The service account must not be the invoking user or a member of Administrators.' }
 # 1. Old account SIDs: every non-administrator principal on either root.
 $candidates = @($accountSid)
 foreach ($root in @($target,$Data)) {
  if (-not (Test-Path -LiteralPath $root)) { continue }
  $acl = Get-Acl -LiteralPath $root
  foreach ($rule in $acl.Access) { $candidates += (Get-SidOf $rule.IdentityReference) }
  try { $candidates += $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value } catch {}
 }
 # Every account owning or holding an explicit ACE anywhere in data (for
 # example a user who pre-created it) is terminated too, so none keeps an open
 # handle into the tree. A reparse point in data refuses before any change.
 $survey = Assert-TreeHasNoReparsePoints $Data
 $candidates += $survey.Sids
 $candidates = Select-ForeignAccountSids $candidates $protected
 Stop-ManagedService $probeService
 $left = Stop-ProcessesOwnedBy $candidates
 if ($left -gt 0) { throw "$left process(es) of the old or new service account are still running; refusing to change ACLs." }
 $adminsOnly = @('S-1-5-18','S-1-5-32-544')
 $allowed = @('S-1-5-18','S-1-5-32-544',$accountSid)
 # Under Program Files the account never owns an entry or holds an explicit
 # ACE; it gets RX only through inheritance from the root. In data its own
 # explicit ACEs (manager private directories) and ownership are kept.
 foreach ($pair in @(@($target,'RX',$adminsOnly),@($Data,'M',$allowed))) {
  $root = $pair[0]
  Lock-RootToAdministrators $root
  # 3. Owners and explicit ACEs outside the tree's allowed set are removed;
  # stale owners pass to Administrators.
  $links = Repair-TreeAccess $root $pair[2] 'S-1-5-32-544'
  if ($links -gt 0) { throw "$links junction/symbolic link(s) appeared in $root during the walk; it was left locked to Administrators. Remove them (as links) and re-run." }
  # 4. Inherited grant on the root only. The service account can modify only
  # data, never the executable.
  & icacls.exe $root '/grant:r' ('*' + $accountSid + ':(OI)(CI)' + $pair[1]) '/L' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not grant the service account on $root." }
  foreach ($rule in (Get-Acl -LiteralPath $root).Access) {
   if ((Get-SidOf $rule.IdentityReference) -notin $allowed) { throw "Unexpected principal $($rule.IdentityReference) remains on $root." }
  }
 }
 # 5. Terminate again anything started during the walk, then verify the whole
 # data tree: no reparse point, no owner or explicit ACE outside the allowed set.
 $left = Stop-ProcessesOwnedBy @($candidates | Where-Object { $_ -ne $accountSid })
 if ($left -gt 0) { throw "$left process(es) of a foreign account started during the ACL repair." }
 $after = Get-TreeSurvey $Data -Strict
 if ($after.Links.Count -gt 0) { throw "A reparse point appeared in $Data during the ACL repair: $($after.Links[0])." }
 $foreign = @($after.Sids | Where-Object { $_ -match '^S-1-[0-9-]+\z' -and $_ -notin $allowed })
 if ($foreign.Count -gt 0) { throw "Foreign owner or explicit ACE ($($foreign[0])) remains in $Data after the ACL repair." }
}
# Updater state is private to Administrators and the LocalSystem updater, which
# sets owners there but never explicit DACLs. A pre-existing tree (kept by
# Uninstall, or pre-created by another user) is fully re-locked: refuse any
# reparse point, terminate every non-administrator account owning or holding an
# explicit ACE in it, lock the root, then per entry (icacls /L, never /T) set
# Administrators as owner and /reset the DACL to the inherited
# Administrators/SYSTEM ACEs, removing every explicit ACE including protected
# DACLs. Terminate again (including accounts only visible once an unreadable
# entry was taken over) and verify the whole tree.
function Lock-UpdaterStateTree([string]$Root) {
 $protected = Get-ProtectedSids
 $survey = Assert-TreeHasNoReparsePoints $Root
 $foreign = Select-ForeignAccountSids $survey.Sids $protected
 $left = Stop-ProcessesOwnedBy $foreign
 if ($left -gt 0) { throw "$left process(es) of an account with access to $Root are still running; refusing to change ACLs." }
 Lock-RootToAdministrators $Root
 $script:stateRoot = [IO.Path]::GetFullPath($Root)
 $script:stateLinks = 0
 $script:stateSids = New-Object 'System.Collections.Generic.HashSet[string]'
 Invoke-TreeNoFollow $Root {
  param($Path, $IsDir)
  try { $null = $script:stateSids.Add((Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value) } catch {}
  & icacls.exe $Path '/setowner' '*S-1-5-32-544' '/C' '/L' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not set Administrators ownership on $Path." }
  # Readable now that Administrators own it: record who had access.
  foreach ($rule in (Get-Acl -LiteralPath $Path).Access) { if (-not $rule.IsInherited) { $null = $script:stateSids.Add((Get-SidOf $rule.IdentityReference)) } }
  if ($Path -ne $script:stateRoot) {
   & icacls.exe $Path '/reset' '/C' '/L' | Out-Null
   if ($LASTEXITCODE -ne 0) { throw "Could not reset the ACL of $Path." }
  }
 } {
  param($Path, $IsDir)
  $script:stateLinks++
 }
 if ($script:stateLinks -gt 0) { throw "$($script:stateLinks) junction/symbolic link(s) appeared in $Root during the walk; it was left locked to Administrators. Remove them (as links) and re-run." }
 $left = Stop-ProcessesOwnedBy (Select-ForeignAccountSids (@($foreign) + @($script:stateSids)) $protected)
 if ($left -gt 0) { throw "$left process(es) of a foreign account started during the updater state repair." }
 $after = Get-TreeSurvey $Root -Strict
 if ($after.Links.Count -gt 0) { throw "A reparse point appeared in $Root during the repair: $($after.Links[0])." }
 $bad = @($after.Sids | Where-Object { $_ -match '^S-1-[0-9-]+\z' -and $_ -notin @('S-1-5-18','S-1-5-32-544') })
 if ($bad.Count -gt 0) { throw "Foreign owner or explicit ACE ($($bad[0])) remains in $Root after the repair." }
}
# Before an administrator deletes a tree the service account could write:
# the same steps 2-3 with no account re-granted. The caller has already
# stopped the services and terminated the account's processes (step 1).
function Lock-TreeToAdministrators([string]$Root) {
 Lock-RootToAdministrators $Root
 $null = Repair-TreeAccess $Root @('S-1-5-18','S-1-5-32-544') 'S-1-5-32-544'
}
# Delete a directory tree without ever following a junction, symbolic link or
# other reparse point: links are removed as links, then plain entries
# bottom-up. Returns the number of links removed.
function Remove-TreeNoFollow([string]$Root) {
 $rootItem = Get-Item -LiteralPath $Root -Force
 if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$Root is itself a reparse point; refusing to delete through it." }
 $script:removeLinks = 0
 $script:removeDirs = New-Object 'System.Collections.Generic.List[string]'
 Invoke-TreeNoFollow $rootItem.FullName {
  param($Path, $IsDir)
  if ($IsDir) { $script:removeDirs.Add($Path); return }
  $attributes = [IO.File]::GetAttributes($Path)
  if ($attributes -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($Path, ($attributes -band (-bnot [IO.FileAttributes]::ReadOnly))) }
  [IO.File]::Delete($Path)
 } {
  param($Path, $IsDir)
  # Removes only the link itself; never enumerates the target.
  if ($IsDir) { [IO.Directory]::Delete($Path,$false) } else { [IO.File]::Delete($Path) }
  $script:removeLinks++
 }
 for ($i = $script:removeDirs.Count - 1; $i -ge 0; $i--) {
  $dir = $script:removeDirs[$i]
  $attributes = [IO.File]::GetAttributes($dir)
  if ($attributes -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($dir,$false); $script:removeLinks++; continue }
  if ($attributes -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($dir, ($attributes -band (-bnot [IO.FileAttributes]::ReadOnly))) }
  [IO.Directory]::Delete($dir,$false)
 }
 return $script:removeLinks
}
# Terminate every process owned by one of $Sids (bounded; returns survivors).
function Stop-ProcessesOwnedBy([string[]]$Sids) {
 if (-not $Sids -or $Sids.Count -eq 0) { return 0 }
 foreach ($process in @(Get-CimInstance Win32_Process)) {
  try { $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop } catch { continue }
  if ($owner.ReturnValue -eq 0 -and $owner.Sid -in $Sids) {
   try { Stop-Process -Id $process.ProcessId -Force -ErrorAction Stop } catch {}
  }
 }
 Start-Sleep -Seconds 2
 $left = 0
 foreach ($process in @(Get-CimInstance Win32_Process)) {
  try { $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop } catch { continue }
  if ($owner.ReturnValue -eq 0 -and $owner.Sid -in $Sids) { $left++ }
 }
 return $left
}
function Test-UnprivilegedAccountName([string]$Name) {
 return ($Name -notmatch '^(LocalSystem|NT AUTHORITY\\SYSTEM|Administrator)$')
}
function Resolve-AccountSid([string]$AccountName) {
 if ([string]::IsNullOrWhiteSpace($AccountName)) { return $null }
 # SCM may represent a local account as .\user instead of MACHINE\user.
 if ($AccountName.StartsWith('.\', [StringComparison]::Ordinal)) { $AccountName = $env:COMPUTERNAME + '\' + $AccountName.Substring(2) }
 if ($AccountName -ieq 'LocalSystem') { return 'S-1-5-18' }
 try { return ([Security.Principal.NTAccount]::new($AccountName)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return $null }
}
function Test-UpdaterJournalPending {
 return (Test-Path -LiteralPath (Join-Path $updaterState 'activation.json'))
}
function Assert-Elevated {
 $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
 if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run from an elevated Administrator session.' }
}
# Remove a service and wait until SCM no longer lists it. Returns $true when gone.
function Remove-ManagedService([string]$Name) {
 if (-not (Get-Service -Name $Name -ErrorAction SilentlyContinue)) { return $true }
 & sc.exe delete $Name | Out-Null
 for ($i = 0; $i -lt 15; $i++) {
  [GC]::Collect(); [GC]::WaitForPendingFinalizers()
  & sc.exe query $Name | Out-Null
  if ($LASTEXITCODE -eq 1060) { return $true }
  Start-Sleep -Seconds 2
 }
 return $false
}
function Start-ManagerService {
 try { Start-Service -Name $serviceName -ErrorAction Stop; return $true } catch { return $false }
}

function Invoke-Install {
 if (-not $Binary -or -not $Credential) { throw 'Install requires -Binary and -Credential.' }
 if (-not (Test-AbsolutePath $Binary) -or -not (Test-AbsolutePath $DataDir)) { throw 'Absolute paths required.' }
 if (-not (Test-UnprivilegedAccountName $Credential.UserName)) { throw 'Use a dedicated unprivileged account.' }
 if (Get-Service -Name MinecraftUI -ErrorAction SilentlyContinue) { throw 'Service already exists. Use -Action Upgrade (or Check/Recover/Uninstall).' }
 # Refuse before creating anything: an unsafe data path, or a reparse point in
 # a pre-existing data or updater-state tree. Set-InstallAcls and
 # Lock-UpdaterStateTree re-check under lock.
 Assert-DataPathAllowed $DataDir
 if (Test-Path -LiteralPath $DataDir) { $null = Assert-TreeHasNoReparsePoints $DataDir }
 if ($UpdaterBinary -and (Test-Path -LiteralPath $updaterState)) { $null = Assert-TreeHasNoReparsePoints $updaterState }
 New-Item -ItemType Directory -Force -Path $target,$DataDir | Out-Null
 Copy-Item -LiteralPath $Binary -Destination $managerExe
 Set-InstallAcls $Credential.UserName $DataDir
 New-Service -Name MinecraftUI -DisplayName 'Minecraft Server UI' -BinaryPathName $expectedPath -Credential $Credential -StartupType Automatic
 # Environment is scoped to this service. User must have 'Log on as a service'.
 New-ItemProperty -Path $serviceKey -Name Environment -PropertyType MultiString -Value @("MINECRAFT_UI_DATA_DIR=$DataDir",'MINECRAFT_UI_ADDR=127.0.0.1:8080') -Force | Out-Null
 Write-Output 'Installed without starting. Verify service logon rights and local policy, then Start-Service MinecraftUI.'

 # Optional bounded LocalSystem update service. The manager keeps RX on binaries;
 # neither JVMs nor the manager receive Program Files write or SCM privileges.
 if ($UpdaterBinary) {
  if ($DataDir -cne 'C:\ProgramData\MinecraftUI') { throw 'Self-update requires the canonical native data directory.' }
  if (-not (Test-AbsolutePath $UpdaterBinary)) { throw 'Absolute updater binary path required.' }
  if (Get-Service -Name MinecraftUIUpdater,MinecraftUIUpdateProbe -ErrorAction SilentlyContinue) { throw 'Updater/probe service already exists; use reviewed maintenance.' }
  $control = Join-Path $DataDir 'selfupdate\control'
  # Never reuse a pre-existing state tree as found: re-lock all of it before
  # creating anything inside. Without -Force New-Item refuses a racing entry.
  if (-not (Test-Path -LiteralPath $updaterState)) { New-Item -ItemType Directory -Path $updaterState | Out-Null }
  Lock-UpdaterStateTree $updaterState
  New-Item -ItemType Directory -Force -Path (Join-Path $updaterState 'stages'),$control,(Join-Path $DataDir 'selfupdate\stages') | Out-Null
  Copy-Item -LiteralPath $UpdaterBinary -Destination $updaterExe
  Copy-Item -LiteralPath $managerExe -Destination (Join-Path $target 'minecraft-ui-probe.exe')
  & icacls.exe $target '/setowner' 'BUILTIN\Administrators' '/T'
  if ($LASTEXITCODE -ne 0) { throw 'Updater executable ownership failed.' }
  $capabilityFile = Join-Path $control 'install-capability.json'
  # The already supplied credential stays in memory/SCM. It is never serialized
  # into command lines, environment, reports or a password file.
  $probeProcess = Start-Process -FilePath $managerExe -ArgumentList 'update-capability' -Credential $Credential -RedirectStandardOutput $capabilityFile -WindowStyle Hidden -PassThru
  if (-not $probeProcess.WaitForExit(10000)) { $probeProcess.Kill(); throw 'Unprivileged capability probe timed out.' }
  if ($probeProcess.ExitCode -ne 0) { throw 'Unprivileged capability probe failed.' }
  if ((Get-Item -LiteralPath $capabilityFile).Length -gt 2048) { throw 'Capability result exceeds bound.' }
  $capability = Get-Content -LiteralPath $capabilityFile -Raw
  $managerSID = ([System.Security.Principal.NTAccount]::new($Credential.UserName)).Translate([System.Security.Principal.SecurityIdentifier]).Value
  Set-Content -LiteralPath (Join-Path $updaterState 'bootstrap-capability.json') -Value $capability -Encoding ASCII
  & icacls.exe (Join-Path $updaterState 'bootstrap-capability.json') '/setowner' 'BUILTIN\Administrators'
  if ($LASTEXITCODE -ne 0) { throw 'Bootstrap capability ownership failed.' }
  & $updaterExe 'bootstrap' $managerSID
  if ($LASTEXITCODE -ne 0) { throw 'Native updater bootstrap failed.' }
  Remove-Item -LiteralPath $capabilityFile
  $trustFile = Join-Path $target 'update-trust.json'
  if (-not (Test-Path -LiteralPath $trustFile)) { Set-Content -LiteralPath $trustFile -Value '{"format":1,"repository":"","public_keys":{}}' -Encoding ASCII }
  & icacls.exe $trustFile '/setowner' 'BUILTIN\Administrators'
  if ($LASTEXITCODE -ne 0) { throw 'Trust configuration ownership failed.' }
  $probePath = '"' + (Join-Path $target 'minecraft-ui-probe.exe') + '" update-schema-service'
  New-Service -Name MinecraftUIUpdateProbe -DisplayName 'Minecraft UI read-only schema probe' -BinaryPathName $probePath -Credential $Credential -StartupType Manual
  $updatePath = '"' + $updaterExe + '" service'
  New-Service -Name MinecraftUIUpdater -DisplayName 'Minecraft UI verified executable updater' -BinaryPathName $updatePath -StartupType Automatic
  # The independent updater completes interrupted-executable recovery before
  # allowing the normal manager service to start. The probe has no dependency.
  & sc.exe config MinecraftUI depend= MinecraftUIUpdater
  if ($LASTEXITCODE -ne 0) { throw 'Updater service ordering failed.' }
  Write-Output 'Updater installed with empty trust. Configure reviewed public keys/repository before enabling updates; native Windows qualification is pending.'
 }
}

# Shared by Upgrade: refuse before changing anything.
function Get-ManagedServiceConfig {
 $service = Get-CimInstance Win32_Service -Filter "Name='MinecraftUI'"
 if (-not $service) { return $null }
 return $service
}

function Invoke-Upgrade {
 if (-not $Binary -or -not (Test-AbsolutePath $Binary)) { throw 'Upgrade requires an absolute -Binary path.' }
 if ($UpdaterBinary -and -not (Test-AbsolutePath $UpdaterBinary)) { throw 'Absolute updater binary path required.' }
 $config = Get-ManagedServiceConfig
 if (-not $config) { throw 'MinecraftUI service is not installed. Use -Action Install or -Action Recover.' }
 if ($config.PathName -cne $expectedPath) { throw 'MinecraftUI service command line differs from the installer layout; refusing to upgrade.' }
 if (Test-UpdaterJournalPending) { throw 'A native self-update activation is pending; let MinecraftUIUpdater finish recovery before a manual upgrade.' }
 $environment = Get-ServiceEnvironment
 if (-not $environment.Valid) { throw 'MinecraftUI service Environment is missing or invalid; run -Action Check.' }
 $healthUrl = Resolve-HealthUrl $environment.Address
 if (-not (Test-Path -LiteralPath $managerExe)) { throw 'Installed executable is missing; use -Action Recover first.' }
 if (-not (Test-Path -LiteralPath $Binary -PathType Leaf)) { throw 'New binary does not exist; nothing was changed.' }
 $resolved = (Resolve-Path -LiteralPath $Binary).Path
 if ($resolved -ieq $managerExe -or $resolved -ieq ($managerExe + $rollbackSuffix)) { throw 'The new binary must be outside the installed executable paths.' }
 $newVersion = Get-BinaryVersion $resolved 'minecraft-ui'
 if (-not $newVersion) { throw 'New binary is not an x64 PE executable that reports "minecraft-ui <version>"; nothing was changed.' }
 $hasUpdater = [bool](Get-Service -Name $updaterService -ErrorAction SilentlyContinue)
 if ($UpdaterBinary) {
  if (-not $hasUpdater) { throw 'No MinecraftUIUpdater service is installed; -UpdaterBinary is only valid when upgrading an installed updater.' }
  if (-not (Test-Path -LiteralPath $UpdaterBinary -PathType Leaf)) { throw 'New updater binary does not exist; nothing was changed.' }
  $resolvedUpdater = (Resolve-Path -LiteralPath $UpdaterBinary).Path
  if (-not (Get-BinaryVersion $resolvedUpdater 'minecraft-ui-update')) { throw 'New updater is not an x64 PE executable that reports "minecraft-ui-update <version>"; nothing was changed.' }
 }
 $oldVersion = Get-BinaryVersion $managerExe 'minecraft-ui'
 Write-Output ('Upgrading manager ' + $(if ($oldVersion) { $oldVersion } else { '(unreadable)' }) + ' -> ' + $newVersion + '. Data directory ' + $environment.DataDir + ' is not modified.')
 Write-Output 'Recommendation: create a manager backup before upgrading; this script does not take one.'

 $wasRunning = ((Get-Service -Name $serviceName).Status -eq 'Running')
 # Stop order: manager first (it depends on the updater), then probe and updater
 # so no concurrent activation can touch the executables.
 Stop-ManagedService $serviceName
 Stop-ManagedService $probeService
 if ($hasUpdater) { Stop-ManagedService $updaterService }
 if (-not (Wait-InstalledProcessesExit 120)) {
  $null = Start-ManagerService
  throw 'Installed manager/launcher processes did not exit; no executable was replaced. A restart of MinecraftUI was attempted.'
 }
 $replaced = @()
 try {
  Copy-Item -LiteralPath $managerExe -Destination ($managerExe + $rollbackSuffix) -Force
  if ((Get-Sha256 $managerExe) -ne (Get-Sha256 ($managerExe + $rollbackSuffix))) { throw 'Rollback copy failed verification.' }
  Set-ExecutableSecurity ($managerExe + $rollbackSuffix)
  if ($UpdaterBinary) {
   Copy-Item -LiteralPath $updaterExe -Destination ($updaterExe + $rollbackSuffix) -Force
   if ((Get-Sha256 $updaterExe) -ne (Get-Sha256 ($updaterExe + $rollbackSuffix))) { throw 'Updater rollback copy failed verification.' }
   Set-ExecutableSecurity ($updaterExe + $rollbackSuffix)
  }
 } catch {
  $null = Start-ManagerService
  throw ('Could not create rollback copies; no executable was replaced. ' + $_.Exception.Message)
 }
 $failure = $null
 try {
  Install-ExecutableFile $resolved $managerExe
  $replaced += $managerExe
  if ($UpdaterBinary) { Install-ExecutableFile $resolvedUpdater $updaterExe; $replaced += $updaterExe }
 } catch { $failure = 'replacement failed: ' + $_.Exception.Message }
 if (-not $failure) {
  if (-not (Start-ManagerService)) { $failure = 'service did not start' }
  elseif (-not (Wait-Health $healthUrl $HealthTimeoutSeconds)) { $failure = "health check did not pass within $HealthTimeoutSeconds seconds" }
 }
 if (-not $failure) {
  Write-Output ("Upgrade complete: manager $newVersion is running and $healthUrl reports ok. Previous executable kept as minecraft-ui.exe$rollbackSuffix.")
  if (-not $wasRunning) { Write-Output 'Note: the service was not running before the upgrade; it is running now.' }
  exit 0
 }
 Write-Output ('Upgrade FAILED: ' + $failure + '. Rolling back to the previous executable.')
 try {
  Stop-ManagedService $serviceName
  if ($hasUpdater) { Stop-ManagedService $updaterService }
  if (-not (Wait-InstalledProcessesExit 120)) { throw 'installed processes did not exit' }
  Install-ExecutableFile ($managerExe + $rollbackSuffix) $managerExe
  if ($UpdaterBinary) { Install-ExecutableFile ($updaterExe + $rollbackSuffix) $updaterExe }
  if (-not (Start-ManagerService)) { throw 'previous executable did not start' }
  if (-not (Wait-Health $healthUrl $HealthTimeoutSeconds)) { throw 'previous executable did not pass the health check' }
 } catch {
  Write-Output ('ROLLBACK FAILED: ' + $_.Exception.Message + '. The installation needs manual recovery; run -Action Recover (rollback copy: minecraft-ui.exe' + $rollbackSuffix + ').')
  exit 2
 }
 Write-Output ('Rolled back: previous manager ' + $(if ($oldVersion) { $oldVersion } else { '(unreadable)' }) + ' is running and healthy. The upgrade to ' + $newVersion + ' was NOT applied.')
 exit 1
}

function Invoke-Check {
 function Report([bool]$Ok, [string]$Name, [string]$Detail = '') {
  if ($Ok) { Write-Output ('PASS ' + $Name + $(if ($Detail) { ': ' + $Detail })) }
  else { Write-Output ('FAIL ' + $Name + $(if ($Detail) { ': ' + $Detail })); $script:checkFailures++ }
 }
 $script:checkFailures = 0
 $config = Get-ManagedServiceConfig
 Report ([bool]$config) 'service MinecraftUI exists'
 $accountSid = $null
 if ($config) {
  Report ($config.PathName -ceq $expectedPath) 'service command line' $config.PathName
  $accountSid = Resolve-AccountSid $config.StartName
  $privileged = @('S-1-5-18','S-1-5-19','S-1-5-20')
  Report ($null -ne $accountSid -and $accountSid -notin $privileged -and $accountSid -notmatch '-500\z') 'service account is dedicated and unprivileged' $config.StartName
  if ($accountSid) {
   try {
    $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Where-Object { $_.SID -and $_.SID.Value -eq $accountSid })
    Report ($admins.Count -eq 0) 'service account is not a direct member of Administrators'
   } catch { Write-Output 'WARN could not enumerate local Administrators membership' }
  }
 }
 $environment = Get-ServiceEnvironment
 Report $environment.Valid 'service Environment (MINECRAFT_UI_DATA_DIR, MINECRAFT_UI_ADDR)' ('data=' + $environment.DataDir + ' addr=' + $environment.Address)
 $exeVersion = Get-BinaryVersion $managerExe 'minecraft-ui'
 Report ([bool]$exeVersion) 'installed executable is a runnable x64 PE' $(if ($exeVersion) { 'minecraft-ui ' + $exeVersion } else { $managerExe })
 if (Test-Path -LiteralPath ($managerExe + $rollbackSuffix)) { Write-Output ('INFO rollback executable present: minecraft-ui.exe' + $rollbackSuffix) }
 foreach ($scratch in @($managerExe + $stagingSuffix, $updaterExe + $stagingSuffix)) {
  if (Test-Path -LiteralPath $scratch) { Report $false 'no interrupted installer staging file' $scratch }
 }
 if ($accountSid -and (Test-Path -LiteralPath $target)) {
  # Every entry under Program Files: owner Administrators/SYSTEM, explicit
  # ACEs only for Administrators/SYSTEM (plus the account's RX on the root).
  $script:targetProblems = @()
  $script:checkAccountSid = $accountSid
  Invoke-TreeNoFollow $target {
   param($Path, $IsDir)
   $acl = Get-Acl -LiteralPath $Path
   $owner = $null; try { $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value } catch {}
   if ($owner -notin @('S-1-5-18','S-1-5-32-544')) { $script:targetProblems += ('owner of ' + $Path) }
   foreach ($rule in $acl.Access) {
    if ($rule.IsInherited) { continue }
    $sid = Get-SidOf $rule.IdentityReference
    $rootGrant = ($Path -ieq $target -and $sid -eq $script:checkAccountSid)
    if ($sid -notin @('S-1-5-18','S-1-5-32-544') -and -not $rootGrant) { $script:targetProblems += ('explicit ACE for ' + $rule.IdentityReference + ' on ' + $Path) }
   }
  } {
   param($Path, $IsDir)
   $script:targetProblems += ('reparse point ' + $Path)
  }
  Report ($script:targetProblems.Count -eq 0) 'Program Files tree: Administrators/SYSTEM owners, no other explicit ACEs' (($script:targetProblems | Select-Object -First 5) -join '; ')
 }
 if ($accountSid) {
  foreach ($entry in @(@{Path=$target;Rights='ReadAndExecute';Protected=$true}, @{Path=$managerExe;Rights='ReadAndExecute';Protected=$false}, @{Path=$environment.DataDir;Rights='Modify';Protected=$true})) {
   if (-not $entry.Path -or -not (Test-Path -LiteralPath $entry.Path)) { Report $false 'ACL' ('missing ' + $entry.Path); continue }
   $problems = @()
   $acl = Get-Acl -LiteralPath $entry.Path
   if ($entry.Protected -and -not $acl.AreAccessRulesProtected) { $problems += 'inheritance enabled' }
   $wanted = [Security.AccessControl.FileSystemRights]$entry.Rights
   $found = $false
   foreach ($rule in $acl.Access) {
    try { $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { $sid = [string]$rule.IdentityReference }
    if ($sid -notin @('S-1-5-18','S-1-5-32-544',$accountSid)) { $problems += ('unexpected principal ' + $rule.IdentityReference) }
    if ($rule.AccessControlType -ne 'Allow') { $problems += 'deny rule present' }
    if ($sid -eq $accountSid) {
     if (($rule.FileSystemRights -band $wanted) -ne $wanted) { $problems += 'service account lacks ' + $entry.Rights }
     if ($entry.Rights -eq 'ReadAndExecute' -and ($rule.FileSystemRights -band ([Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::Delete -bor [Security.AccessControl.FileSystemRights]::ChangePermissions -bor [Security.AccessControl.FileSystemRights]::TakeOwnership)) -ne 0) { $problems += 'service account can modify executables' }
     $found = $true
    }
   }
   if (-not $found) { $problems += 'service account ACE absent' }
   Report ($problems.Count -eq 0) ('ACL ' + $entry.Path + ' (' + $entry.Rights + ')') (($problems | Select-Object -Unique) -join '; ')
  }
 }
 $updater = Get-CimInstance Win32_Service -Filter "Name='MinecraftUIUpdater'"
 $probe = Get-CimInstance Win32_Service -Filter "Name='MinecraftUIUpdateProbe'"
 if ($updater -or $probe) {
  Report ($updater -and (Resolve-AccountSid $updater.StartName) -eq 'S-1-5-18') 'updater service runs as LocalSystem'
  Report ($probe -and $accountSid -and (Resolve-AccountSid $probe.StartName) -eq $accountSid) 'probe service runs as the manager account'
  Report (-not (Test-UpdaterJournalPending)) 'no pending native self-update activation'
 } else { Write-Output 'INFO optional updater services are not installed' }
 $state = if ($config) { [string]$config.State } else { 'absent' }
 Report ($state -eq 'Running') 'service is running' $state
 if ($state -eq 'Running' -and $environment.Valid) {
  $healthUrl = Resolve-HealthUrl $environment.Address
  Report (Test-Health $healthUrl) 'health endpoint' $healthUrl
 }
 if ($script:checkFailures -gt 0) { Write-Output ('Check found ' + $script:checkFailures + ' failure(s).'); exit 1 }
 Write-Output 'Check passed.'
 exit 0
}

function Invoke-Uninstall {
 if ($ConfirmRemoveData -and -not $RemoveData) { throw '-ConfirmRemoveData is only meaningful with -RemoveData.' }
 if ($RemoveData -and -not $ConfirmRemoveData) { throw 'Refusing to delete data: -RemoveData also requires -ConfirmRemoveData. Nothing was changed.' }
 $environment = Get-ServiceEnvironment
 $data = if ($environment.DataDir) { $environment.DataDir } else { $DataDir }
 if (-not (Test-AbsolutePath $data)) { throw 'Data directory path is not absolute; nothing was changed.' }
 if ($RemoveData) {
  # Only delete a directory that is recognisably manager data (the same
  # guard Install and Recover apply before granting the service account).
  $reason = Get-DataPathRefusal $data
  if ($reason) { throw "Refusing to delete ${data}: it $reason. Nothing was changed." }
 }
 # Every non-administrator principal that can write the data tree: the service
 # accounts from SCM plus any explicit SID on the data root.
 $accountSids = @()
 foreach ($name in @($serviceName,$probeService)) {
  $svc = Get-CimInstance Win32_Service -Filter "Name='$name'"
  if ($svc) { $resolved = Resolve-AccountSid $svc.StartName; if ($resolved) { $accountSids += $resolved } }
 }
 if ($RemoveData -and (Test-Path -LiteralPath $data)) {
  foreach ($rule in (Get-Acl -LiteralPath $data).Access) { $accountSids += (Get-SidOf $rule.IdentityReference) }
 }
 # Never the invoking administrator or any direct member of Administrators.
 $protectedSids = Get-ProtectedSids
 $accountSids = @($accountSids | Where-Object { $_ -match '^S-1-5-21-' -and $_ -notin $protectedSids } | Select-Object -Unique)
 $problems = @()
 foreach ($name in @($serviceName,$probeService,$updaterService)) {
  try { Stop-ManagedService $name } catch { $problems += $_.Exception.Message }
 }
 if ($RemoveData -and $problems.Count -eq 0) {
  # No process of the account may run while the tree is taken away from it.
  $left = Stop-ProcessesOwnedBy $accountSids
  if ($left -gt 0) { $problems += "$left process(es) of the service account are still running" }
 }
 if (-not (Wait-InstalledProcessesExit 120)) { $problems += 'installed manager/launcher processes are still running' }
 if ($problems.Count -gt 0) {
  Write-Output ('Uninstall stopped before removing anything: ' + ($problems -join '; '))
  exit 1
 }
 foreach ($name in @($serviceName,$probeService,$updaterService)) {
  if (Remove-ManagedService $name) { Write-Output "Removed service $name (or it was absent)." }
  else { $problems += "service $name is marked for deletion but still registered (close open service consoles or reboot)" }
 }
 if (Test-Path -LiteralPath $target) {
  try { $null = Remove-TreeNoFollow $target; Write-Output "Removed $target." }
  catch { $problems += "could not remove $target ($($_.Exception.GetType().Name))" }
 } else { Write-Output "$target was already absent." }
 if ($RemoveData) {
  foreach ($path in @($data,$updaterState)) {
   if (Test-Path -LiteralPath $path) {
    try {
     Lock-TreeToAdministrators $path
     $links = Remove-TreeNoFollow $path
     Write-Output ("Removed data $path." + $(if ($links -gt 0) { " Removed $links junction/symbolic link(s) as links without following them." }))
    }
    catch { $problems += "could not remove data $path ($($_.Exception.GetType().Name))" }
   }
  }
 } else {
  foreach ($path in @($data,$updaterState)) {
   if (Test-Path -LiteralPath $path) { Write-Output "Kept $path (worlds, backups, manager.db, logs). Use -RemoveData -ConfirmRemoveData to delete it." }
  }
 }
 if ($problems.Count -gt 0) {
  Write-Output ('Uninstall INCOMPLETE: ' + ($problems -join '; ') + '. Re-run -Action Uninstall after resolving.')
  exit 1
 }
 Write-Output 'Uninstall complete.'
 exit 0
}

function Invoke-Recover {
 if ($Binary -and -not (Test-AbsolutePath $Binary)) { throw 'Absolute -Binary path required.' }
 if (Test-UpdaterJournalPending) { throw 'A native self-update activation is pending; MinecraftUIUpdater owns that recovery. Start MinecraftUIUpdater and inspect its log instead.' }
 $config = Get-ManagedServiceConfig
 if ($config -and $config.PathName -cne $expectedPath) { throw 'MinecraftUI service command line differs from the installer layout; refusing to recover.' }
 $environment = Get-ServiceEnvironment
 if ($config -and -not $environment.Valid) { throw 'MinecraftUI service Environment is missing or invalid; reinstall after Uninstall (data is kept).' }
 $data = if ($config) { $environment.DataDir } else { $DataDir }
 if (-not (Test-AbsolutePath $data)) { throw 'Absolute data directory required.' }
 # Recreating the service re-applies install ACLs to $data: refuse an unsafe
 # path or a reparse point in it before changing anything.
 if (-not $config) {
  Assert-DataPathAllowed $data
  if (Test-Path -LiteralPath $data) { $null = Assert-TreeHasNoReparsePoints $data }
 }
 $healthUrl = if ($config) { Resolve-HealthUrl $environment.Address } else { Resolve-HealthUrl '127.0.0.1:8080' }
 $exeVersion = Get-BinaryVersion $managerExe 'minecraft-ui'
 if ($config -and $config.State -eq 'Running' -and $exeVersion -and (Test-Health $healthUrl)) {
  Write-Output "Nothing to recover: manager $exeVersion is running and healthy."
  exit 0
 }
 $actions = @()
 if ($config) { Stop-ManagedService $serviceName }
 if (-not (Wait-InstalledProcessesExit 120)) { throw 'Installed processes did not exit; nothing was changed.' }
 if (-not $exeVersion) {
  $source = $null
  if ($Binary) {
   $source = (Resolve-Path -LiteralPath $Binary).Path
   if (-not (Get-BinaryVersion $source 'minecraft-ui')) { throw '-Binary is not a runnable minecraft-ui executable; nothing was changed.' }
  } elseif (Get-BinaryVersion ($managerExe + $rollbackSuffix) 'minecraft-ui') {
   $source = $managerExe + $rollbackSuffix
  } else {
   throw ('Installed executable is missing or unusable and no valid minecraft-ui.exe' + $rollbackSuffix + ' exists. Re-run with -Binary <minecraft-ui.exe>.')
  }
  if (-not (Test-Path -LiteralPath $target)) { throw "$target is missing; use -Action Install (data is kept)." }
  Install-ExecutableFile $source $managerExe
  $exeVersion = Get-BinaryVersion $managerExe 'minecraft-ui'
  if (-not $exeVersion) { throw 'Restored executable still does not run.' }
  $actions += "restored minecraft-ui.exe ($exeVersion) from $source"
 }
 if (-not $config) {
  if (-not $Credential) { throw 'MinecraftUI service is missing; re-run Recover with -Credential (Get-Credential) for the dedicated service account.' }
  if (-not (Test-UnprivilegedAccountName $Credential.UserName)) { throw 'Use a dedicated unprivileged account.' }
  if (-not (Test-Path -LiteralPath $data -PathType Container)) { throw "Data directory $data is missing; use -Action Install." }
  Set-InstallAcls $Credential.UserName $data
  Set-ExecutableSecurity $managerExe
  New-Service -Name MinecraftUI -DisplayName 'Minecraft Server UI' -BinaryPathName $expectedPath -Credential $Credential -StartupType Automatic | Out-Null
  New-ItemProperty -Path $serviceKey -Name Environment -PropertyType MultiString -Value @("MINECRAFT_UI_DATA_DIR=$data",'MINECRAFT_UI_ADDR=127.0.0.1:8080') -Force | Out-Null
  if (Get-Service -Name $updaterService -ErrorAction SilentlyContinue) {
   & sc.exe config MinecraftUI depend= MinecraftUIUpdater | Out-Null
   if ($LASTEXITCODE -ne 0) { throw 'Updater service ordering failed.' }
  }
  $actions += "recreated service MinecraftUI for $($Credential.UserName) with data $data and address 127.0.0.1:8080"
 }
 if (-not (Start-ManagerService)) {
  Write-Output ('Recover INCOMPLETE: ' + $(if ($actions) { ($actions -join '; ') + '; ' }) + 'but the service did not start. See ' + (Join-Path $data 'logs\manager.log') + '.')
  exit 1
 }
 if (-not (Wait-Health $healthUrl $HealthTimeoutSeconds)) {
  Write-Output ('Recover INCOMPLETE: ' + $(if ($actions) { ($actions -join '; ') + '; ' }) + "service started but $healthUrl did not report ok within $HealthTimeoutSeconds seconds.")
  exit 1
 }
 if ($actions.Count -eq 0) { $actions += 'restarted the stopped service' }
 Write-Output ('Recovered: ' + ($actions -join '; ') + ". Manager $exeVersion is healthy.")
 exit 0
}

Assert-Elevated
switch ($Action) {
 'Install' { Invoke-Install }
 'Upgrade' { Invoke-Upgrade }
 'Check' { Invoke-Check }
 'Uninstall' { Invoke-Uninstall }
 'Recover' { Invoke-Recover }
}
