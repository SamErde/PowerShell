<#
.SYNOPSIS
    Install PowerShell as a .NET global tool on Windows without Administrator privileges.
.DESCRIPTION
    Keep an existing global tool. For a new installation, use a compatible SDK or download
    one to a separate user directory. The SDK channel does not choose the PowerShell package.
    Only the current session's PATH is extended. Other copies of pwsh may take precedence.
    Microsoft's dotnet-install.ps1 defaults to LTS. This script requests the 11.0 SDK for the Windows
    PowerShell 7.7 tool. The unversioned tool install follows the configured NuGet feeds.
.EXAMPLE
    .\Install-PowerShellAsDotNetTool.ps1 -Verbose
.OUTPUTS
    A message with the verified tool version, launcher and PATH selection.
.NOTES
    Author: Sam Erde (@SamErde)
    Date: 2025-02-12
.LINK
    https://learn.microsoft.com/dotnet/core/tools/dotnet-install-script
#>

[CmdletBinding()]
param ()

$ErrorActionPreference = 'Stop'
# Check native failures explicitly, including in Windows PowerShell.
$PSNativeCommandUseErrorActionPreference = $false

function Invoke-CheckedCommand {
    <# .SYNOPSIS
        Run one native command and reject nonzero exits before using its output.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments
    )

    $output = & $FilePath @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "'$FilePath $Arguments' failed with exit code $code. $output"
    }
    $output
}

function Get-Sdk {
    <# .SYNOPSIS
        Distinguish a runtime-only host from an SDK usable for listing or installation.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Dotnet)

    Write-Verbose "Checking $Dotnet."
    $sdks = Invoke-CheckedCommand -FilePath $Dotnet -Arguments '--list-sdks'
    $runtimes = Invoke-CheckedCommand -FilePath $Dotnet -Arguments '--list-runtimes'
    if (-not $sdks) {
        Write-Verbose "No SDK found at $Dotnet."
        return
    }

    $version = Invoke-CheckedCommand -FilePath $Dotnet -Arguments '--version' | Select-Object -Last 1
    $info = Invoke-CheckedCommand -FilePath $Dotnet -Arguments '--info'
    # A different architecture can still list this user's global tools.
    $matchingHost = $info -match ":\s+win\d*-$architecture\s*$"
    # PowerShell 7.7.1's Windows tool package targets Microsoft.NETCore.App 11.0.
    [pscustomobject]@{
        Path = $Dotnet
        Suitable = ($matchingHost -and $version -match '^(\d+)\.\d+\.\d+$' -and [int]$Matches[1] -ge 11 -and
            ($runtimes -match '^Microsoft\.NETCore\.App\s+11\.0\.\d+\s'))
    }
}

function Get-ToolVersion {
    <# .SYNOPSIS
        Read the global PowerShell package independently of PATH.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Dotnet)

    $list = Invoke-CheckedCommand -FilePath $Dotnet -Arguments @('tool', 'list', '--global')
    foreach ($line in $list) {
        if ($line -match '^\s*powershell\s+(\S+)\s+pwsh\s*$') {
            return $Matches[1]
        }
    }
    if (-not ($list -match '^\s*-{3}') -or ($list -match '^\s*powershell\s')) {
        throw "Could not interpret the global tool list from $Dotnet."
    }
}

function Install-UserSdk {
    <# .SYNOPSIS
        Bootstrap the SDK without touching another installation or the user PATH.
    #>
    [CmdletBinding()]
    param ()

    if (Test-Path -LiteralPath $sdkRoot) {
        throw "No suitable SDK found. Check the existing directory '$sdkRoot' before retrying."
    }

    $temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    $null = New-Item -ItemType Directory -Path $temp
    $installer = Join-Path $temp 'dotnet-install.ps1'
    $archive = Join-Path $temp 'sdk.zip'
    try {
        Invoke-WebRequest -Uri 'https://dot.net/v1/dotnet-install.ps1' -UseBasicParsing -OutFile $installer
        $null = New-Item -ItemType Directory -Path $sdkRoot
        try {
            & $installer -InstallDir $sdkRoot -Architecture $architecture -Channel '11.0' -NoPath -ZipPath $archive
            if (-not $? -or -not (Test-Path -LiteralPath (Join-Path $sdkRoot 'dotnet.exe') -PathType Leaf)) {
                throw "SDK installation failed in '$sdkRoot'."
            }
        } catch {
            # Allow a retry after a failed download, but preserve any extracted files.
            try { [IO.Directory]::Delete($sdkRoot) } catch {
                Write-Warning -WarningAction Continue "Inspect the incomplete SDK at '$sdkRoot' before retrying."
            }
            throw
        }
    } finally {
        # File.Delete tolerates missing files, including an archive removed by the installer.
        # Never remove unrelated files or replace the original error with a cleanup error.
        foreach ($file in $installer, $archive) {
            try { [IO.File]::Delete($file) } catch { Write-Warning -WarningAction Continue "Could not remove '$file': $_" }
        }
        try { [IO.Directory]::Delete($temp) } catch { Write-Warning -WarningAction Continue "Could not remove '$temp': $_" }
    }
}

if ($env:OS -ne 'Windows_NT') { throw 'This installer requires Windows.' }
$architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
if ($architecture -notin 'x64', 'arm64') {
    throw "The Windows PowerShell tool package does not support $architecture."
}
$cliHome = if ($env:DOTNET_CLI_HOME) { $env:DOTNET_CLI_HOME } else { $HOME }
$tools = Join-Path $cliHome '.dotnet/tools'
# The SDK creates .exe shims for the dotnet runner and .cmd for the executable runner.
$launchers = (Join-Path $tools 'pwsh.exe'), (Join-Path $tools 'pwsh.cmd')
$sdkRoot = Join-Path $cliHome ".dotnet/powershell-sdk-11-$architecture"
$override = 'DOTNET_ROOT_' + $architecture.ToUpperInvariant()
$oldOverride = [Environment]::GetEnvironmentVariable($override)
$hosts = @(Get-Command -Name dotnet.exe -CommandType Application -All -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty Source)
# Check unregistered per-user installations even when they are not on PATH.
$directories = @(
    $oldOverride
    $env:DOTNET_ROOT
    $env:DOTNET_INSTALL_DIR
    if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Microsoft/dotnet' }
    if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.dotnet' }
    if ($env:ProgramW6432) { Join-Path $env:ProgramW6432 'dotnet' }
    if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'dotnet' }
    $sdkRoot
)
foreach ($directory in $directories) {
    if ($directory -and [IO.Path]::IsPathRooted($directory)) {
        $hosts += [IO.Path]::Combine($directory, 'dotnet.exe')
    }
}

# Keep a project's global.json out of SDK selection and suppress first-run user PATH changes.
$addTools = $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH
Push-Location -LiteralPath ([IO.Path]::GetPathRoot($cliHome))
try {
    $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = '0'
    $sdk = $null
    foreach ($candidate in ($hosts | Select-Object -Unique)) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $probe = Get-Sdk -Dotnet $candidate
            if ($probe) {
                $sdk = $probe
                if ($sdk.Suitable) { break }
            }
        }
    }
    $version = if ($sdk) { Get-ToolVersion -Dotnet $sdk.Path }
    if (-not $version -and (-not $sdk -or -not $sdk.Suitable)) {
        Install-UserSdk
        $sdk = Get-Sdk -Dotnet (Join-Path $sdkRoot 'dotnet.exe')
        if (-not $sdk -or -not $sdk.Suitable) {
            throw "Expected a compatible $architecture SDK and .NET 11.0 runtime in '$sdkRoot'."
        }
        $version = Get-ToolVersion -Dotnet $sdk.Path
    }
    if (-not $version) {
        foreach ($path in $launchers) {
            if (Test-Path -LiteralPath $path) {
                throw "The global tool list does not account for '$path'. Check it before installing."
            }
        }
        $null = Invoke-CheckedCommand -FilePath $sdk.Path -Arguments @('tool', 'install', '--global', 'PowerShell')
        $version = Get-ToolVersion -Dotnet $sdk.Path
        if (-not $version) { throw 'PowerShell was not listed after installation.' }
    }

    $found = @($launchers | Where-Object { Test-Path -LiteralPath $_ })
    if ($found.Count -gt 1) {
        throw "Found both pwsh.exe and pwsh.cmd in '$tools'. Check the conflicting launchers."
    }
    if (!$found.Count -or !(Test-Path -LiteralPath $found[0] -PathType Leaf)) {
        throw "PowerShell $version is listed but its launcher is missing from '$tools'."
    }
    $shim = $found[0]
    $runtimeRoot = $null
    # A private runtime is not registered with Windows. Scope its overrides to this check.
    if ($sdk.Suitable -and $version -like '7.7.*') {
        $runtimeRoot = Split-Path -LiteralPath $sdk.Path
        $oldRoot = $env:DOTNET_ROOT
        $oldPath = $env:PATH
        try {
            $env:PATH = $runtimeRoot + [IO.Path]::PathSeparator + $oldPath
            $env:DOTNET_ROOT = $runtimeRoot
            [Environment]::SetEnvironmentVariable($override, $runtimeRoot)
            $actual = Invoke-CheckedCommand -FilePath $shim -Arguments '--version'
        } finally {
            $env:PATH = $oldPath
            $env:DOTNET_ROOT = $oldRoot
            # Pass a true null to .NET if the variable was absent, not an empty string.
            if ($null -eq $oldOverride) { $oldOverride = [NullString]::Value }
            [Environment]::SetEnvironmentVariable($override, $oldOverride)
        }
    } else {
        # Keep an existing tool's runtime settings unless we know the required runtime.
        try {
            $actual = Invoke-CheckedCommand -FilePath $shim -Arguments '--version'
        } catch {
            $hint = "If PowerShell $version needs a private .NET runtime, retry in a separate shell."
            throw "$_ $hint Put its dotnet directory first on PATH and set DOTNET_ROOT and $override to that directory."
        }
    }
    if ("$actual" -ne "PowerShell $version") {
        throw "Expected PowerShell $version at '$shim', got '$actual'."
    }
} finally {
    $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = $addTools
    Pop-Location
}

$originalPath = $env:PATH
if (($env:PATH -split [IO.Path]::PathSeparator) -notcontains $tools) {
    $env:PATH += [IO.Path]::PathSeparator + $tools
}
$selected = Get-Command -Name pwsh -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $selected) {
    $env:PATH = $originalPath
    throw "Cannot resolve pwsh on PATH. Check PATHEXT and the launcher at '$shim'."
}
if ($runtimeRoot) {
    $hint = "Verified with '$runtimeRoot' first on PATH and both DOTNET_ROOT and $override set to that directory."
    Write-Information "$hint Use those settings in a separate shell if the tool cannot find its runtime." -InformationAction Continue
}
"Verified PowerShell $version at '$shim'. PATH resolves pwsh to '$($selected.Source)'."
