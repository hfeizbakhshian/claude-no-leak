#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Launch', 'Check', 'CheckProxy', 'VerifyFirewall')]
    [string]$Mode = 'Install',
    [switch]$Update,
    [ValidatePattern('^Claude_[A-Za-z0-9._-]+_pzs8sxrjxfjjc$')]
    [string]$PackageFullName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$packageFamily = 'Claude_pzs8sxrjxfjjc'
$installDir = Join-Path $env:ProgramFiles 'Claude Desktop Proxy'
$installedScript = Join-Path $installDir 'setup-windows.ps1'
$settingsPath = Join-Path $env:LOCALAPPDATA 'Claude Desktop Proxy\settings.json'
$launchLogPath = Join-Path (Split-Path $settingsPath) 'launch.log'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
# Full-trust desktop loopback remains local. Use the same Any rule as the
# Windows CLI guard; Windows Firewall rejects explicit zero-length prefixes.
$blockedAddresses = 'Any'

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-Settings {
    $settings = @{ Port = '10808'; Country = 'DE'; Recheck = '120'; ManagedProxy = '' }
    if (Test-Path -LiteralPath $settingsPath) {
        $saved = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
        $settings.Port = "$($saved.Port)"
        $settings.Country = "$($saved.Country)"
        $settings.Recheck = "$($saved.Recheck)"
        if ($saved.PSObject.Properties['ManagedProxy']) {
            $settings.ManagedProxy = [string]$saved.ManagedProxy
        }
    }
    if ($env:CLAUDE_PROXY_PORT) { $settings.Port = $env:CLAUDE_PROXY_PORT }
    if ($env:CLAUDE_EXPECTED_COUNTRY) { $settings.Country = $env:CLAUDE_EXPECTED_COUNTRY }
    if ($env:CLAUDE_COUNTRY_RECHECK_SECONDS) { $settings.Recheck = $env:CLAUDE_COUNTRY_RECHECK_SECONDS }
    if ($env:CLAUDE_PROXY_HOST -and $env:CLAUDE_PROXY_HOST -ne '127.0.0.1') {
        throw 'CLAUDE_PROXY_HOST must be 127.0.0.1.'
    }
    if ($settings.Port -notmatch '^[0-9]{1,5}$' -or [int]$settings.Port -lt 1 -or [int]$settings.Port -gt 65535) {
        throw 'CLAUDE_PROXY_PORT must be between 1 and 65535.'
    }
    if ($settings.Country -cnotmatch '^[A-Z]{2}$') {
        throw 'CLAUDE_EXPECTED_COUNTRY must be a two-letter uppercase code.'
    }
    if ($settings.Recheck -notmatch '^[0-9]{1,5}$' -or [int]$settings.Recheck -lt 1) {
        throw 'CLAUDE_COUNTRY_RECHECK_SECONDS must be between 1 and 99999.'
    }
    return $settings
}

function Set-ClaudeProxyPolicy([switch]$Apply) {
    $machinePath = 'HKLM:\SOFTWARE\Policies\Claude'
    $userPath = 'HKCU:\SOFTWARE\Policies\Claude'
    $machine = if (Test-Path -LiteralPath $machinePath) {
        Get-ItemProperty -LiteralPath $machinePath
    }
    $machinePolicy = $machine -and
        @($machine.PSObject.Properties.Name | Where-Object { $_ -notlike 'PS*' }).Count -gt 0
    $path = if ($machinePolicy) { $machinePath } else { $userPath }
    $policy = if ($machinePolicy) {
        $machine
    } elseif (Test-Path -LiteralPath $userPath) {
        Get-ItemProperty -LiteralPath $userPath
    }
    $pinned = $null
    $pac = $null
    if ($policy) {
        $pinnedProperty = $policy.PSObject.Properties['egressProxyUrl']
        $pacProperty = $policy.PSObject.Properties['egressProxyPacUrl']
        if ($pinnedProperty) { $pinned = $pinnedProperty.Value }
        if ($pacProperty) { $pac = $pacProperty.Value }
    }
    if ($pac) { throw "Claude already has a proxy PAC policy at $path. Resolve it before using the protected launcher." }
    if ($pinned -eq $proxy) { return $true }
    if ($pinned -and ($machinePolicy -or -not $Apply -or $pinned -ne $settings.ManagedProxy)) {
        throw "Claude's proxy policy at $path differs from $proxy. Review the policy or re-run setup with the matching proxy port."
    }
    if (-not $Apply) { return }
    if ($machinePolicy) {
        Write-Warning "Machine-wide Claude policy takes precedence. The launcher will pass $proxy as an Electron argument."
        return
    }
    if (-not (Test-Path -LiteralPath $userPath)) { New-Item -Path $userPath -Force | Out-Null }
    New-ItemProperty -LiteralPath $userPath -Name 'egressProxyUrl' -PropertyType String -Value $proxy -Force | Out-Null
    $settings.ManagedProxy = $proxy
    return $true
}

function Get-ProxyExitCountry {
    $sources = @(
        @{ Name = 'IPinfo'; Url = 'https://ipinfo.io/country'; Field = '' }
        @{ Name = 'IPWHOIS'; Url = 'https://ipwho.is/?fields=success,country_code'
            Field = 'country_code'; Status = 'success'; ExpectedStatus = $true }
        @{ Name = 'Country.is'; Url = 'https://api.country.is/'; Field = 'country' }
        @{ Name = 'ipapi.co'; Url = 'https://ipapi.co/country/'; Field = '' }
    )
    $ipApiKey = $env:CLAUDE_IP_API_KEY
    if (-not $ipApiKey) {
        $ipApiKey = [Environment]::GetEnvironmentVariable('CLAUDE_IP_API_KEY', 'User')
    }
    if ($ipApiKey) {
        $sources += @{ Name = 'IP-API Pro'; Url = 'https://pro.ip-api.com/json/?fields=status,countryCode'
            Field = 'countryCode'; Status = 'status'; ExpectedStatus = 'success'; UseKey = $true }
    }

    foreach ($source in $sources) {
        if ($source.ContainsKey('UseKey')) {
            # Keep the query key out of the curl command line and verbose output.
            $url = $source.Url + '&key=' + [Uri]::EscapeDataString($ipApiKey)
            $body = ('url = "{0}"' -f $url) | & $curl @proxyCurl --fail --max-time 5 --config '-'
        } else {
            $body = & $curl @proxyCurl --fail --max-time 5 $source.Url
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Verbose "$($source.Name) lookup failed (curl exit code $LASTEXITCODE)."
            continue
        }

        $country = ($body -join "`n").Trim()
        if ($source.Field) {
            try { $response = ConvertFrom-Json -InputObject $country -ErrorAction Stop }
            catch {
                Write-Verbose "$($source.Name) returned invalid JSON."
                continue
            }
            if ($null -eq $response) { continue }
            $properties = $response.PSObject.Properties
            if ($source.ContainsKey('Status') -and
                ($null -eq $properties[$source.Status] -or $properties[$source.Status].Value -cne $source.ExpectedStatus)) {
                Write-Verbose "$($source.Name) returned an unsuccessful status."
                continue
            }
            if ($null -eq $properties[$source.Field]) { continue }
            $country = [string]$properties[$source.Field].Value
        }
        if ($country -cmatch '^[A-Z]{2}$') {
            Write-Verbose "$($source.Name) reported $country."
            return $country
        }
        Write-Verbose "$($source.Name) did not return a two-letter country code."
    }
    return 'unknown'
}

function Assert-Proxy {
    $country = Get-ProxyExitCountry
    if ($country -ne $settings.Country) {
        if ($country -eq 'unknown') {
            throw "Could not verify the country through HTTP proxy $proxy. Check its HTTP port or run with -Mode CheckProxy -Verbose for provider results."
        }
        throw "Proxy $proxy reports '$country'. Expected '$($settings.Country)'."
    }
}

function Assert-ClaudeProxyTransport {
    $status = & $curl @proxyCurl --show-error --max-time 12 --output NUL --write-out '%{http_code}' 'https://claude.ai/'
    if ($LASTEXITCODE -ne 0 -or $status -notmatch '^[1-5][0-9]{2}$') {
        throw "Claude.ai could not be reached through $proxy (curl exit code $LASTEXITCODE)."
    }
    Write-Verbose "Claude.ai returned HTTP $status through $proxy."
}

function Get-ClaudePackage {
    $package = Get-AppxPackage -Name Claude |
        Where-Object { $_.PackageFamilyName -eq $packageFamily } |
        Sort-Object Version -Descending | Select-Object -First 1
    return $package
}

function Get-ClaudeInstall($Package) {
    if (-not $Package) { throw 'Install the Claude Desktop MSIX with this script first.' }
    $separator = [IO.Path]::DirectorySeparatorChar
    $root = [IO.Path]::GetFullPath($Package.InstallLocation).TrimEnd($separator) + $separator
    $manifest = Get-AppxPackageManifest -Package $Package.PackageFullName
    $entries = $manifest.SelectNodes(
        "//*[local-name()='Applications']/*[local-name()='Application' and @Id='Claude' and @Executable]"
    )
    $main = @(
        foreach ($entry in $entries) {
            $relative = $entry.GetAttribute('Executable').Replace([char]92, $separator)
            if ([IO.Path]::GetFileName($relative) -ine 'claude.exe') { continue }
            $path = [IO.Path]::GetFullPath((Join-Path $root $relative))
            if ($path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $path }
        }
    )
    $programs = @(Get-ChildItem -LiteralPath $root -Filter '*.exe' -File -Recurse |
        Select-Object -ExpandProperty FullName)
    if ($main.Count -ne 1 -or $main[0] -notin $programs) {
        throw 'The Claude executable from the MSIX manifest could not be located.'
    }
    $install = @{ Main = $main[0]; Programs = $programs; AppId = "$packageFamily!Claude" }
    $direct = $manifest.SelectSingleNode(
        "//*[local-name()='Applications']/*[local-name()='Application' and @Id='ClaudeDirect' and @Executable]"
    )
    if ($direct) {
        $relative = $direct.GetAttribute('Executable').Replace([char]92, $separator)
        if ([IO.Path]::GetFullPath((Join-Path $root $relative)) -ieq $install.Main) {
            $install.DirectAppId = "$packageFamily!ClaudeDirect"
        }
    }
    return $install
}

function Get-GuardStatePath([string]$FullName) {
    Join-Path $installDir "$FullName.guard.json"
}

function Get-GuardedInstall($Package) {
    if (-not $Package) { throw 'Install the Claude Desktop MSIX with this script first.' }
    $statePath = Get-GuardStatePath $Package.PackageFullName
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        throw 'This MSIX version has no guard configuration. Re-run setup as administrator.'
    }
    # Setup writes this file under Program Files. Standard-user launches can
    # verify the configured paths without enumerating the WindowsApps folder.
    Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
}

function Get-RuleName([string]$Program) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Program.ToUpperInvariant())
        $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
        return "ClaudeDesktopProxy-$hash"
    }
    finally { $sha.Dispose() }
}

function Assert-FirewallProfiles {
    if ((Get-Service -Name MpsSvc).Status -ne 'Running') {
        throw 'Windows Defender Firewall service is stopped.'
    }
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    if ($profiles.Count -ne 3) { throw 'Could not verify the three Windows Firewall profiles.' }
    foreach ($profile in $profiles) {
        if ($profile.Enabled -ne 'True' -or $profile.AllowLocalFirewallRules -eq 'False' -or
            @($profile.DisabledInterfaceAliases | Where-Object { $_ -and $_ -ne 'NotConfigured' }).Count -gt 0) {
            throw "Firewall profile '$($profile.Name)' does not enforce local rules on all interfaces."
        }
    }
}

function Assert-FirewallGuard($Install) {
    Assert-FirewallProfiles
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Group 'Claude Desktop Proxy')
    foreach ($program in $Install.Programs) {
        $rule = @($rules | Where-Object Name -eq (Get-RuleName $program))
        if ($rule.Count -ne 1 -or $rule[0].Enabled -ne 'True' -or $rule[0].Direction -ne 'Outbound' -or
            $rule[0].Action -ne 'Block' -or $rule[0].Profile -ne 'Any') {
            throw "The active firewall rule for '$program' is missing or disabled. Re-run setup as administrator."
        }
        $app = $rule[0] | Get-NetFirewallApplicationFilter
        $addresses = $rule[0] | Get-NetFirewallAddressFilter
        $ports = $rule[0] | Get-NetFirewallPortFilter
        if ($app.Program -ine $program -or ($addresses.LocalAddress -join ',') -ne 'Any' -or
            ($addresses.RemoteAddress -join ',') -ne $blockedAddresses -or
            $ports.Protocol -ne 'Any') {
            throw "The firewall filter for '$program' does not match the guard. Re-run setup as administrator."
        }
    }
}

function Add-FirewallGuard($Install) {
    Assert-FirewallProfiles
    foreach ($program in $Install.Programs) {
        $name = Get-RuleName $program
        $filters = @{
            Direction = 'Outbound'; Action = 'Block'; Program = $program; Profile = 'Any'
            Enabled = 'True'; RemoteAddress = $blockedAddresses; LocalAddress = 'Any'; Protocol = 'Any'
        }
        if (Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction SilentlyContinue) {
            Set-NetFirewallRule -PolicyStore PersistentStore -Name $name @filters | Out-Null
        } else {
            New-NetFirewallRule -PolicyStore PersistentStore -Name $name -Group 'Claude Desktop Proxy' `
                -DisplayName "Claude Desktop Proxy - $([IO.Path]::GetFileName($program))" @filters | Out-Null
        }
    }
    Assert-FirewallGuard $Install
}

function Assert-GuardForLaunch($Install, [string]$FullName) {
    try { Assert-FirewallGuard $Install }
    catch {
        $permissionDenied = $_.CategoryInfo.Category -eq 'PermissionDenied' -or
            $_.FullyQualifiedErrorId -match 'AccessDenied|0x80041003|0x80070005' -or
            $_.Exception -is [UnauthorizedAccessException] -or
            $_.Exception.HResult -in -2147024891, -2147217405
        if (-not $permissionDenied -or (Test-Administrator)) { throw }
        if (-not (Test-Path -LiteralPath $installedScript -PathType Leaf)) { throw }
        $verify = Start-Process -FilePath $windowsPowerShell -Verb RunAs -Wait -PassThru -ArgumentList (
            '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode VerifyFirewall -PackageFullName "{1}"' -f
                $installedScript, $FullName
        )
        if ($verify.ExitCode -ne 0) { throw 'The elevated firewall verification failed.' }
    }
}

function Install-ClaudePackage {
    $architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($architecture -eq 'AMD64') { $platform = 'x64' }
    elseif ($architecture -eq 'Arm64') { $platform = 'arm64' }
    else { throw "Unsupported Windows architecture: $architecture." }

    $temp = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        $file = Join-Path $temp 'Claude.msix'
        $url = "https://claude.ai/api/desktop/win32/$platform/msix/latest/redirect"
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            & $curl @proxyCurl --fail --show-error --location --max-time 600 --continue-at '-' --output $file $url
            if ($LASTEXITCODE -eq 0) { break }
            if ($attempt -eq 3 -or $LASTEXITCODE -notin 18, 28, 55, 56, 92) {
                throw 'The official Claude Desktop MSIX download failed.'
            }
            Write-Warning 'The download was interrupted. Resuming through the same proxy.'
        }
        # AppX deployment verifies the package signature and publisher trust.
        Add-AppxPackage -Path $file
    }
    finally { Remove-Item -LiteralPath $temp -Recurse -Force }
}

function Assert-ClaudeClosed($Install) {
    if (Get-Process -Name Claude -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq $Install.Main }) {
        throw 'Quit Claude Desktop completely, including its notification-area icon, and retry.'
    }
}

function Write-LaunchLog([string]$Message) {
    if ($Mode -ne 'Launch') { return }
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Verbose $line
    try { Add-Content -LiteralPath $launchLogPath -Value $line -Encoding UTF8 }
    catch { Write-Verbose "Could not write the launch log: $($_.Exception.Message)" }
}

function Find-ClaudeHandoff($Install, [int]$SessionId, [datetime]$StartedAt) {
    # MSIX activation can return a starter process that exits after handing
    # off to Electron. Only follow the guarded executable in this session.
    $running = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'Claude.exe' AND SessionId = $SessionId" |
        Where-Object {
            $_.ExecutablePath -ieq $Install.Main -and $_.CreationDate -and $_.CreationDate -ge $StartedAt -and
            $_.CommandLine -and $_.CommandLine -notmatch '(?:^|[\s"])--type(?:=|[\s"])'
        })
    if ($running.Count -eq 1) {
        Get-Process -Id $running[0].ProcessId -ErrorAction SilentlyContinue
    }
}

function Wait-ClaudeMainWindow($Process) {
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if ($Process.WaitForExit(250)) { return $false }
        if ([ClaudeDesktopProxy.PackagedApp]::ShowMainWindow($Process.Id)) {
            Write-LaunchLog "Claude Desktop window is visible (process $($Process.Id))."
            return $true
        }
    }
    Write-LaunchLog "Claude Desktop process $($Process.Id) is running; no main window was visible after five seconds."
    return $true
}

function Start-ClaudeFromWindowsShell($Install) {
    Assert-ClaudeClosed $Install
    $startedAt = Get-Date
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    Write-LaunchLog 'Trying the Windows Shell entry with the verified Claude proxy policy.'
    $explorer = Join-Path $env:SystemRoot 'explorer.exe'
    Start-Process -FilePath $explorer -ArgumentList "shell:AppsFolder\$($Install.AppId)"
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $process = Find-ClaudeHandoff $Install $sessionId $startedAt
        if ($process) {
            Write-LaunchLog "Windows Shell started Claude Desktop process $($process.Id)."
            if (Wait-ClaudeMainWindow $process) { return $process }
            throw "Windows Shell started process $($process.Id), which then exited."
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'Windows Shell did not leave a running Claude Desktop process.'
}

function Write-ClaudeStartupDiagnostics([datetime]$StartedAt) {
    $logDirs = @(
        (Join-Path $env:LOCALAPPDATA 'Claude\logs')
        (Join-Path $env:APPDATA 'Claude\logs')
        (Join-Path $env:LOCALAPPDATA "Packages\$packageFamily\LocalCache\Roaming\Claude\logs")
        (Join-Path $env:LOCALAPPDATA "Packages\$packageFamily\LocalCache\Local\Claude\logs")
    )
    $mainLogs = @(foreach ($dir in $logDirs) {
        if (Test-Path -LiteralPath $dir) {
            Get-ChildItem -LiteralPath $dir -Filter 'main*.log' -File -ErrorAction SilentlyContinue
        }
    })
    if ($mainLogs.Count) {
        foreach ($log in $mainLogs | Sort-Object LastWriteTime -Descending | Select-Object -First 3) {
            Write-LaunchLog "Claude app log: $($log.FullName), last changed $($log.LastWriteTime)."
        }
    } else {
        Write-LaunchLog 'No Claude main log was found in the standard or MSIX log directories.'
    }

    foreach ($channel in @('Microsoft-Windows-AppModel-Runtime/Admin', 'Application')) {
        try {
            $events = Get-WinEvent -FilterHashtable @{ LogName = $channel; StartTime = $StartedAt.AddSeconds(-2) } `
                -MaxEvents 40 -ErrorAction SilentlyContinue
            foreach ($event in $events | Where-Object { $_.Message -match 'claude' } | Select-Object -First 6) {
                Write-LaunchLog "Windows event $($event.ProviderName)/$($event.Id): $($event.Message.Trim())"
            }
        }
        catch { Write-LaunchLog "Could not read Windows events from ${channel}: $($_.Exception.Message)" }
    }
}

function Start-GuardedClaude($Install, [string]$Arguments, [switch]$UseWindowsShell) {
    $appIds = @($Install.AppId)
    if ($Install.PSObject.Properties['DirectAppId'] -and $Install.DirectAppId) {
        $appIds += $Install.DirectAppId
    }
    $errors = @()
    $attemptStartedAt = Get-Date
    foreach ($appId in $appIds) {
        Assert-ClaudeClosed $Install
        Write-LaunchLog "Activating $appId."
        try {
            $startedAt = Get-Date
            $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
            $processId = [ClaudeDesktopProxy.PackagedApp]::Activate($appId, $Arguments)
            if (-not $processId) { throw 'Windows did not return a Claude Desktop process ID.' }
            Write-LaunchLog "Windows returned process $processId."
            $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
            if ($process -and $process.ProcessName -ieq 'Claude' -and (Wait-ClaudeMainWindow $process)) {
                return $process
            }
            $exitDetails = ''
            if ($process -and $process.HasExited) {
                try {
                    $exitCode = $process.ExitCode
                    if ($null -ne $exitCode) { $exitDetails = " (exit code $exitCode)" }
                }
                catch { Write-LaunchLog "Windows did not provide the exit code for process $processId." }
            }
            for ($attempt = 0; $attempt -lt 5; $attempt++) {
                try { $handoff = Find-ClaudeHandoff $Install $sessionId $startedAt }
                catch {
                    Write-LaunchLog "Could not look for a replacement process: $($_.Exception.Message)"
                    break
                }
                if ($handoff) {
                    Write-LaunchLog "Following the Claude Desktop handoff from process $processId to $($handoff.Id)."
                    if (Wait-ClaudeMainWindow $handoff) { return $handoff }
                    break
                }
                Start-Sleep -Milliseconds 250
            }
            throw "Process $processId exited during startup$exitDetails and no Claude Desktop process took over."
        }
        catch {
            $message = "${appId}: $($_.Exception.Message)"
            Write-LaunchLog $message
            $errors += $message
            continue
        }
    }
    if ($UseWindowsShell) {
        try { return (Start-ClaudeFromWindowsShell $Install) }
        catch {
            $message = "Windows Shell: $($_.Exception.Message)"
            Write-LaunchLog $message
            $errors += $message
        }
    }
    try { Write-ClaudeStartupDiagnostics $attemptStartedAt }
    catch { Write-LaunchLog "Startup diagnostics failed: $($_.Exception.Message)" }
    throw ($errors -join "`n")
}

$stage = 'Verify Windows Firewall'
try {
    Write-LaunchLog 'Claude (Protected) started.'
    if ($Mode -eq 'VerifyFirewall') {
        if (-not (Test-Administrator)) { throw 'Firewall verification requires administrator privileges.' }
        $targetPackage = if ($PackageFullName) {
            Get-AppxPackage -AllUsers -Name Claude | Where-Object {
                $_.PackageFullName -eq $PackageFullName -and $_.PackageFamilyName -eq $packageFamily
            } | Select-Object -First 1
        } else {
            Get-ClaudePackage
        }
        Assert-FirewallGuard (Get-GuardedInstall $targetPackage)
        exit 0
    }

    $stage = 'Read proxy settings'
    $settings = Get-Settings
    $proxy = 'http://127.0.0.1:{0}' -f [int]$settings.Port
    Remove-Item Env:NO_PROXY -ErrorAction SilentlyContinue
    $proxyCurl = @('-q', '--silent', '--proxy', $proxy, '--proto', '=https',
        '--proto-redir', '=https', '--connect-timeout', '4')

    if ($Mode -eq 'CheckProxy') {
        $stage = 'Check proxy country'
        Assert-Proxy
        $stage = 'Check the route to Claude.ai'
        Assert-ClaudeProxyTransport
        Write-Host "HTTP proxy $proxy confirmed in $($settings.Country). Claude.ai responded through it."
        exit 0
    }

    if ($Mode -eq 'Install') {
        $stage = 'Set up Claude Desktop'
        if (-not (Test-Administrator)) { throw 'Run setup in Windows PowerShell as Administrator.' }
        $package = Get-ClaudePackage
        if ($package) { Assert-ClaudeClosed (Get-ClaudeInstall $package) }
        Assert-FirewallProfiles
        Assert-Proxy
        if ($Update -or -not $package) { Install-ClaudePackage }
        $package = Get-ClaudePackage
        $install = Get-ClaudeInstall $package
        Add-FirewallGuard $install
        $stage = 'Configure the Claude Desktop proxy policy'
        [void](Set-ClaudeProxyPolicy -Apply)

        New-Item -ItemType Directory -Force -Path $installDir, (Split-Path $settingsPath) | Out-Null
        if ($PSCommandPath -ine $installedScript) {
            Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
        }
        $install | ConvertTo-Json | Set-Content -LiteralPath (Get-GuardStatePath $package.PackageFullName) -Encoding UTF8
        $settings | ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding UTF8
        $shell = New-Object -ComObject WScript.Shell
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $programs = [Environment]::GetFolderPath('Programs')
        foreach ($folder in @($desktop, $programs)) {
            $link = $shell.CreateShortcut((Join-Path $folder 'Claude (Protected).lnk'))
            $link.TargetPath = $windowsPowerShell
            $link.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Mode Launch' -f $installedScript
            $link.IconLocation = "$($install.Main),0"
            $link.Save()
        }
        Write-Host "Installed Claude (Protected) in Start and on the desktop. Proxy: $proxy."
        exit 0
    }

    if ($Mode -eq 'Launch' -and (Test-Administrator)) {
        throw 'Open Claude (Protected) from the desktop or Start menu in your normal Windows session.'
    }
    $stage = 'Read the MSIX guard configuration'
    Write-LaunchLog $stage
    $package = Get-ClaudePackage
    $install = Get-GuardedInstall $package
    $stage = 'Verify Windows Firewall'
    Write-LaunchLog $stage
    Assert-GuardForLaunch $install $package.PackageFullName
    $stage = 'Check the protected proxy'
    Write-LaunchLog $stage
    Assert-Proxy
    Assert-ClaudeProxyTransport
    if ($Mode -eq 'Check') {
        Write-Host 'Active firewall rules and the proxy are ready.'
        exit 0
    }

    $stage = 'Check the Claude Desktop proxy policy'
    Write-LaunchLog $stage
    $proxyPolicyMatches = [bool](Set-ClaudeProxyPolicy)
    $stage = 'Activate the Claude Desktop MSIX'
    Write-LaunchLog $stage
    $arguments = @(
        "--proxy-server=$proxy", '--disable-quic',
        '--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost"'
    ) -join ' '
    if (-not ('ClaudeDesktopProxy.PackagedApp' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace ClaudeDesktopProxy {
    public static class PackagedApp {
        private delegate bool EnumWindowsCallback(IntPtr window, IntPtr value);

        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsCallback callback, IntPtr value);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder name, int capacity);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextLength(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr window);
        [DllImport("user32.dll")] private static extern bool ShowWindowAsync(IntPtr window, int command);
        [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);

        public static bool ShowMainWindow(uint processId) {
            bool found = false;
            EnumWindows(delegate(IntPtr window, IntPtr value) {
                uint owner;
                GetWindowThreadProcessId(window, out owner);
                if (owner != processId || GetWindowTextLength(window) == 0) return true;
                var name = new StringBuilder(64);
                GetClassName(window, name, name.Capacity);
                if (name.ToString() != "Chrome_WidgetWin_1") return true;
                found = IsWindowVisible(window) && !IsIconic(window);
                if (!found) ShowWindowAsync(window, 9); // SW_RESTORE
                else SetForegroundWindow(window);
                return false;
            }, IntPtr.Zero);
            return found;
        }

        [ComImport, Guid("2E941141-7F97-4756-BA1D-9DECDE894A3D")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IApplicationActivationManager {
            [PreserveSig]
            int ActivateApplication(
                [MarshalAs(UnmanagedType.LPWStr)] string appUserModelId,
                [MarshalAs(UnmanagedType.LPWStr)] string arguments,
                uint options, out uint processId);
        }

        public static uint Activate(string appUserModelId, string arguments) {
            var managerType = Type.GetTypeFromCLSID(new Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C"), true);
            var manager = (IApplicationActivationManager)Activator.CreateInstance(managerType);
            try {
                uint processId;
                Marshal.ThrowExceptionForHR(manager.ActivateApplication(appUserModelId, arguments, 0, out processId));
                return processId;
            } finally {
                Marshal.ReleaseComObject(manager);
            }
        }
    }
}
'@
    }
    if ((Get-ClaudePackage).PackageFullName -ne $package.PackageFullName) {
        throw 'Claude Desktop changed versions during launch. Re-run setup as administrator.'
    }
    $app = Start-GuardedClaude $install $arguments -UseWindowsShell:$proxyPolicyMatches
    $stage = 'Monitor the protected proxy'
    Write-LaunchLog "Monitoring Claude Desktop process $($app.Id)."
    try {
        while (-not $app.WaitForExit([int]$settings.Recheck * 1000)) {
            Assert-Proxy
        }
    }
    finally {
        if (-not $app.HasExited) {
            $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
            & $taskkill /PID $app.Id /T /F | Out-Null
            if (-not $app.WaitForExit(3000)) { Stop-Process -Id $app.Id -Force }
        }
    }
    Write-LaunchLog 'Claude Desktop closed.'
    exit 0
}
catch {
    $errorText = "${stage}: $($_.Exception.Message)"
    Write-LaunchLog $errorText
    [Console]::Error.WriteLine($errorText)
    if ($Mode -eq 'Launch') {
        try {
            $shell = New-Object -ComObject WScript.Shell
            [void]$shell.Popup("$errorText`n`nLaunch log: $launchLogPath", 0, 'Claude (Protected)', 16)
        }
        catch { Write-LaunchLog "Could not show the error dialog: $($_.Exception.Message)" }
    }
    exit 1
}
