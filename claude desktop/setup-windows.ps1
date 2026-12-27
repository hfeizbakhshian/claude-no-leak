#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Launch', 'Check', 'CheckProxy', 'VerifyFirewall')]
    [string]$Mode = 'Install',
    [switch]$Update
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$packageFamily = 'Claude_pzs8sxrjxfjjc'
$installDir = Join-Path $env:ProgramFiles 'Claude Desktop Proxy'
$installedScript = Join-Path $installDir 'setup-windows.ps1'
$settingsPath = Join-Path $env:LOCALAPPDATA 'Claude Desktop Proxy\settings.json'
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
    $settings = @{ Port = '10808'; Country = 'DE'; Recheck = '120' }
    if (Test-Path -LiteralPath $settingsPath) {
        $saved = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
        $settings = @{ Port = "$($saved.Port)"; Country = "$($saved.Country)"; Recheck = "$($saved.Recheck)" }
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

function Get-ProxyExitCountry {
    $sources = @(
        @{ Name = 'IPinfo'; Url = 'https://ipinfo.io/country'; Field = '' }
        @{ Name = 'Country.is'; Url = 'https://api.country.is/'; Field = 'country' }
        @{ Name = 'IPWHOIS'; Url = 'https://ipwho.is/?fields=success,country_code'
            Field = 'country_code'; Status = 'success'; ExpectedStatus = $true }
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
            $body = ('url = "{0}"' -f $url) | & $curl @proxyCurl --fail --max-time 8 --config '-'
        } else {
            $body = & $curl @proxyCurl --fail --max-time 8 $source.Url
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
    return @{ Main = $main[0]; Programs = $programs }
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

function Assert-GuardForLaunch($Install) {
    try { Assert-FirewallGuard $Install }
    catch {
        if ($_.FullyQualifiedErrorId -notmatch 'AccessDenied|0x80041003|0x80070005' -and
            $_.Exception -isnot [UnauthorizedAccessException]) { throw }
        if (-not (Test-Path -LiteralPath $installedScript -PathType Leaf)) { throw }
        $verify = Start-Process -FilePath $windowsPowerShell -Verb RunAs -Wait -PassThru -ArgumentList (
            '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode VerifyFirewall' -f $installedScript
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

try {
    if ($Mode -eq 'VerifyFirewall') {
        Assert-FirewallGuard (Get-ClaudeInstall (Get-ClaudePackage))
        exit 0
    }

    $settings = Get-Settings
    $proxy = 'http://127.0.0.1:{0}' -f [int]$settings.Port
    Remove-Item Env:NO_PROXY -ErrorAction SilentlyContinue
    $proxyCurl = @('-q', '--silent', '--proxy', $proxy, '--proto', '=https',
        '--proto-redir', '=https', '--connect-timeout', '5')

    if ($Mode -eq 'CheckProxy') {
        Assert-Proxy
        Write-Host "HTTP proxy $proxy confirmed in $($settings.Country)."
        exit 0
    }

    if ($Mode -eq 'Install') {
        if (-not (Test-Administrator)) { throw 'Run setup in Windows PowerShell as Administrator.' }
        $package = Get-ClaudePackage
        if ($package) { Assert-ClaudeClosed (Get-ClaudeInstall $package) }
        Assert-FirewallProfiles
        Assert-Proxy
        if ($Update -or -not $package) { Install-ClaudePackage }
        $install = Get-ClaudeInstall (Get-ClaudePackage)
        Add-FirewallGuard $install

        New-Item -ItemType Directory -Force -Path $installDir, (Split-Path $settingsPath) | Out-Null
        if ($PSCommandPath -ine $installedScript) {
            Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
        }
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
    $install = Get-ClaudeInstall (Get-ClaudePackage)
    Assert-GuardForLaunch $install
    Assert-Proxy
    & $curl @proxyCurl --show-error --max-time 15 --output NUL 'https://claude.ai/'
    if ($LASTEXITCODE -ne 0) { throw 'Claude.ai is unreachable through the proxy.' }
    if ($Mode -eq 'Check') {
        Write-Host 'Active firewall rules and the proxy are ready.'
        exit 0
    }

    Assert-ClaudeClosed $install
    $env:HTTP_PROXY = $proxy
    $env:HTTPS_PROXY = $proxy
    $env:ALL_PROXY = $proxy
    $app = Start-Process -FilePath $install.Main -WorkingDirectory (Split-Path $install.Main) -PassThru -ArgumentList @(
        "--proxy-server=$proxy", '--proxy-bypass-list=<-loopback>', '--disable-quic',
        '--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost"'
    )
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
    exit $app.ExitCode
}
catch {
    if ($Mode -eq 'Launch') {
        $shell = New-Object -ComObject WScript.Shell
        [void]$shell.Popup($_.Exception.Message, 0, 'Claude (Protected)', 16)
    }
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
