# Installer lifecycle qualification: Install, Check, Upgrade, failed Upgrade
# rollback, Recover and Uninstall through deploy/windows/install.ps1 on a real
# SCM. Run only on a fresh disposable hosted Windows VM as Administrator.
param(
 [Parameter(Mandatory=$true)][string]$BinaryV1,
 [Parameter(Mandatory=$true)][string]$BinaryV2,
 [Parameter(Mandatory=$true)][string]$BrokenBinary,
 [Parameter(Mandatory=$true)][string]$UpdaterBinary,
 [Parameter(Mandatory=$true)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Disposable hosted runner required.' }
$administrator = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $administrator.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator required.' }
foreach ($name in @('BinaryV1','BinaryV2','BrokenBinary','UpdaterBinary')) { Set-Variable -Name $name -Value (Resolve-Path -LiteralPath (Get-Variable -Name $name -ValueOnly)).Path }
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$installer = (Resolve-Path (Join-Path $PSScriptRoot '..\windows\install.ps1')).Path
$target = 'C:\Program Files\MinecraftUI'
$exe = Join-Path $target 'minecraft-ui.exe'
$data = 'C:\ProgramData\MinecraftUI'
$updaterState = 'C:\ProgramData\MinecraftUIUpdate'
$services = @('MinecraftUI','MinecraftUIUpdateProbe','MinecraftUIUpdater')
if ((Get-Service $services -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $data)) { throw 'Refusing existing installation.' }

# Pure shipping helpers, extracted through the parser (never dot-sourced).
$tokens = $null; $parseErrors = $null
$tree = [Management.Automation.Language.Parser]::ParseFile($installer,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'Shipping installer has PowerShell parse errors.' }
foreach ($helper in @('Resolve-HealthUrl','Test-PeExecutable')) {
 $found = @($tree.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $helper },$false))
 if ($found.Count -ne 1) { throw "Expected one shipping $helper function." }
 . ([scriptblock]::Create($found[0].Extent.Text))
}

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
public static class InstallerLogonRight {
 [StructLayout(LayoutKind.Sequential)] struct Attributes {
  public uint Length; public IntPtr RootDirectory; public IntPtr ObjectName;
  public uint Flags; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService;
 }
 [StructLayout(LayoutKind.Sequential)] struct UnicodeString {
  public ushort Length; public ushort MaximumLength; public IntPtr Buffer;
 }
 [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr name, ref Attributes attributes, uint access, out IntPtr policy);
 [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr policy, IntPtr sid, UnicodeString[] rights, uint count);
 [DllImport("advapi32.dll")] static extern uint LsaRemoveAccountRights(IntPtr policy, IntPtr sid, [MarshalAs(UnmanagedType.U1)] bool all, UnicodeString[] rights, uint count);
 [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr policy);
 [DllImport("advapi32.dll")] static extern uint LsaNtStatusToWinError(uint status);
 static void Check(uint status) { if (status != 0) throw new Win32Exception((int)LsaNtStatusToWinError(status)); }
 public static void Set(string sidText, bool add) {
  IntPtr policy = IntPtr.Zero, sidMemory = IntPtr.Zero, rightMemory = IntPtr.Zero;
  try {
   var attrs = new Attributes(); attrs.Length = (uint)Marshal.SizeOf(typeof(Attributes));
   Check(LsaOpenPolicy(IntPtr.Zero, ref attrs, 0x00000810, out policy));
   var sid = new SecurityIdentifier(sidText); var bytes = new byte[sid.BinaryLength]; sid.GetBinaryForm(bytes, 0);
   sidMemory = Marshal.AllocHGlobal(bytes.Length); Marshal.Copy(bytes, 0, sidMemory, bytes.Length);
   string right = "SeServiceLogonRight"; rightMemory = Marshal.StringToHGlobalUni(right);
   var value = new UnicodeString { Length = (ushort)(right.Length * 2), MaximumLength = (ushort)((right.Length + 1) * 2), Buffer = rightMemory };
   if (add) Check(LsaAddAccountRights(policy, sidMemory, new [] {value}, 1));
   else Check(LsaRemoveAccountRights(policy, sidMemory, false, new [] {value}, 1));
  } finally {
   if (rightMemory != IntPtr.Zero) Marshal.FreeHGlobal(rightMemory);
   if (sidMemory != IntPtr.Zero) Marshal.FreeHGlobal(sidMemory);
   if (policy != IntPtr.Zero) LsaClose(policy);
  }
 }
}
'@

$script:steps = [Collections.Generic.List[object]]::new()
$script:assertionFailure = $null
function Assert-True([bool]$Condition, [string]$Message) {
 if (-not $Condition) { $script:assertionFailure = $Message; throw $Message }
}
function Add-Step([string]$Name, [string]$Result) {
 $script:steps.Add([ordered]@{step=$Name;result=$Result})
 Write-Output ("STEP $Name : $Result")
}
# Runs a credential-free verb in a child Windows PowerShell 5.1 or pwsh 7
# process and records its (non-secret) output. Returns the exit code.
function Invoke-Verb([string]$Label, [string]$Shell, [string[]]$Arguments) {
 $log = Join-Path $OutputDirectory ($Label + '.txt')
 $exePath = if ($Shell -eq 'powershell') { 'powershell.exe' } else { 'pwsh.exe' }
 & $exePath -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer @Arguments *>&1 | Tee-Object -FilePath $log | Out-Host
 $code = $LASTEXITCODE
 Add-Content -LiteralPath $log -Value ("exit=$code shell=$Shell")
 return $code
}
# Credential-bearing verbs run in-process; the PSCredential never leaves memory.
function Invoke-CredentialVerb([string]$Label, [hashtable]$Parameters) {
 $log = Join-Path $OutputDirectory ($Label + '.txt')
 $global:LASTEXITCODE = 0
 try {
  & $installer @Parameters *>&1 | ForEach-Object { [string]$_ } | Tee-Object -FilePath $log | Out-Host
  $code = $LASTEXITCODE
 } catch {
  Add-Content -LiteralPath $log -Value ('threw ' + $_.Exception.GetType().Name + ': ' + $_.Exception.Message)
  $code = 99
 }
 Add-Content -LiteralPath $log -Value ("exit=$code shell=pwsh-inprocess")
 return $code
}
function Test-Healthy {
 try { return ((Invoke-RestMethod -Uri 'http://127.0.0.1:8080/healthz' -TimeoutSec 3).status -eq 'ok') } catch { return $false }
}
function Wait-Healthy([int]$Seconds = 90) {
 $clock = [Diagnostics.Stopwatch]::StartNew()
 while ($clock.Elapsed.TotalSeconds -lt $Seconds) { if (Test-Healthy) { return $true }; Start-Sleep -Seconds 2 }
 return $false
}
function Get-ExeVersion([string]$Path) {
 $text = & $Path version
 if ($LASTEXITCODE -ne 0) { return $null }
 return ([string]$text).Trim()
}
# The service log records the version of each native service start.
function Get-LoggedServiceVersion {
 $log = Join-Path $data 'logs\manager.log'
 $stream = [IO.File]::Open($log,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete')
 try { $text = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
 $last = $null
 foreach ($line in ($text -split "`n")) {
  if ($line -notmatch 'native service starting') { continue }
  try { $record = $line | ConvertFrom-Json; if ($record.msg -eq 'native service starting') { $last = [string]$record.version } } catch {}
 }
 return $last
}
function Get-ManagerPid {
 $service = Get-CimInstance Win32_Service -Filter "Name='MinecraftUI'"
 if ($service) { return [int]$service.ProcessId } else { return 0 }
}
# SIDs holding any ACE (explicit or inherited) on a path.
function Get-AclSids([string]$Path) {
 return @((Get-Acl -LiteralPath $Path).Access | ForEach-Object { try { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { [string]$_.IdentityReference } })
}
# Entries (never following links) owned by $Sid or carrying an ACE for $Sid.
function Get-TreeSidViolations([string]$Root, [string]$Sid) {
 $found = @()
 $stack = New-Object 'System.Collections.Generic.Stack[string]'
 $stack.Push($Root)
 while ($stack.Count -gt 0) {
  $dir = $stack.Pop()
  $entries = @($dir) + @([IO.Directory]::EnumerateFileSystemEntries($dir))
  foreach ($entry in $entries) {
   $attributes = [IO.File]::GetAttributes($entry)
   if ($attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
   if ($entry -ne $dir -and ($attributes -band [IO.FileAttributes]::Directory)) { $stack.Push($entry); continue }
   $acl = Get-Acl -LiteralPath $entry
   if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq $Sid) { $found += ('owner ' + $entry) }
   foreach ($rule in $acl.Access) { if ($rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $Sid) { $found += ('ace ' + $entry); break } }
  }
 }
 return $found
}
function New-ServiceAccount([string]$Name) {
 $randomBytes = [byte[]]::new(36)
 [Security.Cryptography.RandomNumberGenerator]::Fill($randomBytes)
 $password = ConvertTo-SecureString ('aA1!' + [Convert]::ToBase64String($randomBytes)) -AsPlainText -Force
 [Array]::Clear($randomBytes,0,$randomBytes.Length)
 New-LocalUser -Name $Name -Password $password -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
 return [Management.Automation.PSCredential]::new($env:COMPUTERNAME + '\' + $Name,$password)
}
function Test-ServiceAbsent([string]$Name) {
 & sc.exe query $Name | Out-Null
 return ($LASTEXITCODE -eq 1060)
}
function Wait-ServiceStopped([string]$Name) {
 if (-not (Get-Service -Name $Name -ErrorAction SilentlyContinue)) { return }
 & sc.exe stop $Name | Out-Null
 $clock = [Diagnostics.Stopwatch]::StartNew()
 while ($clock.Elapsed.TotalSeconds -lt 180) {
  $service = Get-CimInstance Win32_Service -Filter "Name='$Name'"
  $running = @(Get-CimInstance Win32_Process -Filter "Name='minecraft-ui.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($target + '\',[StringComparison]::OrdinalIgnoreCase) })
  if ($service.State -eq 'Stopped' -and $running.Count -eq 0) { return }
  Start-Sleep -Seconds 1
 }
 throw "Service $Name and its processes did not stop."
}
function Remove-FileWithRetry([string]$Path) {
 for ($i = 0; $i -lt 15; $i++) {
  try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop; return } catch { Start-Sleep -Seconds 2 }
 }
 Remove-Item -LiteralPath $Path -Force
}

$account = 'mcu' + [Guid]::NewGuid().ToString('N').Substring(0,12)
$accountB = 'mcu' + [Guid]::NewGuid().ToString('N').Substring(0,12)
$sid = $null
$sidB = $null
$accountCreated = $false
$accountBCreated = $false
$rightGranted = $false
$rightBGranted = $false
$sentinel = Join-Path $env:RUNNER_TEMP 'installer-junction-sentinel'
$failed = $false
$stage = 'pure helpers'
try {
 Assert-True ((Resolve-HealthUrl '127.0.0.1:8080') -ceq 'http://127.0.0.1:8080/healthz') 'Loopback address mapping differs.'
 Assert-True ((Resolve-HealthUrl '0.0.0.0:9000') -ceq 'http://127.0.0.1:9000/healthz') 'Wildcard IPv4 address mapping differs.'
 Assert-True ((Resolve-HealthUrl ':8080') -ceq 'http://127.0.0.1:8080/healthz') 'Empty host mapping differs.'
 Assert-True ((Resolve-HealthUrl '[::]:8080') -ceq 'http://[::1]:8080/healthz') 'Wildcard IPv6 mapping differs.'
 foreach ($bad in @('', '127.0.0.1', '127.0.0.1:0', '127.0.0.1:70000', 'host:80/path', 'a b:80', 'http://x:80', "127.0.0.1:8080`n")) {
  Assert-True ($null -eq (Resolve-HealthUrl $bad)) ('Invalid address accepted: ' + ($bad -replace '[^ -~]','?'))
 }
 Assert-True (Test-PeExecutable $BinaryV1) 'Manager build is not detected as x64 PE.'
 $notPe = Join-Path $env:RUNNER_TEMP 'not-a-manager.exe'
 Set-Content -LiteralPath $notPe -Value ('MZ' + ('x' * 1024)) -Encoding ASCII
 Assert-True (-not (Test-PeExecutable $notPe)) 'Text file with MZ prefix accepted as PE.'
 Assert-True (-not (Test-PeExecutable (Join-Path $env:RUNNER_TEMP 'missing.exe'))) 'Missing file accepted as PE.'
 Add-Step 'pure helpers' 'pass'

 $stage = 'inputs'
 $v1 = Get-ExeVersion $BinaryV1; $v2 = Get-ExeVersion $BinaryV2; $vb = Get-ExeVersion $BrokenBinary
 Assert-True ($v1 -ceq 'minecraft-ui v0.0.1' -and $v2 -ceq 'minecraft-ui v0.0.2' -and $vb -ceq 'minecraft-ui v0.0.3-broken') 'Input versions differ.'
 $hash = @{}
 foreach ($name in @('BinaryV1','BinaryV2','BrokenBinary','UpdaterBinary')) { $hash[$name] = (Get-FileHash -Algorithm SHA256 -LiteralPath (Get-Variable -Name $name -ValueOnly)).Hash }
 $hash | ConvertTo-Json | Set-Content (Join-Path $OutputDirectory 'input-sha256.json')

 $stage = 'account'
 $credential = New-ServiceAccount $account
 $accountCreated = $true
 $sid = (Get-LocalUser -Name $account).SID.Value
 [InstallerLogonRight]::Set($sid,$true)
 $rightGranted = $true
 # Second account: Recover with a changed credential must revoke the first.
 $credentialB = New-ServiceAccount $accountB
 $accountBCreated = $true
 $sidB = (Get-LocalUser -Name $accountB).SID.Value
 [InstallerLogonRight]::Set($sidB,$true)
 $rightBGranted = $true

 $stage = 'data directory path guard'
 # Install and Recover must refuse a drive root or system directory before
 # creating, granting or changing anything.
 $rootSddl = (Get-Acl -LiteralPath 'C:\').Sddl
 $windowsSddl = (Get-Acl -LiteralPath $env:SystemRoot).Sddl
 Assert-True ((Invoke-CredentialVerb '00-install-datadir-root' @{Binary=$BinaryV1;Credential=$credential;DataDir='C:\'}) -ne 0) 'Install accepted -DataDir C:\.'
 Assert-True ((Invoke-CredentialVerb '00b-install-datadir-windows' @{Binary=$BinaryV1;Credential=$credential;DataDir=$env:SystemRoot}) -ne 0) 'Install accepted -DataDir %SystemRoot%.'
 Assert-True ((Invoke-CredentialVerb '00c-recover-datadir-root' @{Action='Recover';Binary=$BinaryV1;Credential=$credential;DataDir='C:\'}) -ne 0) 'Recover accepted -DataDir C:\.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '00-install-datadir-root.txt') -Raw) -match 'Refusing data directory') 'Install did not report the data directory refusal.'
 Assert-True ((Get-Acl -LiteralPath 'C:\').Sddl -ceq $rootSddl -and (Get-Acl -LiteralPath $env:SystemRoot).Sddl -ceq $windowsSddl) 'A refused data directory had its ACL changed.'
 Assert-True (-not (Test-Path -LiteralPath $target) -and (Test-ServiceAbsent 'MinecraftUI')) 'A refused data directory left an installation behind.'
 Add-Step 'install/recover refuse -DataDir C:\ and %SystemRoot%' 'pass'

 $stage = 'install v1'
 Assert-True ((Invoke-CredentialVerb '01-install' @{Binary=$BinaryV1;Credential=$credential}) -eq 0) 'Install failed.'
 Assert-True ((Get-Service MinecraftUI).Status -eq 'Stopped') 'Install started the service.'
 Assert-True ((Invoke-CredentialVerb '01b-install-again' @{Binary=$BinaryV1;Credential=$credential}) -ne 0) 'Second Install over an existing service was not refused.'
 Start-Service MinecraftUI
 Assert-True (Wait-Healthy) 'v1 did not become healthy.'
 Assert-True ((Get-LoggedServiceVersion) -ceq 'v0.0.1') 'Service log does not report v0.0.1.'
 Add-Step 'install v1 + start' 'pass'

 $stage = 'check healthy'
 Assert-True ((Invoke-Verb '02-check' 'powershell' @('-Action','Check')) -eq 0) 'Check failed on a healthy install (Windows PowerShell 5.1).'
 Assert-True ((Invoke-Verb '02b-check-pwsh' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed on a healthy install (pwsh).'
 Add-Step 'check (5.1 and 7)' 'pass'

 $stage = 'upgrade preflight refusal'
 $pidBefore = Get-ManagerPid
 Assert-True ((Invoke-Verb '03-upgrade-not-pe' 'powershell' @('-Action','Upgrade','-Binary',$notPe)) -ne 0) 'Upgrade accepted a non-PE binary.'
 Assert-True ((Get-ManagerPid) -eq $pidBefore -and (Test-Healthy)) 'Refused upgrade disturbed the running manager.'
 Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash -eq $hash.BinaryV1) 'Refused upgrade changed the executable.'
 Add-Step 'upgrade refuses non-PE before stopping' 'pass'

 $stage = 'upgrade v2'
 Assert-True ((Invoke-Verb '04-upgrade-v2' 'powershell' @('-Action','Upgrade','-Binary',$BinaryV2)) -eq 0) 'Upgrade to v2 failed.'
 Assert-True (Test-Healthy) 'v2 not healthy after upgrade.'
 Assert-True ((Get-ExeVersion $exe) -ceq 'minecraft-ui v0.0.2') 'Installed executable is not v2.'
 Assert-True ((Get-LoggedServiceVersion) -ceq 'v0.0.2') 'Running service did not log v0.0.2.'
 Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath ($exe + '.install-previous')).Hash -eq $hash.BinaryV1) 'Rollback copy is not v1.'
 Assert-True (Test-Path -LiteralPath (Join-Path $data 'manager.db')) 'Data directory lost manager.db.'
 Assert-True ((Invoke-Verb '04b-check-after-upgrade' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed after upgrade (ACLs/ownership not preserved).'
 Add-Step 'upgrade v1 -> v2' 'pass'

 $stage = 'failed upgrade rollback'
 $code = Invoke-Verb '05-upgrade-broken' 'pwsh' @('-Action','Upgrade','-Binary',$BrokenBinary)
 Assert-True ($code -eq 1) ('Broken upgrade exit code was ' + $code + ', expected 1 (rolled back).')
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '05-upgrade-broken.txt') -Raw) -match 'Rolled back') 'Rollback was not reported.'
 Assert-True (Test-Healthy) 'Manager not healthy after rollback.'
 Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash -eq $hash.BinaryV2) 'Executable is not v2 after rollback.'
 Assert-True ((Get-LoggedServiceVersion) -ceq 'v0.0.2') 'Running service after rollback did not log v0.0.2.'
 Assert-True (-not (Test-Path -LiteralPath ($exe + '.install-next'))) 'Staging file left behind.'
 Assert-True ((Invoke-Verb '05b-check-after-rollback' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed after rollback.'
 Add-Step 'failed upgrade rolls back to v2' 'pass'

 $stage = 'program files ownership and explicit ACEs'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '05b-check-after-rollback.txt') -Raw) -match 'PASS Program Files tree') 'Check did not verify the Program Files tree.'
 $rollbackFile = $exe + '.install-previous'
 & icacls.exe $rollbackFile '/grant' ('*' + $sid + ':R') | Out-Null
 Assert-True ($LASTEXITCODE -eq 0) 'Fixture explicit ACE failed.'
 Assert-True ((Invoke-Verb '05c-check-explicit-ace' 'pwsh' @('-Action','Check')) -eq 1) 'Check passed with an explicit service-account ACE under Program Files.'
 & icacls.exe $rollbackFile '/reset' | Out-Null
 & icacls.exe $rollbackFile '/setowner' ('*' + $sid) | Out-Null
 Assert-True ($LASTEXITCODE -eq 0) 'Fixture owner change failed.'
 Assert-True ((Invoke-Verb '05d-check-account-owner' 'pwsh' @('-Action','Check')) -eq 1) 'Check passed with a service-account owner under Program Files.'
 & icacls.exe $rollbackFile '/setowner' '*S-1-5-32-544' | Out-Null
 Assert-True ((Invoke-Verb '05e-check-restored' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed after restoring Program Files ownership.'
 Add-Step 'check rejects service-account owner/explicit ACE under Program Files' 'pass'

 $stage = 'recover missing executable'
 Wait-ServiceStopped MinecraftUI
 Remove-FileWithRetry $exe
 Assert-True ((Invoke-Verb '06-check-broken' 'pwsh' @('-Action','Check')) -ne 0) 'Check passed with a missing executable.'
 Assert-True ((Invoke-Verb '06b-recover-exe' 'powershell' @('-Action','Recover')) -eq 0) 'Recover of missing executable failed.'
 Assert-True (Test-Healthy) 'Not healthy after executable recovery.'
 Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash -eq $hash.BinaryV2) 'Recovered executable is not v2.'
 Add-Step 'recover deleted minecraft-ui.exe' 'pass'

 $stage = 'recover missing service'
 Wait-ServiceStopped MinecraftUI
 & sc.exe delete MinecraftUI | Out-Null
 for ($i = 0; $i -lt 15 -and -not (Test-ServiceAbsent MinecraftUI); $i++) { Start-Sleep -Seconds 2 }
 Assert-True (Test-ServiceAbsent MinecraftUI) 'Fixture could not delete the service.'
 # Entries account A owns or holds explicit ACEs on, as the manager would
 # create them, plus a junction to an outside sentinel that also grants A.
 Assert-True ((Get-Acl -LiteralPath (Join-Path $data 'manager.db')).GetOwner([Security.Principal.SecurityIdentifier]).Value -eq $sid) 'Fixture expected manager.db to be owned by account A.'
 New-Item -ItemType Directory -Path (Join-Path $data 'nested\a-dir') -Force | Out-Null
 Set-Content -LiteralPath (Join-Path $data 'nested\a-dir\a-owned.txt') -Value 'a'
 foreach ($path in @((Join-Path $data 'nested\a-dir'),(Join-Path $data 'nested\a-dir\a-owned.txt'))) {
  & icacls.exe $path '/grant' ('*' + $sid + ':F') | Out-Null; Assert-True ($LASTEXITCODE -eq 0) 'Fixture ACE grant failed.'
  & icacls.exe $path '/setowner' ('*' + $sid) | Out-Null; Assert-True ($LASTEXITCODE -eq 0) 'Fixture owner change failed.'
 }
 New-Item -ItemType Directory -Path (Join-Path $sentinel 'inner') -Force | Out-Null
 Set-Content -LiteralPath (Join-Path $sentinel 'inner\keep.txt') -Value 'sentinel'
 Set-Content -LiteralPath (Join-Path $sentinel 'keep-file.txt') -Value 'sentinel'
 & icacls.exe $sentinel '/grant' ('*' + $sid + ':(OI)(CI)F') | Out-Null
 & icacls.exe (Join-Path $sentinel 'inner\keep.txt') '/setowner' ('*' + $sid) | Out-Null
 $sentinelSddl = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 $plantedJunction = Join-Path $data 'nested\planted-junction'
 New-Item -ItemType Junction -Path $plantedJunction -Target $sentinel | Out-Null
 Assert-True ((Invoke-Verb '07-recover-no-credential' 'pwsh' @('-Action','Recover')) -ne 0) 'Recover recreated a service without a credential.'
 # A reparse point in the data tree is a hard failure, before any ACL change.
 $dataSddl = (Get-Acl -LiteralPath $data).Sddl
 Assert-True ((Invoke-CredentialVerb '07a-recover-junction' @{Action='Recover';Credential=$credentialB}) -ne 0) 'Recover accepted a junction in the data directory.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '07a-recover-junction.txt') -Raw) -match 'junction/symbolic link/mount point') 'Recover did not report the junction refusal.'
 Assert-True ((Test-ServiceAbsent 'MinecraftUI') -and (Get-Acl -LiteralPath $data).Sddl -ceq $dataSddl) 'Refused Recover changed the service or the data ACL.'
 $junction = Get-Item -LiteralPath $plantedJunction -Force
 Assert-True (($junction.Attributes -band [IO.FileAttributes]::ReparsePoint) -and ((@($junction.Target)[0]).TrimEnd('\') -ieq $sentinel.TrimEnd('\'))) 'Refused Recover changed the planted junction.'
 $after = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 Assert-True (($after -join '|') -ceq ($sentinelSddl -join '|')) 'Refused Recover changed the outside sentinel ACL.'
 [IO.Directory]::Delete($plantedJunction,$false)
 Assert-True ((Test-Path -LiteralPath (Join-Path $sentinel 'inner\keep.txt'))) 'Removing the junction as a link deleted the sentinel.'
 Add-Step 'recover refuses a junction in the data directory' 'pass'
 Assert-True ((Invoke-CredentialVerb '07b-recover-service' @{Action='Recover';Credential=$credentialB}) -eq 0) 'Recover of missing service with account B failed.'
 Assert-True (Test-Healthy) 'Not healthy after service recovery.'
 $service = Get-CimInstance Win32_Service -Filter "Name='MinecraftUI'"
 $process = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $service.ProcessId)
 $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid
 Assert-True ($owner.ReturnValue -eq 0 -and $owner.Sid -eq $sidB) 'Recovered service does not run as account B.'
 foreach ($path in @($target,$exe,$data)) {
  $sids = Get-AclSids $path
  Assert-True ($sid -notin $sids) "Previous account A still holds an ACE on $path after Recover with account B."
  Assert-True ($sidB -in $sids) "Account B holds no ACE on $path."
 }
 $violations = @(Get-TreeSidViolations $data $sid) + @(Get-TreeSidViolations $target $sid)
 # Under Program Files account B may appear only as the inherited root grant.
 foreach ($entry in @(Get-ChildItem -LiteralPath $target -Force)) {
  $acl = Get-Acl -LiteralPath $entry.FullName
  Assert-True ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -in @('S-1-5-18','S-1-5-32-544')) "Non-admin owner on $($entry.FullName) after Recover."
  foreach ($rule in $acl.Access) { if (-not $rule.IsInherited) { Assert-True ($rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -in @('S-1-5-18','S-1-5-32-544')) "Explicit non-admin ACE on $($entry.FullName) after Recover." } }
 }
 $violations | Set-Content (Join-Path $OutputDirectory '07e-account-a-residue.txt')
 Assert-True ($violations.Count -eq 0) ('Account A still owns or holds ACEs in the tree: ' + $violations.Count + ' entries.')
 $after = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 Assert-True (($after -join '|') -ceq ($sentinelSddl -join '|')) 'Recover changed the outside sentinel.'
 Assert-True ((Test-Path -LiteralPath (Join-Path $sentinel 'inner\keep.txt')) -and (Test-Path -LiteralPath (Join-Path $sentinel 'keep-file.txt'))) 'Sentinel contents changed during Recover.'
 Assert-True ((Invoke-Verb '07d-check-account-b' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed after credential change.'
 Assert-True ((Invoke-Verb '07c-recover-idempotent' 'pwsh' @('-Action','Recover')) -eq 0) 'Recover on a healthy install failed.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '07c-recover-idempotent.txt') -Raw) -match 'Nothing to recover') 'Idempotent Recover did not report a no-op.'
 Add-Step 'recover deleted service with changed account B revokes A (+ idempotent rerun)' 'pass'

 $stage = 'uninstall keep data'
 Assert-True ((Invoke-Verb '08-uninstall-removedata-unconfirmed' 'pwsh' @('-Action','Uninstall','-RemoveData')) -ne 0) 'RemoveData without confirmation was accepted.'
 Assert-True ((Get-Service MinecraftUI).Status -eq 'Running') 'Refused RemoveData changed the installation.'
 Assert-True ((Invoke-Verb '08b-uninstall' 'powershell' @('-Action','Uninstall')) -eq 0) 'Uninstall failed.'
 foreach ($name in $services) { Assert-True (Test-ServiceAbsent $name) "Service $name remains after Uninstall." }
 Assert-True (-not (Test-Path -LiteralPath $target)) 'Program Files directory remains.'
 Assert-True (Test-Path -LiteralPath (Join-Path $data 'manager.db')) 'Uninstall removed retained data.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '08b-uninstall.txt') -Raw) -match 'Kept') 'Uninstall did not report kept data.'
 Assert-True ((Invoke-Verb '08c-uninstall-again' 'pwsh' @('-Action','Uninstall')) -eq 0) 'Repeated Uninstall was not idempotent.'
 Add-Step 'uninstall keeps data (+ idempotent rerun)' 'pass'

 $stage = 'install refuses junction in data'
 New-Item -ItemType Junction -Path $plantedJunction -Target $sentinel | Out-Null
 $dataSddl = (Get-Acl -LiteralPath $data).Sddl
 Assert-True ((Invoke-CredentialVerb '09a-install-junction' @{Binary=$BinaryV2;Credential=$credential}) -ne 0) 'Install accepted a junction in the data directory.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '09a-install-junction.txt') -Raw) -match 'junction/symbolic link/mount point') 'Install did not report the junction refusal.'
 Assert-True ((Test-ServiceAbsent 'MinecraftUI') -and -not (Test-Path -LiteralPath $target)) 'Refused Install left an installation behind.'
 Assert-True ((Get-Acl -LiteralPath $data).Sddl -ceq $dataSddl) 'Refused Install changed the data ACL.'
 $after = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 Assert-True (($after -join '|') -ceq ($sentinelSddl -join '|')) 'Refused Install changed the outside sentinel ACL.'
 [IO.Directory]::Delete($plantedJunction,$false)
 Add-Step 'install refuses a junction in the data directory' 'pass'

 $stage = 'reinstall onto kept data'
 Assert-True ((Invoke-CredentialVerb '09-reinstall' @{Binary=$BinaryV2;Credential=$credential}) -eq 0) 'Reinstall onto kept data failed.'
 Start-Service MinecraftUI
 Assert-True (Wait-Healthy) 'Reinstalled manager is not healthy on kept data.'
 Assert-True ((Invoke-Verb '09b-check' 'pwsh' @('-Action','Check')) -eq 0) 'Check failed after reinstall.'
 foreach ($path in @($target,$exe,$data)) { Assert-True ($sidB -notin (Get-AclSids $path)) "Account B still holds an ACE on $path after reinstall as account A." }
 # A junction and a file symlink planted in the data directory must be
 # removed as links; the outside sentinel must survive (Windows PowerShell 5.1).
 New-Item -ItemType Junction -Path $plantedJunction -Target $sentinel | Out-Null
 Assert-True ((Get-Item -LiteralPath (Join-Path $data 'nested\planted-junction') -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) 'Planted junction missing before RemoveData.'
 $violationsB = @(Get-TreeSidViolations $data $sidB)
 Assert-True ($violationsB.Count -eq 0) 'Account B still owns or holds ACEs after reinstall as account A.'
 New-Item -ItemType SymbolicLink -Path (Join-Path $data 'planted-file-link.txt') -Target (Join-Path $sentinel 'keep-file.txt') | Out-Null
 Assert-True ((Invoke-Verb '09c-uninstall-removedata' 'powershell' @('-Action','Uninstall','-RemoveData','-ConfirmRemoveData')) -eq 0) 'Uninstall -RemoveData failed.'
 foreach ($name in $services) { Assert-True (Test-ServiceAbsent $name) "Service $name remains after Uninstall -RemoveData." }
 Assert-True (-not (Test-Path -LiteralPath $target) -and -not (Test-Path -LiteralPath $data)) 'Files remain after Uninstall -RemoveData.'
 Assert-True ((Test-Path -LiteralPath (Join-Path $sentinel 'inner\keep.txt')) -and (Test-Path -LiteralPath (Join-Path $sentinel 'keep-file.txt'))) 'Uninstall -RemoveData followed a planted link and deleted the outside sentinel.'
 $after = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 Assert-True (($after -join '|') -ceq ($sentinelSddl -join '|')) 'Uninstall takeover followed the planted junction and changed the outside sentinel ACL.'
 Assert-True ((Get-Content -LiteralPath (Join-Path $OutputDirectory '09c-uninstall-removedata.txt') -Raw) -match 'Removed 2 junction/symbolic link') 'Uninstall did not report the planted links.'
 Add-Step 'uninstall -RemoveData removes planted junction/symlink as links; sentinel survives' 'pass'
 Add-Step 'reinstall on kept data, then uninstall -RemoveData' 'pass'

 $stage = 'pre-created updater state'
 # Simulate a local non-administrator (account B) who pre-created both trees:
 # B owns the roots and the stages directories. The state stages directory has
 # a protected DACL granting B (the relock must /reset it so SYSTEM inherits
 # again); data stages has an explicit inheritable B grant (data keeps
 # protected manager-private DACLs, so only foreign ACEs are stripped there).
 $stateStages = Join-Path $updaterState 'stages'
 $dataStages = Join-Path $data 'selfupdate\stages'
 New-Item -ItemType Directory -Force -Path $stateStages,$dataStages | Out-Null
 foreach ($path in @($updaterState,$stateStages,$data,(Join-Path $data 'selfupdate'),$dataStages)) {
  & icacls.exe $path '/setowner' ('*' + $sidB) | Out-Null; Assert-True ($LASTEXITCODE -eq 0) 'Fixture owner change failed.'
 }
 & icacls.exe $stateStages '/inheritance:r' '/grant:r' ('*' + $sidB + ':(OI)(CI)F') 'BUILTIN\Administrators:(OI)(CI)F' | Out-Null
 Assert-True ($LASTEXITCODE -eq 0) 'Fixture foreign state stages ACE failed.'
 & icacls.exe $dataStages '/grant' ('*' + $sidB + ':(OI)(CI)F') | Out-Null
 Assert-True ($LASTEXITCODE -eq 0) 'Fixture foreign data stages ACE failed.'
 # A junction in the state tree is refused before anything is installed.
 $stateJunction = Join-Path $stateStages 'planted-junction'
 New-Item -ItemType Junction -Path $stateJunction -Target $sentinel | Out-Null
 $stateSddl = (Get-Acl -LiteralPath $stateStages).Sddl
 Assert-True ((Invoke-CredentialVerb '10a-install-updater-junction' @{Binary=$BinaryV1;Credential=$credential;UpdaterBinary=$UpdaterBinary}) -ne 0) 'Install accepted a junction in the updater state directory.'
 Assert-True ((Test-ServiceAbsent 'MinecraftUI') -and -not (Test-Path -LiteralPath $target)) 'Refused updater Install left an installation behind.'
 Assert-True ((Get-Acl -LiteralPath $stateStages).Sddl -ceq $stateSddl) 'Refused updater Install changed the state ACL.'
 $after = @($sentinel,(Join-Path $sentinel 'inner\keep.txt')) | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl }
 Assert-True (($after -join '|') -ceq ($sentinelSddl -join '|')) 'Refused updater Install changed the outside sentinel ACL.'
 [IO.Directory]::Delete($stateJunction,$false)
 Add-Step 'install refuses a junction in the updater state directory' 'pass'

 $stage = 'updater services lifecycle'
 Assert-True ((Invoke-CredentialVerb '10-install-updater' @{Binary=$BinaryV1;Credential=$credential;UpdaterBinary=$UpdaterBinary}) -eq 0) 'Install with updater failed.'
 # Both pre-created trees were re-locked: B owns nothing and holds no ACE, the
 # state tree carries only Administrators/SYSTEM, and stages inherits again.
 $residue = @(Get-TreeSidViolations $updaterState $sidB) + @(Get-TreeSidViolations $data $sidB)
 $residue | Set-Content (Join-Path $OutputDirectory '10-foreign-residue.txt')
 Assert-True ($residue.Count -eq 0) ('Pre-creating account still owns or holds ACEs: ' + $residue.Count + ' entries.')
 foreach ($path in @($updaterState,$stateStages)) {
  $acl = Get-Acl -LiteralPath $path
  Assert-True ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544') "Updater state $path is not owned by Administrators."
  foreach ($sidOnPath in (Get-AclSids $path)) { Assert-True ($sidOnPath -in @('S-1-5-18','S-1-5-32-544')) "Updater state $path grants $sidOnPath." }
 }
 Assert-True (-not (Get-Acl -LiteralPath $stateStages).AreAccessRulesProtected) 'Updater stages DACL is still protected after Install.'
 Assert-True ('S-1-5-18' -in (Get-AclSids $stateStages)) 'SYSTEM has no access to updater stages after Install.'
 Add-Step 'install re-locks pre-created data/updater-state trees with foreign stages ACEs' 'pass'
 foreach ($name in $services) { Assert-True (-not (Test-ServiceAbsent $name)) "Service $name was not installed." }
 # Services are deliberately left stopped: Check must report that as a failure.
 Assert-True ((Invoke-Verb '10b-check-stopped' 'pwsh' @('-Action','Check')) -eq 1) 'Check did not fail for a stopped service.'
 $checkText = Get-Content -LiteralPath (Join-Path $OutputDirectory '10b-check-stopped.txt') -Raw
 Assert-True ($checkText -match 'PASS updater service runs as LocalSystem' -and $checkText -match 'PASS probe service runs as the manager account') 'Check did not verify updater/probe identities.'
 Assert-True ((Invoke-Verb '10c-uninstall-removedata' 'powershell' @('-Action','Uninstall','-RemoveData','-ConfirmRemoveData')) -eq 0) 'Uninstall of updater installation failed.'
 foreach ($name in $services) { Assert-True (Test-ServiceAbsent $name) "Service $name remains after updater Uninstall." }
 foreach ($path in @($target,$data,$updaterState)) { Assert-True (-not (Test-Path -LiteralPath $path)) "$path remains after updater Uninstall -RemoveData." }
 Add-Step 'install with updater, check, uninstall -RemoveData' 'pass'
 Write-Output 'PASS Windows installer lifecycle'
} catch {
 $failed = $true
 Write-Output ('FAIL installer lifecycle at ' + $stage + ' (' + $_.Exception.GetType().Name + ')')
 if ($script:assertionFailure) { Write-Output ('Assertion: ' + $script:assertionFailure) } else { Write-Output ('Error: ' + $_.Exception.Message) }
 Add-Step $stage 'fail'
} finally {
 try {
  if (Test-Path -LiteralPath (Join-Path $data 'logs\manager.log')) {
   # Bounded tail of the scrubbed structured service log for diagnosis.
   Get-Content -LiteralPath (Join-Path $data 'logs\manager.log') -Tail 60 | Set-Content (Join-Path $OutputDirectory 'manager-log-tail.txt')
  }
  foreach ($name in $services) {
   $service = Get-Service -Name $name -ErrorAction SilentlyContinue
   if ($service) {
    if ($service.Status -ne 'Stopped') { Stop-Service -Name $name -Force -NoWait; $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(180)) }
    $service.Dispose()
    & sc.exe delete $name | Out-Null
   }
  }
  foreach ($path in @($target,$data,$updaterState)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
 } catch { $failed = $true; Write-Output 'FAIL installed service/file cleanup' }
 try {
  if ($rightGranted) { [InstallerLogonRight]::Set($sid,$false) }
  if ($rightBGranted) { [InstallerLogonRight]::Set($sidB,$false) }
  if ($accountCreated) { Remove-LocalUser -Name $account }
  if ($accountBCreated) { Remove-LocalUser -Name $accountB }
  if (Test-Path -LiteralPath $sentinel) { Remove-Item -LiteralPath $sentinel -Recurse -Force }
 } catch { $failed = $true; Write-Output 'FAIL ephemeral account/right cleanup' }
 $os = Get-CimInstance Win32_OperatingSystem
 [ordered]@{
  scope = 'deploy/windows/install.ps1 lifecycle verbs on a hosted runner; no game, updater activation or physical-host evidence'
  failed = $failed
  last_stage = $stage
  os_caption = $os.Caption
  os_build = $os.BuildNumber
  steps = $script:steps.ToArray()
 } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $OutputDirectory 'summary.json')
}
if ($failed) { exit 1 }
exit 0
