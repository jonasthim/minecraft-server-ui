# Fresh disposable GitHub-hosted Windows Server 2022/2025 Administrator only.
param(
 [Parameter(Mandatory=$true)][string]$Binary,
 [Parameter(Mandatory=$true)][string]$OutputDirectory,
 [Parameter(Mandatory=$true)][ValidateSet('1.12.2','1.16.5','1.18.2','1.20.5','1.21.9','26.1','paper-1.21.10','fabric-1.21.9','forge-1.20.1','forge-1.12.2','neoforge-1.21.1','26.3')][string]$MinecraftVersion
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'hosted_only' }
$administrator = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $administrator.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'administrator_required' }
$os = Get-CimInstance Win32_OperatingSystem
if ($os.Caption -notmatch 'Windows Server 20(22|25)' -or [Environment]::Is64BitOperatingSystem -ne $true) { throw 'host_not_allowlisted' }
foreach ($path in @($Binary,$OutputDirectory)) {
 $item = Get-Item -LiteralPath $path
 if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'unsafe_input_path' }
}
$Binary = (Resolve-Path -LiteralPath $Binary).Path
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) { throw 'report_directory_absent' }
foreach ($entry in @(Get-ChildItem -LiteralPath $OutputDirectory -Force)) {
 if ($entry.Name -notin @('commit.txt','go-version.txt','runner.txt') -or $entry.PSIsContainer -or $entry.Length -gt 4096 -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'unexpected_report_file' }
}
if ($OutputDirectory.StartsWith('C:\ProgramData\MinecraftUI',[StringComparison]::OrdinalIgnoreCase) -or $OutputDirectory.StartsWith('C:\Program Files\MinecraftUI',[StringComparison]::OrdinalIgnoreCase)) { throw 'unsafe_output_path' }
$target = 'C:\Program Files\MinecraftUI'
$data = 'C:\ProgramData\MinecraftUI'
function Get-BoundedCimNumericCodes($Exception) {
 $codes = @{}
 foreach ($name in @('NativeErrorCode','StatusCode','HResult')) {
  $property = $Exception.PSObject.Properties[$name]
  if ($null -eq $property -or $null -eq $property.Value) { continue }
  $value = $property.Value
  if ($value -isnot [byte] -and $value -isnot [sbyte] -and $value -isnot [int16] -and $value -isnot [uint16] -and
      $value -isnot [int32] -and $value -isnot [uint32] -and $value -isnot [int64] -and $value -isnot [uint64] -and $value -isnot [enum]) { continue }
  try { $number = [Convert]::ToInt64($value) } catch { continue }
  if ($number -lt -4294967295 -or $number -gt 4294967295) { continue }
  $codes[$name] = $number
 }
 return $codes
}
if ((Get-Service MinecraftUI -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $data)) { throw 'existing_installation' }
# Existing reviewed helper defines LSA/SID/ACL functions only; no updater install.
. (Join-Path $PSScriptRoot 'windows-updater-support.ps1')
$account = 'mcg' + [Guid]::NewGuid().ToString('N').Substring(0,12)
$sid = $null
$accountCreated = $false
$rightGranted = $false
$installStarted = $false
$firewallCreated = $false
$failed = $false
$failureDiagnostic = $null
$stage = 'dependencies'
$binaryHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Binary).Hash.ToLowerInvariant()
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('minecraft-game-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch | Out-Null
try {
 $stage = 'dependency_node'
 & node -e 'if(Number(process.versions.node.split(".")[0])<22)process.exit(1)'
 if ($LASTEXITCODE -ne 0) { throw 'node_version' }
 $stage = 'dependency_npm'
 # npm.ps1 reparses the command in Invoke-Expression, where PSScriptRoot is
 # empty. Resolve caller-relative arguments before invoking that shim.
 $gameClientDirectory = Join-Path $PSScriptRoot 'game-client'
 $npmLog = Join-Path $scratch 'npm'
 & npm ci --ignore-scripts --prefix $gameClientDirectory *> $npmLog
 if ($LASTEXITCODE -ne 0) { throw 'npm_ci' }
 $stage = 'firewall'
 if (@(Get-NetFirewallProfile | Where-Object { -not $_.Enabled }).Count -ne 0) { throw 'firewall_disabled' }
 if (Get-NetFirewallRule -Name MinecraftGameAcceptance -ErrorAction SilentlyContinue) { throw 'existing_firewall_rule' }
 # The native provider rejects ::/0; the two CIDRs cover the same complete
 # IPv6 range and were accepted with exact normalized readback. Exclude only
 # IPv4 loopback; all other IPv4 and IPv6 ingress stays blocked.
 New-NetFirewallRule -Name MinecraftGameAcceptance -DisplayName MinecraftGameAcceptance -Direction Inbound -Action Block -Protocol TCP -LocalPort 25565,8080 -RemoteAddress @('0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255','::/1','8000::/1') -Profile Any | Out-Null
 $firewallCreated = $true
 Assert-True ((Get-NetFirewallRule -Name MinecraftGameAcceptance).Enabled -eq 'True') 'firewall_rule_disabled'
 $stage = 'account'
 $bytes = [byte[]]::new(36)
 [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
 $secret = ConvertTo-SecureString ('aA1!' + [Convert]::ToBase64String($bytes)) -AsPlainText -Force
 [Array]::Clear($bytes,0,$bytes.Length)
 New-LocalUser -Name $account -Password $secret -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
 $accountCreated = $true
 $sid = (Get-LocalUser -Name $account).SID.Value
 $qualified = $env:COMPUTERNAME + '\' + $account
 $credential = [Management.Automation.PSCredential]::new($qualified,$secret)
 [NativeUpdaterLogonRight]::Set($sid,$true)
 $rightGranted = $true
 Assert-True (-not (Get-LocalGroupMember -SID 'S-1-5-32-544' | Where-Object { $_.SID.Value -eq $sid })) 'service_account_privileged'
 $stage = 'installer'
 $installStarted = $true
 & (Join-Path $PSScriptRoot '..\windows\install.ps1') -Binary $Binary -Credential $credential *> (Join-Path $scratch 'installer')
 $service = Get-CimInstance Win32_Service -Filter "Name='MinecraftUI'"
 Assert-True ((Resolve-ServiceAccountSid $service.StartName) -eq $sid) 'scm_identity_mismatch'
 Assert-PrivateAcl $target $sid ([Security.AccessControl.FileSystemRights]::ReadAndExecute)
 Assert-PrivateAcl $data $sid ([Security.AccessControl.FileSystemRights]::Modify)
 $stage = 'native_start'
 Start-Service MinecraftUI
 (Get-Service MinecraftUI).WaitForStatus('Running',[TimeSpan]::FromSeconds(60))
 $stage = 'game_api'
 & python (Join-Path $PSScriptRoot 'game_api.py') --minecraft-version $MinecraftVersion --output $OutputDirectory
 if ($LASTEXITCODE -ne 0) { throw 'game_acceptance_failed' }
 $stage = 'complete'
} catch {
 $failed = $true
 $exceptionTypeName = $_.Exception.GetType().Name
 $failureDiagnostic = @{code='unclassified';source_line=0}
 $failureLine = [int]$_.InvocationInfo.ScriptLineNumber
 if ($failureLine -lt 0 -or $failureLine -gt 10000) { $failureLine = 0 }
 $failureCode = 'unclassified'
 if ($exceptionTypeName -eq 'ParameterBindingValidationException') { $failureCode = 'parameter_binding_validation' }
 $failureDiagnostic = @{code=$failureCode;source_line=$failureLine}
 if ($exceptionTypeName -eq 'CimException') {
  $failureDiagnostic.cim_codes = Get-BoundedCimNumericCodes $_.Exception
 }
 # Fixed stage/type only: exception messages may contain arbitrary native data.
 Write-Output ('FAIL game acceptance stage=' + $stage + ' type=' + $exceptionTypeName)
} finally {
 try {
  if ($installStarted) {
   $service = Get-Service MinecraftUI -ErrorAction SilentlyContinue
   if ($service) {
    if ($service.Status -ne 'Stopped') { Stop-Service MinecraftUI; $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(160)) }
    & sc.exe delete MinecraftUI *> (Join-Path $scratch 'delete')
    if ($LASTEXITCODE -ne 0) { throw 'service_delete_failed' }
    $service.Dispose()
   }
   $remaining = @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -eq (Join-Path $target 'minecraft-ui.exe') -or ($_.ExecutablePath -and $_.ExecutablePath.StartsWith(($data + '\runtimes\'),[StringComparison]::OrdinalIgnoreCase)) })
   if ($remaining.Count -ne 0) {
    # Only processes executing within this newly owned canonical installation.
    $remaining | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    $failed = $true
    Write-Output 'FAIL orphan_game_or_manager_at_cleanup'
   }
   foreach ($path in @($target,$data)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
  }
 } catch { $failed = $true; Write-Output 'FAIL service_or_private_state_cleanup' }
 try {
  if ($rightGranted) { [NativeUpdaterLogonRight]::Set($sid,$false) }
  if ($accountCreated) { Remove-LocalUser -Name $account }
 } catch { $failed = $true; Write-Output 'FAIL account_right_cleanup' }
 try { if ($firewallCreated) { Remove-NetFirewallRule -Name MinecraftGameAcceptance } } catch { $failed = $true; Write-Output 'FAIL firewall_cleanup' }
 try { Remove-Item -LiteralPath $scratch -Recurse -Force } catch { $failed = $true; Write-Output 'FAIL private_scratch_cleanup' }
 @{scope=($(if ($MinecraftVersion -match '^[0-9]') { 'vanilla-' + $MinecraftVersion } else { $MinecraftVersion }) + '-real-headless-game');minecraft_version=$MinecraftVersion;failed=$failed;last_stage=$stage;manager_sha256=$binaryHash;failure_diagnostic=$failureDiagnostic} | ConvertTo-Json | Set-Content (Join-Path $OutputDirectory 'result.json')
}
if ($failed) { exit 1 }
