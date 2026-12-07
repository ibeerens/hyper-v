<#
.SYNOPSIS
    Binds the iSCSI sessions of one Hyper-V host to explicit initiator IPs (MPIO best practice).

.DESCRIPTION
    Run from the management server against ONE host at a time.

      Step 1  Drain the cluster node (Suspend-ClusterNode -Drain).
      Step 2  Replace every iSCSI session that uses Initiator IP "Default" (0.0.0.0) with a
              session bound to the local IP Windows routes through for that target IP
              (persistent + multipath). Per target: connect the new session first, then
              unregister (remove from Favorite Targets) and disconnect the old one(s), so the
              path stays up. Duplicate sessions to the same target IP collapse into one.
              After each target the new session is verified; the script stops on the first
              failure.
      Step 2b Make every connected, bound session persistent (Register-IscsiSession), so
              it is restored after a reboot. Non-disruptive.
      Step 3  Bind discovery portals that have no initiator IP to the right local IP.
              Removing/re-adding a portal does not disconnect sessions.

    Without -Apply nothing is changed: the script only shows what it would do (dry run).
    The node is NOT resumed unless -Resume is given and every MPIO disk still has at
    least -MinPaths paths. With -Apply a transcript is written to -LogFolder.

.EXAMPLE
    .\Set-IscsiInitiatorBinding.ps1 -ComputerName P4-HYPV-MGT-51
    Dry run: shows the drain, the sessions that would be rebound and the portals.

.EXAMPLE
    .\Set-IscsiInitiatorBinding.ps1 -ComputerName P6-HYPV-INT-14 -Apply
    Drains the node, rebinds the sessions and portals. Node stays paused for checks.

.EXAMPLE
    .\Set-IscsiInitiatorBinding.ps1 -ComputerName P6-HYPV-INT-14 -Apply -Resume
    Same, and resumes the node when all MPIO disks still have enough paths.
#>
[CmdletBinding()]
param(
    # The ONE Hyper-V host to change
    [Parameter(Mandatory)]
    [string]$ComputerName,

    # Make the changes (without it: dry run)
    [switch]$Apply,

    # Do not drain the node (not recommended)
    [switch]$SkipDrain,

    # Leave discovery portals as they are (skip step 3)
    [switch]$SkipPortals,

    # Resume the cluster node at the end if all MPIO disks are healthy
    [switch]$Resume,

    # Minimum MPIO paths per disk for the final check / resume
    [int]$MinPaths = 2,

    [pscredential]$Credential,

    [string]$LogFolder = (Join-Path $PSScriptRoot 'Logs')
)

function Write-Step([string]$Text) { Write-Host "`n=== $Text ===" -ForegroundColor Cyan }

# =============================================================================
#  Remote scriptblocks (run ON the Hyper-V host)
# =============================================================================

# Step 2: rebind "Default" (0.0.0.0) sessions to explicit initiator IPs
$RebindSessions = {
    param([bool]$Apply)
    $ErrorActionPreference = 'Stop'

    function Get-SourceIP($ip) {
        (Find-NetRoute -RemoteIPAddress $ip -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress
    }

    # Is there already a connected session to this target via this initiator IP -> target IP?
    function Test-BoundSession($target, $initiatorIP, $targetIP) {
        [bool](Get-IscsiSession | Where-Object { $_.IsConnected -and $_.TargetNodeAddress -eq $target } |
               Get-IscsiConnection | Where-Object { $_.InitiatorAddress -eq $initiatorIP -and $_.TargetAddress -eq $targetIP })
    }

    # Log out one session. Disconnect-IscsiTarget needs -NodeAddress together with
    # -SessionIdentifier (only -SessionIdentifier gives "The parameter is incorrect");
    # iscsicli LogoutTarget is the fallback. Verifies the session is really gone.
    function Remove-OldSession($target, $sessionId, $persistent) {
        if ($persistent) {
            try { Unregister-IscsiSession -SessionIdentifier $sessionId }
            catch { Write-Warning "  Unregister-IscsiSession failed ($($_.Exception.Message)); check Favorite Targets afterwards" }
        }
        try {
            Disconnect-IscsiTarget -NodeAddress $target -SessionIdentifier $sessionId -Confirm:$false
        }
        catch {
            Write-Warning "  Disconnect-IscsiTarget failed ($($_.Exception.Message)); trying iscsicli LogoutTarget"
            $out = iscsicli.exe LogoutTarget $sessionId 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "Could not log out session $sessionId : $out" }
        }
        Start-Sleep -Seconds 2
        if (Get-IscsiSession | Where-Object SessionIdentifier -eq $sessionId) {
            throw "Session $sessionId to $target is still present after logout; stopped."
        }
    }

    $plan = foreach ($s in @(Get-IscsiSession | Where-Object IsConnected)) {
        foreach ($c in @($s | Get-IscsiConnection)) {
            if ($c.InitiatorAddress -and $c.InitiatorAddress -ne '0.0.0.0') { continue }   # already bound
            [pscustomobject]@{
                Target      = $s.TargetNodeAddress
                TargetIP    = $c.TargetAddress
                Port        = $c.TargetPortNumber
                InitiatorIP = Get-SourceIP $c.TargetAddress
                OldSession  = $s.SessionIdentifier
                Persistent  = $s.IsPersistent
            }
        }
    }

    if (-not $plan) { Write-Host 'No sessions with Initiator IP "Default" - all sessions are already bound.' -ForegroundColor Green; return }

    Write-Host ($plan | Sort-Object Target | Format-Table Target, TargetIP, InitiatorIP, Persistent -AutoSize | Out-String -Width 300)
    $groups = @($plan | Group-Object Target, TargetIP)
    $groups | Where-Object Count -gt 1 | ForEach-Object {
        Write-Host "Duplicate: $($_.Count) sessions to $($_.Group[0].Target) -> $($_.Group[0].TargetIP); will become 1 bound session" -ForegroundColor Yellow
    }

    if (-not $Apply) { Write-Host "DRY RUN: would rebind $($groups.Count) target path(s)." -ForegroundColor Yellow; return }

    foreach ($grp in $groups) {
        $p = $grp.Group[0]
        if (-not $p.InitiatorIP) { Write-Warning "No route/source IP for $($p.TargetIP) - skipped $($p.Target)"; continue }

        $new = @{
            NodeAddress            = $p.Target
            TargetPortalAddress    = $p.TargetIP
            TargetPortalPortNumber = $p.Port
            InitiatorPortalAddress = $p.InitiatorIP
            IsPersistent           = $true
            IsMultipathEnabled     = $true
        }
        Write-Host "Rebinding $($p.Target) -> $($p.TargetIP) via $($p.InitiatorIP)"

        # Preferred: new session first, so the path never goes down.
        # Re-run safe: if the bound session already exists (earlier run), don't add another.
        $connectedFirst = $true
        if (Test-BoundSession $p.Target $p.InitiatorIP $p.TargetIP) {
            Write-Host '  Bound session already exists - only removing the old session(s)'
        }
        else {
            try { Connect-IscsiTarget @new | Out-Null }
            catch {
                Write-Warning "  Connect-first failed ($($_.Exception.Message)); using disconnect-first for this target"
                $connectedFirst = $false
            }
        }

        foreach ($old in $grp.Group) {
            Remove-OldSession $old.Target $old.OldSession $old.Persistent
        }

        if (-not $connectedFirst) {
            try { Connect-IscsiTarget @new | Out-Null }
            catch {
                # Restore the original (default) session so this path is not lost, then stop
                $restore = $new.Clone(); $restore.Remove('InitiatorPortalAddress')
                Connect-IscsiTarget @restore | Out-Null
                throw "Could not connect $($p.Target) via $($p.InitiatorIP): $($_.Exception.Message). Restored the default session; stopped."
            }
        }

        # Verify the bound session before touching the next target
        Start-Sleep -Seconds 5
        if (-not (Test-BoundSession $p.Target $p.InitiatorIP $p.TargetIP)) { throw "Bound session $($p.Target) via $($p.InitiatorIP) -> $($p.TargetIP) is not connected; stopped." }
        Write-Host '  OK' -ForegroundColor Green
    }
}

# Step 2b: make connected, bound sessions persistent (survive a reboot)
$MakePersistent = {
    param([bool]$Apply)
    $ErrorActionPreference = 'Stop'

    $todo = @(Get-IscsiSession | Where-Object { $_.IsConnected -and -not $_.IsPersistent })
    if (-not $todo) { Write-Host 'All connected sessions are persistent.' -ForegroundColor Green; return }

    foreach ($s in $todo) {
        $c = @($s | Get-IscsiConnection) | Select-Object -First 1
        $label = "$($s.TargetNodeAddress) via $($c.InitiatorAddress) -> $($c.TargetAddress)"

        if (-not $c.InitiatorAddress -or $c.InitiatorAddress -eq '0.0.0.0') {
            Write-Warning "Not registering unbound (Default) session: $label"
            continue
        }
        if (-not $Apply) { Write-Host "DRY RUN: would make persistent: $label" -ForegroundColor Yellow; continue }

        Register-IscsiSession -SessionIdentifier $s.SessionIdentifier -IsMultipathEnabled $true
        if ((Get-IscsiSession | Where-Object SessionIdentifier -eq $s.SessionIdentifier).IsPersistent) {
            Write-Host "Persistent: $label" -ForegroundColor Green
        }
        else { Write-Warning "Register-IscsiSession did not make it persistent: $label" }
    }
}

# Step 3: bind discovery portals without an initiator IP
$BindPortals = {
    param([bool]$Apply)
    $ErrorActionPreference = 'Stop'

    $portals = @(Get-IscsiTargetPortal)
    Write-Host ($portals | Format-Table TargetPortalAddress, TargetPortalPortNumber, InitiatorPortalAddress -AutoSize | Out-String)

    $todo = @($portals | Where-Object { -not $_.InitiatorPortalAddress -or $_.InitiatorPortalAddress -eq '0.0.0.0' })
    if (-not $todo) { Write-Host 'All discovery portals are already bound.' -ForegroundColor Green; return }

    foreach ($p in $todo) {
        $src = (Find-NetRoute -RemoteIPAddress $p.TargetPortalAddress -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress
        if (-not $src) { Write-Warning "No route/source IP for portal $($p.TargetPortalAddress) - skipped"; continue }

        if (-not $Apply) { Write-Host "DRY RUN: would bind portal $($p.TargetPortalAddress) to initiator $src" -ForegroundColor Yellow; continue }

        Write-Host "Binding portal $($p.TargetPortalAddress) to initiator $src"
        Remove-IscsiTargetPortal -TargetPortalAddress $p.TargetPortalAddress -TargetPortalPortNumber $p.TargetPortalPortNumber -Confirm:$false
        try {
            New-IscsiTargetPortal -TargetPortalAddress $p.TargetPortalAddress -TargetPortalPortNumber $p.TargetPortalPortNumber -InitiatorPortalAddress $src | Out-Null
            Write-Host '  OK' -ForegroundColor Green
        }
        catch {
            # Put the portal back as it was
            New-IscsiTargetPortal -TargetPortalAddress $p.TargetPortalAddress -TargetPortalPortNumber $p.TargetPortalPortNumber | Out-Null
            Write-Warning "  Could not bind portal $($p.TargetPortalAddress) ($($_.Exception.Message)); restored it unbound"
        }
    }
}

# Final state: sessions, MPIO paths, cluster node
$GetState = {
    $sessions = Get-IscsiSession | ForEach-Object {
        $s = $_
        $s | Get-IscsiConnection | ForEach-Object {
            [pscustomobject]@{ Target = $s.TargetNodeAddress; Initiator = $_.InitiatorAddress; TargetIP = $_.TargetAddress; Connected = $s.IsConnected; Persistent = $s.IsPersistent }
        }
    }
    $disks = @(Get-CimInstance -Namespace root\wmi -ClassName MPIO_DISK_INFO -ErrorAction SilentlyContinue | ForEach-Object { $_.DriveInfo }) |
             ForEach-Object { [pscustomobject]@{ MpioDisk = $_.Name; Paths = $_.NumberPaths } }
    $node = Get-ClusterNode -Name $env:COMPUTERNAME -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Sessions    = @($sessions | Sort-Object Target)
        Disks       = @($disks)
        NodeState   = "$($node.State)"
        DrainStatus = "$($node.DrainStatus)"
        RunningVMs  = @(Get-VM -ErrorAction SilentlyContinue | Where-Object State -eq 'Running').Count
    }
}

# =============================================================================
#  Main
# =============================================================================
$mode = if ($Apply) { 'APPLY' } else { 'DRY RUN (no changes; add -Apply to execute)' }
Write-Host "Host: $ComputerName   Mode: $mode" -ForegroundColor Magenta

if ($Apply) {
    if (-not (Test-Path $LogFolder)) { New-Item -ItemType Directory -Path $LogFolder | Out-Null }
    $log = Join-Path $LogFolder ("IscsiBinding_{0}_{1:yyyyMMdd_HHmmss}.log" -f $ComputerName, (Get-Date))
    Start-Transcript -Path $log | Out-Null
}

$sp = @{ ComputerName = $ComputerName; ErrorAction = 'Stop' }
if ($Credential) { $sp.Credential = $Credential }
$session = New-PSSession @sp

try {
    # --- Pre-checks -----------------------------------------------------------
    $pre = Invoke-Command -Session $session -ScriptBlock {
        $node = Get-ClusterNode -Name $env:COMPUTERNAME -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Mpio       = [bool](Get-WindowsFeature Multipath-IO -ErrorAction SilentlyContinue).Installed
            Iscsi      = "$((Get-Service MSiSCSI -ErrorAction SilentlyContinue).Status)"
            NodeState  = "$($node.State)"
            RunningVMs = @(Get-VM -ErrorAction SilentlyContinue | Where-Object State -eq 'Running').Count
        }
    }
    Write-Host "MPIO installed: $($pre.Mpio)   MSiSCSI: $($pre.Iscsi)   Node: $($pre.NodeState)   Running VMs: $($pre.RunningVMs)"
    if (-not $pre.Mpio)            { throw 'Multipath-IO is not installed on this host; stopping.' }
    if ($pre.Iscsi -ne 'Running')  { throw 'iSCSI Initiator service (MSiSCSI) is not running; stopping.' }

    # --- Step 1: drain --------------------------------------------------------
    Write-Step 'Step 1 - Drain cluster node'
    if ($SkipDrain) {
        Write-Warning 'Drain skipped (-SkipDrain). VMs keep running on this host during the change.'
    }
    elseif (-not $Apply) {
        Write-Host "DRY RUN: would run Suspend-ClusterNode -Drain on $ComputerName (state $($pre.NodeState), $($pre.RunningVMs) running VM(s))." -ForegroundColor Yellow
    }
    elseif ($pre.NodeState -eq 'Paused') {
        Write-Host 'Node is already paused.' -ForegroundColor Green
    }
    else {
        Invoke-Command -Session $session -ScriptBlock { Suspend-ClusterNode -Name $env:COMPUTERNAME -Drain -Wait -ErrorAction Stop | Out-Null }
        $st = Invoke-Command -Session $session -ScriptBlock $GetState
        if ($st.NodeState -ne 'Paused' -or $st.DrainStatus -ne 'Completed') {
            throw "Drain did not complete (State $($st.NodeState), DrainStatus $($st.DrainStatus)); stopping before any iSCSI change."
        }
        Write-Host "Node paused, drain completed. Running VMs left (non-clustered): $($st.RunningVMs)" -ForegroundColor Green
    }

    # --- Step 2: rebind sessions ----------------------------------------------
    Write-Step 'Step 2 - Bind iSCSI sessions to explicit initiator IPs'
    Invoke-Command -Session $session -ScriptBlock $RebindSessions -ArgumentList ([bool]$Apply)

    # --- Step 2b: persistence -------------------------------------------------
    Write-Step 'Step 2b - Make bound sessions persistent'
    Invoke-Command -Session $session -ScriptBlock $MakePersistent -ArgumentList ([bool]$Apply)

    # --- Step 3: bind portals -------------------------------------------------
    Write-Step 'Step 3 - Bind discovery portals'
    if ($SkipPortals) { Write-Host 'Skipped (-SkipPortals).' }
    else { Invoke-Command -Session $session -ScriptBlock $BindPortals -ArgumentList ([bool]$Apply) }

    # --- Result ---------------------------------------------------------------
    Write-Step 'Result'
    $st = Invoke-Command -Session $session -ScriptBlock $GetState
    $st.Sessions | Format-Table Target, Initiator, TargetIP, Connected, Persistent -AutoSize | Out-String -Width 300 | Out-Host
    $st.Disks    | Format-Table MpioDisk, Paths -AutoSize | Out-String | Out-Host

    $unbound = @($st.Sessions | Where-Object { -not $_.Initiator -or $_.Initiator -eq '0.0.0.0' }).Count
    $notPers = @($st.Sessions | Where-Object { $_.Connected -and -not $_.Persistent }).Count
    $lowPath = @($st.Disks | Where-Object Paths -lt $MinPaths)
    Write-Host "Sessions: $(@($st.Sessions).Count)   Still unbound: $unbound   Not persistent: $notPers   MPIO disks: $(@($st.Disks).Count)   Disks below $MinPaths paths: $($lowPath.Count)   Node: $($st.NodeState)"

    # --- Resume ---------------------------------------------------------------
    if ($Apply -and $Resume -and -not $SkipDrain) {
        if ($lowPath) {
            Write-Warning "Not resuming: $($lowPath.Count) MPIO disk(s) have fewer than $MinPaths paths. Check, then: Resume-ClusterNode -Name $ComputerName"
        }
        else {
            Invoke-Command -Session $session -ScriptBlock { Resume-ClusterNode -Name $env:COMPUTERNAME -ErrorAction Stop | Out-Null }
            Write-Host 'Node resumed.' -ForegroundColor Green
        }
    }
    elseif ($Apply -and -not $SkipDrain) {
        Write-Host "Node left paused. After checking: Resume-ClusterNode -Name $ComputerName  (or re-run with -Resume)" -ForegroundColor Yellow
    }
}
catch {
    Write-Error $_
    Write-Warning "Stopped. The node is left as it is (paused if it was drained). Check 'mpclaim -s -d' and Get-IscsiSession on $ComputerName."
}
finally {
    $session | Remove-PSSession
    if ($Apply) { Stop-Transcript | Out-Null; Write-Host "Log: $log" }
}
