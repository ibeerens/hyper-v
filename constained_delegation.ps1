<#
    Configure Kerberos constrained delegation ("Use Kerberos only") for Hyper-V Live Migration
    and set the Live Migration settings on each host.

    Notes:
    - Performance option: SMB only makes sense with RDMA/SMB Direct. Without RDMA, use Compression.
    - Live Migration network: in a cluster, Failover Cluster Manager decides this
      (Networks > Live Migration Settings). For non-clustered moves, limit it per host with
      Set-VMMigrationNetwork <subnet> -Priority 1 (see $migrationSubnet below).
    - AD has to replicate to all domain controllers before the delegation works everywhere.
      If a migration still fails with 0x8009030E or "no credentials available", wait a few
      minutes or restart the VMMS service on the host (step 3).
    - Run as a domain admin (or an account allowed to change these computer objects)
      from a machine with the ActiveDirectory and Hyper-V PowerShell modules.
#>

Import-Module ActiveDirectory

# ---- Settings -------------------------------------------------------------
$hosts              = 'P4-HYPV-MGT-51', 'P6-HYPV-MGT-52'
$services           = 'Microsoft Virtual System Migration Service', 'cifs'
$searchBase         = 'OU=Hyper-V,OU=Servers,OU=..........'
$dnsDomain          = (Get-ADDomain).DNSRoot          # e.g. management.vts.nl
$performanceOption  = 'Compression'                   # 'SMB' only with RDMA/SMB Direct, otherwise 'Compression'
$migrationSubnet    = $null                           # e.g. '172.20.3.0/24'; $null = leave as is
$maxMigrations      = 2
# ---------------------------------------------------------------------------

# 1. Constrained delegation in AD ("Use Kerberos only")
foreach ($source in $hosts) {
    $computer = Get-ADComputer -Identity $source -Properties 'msDS-AllowedToDelegateTo', TrustedForDelegation -ErrorAction Stop
    $existing = @($computer.'msDS-AllowedToDelegateTo')

    $targets = $hosts | Where-Object { $_ -ne $source }
    $spns = foreach ($target in $targets) {
        foreach ($svc in $services) {
            "$svc/$target"
            "$svc/$target.$dnsDomain"
        }
    }

    $toAdd = @($spns | Where-Object { $_ -notin $existing })
    if ($toAdd.Count -gt 0) {
        Set-ADComputer -Identity $computer -Add @{ 'msDS-AllowedToDelegateTo' = [string[]]$toAdd }
        Write-Host "$source : $($toAdd.Count) SPN(s) added" -ForegroundColor Green
    } else {
        Write-Host "$source : delegation already configured" -ForegroundColor Yellow
    }

    # Kerberos only: no protocol transition, and no unconstrained delegation
    Set-ADAccountControl -Identity $computer -TrustedToAuthForDelegation $false
    if ($computer.TrustedForDelegation) {
        Set-ADAccountControl -Identity $computer -TrustedForDelegation $false
        Write-Host "$source : unconstrained delegation removed" -ForegroundColor Yellow
    }
}

# Check that the computer objects are in the expected OU
$found = Get-ADComputer -SearchBase $searchBase -Filter * | Select-Object -ExpandProperty Name
foreach ($h in $hosts | Where-Object { $_ -notin $found }) {
    Write-Warning "$h is not in $searchBase"
}

# 2. Live Migration settings on each host
Invoke-Command -ComputerName $hosts -ArgumentList $performanceOption, $migrationSubnet, $maxMigrations -ScriptBlock {
    param($performanceOption, $migrationSubnet, $maxMigrations)

    Enable-VMMigration
    Set-VMHost -VirtualMachineMigrationAuthenticationType Kerberos `
               -VirtualMachineMigrationPerformanceOption $performanceOption `
               -MaximumVirtualMachineMigrations $maxMigrations

    if ($migrationSubnet) {
        Set-VMHost -UseAnyNetworkForMigration $false
        if (-not (Get-VMMigrationNetwork | Where-Object Subnet -eq $migrationSubnet)) {
            Add-VMMigrationNetwork -Subnet $migrationSubnet -Priority 1
        }
    }

    Get-VMHost | Select-Object ComputerName, VirtualMachineMigrationEnabled,
        VirtualMachineMigrationAuthenticationType, VirtualMachineMigrationPerformanceOption,
        MaximumVirtualMachineMigrations, UseAnyNetworkForMigration
} | Format-Table -AutoSize

# 3. Optional: restart VMMS so it picks up the new Kerberos tickets
#    (safe: running VMs keep running, but don't do it during a migration)
# Invoke-Command -ComputerName $hosts { Restart-Service vmms }

# Show the result
foreach ($h in $hosts) {
    Get-ADComputer $h -Properties 'msDS-AllowedToDelegateTo' |
        Select-Object Name, @{ n = 'AllowedToDelegateTo'; e = { $_.'msDS-AllowedToDelegateTo' -join "`n" } } |
        Format-List
}
