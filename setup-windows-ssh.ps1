# setup-windows-ssh.ps1 - Enable OpenSSH Server on Windows 10/11 (idempotent)
#
# Run in an elevated PowerShell (Run as Administrator).
#
# Usage:
#   Basic (install/start sshd, open TCP 22 on Domain/Private networks, default shell = Windows PowerShell):
#     irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1 | iex
#
#   With options (register a public key and turn off password login):
#     & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1))) -PublicKey "ssh-ed25519 AAAA... user@host" -DisablePasswordAuth
#
# Options:
#   -PublicKey "<key>"     Add an SSH public key for the current user.
#                          Administrators -> %ProgramData%\ssh\administrators_authorized_keys
#                          Others         -> %USERPROFILE%\.ssh\authorized_keys
#   -DisablePasswordAuth   Set 'PasswordAuthentication no' in sshd_config and restart sshd.
#                          Skipped (password login kept) if the current user has no authorized key.
#   -EnableRdp             Enable Remote Desktop and its firewall rules (Pro/Enterprise only)
#   -SetPrivateNetwork     Change Public network profiles to Private (trusted networks / VMs only)
#   -AllowPublicNetwork    Also open SSH (and RDP with -EnableRdp) on Public networks.
#                          Default: Domain and Private networks only, so a laptop on cafe/airport
#                          Wi-Fi does not expose SSH.
#   -DefaultShell <name>   powershell (default) | pwsh | cmd | keep
#   -Log                   Write a full transcript to %TEMP%\setup-windows-ssh_<timestamp>.log (for troubleshooting)
#   -LogFile "<path>"      Write the transcript to an explicit path (implies -Log)
#
# Every step checks the current state first, so running it again is safe.
# Without -Log / -LogFile nothing is logged: behavior is exactly the same.

[CmdletBinding()]
param(
    [string]$PublicKey = "",
    [switch]$DisablePasswordAuth,
    [switch]$EnableRdp,
    [switch]$SetPrivateNetwork,
    [switch]$AllowPublicNetwork,
    [ValidateSet("powershell", "pwsh", "cmd", "keep")]
    [string]$DefaultShell = "powershell",
    [switch]$Log,
    [string]$LogFile = ""
)

############################################
# Output helpers
############################################
function Write-Info([string]$Message) { Write-Host "[INFO] $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "[WARN] $Message" -ForegroundColor Yellow }
function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Stop-WithError([string]$Message) {
    Write-Host "[ERROR] $Message" -ForegroundColor Red
    throw $Message
}

# Well-known SIDs (locale independent: works on Korean/other language Windows)
$SidAdministrators = "S-1-5-32-544"
$SidSystem = "S-1-5-18"
$RdpFirewallGroup = "@FirewallAPI.dll,-28752"   # "Remote Desktop" rule group
$SshFirewallRuleName = "OpenSSH-Server-In-TCP"  # same name Windows uses

# Firewall profile bit mask (NetSecurity Profile enum): Domain=1, Private=2, Public=4, Any=0 (= all three)
$ProfilePublicBit = 4
$ProfileAllMask = 7
if ($AllowPublicNetwork) {
    $FirewallProfile = "Any"
    $FirewallProfileMask = $ProfileAllMask
} else {
    $FirewallProfile = "Domain,Private"
    $FirewallProfileMask = 3
}
function Get-ProfileMask($Value) {
    $mask = [int]$Value
    if ($mask -eq 0) { return $ProfileAllMask }
    return $mask
}

############################################
# 0. Preconditions
############################################
function Test-Preconditions {
    Write-Step "Checking preconditions"

    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Stop-WithError "Run this script in an elevated PowerShell (right-click > Run as administrator)."
    }

    $build = [int](Get-CimInstance Win32_OperatingSystem).BuildNumber
    if ($build -lt 17763) {
        Stop-WithError "Windows build $build is too old. OpenSSH Server needs Windows 10 1809 (build 17763) or later."
    }
    $caption = (Get-CimInstance Win32_OperatingSystem).Caption
    Write-Info "$caption (build $build), running as administrator"
}

############################################
# 1. OpenSSH Server capability
############################################
function Install-OpenSshServer {
    Write-Step "OpenSSH Server"

    $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" | Select-Object -First 1
    if ($null -eq $cap) {
        Stop-WithError "OpenSSH.Server capability not found on this Windows image."
    }
    if ($cap.State -eq "Installed") {
        Write-Info "Already installed ($($cap.Name))"
        return
    }

    Write-Info "Installing $($cap.Name) ... (downloads from Windows Update, may take several minutes)"
    try {
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    } catch {
        Stop-WithError ("Install failed: {0}`n        Check internet/Windows Update, or install 'OpenSSH Server' from Settings > System > Optional features." -f $_.Exception.Message)
    }

    $cap = Get-WindowsCapability -Online -Name $cap.Name
    if ($cap.State -ne "Installed") {
        Stop-WithError "Install did not finish (state: $($cap.State)). Wait for Windows Update to finish and run again."
    }
    Write-Info "Installed"
}

############################################
# 2. sshd service
############################################
function Enable-SshdService {
    Write-Step "sshd service"

    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($null -eq $svc) {
        Stop-WithError "Service 'sshd' not found after installation. Reboot and run again."
    }
    if ($svc.StartType -ne "Automatic") {
        Set-Service -Name sshd -StartupType Automatic
        Write-Info "Startup type set to Automatic"
    } else {
        Write-Info "Startup type already Automatic"
    }
    if ($svc.Status -ne "Running") {
        Start-Service -Name sshd
        Write-Info "Started"
    } else {
        Write-Info "Already running"
    }
}

############################################
# 3. Firewall rule for TCP 22
############################################
function Enable-SshFirewallRule {
    Write-Step "Firewall (inbound TCP 22)"

    $rule = Get-NetFirewallRule -Name $SshFirewallRuleName -ErrorAction SilentlyContinue
    if ($null -eq $rule) {
        New-NetFirewallRule -Name $SshFirewallRuleName -DisplayName "OpenSSH Server (sshd)" `
            -Enabled True -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile $FirewallProfile | Out-Null
        Write-Info "Created rule '$SshFirewallRuleName' (profiles: $FirewallProfile)"
        return
    }

    $changed = $false
    if ($rule.Enabled -ne "True") { $changed = $true }
    if ((Get-ProfileMask $rule.Profile) -ne $FirewallProfileMask) { $changed = $true }
    if ($changed) {
        Set-NetFirewallRule -Name $SshFirewallRuleName -Enabled True -Profile $FirewallProfile
        Write-Info "Rule '$SshFirewallRuleName' enabled for $FirewallProfile (was: Enabled=$($rule.Enabled), Profile=$($rule.Profile))"
    } else {
        Write-Info "Rule '$SshFirewallRuleName' already enabled for $FirewallProfile"
    }
}

############################################
# 4. Default shell for SSH sessions
############################################
function Set-SshDefaultShell {
    Write-Step "Default shell"

    if ($DefaultShell -eq "keep") {
        Write-Info "Kept as is (-DefaultShell keep)"
        return
    }

    switch ($DefaultShell) {
        "powershell" { $shellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }
        "cmd"        { $shellPath = "$env:SystemRoot\System32\cmd.exe" }
        "pwsh"       {
            $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
            if ($null -eq $cmd) {
                Write-Warn "pwsh.exe (PowerShell 7) not found. Default shell not changed."
                return
            }
            $shellPath = $cmd.Source
        }
    }

    $key = "HKLM:\SOFTWARE\OpenSSH"
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    $current = (Get-ItemProperty -Path $key -Name DefaultShell -ErrorAction SilentlyContinue).DefaultShell
    if ($current -eq $shellPath) {
        Write-Info "Already $shellPath"
        return
    }
    New-ItemProperty -Path $key -Name DefaultShell -Value $shellPath -PropertyType String -Force | Out-Null
    Write-Info "Set to $shellPath"
}

############################################
# 5. Public key (optional)
############################################
function Add-SshPublicKey {
    if ([string]::IsNullOrWhiteSpace($PublicKey)) { return }
    Write-Step "SSH public key"

    $key = $PublicKey.Trim()
    if ($key -notmatch '^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/=]+( .*)?$') {
        Stop-WithError "-PublicKey does not look like an OpenSSH public key (one line from ~/.ssh/*.pub)."
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdminMember = $false
    foreach ($group in $identity.Groups) {
        if ($group.Value -eq $SidAdministrators) { $isAdminMember = $true; break }
    }

    if ($isAdminMember) {
        $dir = Join-Path $env:ProgramData "ssh"
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $file = Join-Path $env:ProgramData "ssh\administrators_authorized_keys"
    } else {
        $dir = Join-Path $env:USERPROFILE ".ssh"
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
        $file = Join-Path $dir "authorized_keys"
    }

    $existing = @()
    if (Test-Path $file) { $existing = Get-Content -Path $file -ErrorAction SilentlyContinue }
    $keyBody = ($key -split ' ')[0..1] -join ' '
    $already = $false
    foreach ($line in $existing) {
        if ($line.Trim().StartsWith($keyBody)) { $already = $true; break }
    }

    if ($already) {
        Write-Info "Key already present in $file"
    } else {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $prefix = ""
        if ((Test-Path $file) -and ((Get-Item $file).Length -gt 0)) {
            $raw = [System.IO.File]::ReadAllText($file)
            if (-not $raw.EndsWith("`n")) { $prefix = "`r`n" }
        }
        [System.IO.File]::AppendAllText($file, ($prefix + $key + "`r`n"), $utf8NoBom)
        Write-Info "Key added to $file"
    }

    if ($isAdminMember) {
        # sshd ignores administrators_authorized_keys unless only Administrators and SYSTEM can access it
        & icacls.exe $file /inheritance:r /grant "*${SidAdministrators}:F" /grant "*${SidSystem}:F" | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-WithError "icacls failed on $file" }
        Write-Info "Permissions set (Administrators, SYSTEM only)"
    }
}

############################################
# 5b. Password login off (optional)
############################################
function Get-SshdExe {
    $pathName = (Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName
    if ([string]::IsNullOrWhiteSpace($pathName)) { return $null }
    if ($pathName -match '^"([^"]+)"') { return $Matches[1] }
    return ($pathName -split ' ')[0]
}

# Run a native command without letting stderr turn into a terminating error
# (Windows PowerShell 5.1 + ErrorActionPreference=Stop would throw on the first stderr line).
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $Exe @Arguments 2>&1 | Out-String
        return @{ ExitCode = $LASTEXITCODE; Output = $out.Trim() }
    } finally {
        $ErrorActionPreference = $saved
    }
}

function Test-CurrentUserHasKey {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdminMember = $false
    foreach ($group in $identity.Groups) {
        if ($group.Value -eq $SidAdministrators) { $isAdminMember = $true; break }
    }
    # Default sshd_config reads only administrators_authorized_keys for Administrators members
    if ($isAdminMember) {
        $file = Join-Path $env:ProgramData "ssh\administrators_authorized_keys"
    } else {
        $file = Join-Path $env:USERPROFILE ".ssh\authorized_keys"
    }
    if (-not (Test-Path $file)) { return @{ HasKey = $false; File = $file } }
    foreach ($line in (Get-Content -Path $file -ErrorAction SilentlyContinue)) {
        $t = $line.Trim()
        if ($t -ne "" -and -not $t.StartsWith("#")) { return @{ HasKey = $true; File = $file } }
    }
    return @{ HasKey = $false; File = $file }
}

function Disable-SshPasswordAuth {
    if (-not $DisablePasswordAuth) { return }
    Write-Step "Password login"

    # Guard against lockout: keep password login unless the current user can log in with a key
    $keyState = Test-CurrentUserHasKey
    if (-not $keyState.HasKey) {
        Write-Warn "No authorized key for $env:USERNAME in $($keyState.File). Password login kept to avoid lockout."
        Write-Warn "Run again with -PublicKey `"<contents of ~/.ssh/id_ed25519.pub>`" -DisablePasswordAuth."
        return
    }

    $cfg = Join-Path $env:ProgramData "ssh\sshd_config"
    if (-not (Test-Path $cfg)) {
        Write-Warn "$cfg not found (sshd creates it on first start). Password login not changed."
        return
    }
    $sshdExe = Get-SshdExe
    if (($null -eq $sshdExe) -or -not (Test-Path $sshdExe)) {
        Write-Warn "sshd.exe not found from the service definition. Password login not changed."
        return
    }

    # Global settings must come before the first 'Match' block; sshd uses the first value it reads.
    $lines = [System.IO.File]::ReadAllLines($cfg)
    $matchIdx = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*Match\s') { $matchIdx = $i; break }
    }
    $found = $false
    $allNo = $true
    for ($i = 0; $i -lt $matchIdx; $i++) {
        if ($lines[$i] -match '^\s*PasswordAuthentication\s+(\S+)') {
            $found = $true
            if ($Matches[1] -ne "no") { $allNo = $false }
        }
    }
    for ($i = $matchIdx; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*PasswordAuthentication\s+yes') {
            Write-Warn "A 'Match' block in $cfg sets 'PasswordAuthentication yes' (line $($i + 1)). Matching users can still log in with a password."
        }
    }
    if ($found -and $allNo) {
        Write-Info "Already disabled in $cfg"
        return
    }

    $newLines = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ((-not $found) -and ($i -eq $matchIdx)) {
            $newLines.Add("# Added by setup-windows-ssh.ps1 -DisablePasswordAuth")
            $newLines.Add("PasswordAuthentication no")
            $newLines.Add("")
        }
        if (($i -lt $matchIdx) -and ($lines[$i] -match '^\s*PasswordAuthentication\s+')) {
            $newLines.Add("PasswordAuthentication no")
            continue
        }
        $newLines.Add($lines[$i])
    }
    if ((-not $found) -and ($matchIdx -eq $lines.Count)) {
        $newLines.Add("")
        $newLines.Add("# Added by setup-windows-ssh.ps1 -DisablePasswordAuth")
        $newLines.Add("PasswordAuthentication no")
    }

    $backup = "{0}.bak-{1}" -f $cfg, (Get-Date -Format "yyyyMMdd_HHmmss")
    Copy-Item -Path $cfg -Destination $backup -Force
    # Write in place so the file keeps its existing (restricted) permissions
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($cfg, $newLines, $utf8NoBom)

    $check = Invoke-Native $sshdExe @("-t", "-f", $cfg)
    if ($check.ExitCode -ne 0) {
        Copy-Item -Path $backup -Destination $cfg -Force
        Stop-WithError ("sshd rejected the new config, restored from {0}: {1}" -f $backup, $check.Output)
    }
    Write-Info "Set 'PasswordAuthentication no' (backup: $backup)"

    if ($env:SSH_CONNECTION) {
        Write-Warn "Running over SSH: restarting sshd may drop this session. Reconnect with your key."
    }
    Restart-Service -Name sshd
    Write-Info "sshd restarted"
}

############################################
# 6. Remote Desktop (optional)
############################################
function Enable-RemoteDesktop {
    if (-not $EnableRdp) { return }
    Write-Step "Remote Desktop"

    $edition = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion").EditionID
    if ($edition -match "Core|Home") {
        Write-Warn "Edition '$edition' cannot accept Remote Desktop connections. Skipped."
        return
    }

    $tsKey = "HKLM:\System\CurrentControlSet\Control\Terminal Server"
    if ((Get-ItemProperty -Path $tsKey).fDenyTSConnections -ne 0) {
        Set-ItemProperty -Path $tsKey -Name fDenyTSConnections -Value 0
        Write-Info "Remote Desktop enabled"
    } else {
        Write-Info "Remote Desktop already enabled"
    }
    $rules = @(Get-NetFirewallRule -Group $RdpFirewallGroup -ErrorAction SilentlyContinue)
    if ($rules.Count -eq 0) {
        Write-Warn "Remote Desktop firewall rules not found. Check Windows Defender Firewall manually."
        return
    }
    # Every run converges the rules to the requested scope, whatever an earlier run left behind
    $changed = 0
    foreach ($r in $rules) {
        $mask = Get-ProfileMask $r.Profile
        if ($AllowPublicNetwork) {
            if ($mask -ne $ProfileAllMask) {
                Set-NetFirewallRule -Name $r.Name -Profile Any
                $changed++
            }
        } elseif ($mask -band $ProfilePublicBit) {
            if ($mask -eq $ProfilePublicBit) {
                # Public-only rule: keep it off unless -AllowPublicNetwork
                if ($r.Enabled -eq "True") {
                    Disable-NetFirewallRule -Name $r.Name
                    Write-Info "'$($r.DisplayName)' (Public only) disabled"
                    $changed++
                }
                continue
            }
            Set-NetFirewallRule -Name $r.Name -Profile $FirewallProfile
            $changed++
        }
        if ($r.Enabled -ne "True") {
            Enable-NetFirewallRule -Name $r.Name
            $changed++
        }
    }
    if ($changed -gt 0) {
        Write-Info "Remote Desktop firewall rules enabled ($FirewallProfile)"
    } else {
        Write-Info "Remote Desktop firewall rules already enabled ($FirewallProfile)"
    }
}

############################################
# 7. Network profile (optional)
############################################
function Set-PrivateNetworkProfile {
    if (-not $SetPrivateNetwork) { return }
    Write-Step "Network profile"

    foreach ($p in Get-NetConnectionProfile) {
        if ($p.NetworkCategory -eq "Public") {
            Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private
            Write-Info "'$($p.InterfaceAlias)': Public -> Private"
        } else {
            Write-Info "'$($p.InterfaceAlias)': $($p.NetworkCategory) (unchanged)"
        }
    }
}

############################################
# 8. Verify and summarize
############################################
function Test-PortFilterAllowsSsh($Port) {
    if ($null -eq $Port) { return $false }
    $proto = "$($Port.Protocol)"
    if (($proto -ne "Any") -and ($proto -ne "TCP") -and ($proto -ne "6")) { return $false }
    foreach ($p in @($Port.LocalPort)) {
        if (($p -eq "Any") -or ($p -eq "22")) { return $true }
        if (($p -match '^(\d+)-(\d+)$') -and ([int]$Matches[1] -le 22) -and ([int]$Matches[2] -ge 22)) { return $true }
    }
    return $false
}

function Test-AddressListHasIp($List, [string[]]$Addresses) {
    foreach ($entry in @($List)) {
        foreach ($ip in @($Addresses)) {
            if (("$entry" -eq $ip) -or ("$entry" -eq "$ip/32") -or ("$entry" -eq "$ip/255.255.255.255")) { return $true }
        }
    }
    return $false
}

# VPN clients open their tunnel with an inbound allow rule scoped to it, so SSH can still
# come in over that interface even when its network category is Public. The scope is either
# the interface (New-NetFirewallRule -InterfaceAlias) or the tunnel address (NetBird runs
# 'netsh advfirewall firewall add rule name=Netbird dir=in action=allow profile=any localip=<wt0 IP>').
# Returns the display name of such a rule, or $null. Read-only; never fails the run.
function Find-InterfaceAllowRule([string]$Alias, [string[]]$Addresses) {
    try {
        $candidates = @(Get-NetFirewallInterfaceFilter -All -ErrorAction SilentlyContinue |
            Where-Object { @($_.InterfaceAlias) -contains $Alias } |
            ForEach-Object { Get-NetFirewallRule -AssociatedNetFirewallInterfaceFilter $_ -ErrorAction SilentlyContinue })
        if (@($Addresses).Count -gt 0) {
            $candidates += @(Get-NetFirewallAddressFilter -All -ErrorAction SilentlyContinue |
                Where-Object { Test-AddressListHasIp $_.LocalAddress $Addresses } |
                ForEach-Object { Get-NetFirewallRule -AssociatedNetFirewallAddressFilter $_ -ErrorAction SilentlyContinue })
        }
        foreach ($rule in $candidates) {
            if (($null -eq $rule) -or ($rule.Name -eq $SshFirewallRuleName)) { continue }
            if (($rule.Enabled -ne "True") -or ($rule.Direction -ne "Inbound") -or ($rule.Action -ne "Allow")) { continue }
            if (-not ((Get-ProfileMask $rule.Profile) -band $ProfilePublicBit)) { continue }
            # Not narrowed to another interface or another local address
            $ifFilter = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
            if ($ifFilter -and (@($ifFilter.InterfaceAlias) -notcontains "Any") -and (@($ifFilter.InterfaceAlias) -notcontains $Alias)) { continue }
            $addrFilter = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
            if ($addrFilter -and (@($addrFilter.LocalAddress) -notcontains "Any") -and (-not (Test-AddressListHasIp $addrFilter.LocalAddress $Addresses))) { continue }
            # Covers TCP 22 and is not limited to another program or service
            $port = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
            if (-not (Test-PortFilterAllowsSsh $port)) { continue }
            $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
            if ($app -and ($app.Program -ne "Any") -and ($app.Program -notlike "*\sshd.exe")) { continue }
            $svc = Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
            if ($svc -and ($svc.Service -ne "Any") -and ($svc.Service -ne "sshd")) { continue }
            return $rule.DisplayName
        }
    } catch { }
    return $null
}

function Show-Summary {
    Write-Step "Verification"
    $ok = $true

    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq "Running") {
        Write-Info "sshd: Running ($($svc.StartType))"
    } else {
        Write-Warn "sshd: not running"; $ok = $false
    }

    $listen = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
    if ($listen) {
        Write-Info "Port 22: listening"
    } else {
        Write-Warn "Port 22: not listening"; $ok = $false
    }

    $rule = Get-NetFirewallRule -Name $SshFirewallRuleName -ErrorAction SilentlyContinue
    if ($rule -and $rule.Enabled -eq "True") {
        Write-Info "Firewall: '$SshFirewallRuleName' enabled (profile: $($rule.Profile))"
    } else {
        Write-Warn "Firewall: rule '$SshFirewallRuleName' missing or disabled"; $ok = $false
    }

    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
    $addrs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" })
    $closedIndex = @{}
    foreach ($p in $profiles) {
        if ((-not $AllowPublicNetwork) -and ($p.NetworkCategory -eq "Public")) {
            $ifAddrs = @($addrs | Where-Object { [int]$_.InterfaceIndex -eq [int]$p.InterfaceIndex } | ForEach-Object { $_.IPAddress })
            $via = Find-InterfaceAllowRule $p.InterfaceAlias $ifAddrs
            if ($via) {
                Write-Info "Network '$($p.InterfaceAlias)': Public, but firewall rule '$via' allows inbound on this interface"
            } else {
                Write-Warn "Network '$($p.InterfaceAlias)': Public -> SSH is closed on this network (default)."
                Write-Warn "  Trusted network or VM: run again with -SetPrivateNetwork (or -AllowPublicNetwork)."
                $closedIndex[[int]$p.InterfaceIndex] = $true
                $ok = $false
            }
        } else {
            Write-Info "Network '$($p.InterfaceAlias)': $($p.NetworkCategory)"
        }
    }

    $sshdExe = Get-SshdExe
    if ($sshdExe -and (Test-Path $sshdExe)) {
        $effective = Invoke-Native $sshdExe @("-T")
        $pwLine = ($effective.Output -split "`r?`n") | Where-Object { $_ -match '^passwordauthentication\s' } | Select-Object -First 1
        if ($pwLine -match '\sno$') {
            Write-Info "Password login: disabled (key only)"
        } elseif ($pwLine -match '\syes$') {
            Write-Info "Password login: enabled (use -PublicKey ... -DisablePasswordAuth to turn it off)"
        }
    }

    # Only addresses on connected networks; skips WSL/Hyper-V/Docker virtual adapters (vEthernet)
    $profileIndex = @($profiles | ForEach-Object { [int]$_.InterfaceIndex })
    $onNetworks = @($addrs | Where-Object { $profileIndex -contains [int]$_.InterfaceIndex })
    if ($onNetworks.Count -gt 0) { $addrs = $onNetworks }
    $user = $env:USERNAME

    Write-Host ""
    if ($ok) {
        Write-Host "SSH server is ready. From another machine:" -ForegroundColor Green
    } else {
        Write-Host "Some checks failed (see [WARN] above). After fixing, try from another machine:" -ForegroundColor Yellow
    }
    foreach ($a in $addrs) {
        $note = $a.InterfaceAlias
        if ($closedIndex.ContainsKey([int]$a.InterfaceIndex)) { $note += ", closed: Public network" }
        Write-Host ("  ssh {0}@{1}    # {2}" -f $user, $a.IPAddress, $note)
    }
    Write-Host ""
    Write-Host "Notes:"
    Write-Host "  - Log in with the Windows account name above (for a Microsoft account, use its password, not the PIN)."
    Write-Host "  - If the connection times out, check the network path and any hypervisor/VM firewall in between."
    Write-Host "  - To copy a key from macOS/Linux: run this script again with -PublicKey `"<contents of ~/.ssh/id_ed25519.pub>`"."
    Write-Host "  - After key login works, add -DisablePasswordAuth to turn off password login."
    # No 'exit' here: with 'irm | iex' it would close the caller's PowerShell window.
}

############################################
# Main
############################################
# 'irm | iex' runs in the caller's scope, so restore the preference afterwards.
$previousErrorAction = $ErrorActionPreference
$ErrorActionPreference = "Stop"

# Optional logging (-Log / -LogFile). Off by default: with neither switch,
# no transcript is started and the run behaves exactly as before.
$logPath = ""
if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
    $logPath = $LogFile
} elseif ($Log) {
    $logPath = Join-Path $env:TEMP ("setup-windows-ssh_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
}

$transcriptStarted = $false
if ($logPath -ne "") {
    try {
        $logDir = Split-Path -Path $logPath -Parent
        if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Start-Transcript -Path $logPath -Force | Out-Null
        $transcriptStarted = $true
        Write-Info "Logging this run to $logPath"
    } catch {
        Write-Warn ("Could not start logging ({0}). Continuing without a log file." -f $_.Exception.Message)
    }
}

try {
    Test-Preconditions
    Install-OpenSshServer
    Enable-SshdService
    Enable-SshFirewallRule
    Set-SshDefaultShell
    Add-SshPublicKey
    Disable-SshPasswordAuth
    Enable-RemoteDesktop
    Set-PrivateNetworkProfile
    Show-Summary
} finally {
    $ErrorActionPreference = $previousErrorAction
    # Always stop a transcript we started, so 'irm | iex' does not leave logging
    # running in the caller's session.
    if ($transcriptStarted) {
        try { Stop-Transcript | Out-Null } catch { }
        Write-Host ""
        Write-Host "[INFO] Full log saved to: $logPath" -ForegroundColor Green
    }
}
