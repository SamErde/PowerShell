<#
.SYNOPSIS
    Install or update PowerShell as the current user's .NET global tool on Windows.
.DESCRIPTION
    Resolve the latest stable PowerShell package by default. Check NuGet.org for
    the exact package and its Windows framework. Automatic selection also checks
    PowerShell release tags. LTS uses Microsoft's lifecycle dates as of today (UTC).
    Missing or conflicting data stops the request. The .NET CLI uses your configured
    feeds, which must provide the same trusted packages.

    An absent tool is installed. For a new installation the script can download
    a compatible SDK into a separate user directory. Upgrades require a compatible
    SDK and runtime already available. SDK 8 or later is required for exact pins.
    Installs and upgrades extend only this session's PATH. Other copies of
    pwsh may take precedence. The script checks the global launcher directly
    and verifies its version and PowerShell home under the package store.
    After a failure inspect dotnet tool list --global and the reported launcher
    before retrying. A failed native update may have changed the installation.
.PARAMETER Stable
    Select the latest stable release. This is the default.
.PARAMETER LTS
    Select the latest stable patch of the newest supported long-term support line.
.PARAMETER Version
    Request an exact major.minor.patch version of the PowerShell package.
    An optional -preview.N or -rc.N suffix is allowed for a published pin.
    An explicit pin can select an unlisted version of the PowerShell tool.
    Some versions also require a Windows architecture package.
.PARAMETER Update
    Upgrade an older global tool to the selected version. A matching or newer tool
    is verified and kept. This switch never permits a downgrade.
.EXAMPLE
    .\Install-PowerShellAsDotNetTool.ps1
    Request the latest stable release. Equivalent to -Stable.
.EXAMPLE
    .\Install-PowerShellAsDotNetTool.ps1 -LTS
    Request the newest supported LTS release and report any available upgrade.
.EXAMPLE
    .\Install-PowerShellAsDotNetTool.ps1 -Version 7.6.10
    Pin the request to PowerShell 7.6.10.
.EXAMPLE
    .\Install-PowerShellAsDotNetTool.ps1 -Stable -Update
    Allow an upgrade to the latest stable version.
.OUTPUTS
    A message with the selection, target, previous version, outcome, verified
    global launcher and first pwsh application on PATH.
.NOTES
    Author: Sam Erde (@SamErde)
    Date: 2025-02-12
.LINK
    https://learn.microsoft.com/dotnet/core/tools/dotnet-install-script
#>

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Stable', PositionalBinding = $false)]
param (
    [Parameter(ParameterSetName = 'Stable')][switch]$Stable,
    [Parameter(Mandatory, ParameterSetName = 'LTS')][switch]$LTS,
    [Parameter(Mandatory, ParameterSetName = 'Exact')]
    [ValidateNotNullOrEmpty()][string]$Version,
    [switch]$Update
)

$Selection = $PSCmdlet.ParameterSetName
$VersionPattern = '(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'
$PinPattern = "$VersionPattern(?:-(?:preview|rc)\.(?:0|[1-9][0-9]{0,8}))?"
if ($Selection -eq 'Exact' -and ($Version -cnotmatch "^$PinPattern\z" -or !($Version.Split('-')[0] -as [version]))) {
    throw 'Specify major.minor.patch, optionally followed by -preview.N or -rc.N.'
}
if (($Selection -eq 'LTS' -and !$LTS) -or ($PSBoundParameters.ContainsKey('Stable') -and !$Stable)) {
    throw 'Omit a disabled release selector.'
}

$ErrorActionPreference = 'Stop'
# Check native failures explicitly, including in Windows PowerShell.
$PSNativeCommandUseErrorActionPreference = $false

function Get-PackageFramework {
    <# .SYNOPSIS
        Verify the exact NuGet package and read the tool's target framework.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][string]$Package,
        [Parameter(Mandatory)][string]$Release
    )

    $Name = $Package.ToLowerInvariant()
    $Registration = Invoke-RestMethod -UseBasicParsing -Uri "https://api.nuget.org/v3/registration5-gz-semver2/$Name/$Release.json"
    $Entry = $Registration.catalogEntry
    $Expected = [regex]::Escape("$Name.$Release.json")
    if ($Registration.listed -isnot [bool] -or (!$Registration.listed -and $Selection -ne 'Exact') -or
        $Entry -isnot [string] -or
        $Entry -notmatch "^https://api\.nuget\.org/v3/catalog0/data/[0-9.]+/$Expected\z") {
        throw "Missing or invalid NuGet registration for $Package $Release."
    }

    $Catalog = Invoke-RestMethod -UseBasicParsing -Uri $Entry
    $Type = if ($Package -eq 'PowerShell') { 'DotnetTool' } else { 'DotnetToolRidPackage' }
    if ($Catalog.id -isnot [string] -or $Catalog.id -ne $Package -or
        $Catalog.version -isnot [string] -or $Catalog.version -ne "$Release" -or
        $Catalog.packageTypes.name -notcontains $Type -or
        $Catalog.listed -isnot [bool] -or $Catalog.listed -ne $Registration.listed -or $Catalog.packageEntries -isnot [array]) {
        throw "Unexpected NuGet catalog entry for $Package $Release."
    }
    $Settings = @(@($Catalog.packageEntries.fullName) -match '^tools/.+/DotnetToolSettings\.xml$')
    if ($Settings.Count -eq 1) {
        # Newer tools ship a dispatcher with separate Windows architecture packages.
        if ($Package -eq 'PowerShell' -and $Settings[0] -eq 'tools/any/any/DotnetToolSettings.xml') {
            return Get-PackageFramework -Package "PowerShell.win-$architecture" -Release $Release
        }
        $Platform = if ($Package -eq 'PowerShell') { 'any' } else { "win-$architecture" }
        if ($Settings[0] -match "^tools/net([1-9][0-9]*)\.0/$Platform/DotnetToolSettings\.xml$") {
            return [int]$Matches[1]
        }
    }
    throw "Unknown or incompatible tool framework for $Package $Release on win-$architecture ($Settings)."
}

function Get-LtsVersion {
    <# .SYNOPSIS
        Find the newest supported LTS line in the source for Microsoft's lifecycle page.
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param ([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Tags)

    if ($Tags -isnot [array] -or !$Tags.Count) { throw 'Missing or invalid LTSReleaseTag array.' }
    $Lifecycle = Invoke-RestMethod -UseBasicParsing -Uri 'https://raw.githubusercontent.com/MicrosoftDocs/PowerShell-Docs/live/reference/docs-conceptual/install/PowerShell-Support-Lifecycle.md'
    $Today = [datetime]::UtcNow.Date
    $Lines = @{}
    foreach ($Row in ($Lifecycle -split '\r?\n')) {
        if ($Row -notmatch '^\s*\|.*\(LTS\)') { continue }
        $Cells = $Row.Trim().Split('|')
        if ($Cells.Count -ne 6 -or $Cells[1].Trim() -notmatch '^PowerShell ([0-9]+\.[0-9]+) \(LTS\)$') {
            throw "Malformed LTS lifecycle row '$Row'."
        }
        $Line = $Matches[1]
        try {
            $Start = [datetime]::ParseExact($Cells[2].Trim(), 'd-MMM-yyyy', [cultureinfo]::InvariantCulture)
            $End = [datetime]::ParseExact($Cells[3].Trim(), 'd-MMM-yyyy', [cultureinfo]::InvariantCulture)
        } catch { throw "Invalid lifecycle dates for PowerShell $Line." }
        if ($Lines.ContainsKey($Line) -or $End -le $Start) { throw "Invalid lifecycle for PowerShell $Line." }
        $Lines[$Line] = $Start -le $Today -and $Today -le $End
    }
    $Newest = $Lines.Keys | Where-Object { $Lines[$_] } | Sort-Object { [version]$_ } -Descending | Select-Object -First 1
    if (!$Newest) { throw 'No supported LTS line in the PowerShell lifecycle.' }

    $Candidates = foreach ($Tag in $Tags) {
        if ($Tag -is [string] -and $Tag -cmatch "^v$VersionPattern-(preview|rc)\.[0-9]+\z") { continue }
        if ($Tag -isnot [string] -or $Tag -cnotmatch "^v$VersionPattern\z") { throw "Invalid LTSReleaseTag '$Tag'." }
        $Release = [version]$Tag.Substring(1)
        $Line = $Release.ToString(2)
        if (!$Lines.ContainsKey($Line)) { throw "PowerShell $Line is missing from the LTS lifecycle." }
        if ($Line -eq $Newest) { $Release }
    }
    if (!$Candidates) { throw "No LTSReleaseTag for supported PowerShell $Newest." }
    $Candidates | Sort-Object -Descending | Select-Object -First 1
}

function Resolve-ToolVersion {
    <# .SYNOPSIS
        Reconcile release tags with stable packages on NuGet before probing the machine.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)][string]$Selection)

    $Index = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.nuget.org/v3-flatcontainer/powershell/index.json'
    if ($Index.versions -isnot [array] -or !$Index.versions.Count) { throw 'Missing NuGet PowerShell versions.' }
    $Packages = foreach ($Item in $Index.versions) {
        if ($Item -is [string] -and $Item -cmatch "^$VersionPattern\z") { [version]$Item }
        elseif ($Item -isnot [string] -or $Item -cnotmatch "^$VersionPattern-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*\z") {
            throw "Malformed NuGet PowerShell version '$Item'."
        }
    }
    if ($Selection -eq 'Exact') {
        if ($Index.versions -cnotcontains $Version) { throw "PowerShell $Version is unavailable on NuGet." }
        return $Version
    }

    $Metadata = Invoke-RestMethod -UseBasicParsing -Uri 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/tools/metadata.json'
    if ($Selection -eq 'LTS') {
        $Release = Get-LtsVersion -Tags $Metadata.LTSReleaseTag
        $Packages = $Packages | Where-Object { $_.ToString(2) -eq $Release.ToString(2) }
    } else {
        $Tag = $Metadata.StableReleaseTag
        if ($Tag -isnot [string] -or $Tag -cnotmatch "^v$VersionPattern\z") { throw 'Invalid StableReleaseTag.' }
        $Release = [version]$Tag.Substring(1)
    }
    $Latest = $Packages | Sort-Object -Descending | Select-Object -First 1
    if ($Release -ne $Latest) {
        throw "$Selection PowerShell $Release is unavailable or disagrees with the latest NuGet package '$Latest'."
    }
    "$Release"
}

function Compare-ToolVersion {
    <# .SYNOPSIS
        Compare numeric cores, then preview, release candidate and final precedence.
        Windows PowerShell 5.1 does not have the SemanticVersion type.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][string]$Current,
        [Parameter(Mandatory)][string]$Requested
    )

    $Left, $Right = $Current.Split('-'), $Requested.Split('-')
    $Order = ([version]$Left[0]).CompareTo([version]$Right[0])
    if ($Order -ne 0) { return $Order }
    if ($Left.Count -ne $Right.Count) { return $Right.Count - $Left.Count }
    if ($Left.Count -eq 1) { return 0 }
    $LeftLabel, $LeftNumber = $Left[1].Split('.')
    $RightLabel, $RightNumber = $Right[1].Split('.')
    if ($LeftLabel -ne $RightLabel) {
        if ($LeftLabel -eq 'rc') { return 1 }
        return -1
    }
    ([int]$LeftNumber).CompareTo([int]$RightNumber)
}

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
    # SDK 8 introduced exact three-part --version semantics.
    [pscustomobject]@{
        Path = $Dotnet
        Suitable = ($matchingHost -and $version -match '^(\d+)\.\d+\.\d+$' -and [int]$Matches[1] -ge [Math]::Max(8, $Framework) -and
            ($runtimes -match "^Microsoft\.NETCore\.App\s+$Framework\.0\.\d+\s"))
    }
}

function Get-ToolVersion {
    <# .SYNOPSIS
        Read the global PowerShell package independently of PATH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)][string]$Dotnet)

    $list = Invoke-CheckedCommand -FilePath $Dotnet -Arguments @('tool', 'list', '--global')
    $Rows = @(@($list) -match '^\s*powershell(?:\s|$)')
    if ($Rows.Count -eq 1 -and $Rows[0] -match "^\s*powershell\s+($PinPattern)\s+pwsh\s*$") {
        return $Matches[1]
    }
    if ($Rows.Count -or !($list -match '^\s*-{3,}\s*$')) {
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
            & $installer -InstallDir $sdkRoot -Architecture $architecture -Channel $Channel -NoPath -ZipPath $archive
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

function Get-VerifiedLauncher {
    <# .SYNOPSIS
        Verify the listed package through its own global launcher, independent of PATH.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Installed)

    $found = @($launchers | Where-Object { Test-Path -LiteralPath $_ })
    if ($found.Count -gt 1) {
        throw "Found both pwsh.exe and pwsh.cmd in '$tools'. Check the conflicting launchers."
    }
    if (!$found.Count -or !(Test-Path -LiteralPath $found[0] -PathType Leaf)) {
        throw "PowerShell $Installed is listed but its launcher is missing from '$tools'."
    }
    $shim = $found[0]
    if ((Get-Item -LiteralPath $shim -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Unexpected launcher link at '$shim'."
    }
    $Store = Join-Path $tools ".store/powershell/$Installed"
    $Probe = '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', '$PSVersionTable.PSVersion.ToString(); $PSHOME'
    $runtimeRoot = $null
    # A private runtime is not registered with Windows. Scope its overrides to this check.
    if ($sdk.Suitable -and $Installed -eq $Target) {
        $runtimeRoot = Split-Path -LiteralPath $sdk.Path
    } elseif ($PrivateRoots.Count -and (Test-Path -LiteralPath $Store -PathType Container)) {
        # Read the retained tool's own framework even if it is no longer listed online.
        foreach ($Package in Get-ChildItem -LiteralPath $Store -Directory -Filter 'powershell*') {
            $Folder = Join-Path $Package.FullName "$Installed/tools"
            if (!(Test-Path -LiteralPath $Folder -PathType Container)) { continue }
            foreach ($Tfm in Get-ChildItem -LiteralPath $Folder -Directory) {
                if ($Tfm.Name -match '^net([0-9]+)\.0$') {
                    $Major = $Matches[1]
                    $PrivateRoot = Join-Path $cliHome ".dotnet/powershell-sdk-$Major-$architecture"
                    # A partial extraction must not override a working registered runtime.
                    $Shared = Join-Path $PrivateRoot 'shared/Microsoft.NETCore.App'
                    if ($PrivateRoots -notcontains $PrivateRoot -or
                        !(Test-Path -LiteralPath (Join-Path $PrivateRoot 'dotnet.exe') -PathType Leaf) -or
                        !(Test-Path -LiteralPath $Shared -PathType Container)) { continue }
                    foreach ($Runtime in Get-ChildItem -LiteralPath $Shared -Directory) {
                        if ($Runtime.Name -match "^$Major\.0\.[0-9]+$" -and
                            (Test-Path -LiteralPath (Join-Path $Runtime.FullName 'coreclr.dll') -PathType Leaf)) {
                            $runtimeRoot = $PrivateRoot
                            break
                        }
                    }
                }
            }
        }
    }
    if ($runtimeRoot) {
        $oldPath = $env:PATH
        try {
            $env:PATH = $runtimeRoot + [IO.Path]::PathSeparator + $oldPath
            # An existing x64 launcher on Arm64 may rely on the generic DOTNET_ROOT.
            [Environment]::SetEnvironmentVariable($override, $runtimeRoot)
            $actual = @(Invoke-CheckedCommand -FilePath $shim -Arguments $Probe)
        } finally {
            $env:PATH = $oldPath
            # Pass a true null to .NET if the variable was absent, not an empty string.
            if ($null -eq $oldOverride) { $oldOverride = [NullString]::Value }
            [Environment]::SetEnvironmentVariable($override, $oldOverride)
        }
    } else {
        # Keep an existing tool's runtime settings unless we know the required runtime.
        try {
            $actual = @(Invoke-CheckedCommand -FilePath $shim -Arguments $Probe)
        } catch {
            $hint = "If PowerShell $Installed needs a private .NET runtime, retry in a separate shell."
            throw "$_ $hint Put its dotnet directory first on PATH and set DOTNET_ROOT and $override to that directory."
        }
    }
    if ($actual.Count -ne 2 -or $actual[0] -ne $Installed) {
        throw "Expected PowerShell $Installed at '$shim', got '$actual'."
    }
    $Prefix = [IO.Path]::GetFullPath($Store) + [IO.Path]::DirectorySeparatorChar
    if (![IO.Path]::IsPathRooted($actual[1]) -or
        ![IO.Path]::GetFullPath($actual[1]).StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unexpected PowerShell home '$($actual[1])' for '$shim'. Expected a directory under '$Store'."
    }
    [pscustomobject]@{ Path = $shim; RuntimeRoot = $runtimeRoot }
}

if ($env:OS -ne 'Windows_NT') { throw 'This installer requires Windows.' }
$architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
if ($architecture -notin 'x64', 'arm64') {
    throw "The Windows PowerShell tool package does not support $architecture."
}
try {
    $Target = Resolve-ToolVersion -Selection $Selection
    $Framework = Get-PackageFramework -Package PowerShell -Release $Target
} catch {
    throw "Could not resolve $Selection PowerShell $Version or verify its package. $_"
}
$Channel = "$Framework.0"
$cliHome = if ($env:DOTNET_CLI_HOME) { $env:DOTNET_CLI_HOME } else { $HOME }
if (![IO.Path]::IsPathRooted($cliHome)) { throw 'DOTNET_CLI_HOME must be an absolute path.' }
$tools = Join-Path $cliHome '.dotnet/tools'
# The SDK creates .exe shims for the dotnet runner and .cmd for the executable runner.
$launchers = (Join-Path $tools 'pwsh.exe'), (Join-Path $tools 'pwsh.cmd')
$sdkRoot = Join-Path $cliHome ".dotnet/powershell-sdk-$Framework-$architecture"
$override = 'DOTNET_ROOT_' + $architecture.ToUpperInvariant()
$oldOverride = [Environment]::GetEnvironmentVariable($override)
$hosts = @(Get-Command -Name dotnet.exe -CommandType Application -All -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty Source)
# Check unregistered per-user installations even when they are not on PATH.
$PrivateRoots = @(
    $Parent = Join-Path $cliHome '.dotnet'
    if (Test-Path -LiteralPath $Parent -PathType Container) {
        Get-ChildItem -LiteralPath $Parent -Directory -Filter "powershell-sdk-*-$architecture" |
            Where-Object { $_.Name -match "^powershell-sdk-[0-9]+-$architecture$" } |
            Select-Object -ExpandProperty FullName
    }
)
$directories = @(
    $oldOverride
    $env:DOTNET_ROOT
    $env:DOTNET_INSTALL_DIR
    if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Microsoft/dotnet' }
    if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.dotnet' }
    if ($env:ProgramW6432) { Join-Path $env:ProgramW6432 'dotnet' }
    if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'dotnet' }
    $sdkRoot
    $PrivateRoots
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
    $Installed = if ($sdk) { Get-ToolVersion -Dotnet $sdk.Path }
    if (!$Installed -and (!$sdk -or !$sdk.Suitable)) {
        foreach ($path in $launchers) {
            if (Test-Path -LiteralPath $path) {
                throw "Found launcher '$path'. Check it and provide a compatible SDK before retrying."
            }
        }
        if ($Framework -lt 8) {
            throw "PowerShell $Target requires an existing SDK 8 or later with the .NET $Channel runtime."
        }
        if (!$PSCmdlet.ShouldProcess($sdkRoot, "Install .NET SDK $Channel for PowerShell $Target")) { return }
        Install-UserSdk
        $sdk = Get-Sdk -Dotnet (Join-Path $sdkRoot 'dotnet.exe')
        if (!$sdk -or !$sdk.Suitable) {
            throw "Expected a compatible $architecture SDK and .NET $Channel runtime in '$sdkRoot'."
        }
        $Installed = Get-ToolVersion -Dotnet $sdk.Path
    }

    $Action = $null
    $Before = if ($Installed) { "$Installed" } else { 'absent' }
    $Summary = "$Selection resolved to $Target. Previously installed: $Before."
    if (!$Installed) {
        foreach ($path in $launchers) {
            if (Test-Path -LiteralPath $path) {
                throw "The global tool list does not account for '$path'. Check it before installing."
            }
        }
        $Action = 'install'
        $Outcome = 'Installed'
    } else {
        $Verified = Get-VerifiedLauncher -Installed $Installed
        $Order = Compare-ToolVersion -Current $Installed -Requested $Target
        if ($Order -eq 0) {
            $Outcome = 'Already installed'
        } elseif ($Order -gt 0) {
            $Outcome = 'No downgrade. The installed version is newer'
        } elseif (!$Update) {
            $Outcome = 'Upgrade available. Repeat with -Update to upgrade'
        } elseif (!$sdk.Suitable) {
            throw "$Summary Upgrade requires a compatible $architecture SDK and .NET $Channel runtime."
        } else {
            $Action = 'update'
            $Outcome = 'Updated'
        }
    }

    if ($Action) {
        if (!$PSCmdlet.ShouldProcess($tools, "$Action PowerShell $Target")) { return }
        try {
            $Arguments = 'tool', $Action, '--global', 'PowerShell', '--version', "$Target"
            $null = Invoke-CheckedCommand -FilePath $sdk.Path -Arguments $Arguments
            $Installed = Get-ToolVersion -Dotnet $sdk.Path
            if (!$Installed) { throw "PowerShell was not listed after $Action." }
            if ($Installed -ne $Target) { throw "Expected package $Target after $Action, found $Installed." }
            $Verified = Get-VerifiedLauncher -Installed $Installed
        } catch {
            throw "$Summary $Action failed. $_ Check 'dotnet tool list --global' and the launcher in '$tools' before retrying."
        }
    }
    $shim = $Verified.Path
    $runtimeRoot = $Verified.RuntimeRoot
} finally {
    $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = $addTools
    Pop-Location
}

$originalPath = $env:PATH
if ($Action -and ($env:PATH -split [IO.Path]::PathSeparator) -notcontains $tools) {
    $env:PATH += [IO.Path]::PathSeparator + $tools
}
$selected = Get-Command -Name pwsh -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (!$selected -and $Action) {
    $env:PATH = $originalPath
    throw "Cannot resolve pwsh on PATH. Check PATHEXT and the launcher at '$shim'."
}
if ($runtimeRoot) {
    $hint = "Verified with '$runtimeRoot' first on PATH and $override set to that directory."
    Write-Information "$hint Use those settings in a separate shell if the tool cannot find its runtime." -InformationAction Continue
}
$PathReport = if ($selected) { "PATH resolves pwsh to '$($selected.Source)'." } else { 'pwsh is not on PATH.' }
"$Summary $Outcome. Verified PowerShell $Installed at '$shim'. $PathReport"
