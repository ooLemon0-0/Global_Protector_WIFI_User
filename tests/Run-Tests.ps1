$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\src\Engine.ps1') -Mode Library -DataDirectory (Join-Path $PSScriptRoot 'bin\mock-session')
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Reset-Fixture {
    $script:Target='192.0.2.10'; $script:AllowedDns='8.8.8.8'
    $script:FakeVpn=[pscustomobject]@{Name='VPN';InterfaceDescription='PANGP Virtual Ethernet Adapter';ifIndex=3;InterfaceGuid='{11111111-1111-1111-1111-111111111111}';Status='Up'}
    $script:FakeLocal=[pscustomobject]@{Name='WLAN';InterfaceDescription='Wi-Fi';ifIndex=6;InterfaceGuid='wifi-guid';Status='Up';HardwareInterface=$true}
    $script:FakeAddress='10.8.0.2'
    $script:FakePhysicalDns=@('10.20.0.53','10.20.0.54')
    $script:DnsProbeResults=@{}
    $script:DnsProbes=@()
    $script:Routes=@(
        [pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop='10.20.0.1';InterfaceIndex=6;RouteMetric=0},
        [pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop='0.0.0.0';InterfaceIndex=3;RouteMetric=0},
        [pscustomobject]@{DestinationPrefix='8.8.8.8/32';NextHop='0.0.0.0';InterfaceIndex=3;RouteMetric=0},
        [pscustomobject]@{DestinationPrefix='10.8.0.1/32';NextHop='0.0.0.0';InterfaceIndex=3;RouteMetric=0}
    )
    $script:FakeDns=@('10.20.0.53','10.20.0.54','127.0.0.1','10.8.0.1','8.8.8.8')
    $script:RegistryDns=$script:FakeDns -join ','; $script:RegistryDnsExists=$true
    $script:Writes=@(); $script:FailDnsOnce=$false; $script:FailResolve=$false; $script:InjectPrefix=$false
    $script:Fixture=[pscustomobject]@{
        VpnIndex=3;VpnGuid='{11111111-1111-1111-1111-111111111111}';VpnAddress='10.8.0.2';VpnNextHop='0.0.0.0';LocalIndex=6
        DnsBefore=@($script:FakeDns);Targets=@($script:Target);AddedTargets=@($script:Target)
        DnsSource='Vpn';PhysicalBaseline=[pscustomobject]@{InterfaceIndex=6;InterfaceGuid='wifi-guid';NextHop='10.20.0.1'}
        DnsRegistryBefore=[pscustomobject]@{NameServerExists=$true;NameServer=$script:RegistryDns}
        RemovedRoutes=@($script:Routes | Where-Object { $_.InterfaceIndex -eq 3 -and $_.DestinationPrefix -in @('0.0.0.0/0','10.8.0.1/32') } | Select-Object DestinationPrefix,NextHop,RouteMetric)
    }
}
function Get-NetAdapter { param([int]$InterfaceIndex) if ($PSBoundParameters.ContainsKey('InterfaceIndex')) { @($script:FakeVpn,$script:FakeLocal) | Where-Object ifIndex -eq $InterfaceIndex } else { $script:FakeVpn; $script:FakeLocal } }
function Get-NetIPAddress { param($InterfaceIndex,$AddressFamily) [pscustomobject]@{IPAddress=$script:FakeAddress} }
function Get-NetRoute { param([int]$InterfaceIndex,$AddressFamily,$PolicyStore) if ($PSBoundParameters.ContainsKey('InterfaceIndex')) { @($script:Routes | Where-Object InterfaceIndex -eq $InterfaceIndex) } else { $script:Routes } }
function New-NetRoute {
    param($DestinationPrefix,[int]$InterfaceIndex,$NextHop,[int]$RouteMetric,$PolicyStore,$AddressFamily)
    Assert ($PolicyStore -eq 'ActiveStore') 'A route would have been made persistent.'
    Assert ($InterfaceIndex -eq 3) 'Unexpected route write to a physical adapter.'
    $script:Writes+=('add '+$DestinationPrefix)
    $script:Routes+=[pscustomobject]@{DestinationPrefix=$DestinationPrefix;InterfaceIndex=$InterfaceIndex;NextHop=$NextHop;RouteMetric=$RouteMetric}
}
function Remove-NetRoute {
    [CmdletBinding(SupportsShouldProcess=$true)]param($DestinationPrefix,[int]$InterfaceIndex,$NextHop,$PolicyStore,$AddressFamily)
    Assert ($InterfaceIndex -eq 3 -and $PolicyStore -eq 'ActiveStore') 'Unexpected route removal scope.'
    $script:Writes+=('remove '+$DestinationPrefix)
    $script:Routes=@($script:Routes | Where-Object { -not ($_.DestinationPrefix -eq $DestinationPrefix -and $_.InterfaceIndex -eq $InterfaceIndex -and $_.NextHop -eq $NextHop) })
}
function Get-DnsClientServerAddress {
    param([int]$InterfaceIndex,$AddressFamily)
    if ($InterfaceIndex -eq 6) { [pscustomobject]@{InterfaceIndex=6;ServerAddresses=@($script:FakePhysicalDns)}; return }
    if ($script:FakeVpn.Status -ne 'Up') { throw 'No matching CIM DNS object for disabled VPN adapter.' }
    [pscustomobject]@{InterfaceIndex=$InterfaceIndex;ServerAddresses=@($script:FakeDns)}
}
function Get-ItemProperty {
    param($LiteralPath)
    Assert ($LiteralPath -like '*{11111111-1111-1111-1111-111111111111}') 'Read unexpected registry path.'
    if ($script:RegistryDnsExists) { [pscustomobject]@{NameServer=$script:RegistryDns} } else { [pscustomobject]@{} }
}
function Set-ItemProperty {
    param($LiteralPath,$Name,$Value)
    Assert ($LiteralPath -like '*{11111111-1111-1111-1111-111111111111}' -and $Name -eq 'NameServer') 'Wrote unexpected registry value.'
    $script:Writes+='restore-raw-dns'; $script:RegistryDnsExists=$true
    $script:RegistryDns=[string]$Value; $script:FakeDns=@($script:RegistryDns -split ',')
}
function Remove-ItemProperty {
    param($LiteralPath,$Name)
    Assert ($LiteralPath -like '*{11111111-1111-1111-1111-111111111111}' -and $Name -eq 'NameServer') 'Removed unexpected registry value.'
    $script:Writes+='restore-automatic-dns'; $script:RegistryDnsExists=$false; $script:RegistryDns=''
}
function Set-DnsClientServerAddress {
    param($InputObject,[string[]]$ServerAddresses,[switch]$ResetServerAddresses)
    Assert ($InputObject.InterfaceIndex -eq 3) 'Unexpected DNS write to a physical adapter.'
    $script:Writes+='dns'
    if ($script:FailDnsOnce) { $script:FailDnsOnce=$false; throw 'Injected DNS write failure' }
    $script:FakeDns=@($ServerAddresses)
    if ($script:InjectPrefix) { $script:FakeDns=@('10.20.0.53','10.20.0.54','127.0.0.1')+@($ServerAddresses) }
    $script:RegistryDnsExists=$true; $script:RegistryDns=$script:FakeDns -join ','
}
function Clear-DnsClientCache { }
function Write-Event { param($Event,$Data) }
function Find-NetRoute {
    param($RemoteIPAddress)
    $hostRoute=@($script:Routes | Where-Object DestinationPrefix -eq ($RemoteIPAddress+'/32'))
    if ($hostRoute.Count -gt 0) { $hostRoute[0]; return }
    $defaults=@($script:Routes | Where-Object DestinationPrefix -eq '0.0.0.0/0' | Sort-Object InterfaceIndex)
    if ($defaults.Count -gt 0) { $defaults[0] }
}
function Test-Tcp { param($Address,$Port) return $true }
function Test-DnsServer {
    param($Server,$Name)
    $script:DnsProbes+=($Server+' '+$Name)
    return [bool]$script:DnsProbeResults[($Server+' '+$Name)]
}
function Test-SystemDns { return (-not $script:FailResolve) }

Reset-Fixture
$physicalBefore=$script:Routes[0] | ConvertTo-Json -Compress
Apply-Split $script:Fixture
Assert (@($script:Routes | Where-Object { $_.InterfaceIndex -eq 3 -and $_.DestinationPrefix -eq '0.0.0.0/0' }).Count -eq 0) 'VPN default route survived apply.'
Assert (@($script:Routes | Where-Object DestinationPrefix -eq '10.8.0.1/32').Count -eq 0) 'Unavailable DNS route survived apply.'
Assert (@($script:Routes | Where-Object DestinationPrefix -eq '8.8.8.8/32').Count -eq 1) 'Allowed VPN DNS route was lost.'
Assert (@($script:Routes | Where-Object DestinationPrefix -eq '192.0.2.10/32').Count -eq 1) 'RDP host route missing.'
Assert (($script:FakeDns -join ',') -eq '8.8.8.8') 'VPN DNS not scoped to tested server.'
Assert ((Test-ConnectionResult $script:Fixture).Success) 'Happy-path verification failed.'
Assert (($script:Routes | Where-Object InterfaceIndex -eq 6 | ConvertTo-Json -Compress) -eq $physicalBefore) 'Physical route changed.'
'PASS: targeted split keeps physical route and allowed DNS; verification selects correct interfaces.'

Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object { $_.InterfaceIndex -eq 3 -and $_.DestinationPrefix -eq '0.0.0.0/0' }).Count -eq 1) 'Default not restored.'
Assert (@($script:Routes | Where-Object DestinationPrefix -eq '192.0.2.10/32').Count -eq 0) 'Temporary host route survived rollback.'
Assert (($script:FakeDns -join ',') -eq ($script:Fixture.DnsBefore -join ',')) 'DNS not restored.'
'PASS: rollback restores original VPN defaults and DNS and removes temporary host route.'

Reset-Fixture
$script:FailDnsOnce=$true
try { Apply-Split $script:Fixture; throw 'Expected injected failure.' } catch { Assert ($_.Exception.Message -eq 'Injected DNS write failure') 'Wrong failure during apply.' }
Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object { $_.InterfaceIndex -eq 3 -and $_.DestinationPrefix -eq '0.0.0.0/0' }).Count -eq 1) 'Partial apply not rolled back.'
Assert (($script:FakeDns -join ',') -eq ($script:Fixture.DnsBefore -join ',')) 'Partial-apply DNS rollback failed.'
'PASS: rollback recovers partial application when a DNS write fails.'

Reset-Fixture
Apply-Split $script:Fixture
$script:FakeVpn.Status='Disabled'
$script:Routes=@($script:Routes | Where-Object InterfaceIndex -ne 3)
Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object InterfaceIndex -eq 3).Count -eq 0) 'Rollback recreated routes after VPN disconnected.'
'PASS: disconnect cleanup does not recreate stale VPN routes.'

Reset-Fixture
$script:Fixture.AddedTargets=@()
$script:Routes+=[pscustomobject]@{DestinationPrefix='192.0.2.10/32';InterfaceIndex=3;NextHop='0.0.0.0';RouteMetric=7}
Apply-Split $script:Fixture
Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object { $_.DestinationPrefix -eq '192.0.2.10/32' -and $_.RouteMetric -eq 7 }).Count -eq 1) 'Pre-existing host route was changed.'
'PASS: existing user host route is preserved.'

Reset-Fixture
$script:FakeVpn.InterfaceGuid='different-guid'
$blocked=$false
try { Apply-Split $script:Fixture } catch { $blocked=$true }
Assert ($blocked -and $script:Writes.Count -eq 0) 'Identity mismatch allowed changes.'
'PASS: adapter identity mismatch blocks every mutation.'

Reset-Fixture
Apply-Split $script:Fixture
$script:FailResolve=$true
Assert (-not (Test-ConnectionResult $script:Fixture).Success) 'Broken DNS was accepted as success.'
Restore-Split $script:Fixture
'PASS: verification rejects functioning routes with broken DNS.'

Reset-Fixture
$script:FakeAddress='10.8.0.3'
$blocked=$false
try { Restore-Split $script:Fixture } catch { $blocked=$true }
Assert ($blocked -and $script:Writes.Count -eq 0) 'Restore changed a different live VPN session.'
'PASS: recovery does not modify a different live VPN session.'

Reset-Fixture
$script:InjectPrefix=$true
Apply-Split $script:Fixture
Restore-Split $script:Fixture
Assert (Test-DnsEquivalent @($script:RegistryDns) @($script:Fixture.DnsRegistryBefore.NameServer)) 'DNS server addresses were not restored during rollback.'
'PASS: DNS rollback verifies restored server addresses despite duplicate prefixes.'

Reset-Fixture
$script:InjectPrefix=$true
Apply-Split $script:Fixture
$observation=Get-VpnDnsObservation $script:Fixture
Assert ($observation.EffectiveServers.Count -gt 1) 'Did not reproduce effective DNS list drift.'
$health=Test-ConnectionResult $script:Fixture
Assert ($health.Success -and -not (Get-HealthDecision $health 0).Rollback) 'Working DNS list drift triggered rollback.'
'PASS: a working DNS list with additional addresses no longer triggers rollback.'

Reset-Fixture
Apply-Split $script:Fixture
$health=Test-ConnectionResult $script:Fixture
$health.SystemDnsWorking=$false
$first=Get-HealthDecision $health 0
Assert (-not $first.Rollback -and $first.Failures -eq 0) 'Resolver failure counted against working IP connectivity.'
$health.SystemDnsWorking=$true
$recovered=Get-HealthDecision $health $first.Failures
Assert (-not $recovered.Rollback -and $recovered.Failures -eq 0) 'Recovery did not reset consecutive failure count.'
'PASS: transient DNS failures are tolerated and successful recovery resets the counter.'

$health.SystemDnsWorking=$false
$first=Get-HealthDecision $health 0
$second=Get-HealthDecision $health $first.Failures
$third=Get-HealthDecision $health $second.Failures
Assert (-not $first.Rollback -and -not $second.Rollback -and -not $third.Rollback) 'DNS-only failure rolled back valid routes.'
$health.InternetTcpReachable=$false
$first=Get-HealthDecision $health $third.Failures
$second=Get-HealthDecision $health $first.Failures
$third=Get-HealthDecision $health $second.Failures
Assert (-not $first.Rollback -and -not $second.Rollback -and $third.Rollback) 'Persistent IP failure did not roll back on the third failure.'
$health.InternetTcpReachable=$true
'PASS: DNS-only failures retain working routes; persistent IP failure still rolls back.'

$health.SystemDnsWorking=$true; $health.RdpPortReachable=$false
Assert (-not (Get-HealthDecision $health 0).Rollback) 'An offline RDP server caused unrelated internet rollback.'
'PASS: an offline remote server does not cause unrelated internet rollback.'

$health.InternetViaOriginalAdapter=$false
Assert ((Get-HealthDecision $health 0).Rollback) 'A wrong internet route was not rejected immediately.'
'PASS: unexpected routing still triggers immediate rollback.'

Reset-Fixture
$script:Fixture.DnsRegistryBefore=[pscustomobject]@{NameServerExists=$false;NameServer=''}
$script:Fixture.DnsBefore=@()
Apply-Split $script:Fixture
$script:FakeVpn.Status='Disabled'
Restore-Split $script:Fixture
Assert (-not $script:RegistryDnsExists) 'Originally automatic DNS was replaced by static DNS during recovery.'
'PASS: recovery restores originally absent static DNS on disabled adapters.'

Reset-Fixture
$script:Fixture.PSObject.Properties.Remove('DnsRegistryBefore')
Apply-Split $script:Fixture
$script:FakeVpn.Status='Disabled'
$script:RegistryDns='10.20.0.53,10.20.0.54,127.0.0.1,'+($script:Fixture.DnsBefore -join ',')
Restore-Split $script:Fixture
Assert (Test-DnsEquivalent @($script:RegistryDns) @($script:Fixture.DnsBefore)) 'Version 1 state did not recover its DNS list.'
'PASS: version 1 state recovery accepts equivalent lists without a CIM DNS object.'

Reset-Fixture
$script:Fixture | Add-Member -NotePropertyName Stage -NotePropertyValue 'restored'
$script:FakeVpn.Status='Disabled'
$script:RegistryDns='10.20.0.53,10.20.0.54,127.0.0.1,'+($script:Fixture.DnsBefore -join ',')
$script:Routes=@($script:Routes | Where-Object InterfaceIndex -eq 6)
$script:StatePath=Join-Path $PSScriptRoot 'test-state.json'
$script:Fixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
$startup=Get-StartContext
Assert ($startup.BaselineRoute.InterfaceIndex -eq 6 -and $script:Writes.Count -eq 0) 'Restored legacy state triggered network writes during startup.'
'PASS: startup with restored legacy DNS duplicates performs no network or registry writes.'

Reset-Fixture
$script:Fixture | Add-Member -NotePropertyName Stage -NotePropertyValue 'restored'
$script:FakeVpn.Status='Disabled'
$script:RegistryDns='9.9.9.9,'+($script:Fixture.DnsBefore -join ',')
$script:Routes=@($script:Routes | Where-Object InterfaceIndex -eq 6)
$script:Fixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
$startup=Get-StartContext
Assert ($startup.BaselineRoute.InterfaceIndex -eq 6 -and $script:Writes.Count -eq 0) 'Startup rewrote unrelated DNS settings.'
'PASS: startup preserves unrelated DNS customizations instead of forcing an old snapshot.'

$script:Fixture.Stage='applying'
$script:Fixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
$blocked=$false
try { $null=Get-StartContext } catch { $blocked=$true }
Assert ($blocked -and $script:Writes.Count -eq 0) 'Startup ignored an incomplete prior transaction.'
'PASS: incomplete previous changes still block startup until restored.'

Assert (Test-DnsEquivalent @('10.20.0.53,10.20.0.54,10.20.0.53;8.8.8.8') @('10.20.0.53','10.20.0.54','8.8.8.8')) 'Equivalent duplicate DNS representations were rejected.'
'PASS: duplicate addresses and common separators are normalized for DNS recovery.'

Assert (-not (Test-DnsEquivalent @('8.8.8.8','10.20.0.53') @('10.20.0.53','8.8.8.8'))) 'A changed DNS priority was hidden by normalization.'
'PASS: normalization still detects changed DNS priority.'

Reset-Fixture
$script:RegistryDns=$script:Fixture.DnsRegistryBefore.NameServer
$script:FakeDns=@('8.8.8.8')
Restore-VpnDns $script:Fixture $script:FakeVpn
Assert (($script:FakeDns -join ',') -eq ($script:Fixture.DnsBefore -join ',')) 'Configured and effective DNS disagreement was not recovered.'
Assert ($script:Writes -contains 'dns') 'Effective DNS needed restoration but no supported DNS API write occurred.'
'PASS: DNS recovery checks effective addresses as well as registry representation.'
'ALL 22 OFFLINE BEHAVIOR CHECKS PASSED. No real network commands were executed.'

Assert ((@(Parse-Targets '192.0.2.10,192.0.2.11')).Count -eq 2) 'Multi-target parsing failed.'
foreach ($bad in @('0.0.0.0','127.0.0.1','224.0.0.1','192.0.2.1;Write-Host','::1','1.2.3.999')) {
    $blocked=$false; try { $null=Parse-Targets $bad } catch { $blocked=$true }; Assert $blocked ('Unsafe target accepted: '+$bad)
}
Reset-Fixture
$script:Fixture.Targets=@('192.0.2.10','192.0.2.11'); $script:Fixture.AddedTargets=@('192.0.2.10','192.0.2.11')
Apply-Split $script:Fixture
Assert (@($script:Routes | Where-Object DestinationPrefix -eq '192.0.2.11/32').Count -eq 1) 'Second host route missing.'
Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object DestinationPrefix -like '192.0.2.*/32').Count -eq 0) 'Multi-target rollback incomplete.'
'PASS: multi-target routes, rollback and backend input validation.'

Reset-Fixture
$script:Fixture | Add-Member -NotePropertyName Stage -NotePropertyValue 'restored'
$script:Fixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
$context=Get-StartContext
Assert ($context.AlreadyConnected -and $context.BaselineRoute.InterfaceIndex -eq 6 -and $script:Writes.Count -eq 0) 'Connected retry did not reuse the validated physical baseline.'
$script:FakeLocal.InterfaceGuid='different-guid'
$blocked=$false; try{$null=Get-StartContext}catch{$blocked=$true}
Assert ($blocked -and $script:Writes.Count -eq 0) 'Connected retry accepted a different physical adapter.'
Reset-Fixture
$script:StatePath=Join-Path $PSScriptRoot ('bin\missing-'+[guid]::NewGuid().ToString('N')+'.json')
$context=Get-StartContext
Assert ($context.AlreadyConnected -and $context.BaselineRoute.InterfaceIndex -eq 6) 'First start failed to identify the only physical default route.'
$script:Routes+=[pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop='10.20.0.2';InterfaceIndex=6;RouteMetric=1}
$blocked=$false; try{$null=Get-StartContext}catch{$blocked=$true}
Assert ($blocked -and $script:Writes.Count -eq 0) 'First start accepted an ambiguous physical exit.'
'PASS: a connected retry works with a verified or unique physical route and refuses ambiguous exits.'

Reset-Fixture
$script:StopPath=Join-Path $PSScriptRoot ('bin\missing-stop-'+[guid]::NewGuid().ToString('N'))
$script:DnsProbeResults['8.8.8.8 example.org']=$true
$working=Get-WorkingDns @('127.0.0.1','8.8.8.8') 3 2
Assert ($working -eq '8.8.8.8' -and $script:DnsProbes.Count -eq 2) 'A first failed query prevented retry or tried a loopback resolver.'

Reset-Fixture
$script:AllowedDns=''
$script:Fixture.DnsSource='Pending'
$script:DnsProbeResults['10.20.0.53 example.com']=$true
$script:DnsProbeResults['10.20.0.54 example.com']=$true
$script:Routes+=[pscustomobject]@{DestinationPrefix='10.20.0.53/32';NextHop='0.0.0.0';InterfaceIndex=3;RouteMetric=0}
Apply-Split $script:Fixture
New-Item -ItemType Directory -Path (Split-Path $script:StatePath) -Force | Out-Null
Assert (Set-PhysicalDnsFallback $script:Fixture) 'Expected a working fallback.'
Assert ($script:Fixture.DnsSource -eq 'Physical' -and ($script:FakeDns -join ',') -eq '10.20.0.54') 'Fallback selected a physical DNS candidate routed via VPN.'
Assert ($script:DnsProbes -notcontains '10.20.0.53 example.com') 'Fallback probed an address through the wrong adapter.'
Restore-Split $script:Fixture
Assert (Test-DnsEquivalent @($script:FakeDns) @($script:Fixture.DnsBefore)) 'Fallback did not preserve the original VPN DNS for recovery.'

Reset-Fixture
$script:AllowedDns=''
$script:Fixture.DnsSource='Pending'
Apply-Split $script:Fixture
Assert (-not (Set-PhysicalDnsFallback $script:Fixture) -and $script:Writes -notcontains 'dns') 'Unreachable physical DNS was applied.'
$script:FailResolve=$true
$result=Test-ConnectionResult $script:Fixture
Assert ((Get-StartupResult $result) -eq 'DnsPending') 'DNS outage prevented startup despite working IP routing.'
$result.InternetTcpReachable=$false
Assert ((Get-StartupResult $result) -eq 'PublicUnreachable') 'A public IP outage was accepted as DNS-only.'
$result.RdpViaVpn=$false
Assert ((Get-StartupResult $result) -eq 'RouteMismatch') 'Broken routes were accepted as DNS-only.'
$script:DnsProbeResults['8.8.8.8 example.com']=$true
Assert ((Repair-AutomaticDns $script:Fixture) -and $script:Fixture.DnsSource -eq 'Vpn' -and $script:FakeDns[0] -eq '8.8.8.8') 'VPN DNS did not recover without restarting the split.'
$script:FailResolve=$false
Assert ((Get-StartupResult (Test-ConnectionResult $script:Fixture)) -eq 'Ready') 'Recovered DNS did not restore ready state.'
Restore-Split $script:Fixture
Assert (@($script:Routes | Where-Object {$_.InterfaceIndex -eq 3 -and $_.DestinationPrefix -eq '0.0.0.0/0'}).Count -eq 1) 'Failed fallback could not restore the VPN default route.'
'PASS: DNS-only outage waits and recovers without a restart, while bad routes or failed public IP checks remain distinct.'

Reset-Fixture
for($cycle=0;$cycle -lt 3;$cycle++) {
    Apply-Split $script:Fixture
    Assert (@($script:Routes | Where-Object DestinationPrefix -eq '192.0.2.10/32').Count -eq 1) 'Repeated connection created duplicate routes.'
    Restore-Split $script:Fixture
    Assert (@($script:Routes | Where-Object DestinationPrefix -eq '192.0.2.10/32').Count -eq 0) 'Repeated disconnection leaked a host route.'
}
'PASS: three connect/disconnect cycles restore without duplicate or leaked routes.'

function Add-ReturnedVpnDefault([string]$NextHop='0.0.0.0') {
    $script:Routes+=[pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop=$NextHop;InterfaceIndex=3;RouteMetric=1}
}
function New-RouteRepairFixture {
    Reset-Fixture
    Apply-Split $script:Fixture
    $script:Writes=@()
    [pscustomobject]@{SeenSince=$null;Repairs=@()}
}
$script:RouteClock=[datetime]'2026-01-01'
function Get-Date { $script:RouteClock }
try {
    $guard=New-RouteRepairFixture
    $script:Routes+=[pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop='10.23.0.1';InterfaceIndex=21;RouteMetric=15}
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Clear' -and $script:Writes.Count -eq 0) 'Another VPN default triggered a GlobalProtect route write.'
    Add-ReturnedVpnDefault
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Waiting' -and $script:Writes.Count -eq 0) 'Single route observation triggered a write.'
    $script:Routes=@($script:Routes | Where-Object { $_.InterfaceIndex -ne 3 -or $_.DestinationPrefix -ne '0.0.0.0/0' })
    $script:RouteClock=$script:RouteClock.AddSeconds(3)
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Clear' -and $script:Writes.Count -eq 0) 'Transient GlobalProtect default triggered a write.'
    Add-ReturnedVpnDefault
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Waiting') 'Transient route consumed the next repair observation.'
    $script:RouteClock=$script:RouteClock.AddSeconds(3)
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Repaired') 'Reinserted original GlobalProtect default was not repaired.'
    Assert (($script:Writes -join ',') -eq 'remove 0.0.0.0/0') 'Repair changed DNS or another route.'
    Assert (@($script:Routes | Where-Object { $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.InterfaceIndex -in @(6,21) }).Count -eq 2) 'Repair touched another adapter.'
    Assert ((Test-ConnectionResult $script:Fixture).Success) 'Routes did not work after repair.'

    Add-ReturnedVpnDefault
    Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Waiting') 'Repeated route was not observed.'
    $script:RouteClock=$script:RouteClock.AddSeconds(3)
    $blocked=$false; try { $null=Sync-VpnDefaultRoute $script:Fixture $guard } catch { $blocked=$true }
    Assert ($blocked -and $script:Writes.Count -eq 1) 'Rapid reinstallation fought the VPN client.'
    Restore-Split $script:Fixture
    Assert (Test-DnsEquivalent @($script:FakeDns) @($script:Fixture.DnsBefore)) 'Rollback after repair lost original DNS settings.'

    foreach ($changed in @('Gateway','Session','Route','Target')) {
        $guard=New-RouteRepairFixture
        if ($changed -eq 'Route') { Add-ReturnedVpnDefault '10.8.0.1' } else { Add-ReturnedVpnDefault }
        if ($changed -eq 'Gateway') { ($script:Routes | Where-Object InterfaceIndex -eq 6).NextHop='10.20.0.2' }
        if ($changed -eq 'Session') { $script:FakeAddress='10.8.0.3' }
        if ($changed -eq 'Target') { $script:Routes=@($script:Routes | Where-Object DestinationPrefix -ne ($script:Target+'/32')) }
        Assert ((Sync-VpnDefaultRoute $script:Fixture $guard) -eq 'Waiting') 'Route check skipped its initial observation.'
        $script:RouteClock=$script:RouteClock.AddSeconds(3)
        $blocked=$false; try { $null=Sync-VpnDefaultRoute $script:Fixture $guard } catch { $blocked=$true }
        Assert ($blocked -and $script:Writes.Count -eq 0) ('Repair wrote a route after '+$changed+' changed.')
    }
    'PASS: route repair absorbs one-off VPN changes, observes brief transitions and protects other adapters, changed sessions and repeated policy reinstallation.'
} finally {
    Remove-Item Function:\Get-Date
}

Reset-Fixture
$script:WaitRoutes=@($script:Routes)
$script:WaitTicks=0
$script:WaitClock=[datetime]'2026-01-01'
$script:StopPath=Join-Path $PSScriptRoot 'bin\wait-stop.request'
New-Item -ItemType Directory -Path (Split-Path $script:StopPath) -Force | Out-Null
function Get-Date { $script:WaitClock }
function Start-Sleep {
    param($Seconds)
    $script:WaitTicks++; $script:WaitClock=$script:WaitClock.AddSeconds($Seconds)
    if($script:WaitTicks -eq 1){$script:Routes=@()}
    elseif($script:WaitTicks -eq 2){$script:Routes=@($script:WaitRoutes)}
    if($script:WaitTicks -gt 8){throw 'VPN readiness test failed to finish.'}
}
try {
    $ready=Wait-VpnReady -StableSeconds 4
    Assert ($null -ne $ready -and $script:WaitTicks -eq 4 -and $ready.Defaults.Count -eq 1 -and $script:Writes.Count -eq 0) 'Transient route loss was not retried with a fresh stability interval.'
    Set-Content -LiteralPath $script:StopPath -Value 'test stop'
    Assert ($null -eq (Wait-VpnReady) -and $script:Writes.Count -eq 0) 'Cancelled routing wait did not exit without network writes.'
    'PASS: transient empty VPN routes reset readiness; cancellation exits without network changes.'
} finally {
    Remove-Item -LiteralPath $script:StopPath -ErrorAction SilentlyContinue
    Remove-Item Function:\Get-Date,Function:\Start-Sleep
}

$script:ControllerPath=''
$script:StopPath=Join-Path $PSScriptRoot ('bin\startup-stop-'+[guid]::NewGuid().ToString('N')+'.request')
function Start-Sleep {
    param($Seconds)
    if ($script:StartupScenario -eq 'Dropped') { $script:FakeVpn.Status='Disabled' }
    if ($script:StartupScenario -eq 'Stopped') { Set-Content -LiteralPath $script:StopPath -Value 'test stop' }
}
try {
    foreach ($script:StartupScenario in @('Active','Dropped','Stopped')) {
        Reset-Fixture
        Apply-Split $script:Fixture
        $script:Writes=@()
        $startupResult=Test-ConnectionResult $script:Fixture
        Assert $startupResult.Success 'Startup fixture was not ready before the tunnel recheck.'
        $expected=if ($script:StartupScenario -eq 'Dropped') {'Disconnected'} else {$script:StartupScenario}
        Assert ((Confirm-StartupVpn $script:Fixture) -eq $expected -and $script:Writes.Count -eq 0) 'Startup verification accepted a stale tunnel or a stop request.'
    }
    'PASS: startup VPN recheck rejects a tunnel lost after a successful probe or a pending stop request.'
} finally {
    Remove-Item -LiteralPath $script:StopPath -ErrorAction SilentlyContinue
    Remove-Item Function:\Start-Sleep
}
$script:StatePath=Join-Path $PSScriptRoot ('bin\vpn-stop-'+[guid]::NewGuid().ToString('N')+'.json')
$script:StopEvents=@()
$script:AutoRequests=0
function Write-Event { param($Event,$Data) $script:StopEvents+=@($Event) }
function Start-Process {
    param($FilePath,$ArgumentList,$WindowStyle,[switch]$PassThru)
    Assert ($FilePath -eq $script:ControllerPath -and $ArgumentList -eq '--request-vpn-disconnect') 'Unexpected command used to stop the VPN.'
    $script:AutoRequests++
    $request=[pscustomobject]@{HasExited=$true}
    $request|Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
    return $request
}
function Start-Sleep {
    param($Seconds)
    if ($script:FakeVpn.Status -eq 'Up') {
        Assert ($script:Writes.Count -eq 0) 'Cleanup wrote routes or DNS while GlobalProtect was still up.'
        Assert ($script:AutoRequests -eq 1 -or $script:StopEvents -contains 'VPN_DISCONNECT_MANUAL') 'The tool did not request or surface the need for disconnection.'
        $script:FakeVpn.Status='Disabled'
        $script:Routes=@($script:Routes | Where-Object InterfaceIndex -ne 3)
    }
}
try {
    foreach ($reason in @('Stopped','Fault','Restore','VpnLost')) {
        Reset-Fixture
        $script:Fixture | Add-Member -NotePropertyName Stage -NotePropertyValue 'applied'
        Apply-Split $script:Fixture
        $script:Writes=@();$script:StopEvents=@()
        if ($reason -eq 'VpnLost') {
            $script:FakeVpn.Status='Disabled'
            $script:Routes=@($script:Routes | Where-Object InterfaceIndex -ne 3)
        }
        Complete-VpnSession $reason $script:Fixture $false
        $downAt=[array]::IndexOf($script:StopEvents,'VPN_DISCONNECTED')
        $restoredAt=[array]::IndexOf($script:StopEvents,'RESTORED')
        Assert ($script:Fixture.Stage -eq 'restored' -and $downAt -ge 0 -and $restoredAt -gt $downAt) 'Cleanup did not complete after disconnect.'
        Assert (($script:StopEvents -contains 'VPN_DISCONNECT_MANUAL') -eq ($reason -ne 'VpnLost')) 'Already disconnected tunnel took the wrong stop path.'
        Assert ($script:Writes -notcontains 'add 0.0.0.0/0') 'Cleanup put the VPN default route back.'
    }
    Reset-Fixture
    $script:Fixture | Add-Member -NotePropertyName Stage -NotePropertyValue 'applied'
    Apply-Split $script:Fixture
    $script:Writes=@();$script:StopEvents=@();$script:ControllerPath=$PSCommandPath
    Complete-VpnSession 'Stopped' $script:Fixture $false
    Assert ($script:AutoRequests -eq 1 -and $script:StopEvents -notcontains 'VPN_DISCONNECT_MANUAL' -and $script:Fixture.Stage -eq 'restored') 'Automatic disconnection did not precede successful cleanup.'
    Reset-Fixture
    $blocked=$false
    try { Restore-Split $script:Fixture -OnlyWhenVpnDown } catch { $blocked=$true }
    Assert ($blocked -and $script:Writes.Count -eq 0) 'A reconnect raced past the cleanup guard.'
    'PASS: automatic stop, manual stop, engine fault, recovery, and spontaneous drop await VPN disconnection before cleanup; reconnect race is blocked.'
} finally {
    Remove-Item Function:\Start-Sleep,Function:\Start-Process
    Remove-Item -LiteralPath $script:StatePath -ErrorAction SilentlyContinue
}

# Replay a service timeout, the brief removal of the PANGP interface's routes
# and the return of the same tunnel, without launching the client or waiting.
function Get-Date { $script:ReplayTime }
function Test-StopRequested { return $script:SimulatedStop }
function Get-TunnelTransport { return 'SSL · TCP 443' }
function Get-RdpConnection { return $script:DesktopUp }
function Start-Process { $script:AutoRequests++; throw 'Unwanted disconnect request during passive recovery' }
function Reset-Replay {
    Reset-Fixture
    Apply-Split $script:Fixture
    $script:Writes=@();$script:StopEvents=@();$script:AutoRequests=0
    $script:SimulatedStop=$false;$script:DesktopUp=$false
    $script:ReplayTime=[datetime]'2026-12-28T09:02:35'
    $script:Ticks=0
    $script:ReplayGuard=[pscustomobject]@{SeenSince=$null;Repairs=@()}
    $script:ReplayMode='None'
}
function Start-Sleep {
    param([int]$Seconds)
    $script:ReplayTime=$script:ReplayTime.AddSeconds($Seconds)
    $script:Ticks+=$Seconds
    if ($script:Ticks -gt 90) { throw 'Recovery did not terminate.' }
    if ($script:ReplayMode -eq 'Cancel') { $script:SimulatedStop=$true }
    if ($script:ReplayMode -eq 'ReturnAtCleanup') { $script:FakeVpn.Status='Up' }
    if ($script:ReplayMode -eq 'Repeat') {
        if ($script:Ticks -ge 12 -and $script:FakeVpn.Status -ne 'Up') {
            $script:FakeVpn.Status='Up'
            Add-ReturnedVpnDefault
        }
        if ($script:Ticks -ge 18) { $script:SimulatedStop=$true }
    }
}
try {
    Reset-Replay
    Assert ((Get-TransportFromLog @('Connected ipsec to 192.0.2.10(4501)','Connected ssl tunnel to 192.0.2.10(443)')) -eq 'SSL · TCP 443') 'Did not select latest successful transport.'
    Assert ((Get-TransportFromLog @('Connected ipsec to 192.0.2.10(4501)','Open HTTPS control channel')) -eq 'IPSec · UDP 4501') 'HTTPS was mistaken for SSL tunneling.'
    Assert ((Get-TransportFromLog @('Connected ipsec to 192.0.2.10(4501)','Trying to do SSL connection to 192.0.2.10(443)')) -eq '') 'A stale transport was displayed.'
    $slow=[Threading.Tasks.TaskCompletionSource[Net.IPAddress[]]]::new()
    $valid=[Threading.Tasks.TaskCompletionSource[Net.IPAddress[]]]::new()
    $valid.SetResult([Net.IPAddress[]]@([Net.IPAddress]::Loopback))
    $failed=[Threading.Tasks.TaskCompletionSource[Net.IPAddress[]]]::new()
    $failed.SetCanceled()
    Assert (Wait-DnsAnswer @($slow.Task,$valid.Task)) 'A slow name suppressed the available DNS result.'
    Assert (Wait-DnsAnswer @($failed.Task,$valid.Task)) 'One rejected lookup blocked the working resolver.'
    Assert (-not (Wait-DnsAnswer @($slow.Task) 10)) 'An unfinished lookup was reported as successful.'
    Assert ((Confirm-RouteMismatch $script:Fixture) -eq 'Clear') 'Stable routes were not accepted on recheck.'
    Add-ReturnedVpnDefault
    Assert ((Confirm-RouteMismatch $script:Fixture) -eq 'Mismatch') 'A persistent wrong route was ignored.'
    $script:FakeVpn.Status='Disabled'
    Assert ((Confirm-RouteMismatch $script:Fixture) -eq 'VpnLost') 'An outage during route verification was treated as a fault.'
    'PASS: DNS timeout, independent successful lookup, transient route recovery and sustained route mismatch.'
    Reset-Replay
    $result=Wait-VpnRecovery $script:Fixture $script:ReplayGuard
    Assert ($result -eq 'Resumed' -and $script:Writes.Count -eq 0 -and $script:Ticks -ge 2) 'Intact split was needlessly changed.'
    Reset-Replay
    $script:FakeVpn.Status='Disabled'
    $script:ReplayMode='Repeat'
    $script:Routes=@($script:Routes | Where-Object InterfaceIndex -ne 3)
    $result=Watch-VpnSession $script:Fixture
    Assert ($result -eq 'Stopped' -and $script:StopEvents -contains 'VPN_RECONNECTING' -and $script:StopEvents -contains 'VPN_RESUMED' -and $script:StopEvents -contains 'READY') ('Reconnection did not reach ready state: '+($script:StopEvents -join ','))
    Assert ($script:AutoRequests -eq 0 -and $script:StopEvents -notcontains 'VPN_DISCONNECTING' -and $script:StopEvents -notcontains 'VPN_DISCONNECTED') 'Reconnect sent a disconnect request.'
    Assert (($script:Writes -join ',') -eq 'add 192.0.2.10/32,remove 0.0.0.0/0') 'Reconnect touched routes or DNS outside this session.'
    Assert ($script:StopEvents -contains 'CONNECTION_DETAIL') 'Missing live status after recovery.'
    'PASS: 12-second GlobalProtect outage, stable restored routes, transport detection, re-verification and no disconnect request.'

    foreach ($change in @('Address','Gateway','Adapter','Default','UnknownTarget','HalfDefault','IPv6')) {
        Reset-Replay
        Add-ReturnedVpnDefault
        switch ($change) {
            'Address' { $script:FakeAddress='10.8.0.5' }
            'Gateway' { $script:Routes[0].NextHop='10.20.0.55' }
            'Adapter' { $script:FakeVpn.InterfaceGuid='{22222222-2222-2222-2222-222222222222}' }
            'Default' { $script:Routes[-1].NextHop='10.8.0.3' }
            'UnknownTarget' { $script:Fixture.AddedTargets=@(); $script:Routes=@($script:Routes | Where-Object DestinationPrefix -ne '192.0.2.10/32') }
            'HalfDefault' { $script:Routes+=[pscustomobject]@{InterfaceIndex=3;DestinationPrefix='128.0.0.0/1'} }
            'IPv6' { $script:Routes+=[pscustomobject]@{InterfaceIndex=3;DestinationPrefix='::/0'} }
        }
        $outcome=Wait-VpnRecovery $script:Fixture $script:ReplayGuard 4
        Assert ($outcome -eq 'VpnLost' -and $script:Writes.Count -eq 0) ('Incorrect snapshot reused: '+$change)
        $blocked=$false
        try { Complete-VpnSession 'VpnLost' $script:Fixture $false } catch { $blocked=$true }
        Assert ($blocked -and $script:AutoRequests -eq 0 -and $script:Writes.Count -eq 0 -and $script:StopEvents -notcontains 'VPN_DISCONNECT_MANUAL') ('Cleanup affected a different tunnel: '+$change)
    }
    Reset-Replay
    $script:FakeVpn.Status='Disabled'
    $outcome=Wait-VpnRecovery $script:Fixture $script:ReplayGuard
    Assert ($outcome -eq 'VpnLost' -and $script:Ticks -eq 30 -and !$script:Writes.Count) 'Incorrect grace window.'
    $script:ReplayMode='ReturnAtCleanup'
    $blocked=$false
    try { Complete-VpnSession $outcome $script:Fixture $false } catch { $blocked=$true }
    Assert ($blocked -and !$script:AutoRequests -and !$script:Writes.Count -and $script:StopEvents -notcontains 'VPN_DISCONNECTING') 'The cleanup race disconnected a recovered VPN.'
    Reset-Replay
    $script:FakeVpn.Status='Disabled'; $script:ReplayMode='Cancel'
    Assert ((Wait-VpnRecovery $script:Fixture $script:ReplayGuard) -eq 'Stopped' -and $script:Ticks -eq 1) 'Explicit stop ignored during grace.'
    'PASS: 30-second outage, last-moment reconnection, seven changed network scenarios and explicit stop during retry.'
} finally {
    Remove-Item Function:\Get-Date,Function:\Start-Sleep,Function:\Start-Process
}
