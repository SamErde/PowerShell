# Run with Pester 5 on Linux. POSIX stubs exercise native exit codes without a real SDK or network.
Describe 'Install-PowerShellAsDotNetTool' -Skip:(-not $IsLinux -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    BeforeAll {
        $script:scriptPath = Join-Path $PSScriptRoot 'Install-PowerShellAsDotNetTool.ps1'
        function Write-NativeStub {
            <# .SYNOPSIS
                Write an executable POSIX test double inside TestDrive.
            #>
            [CmdletBinding()]
            param ([string]$Path, [string]$Body)

            $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
            [IO.File]::WriteAllText($Path, "#!/bin/sh`n" + $Body.Replace("`r", ''))
            & /bin/chmod +x $Path
        }
    }

    BeforeEach {
        $root = "$TestDrive/$([guid]::NewGuid())"
        $saved = @{}
        $variables = 'OS', 'PATH', 'TMPDIR', 'TEMP', 'DOTNET_CLI_HOME', 'DOTNET_ROOT', 'DOTNET_ROOT_X64',
            'DOTNET_ADD_GLOBAL_TOOLS_TO_PATH', 'DOTNET_INSTALL_DIR', 'LOCALAPPDATA', 'USERPROFILE', 'ProgramFiles', 'ProgramW6432'
        foreach ($name in $variables) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:OS = 'Windows_NT'
        $env:USERPROFILE = "$root/profile"
        $env:LOCALAPPDATA = "$root/local"
        $env:DOTNET_INSTALL_DIR = "$root/custom"
        $env:ProgramFiles = $env:ProgramW6432 = "$root/programs"
        $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = 'original'
        $script:initialLocation = $PWD.Path
        $env:DOTNET_ROOT = $env:DOTNET_ROOT_X64 = $null
        $env:DOTNET_CLI_HOME = "$root/user home"
        $env:TMPDIR = $env:TEMP = "$root/temp"
        $null = New-Item -ItemType Directory -Path $env:TEMP, $env:DOTNET_CLI_HOME
        $DownloadPath = "$env:TEMP/dotnet-install.ps1"
        Set-Content -LiteralPath $DownloadPath -Value 'keep'
        $env:PATH = "$root/bin"
        # Linux resolves bare names without Windows PATHEXT.
        Write-NativeStub "$env:PATH/pwsh" 'exit 8'
        $script:shim = "$env:DOTNET_CLI_HOME/.dotnet/tools/pwsh.cmd"
        $script:log = "$env:DOTNET_CLI_HOME/log"
        $script:native = @'
echo "$0 $*" >> "$DOTNET_CLI_HOME/log"
case "$*" in
    --list-sdks) echo "11.0.101 [/sdk]";;
    --list-runtimes) echo "Microsoft.NETCore.App 11.0.1 [/runtime]"; echo "Microsoft.NETCore.App 10.0.1 [/runtime]";;
    --version) echo 11.0.101;;
    --info) echo "RID: win-x64";;
    "tool list --global")
        echo 'Package Id   Version   Commands'
        echo '-------------------------------'
        if [ -f "$DOTNET_CLI_HOME/installed" ]; then echo "powershell   $(/bin/cat "$DOTNET_CLI_HOME/installed")   pwsh"; fi;;
    "tool install --global PowerShell --version "*|"tool update --global PowerShell --version "*)
        [ "$#" = 6 ] || exit 26
        echo "$6" > "$DOTNET_CLI_HOME/installed"
        /bin/mkdir -p "$DOTNET_CLI_HOME/.dotnet/tools"
        /bin/cp "$DOTNET_CLI_HOME/launcher" "$DOTNET_CLI_HOME/.dotnet/tools/pwsh.cmd";;
    *) exit 17;;
esac
'@
        $LauncherBody = @'
echo "$0 $*" >> "$DOTNET_CLI_HOME/log"
release=$(/bin/cat "$DOTNET_CLI_HOME/installed")
echo "$release"
echo "$DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/$release/powershell/$release/tools/net10.0/any/win"
'@
        Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" $LauncherBody
        Mock Invoke-WebRequest { throw 'Unexpected download' }
        $MockReleases = @{ StableReleaseTag = 'v7.7.1'; LTSReleaseTag = @('v7.6.10', 'v7.4.1', 'v7.6.9') }
        $MockPackages = @{ versions = @('7.6.10', '7.7.1', '7.4.1', '7.6.9', '7.8.0-preview.1') }
        $MockLifecycle = @'
| PowerShell 7.4 (LTS) | 16-Nov-2023 | 10-Nov-2098 | [.NET 8.0][15] |
| PowerShell 7.6 (LTS) | 18-Mar-2026 | 14-Nov-2099 | [.NET 10.0][07] |
'@
        $MockPackages.Listed = $true
        $MockFrameworks = @{ '7.7.1' = '11'; '7.6.10' = '10'; '7.6.9' = '10'; '7.4.1' = '8' }
        Mock Invoke-RestMethod {
            switch -Regex ($Uri) {
                '^https://raw\.githubusercontent\.com/PowerShell/PowerShell/master/tools/metadata\.json$' { return $MockReleases }
                '^https://raw\.githubusercontent\.com/MicrosoftDocs/PowerShell-Docs/live/reference/docs-conceptual/install/PowerShell-Support-Lifecycle\.md$' {
                    return $MockLifecycle
                }
                '^https://api\.nuget\.org/v3-flatcontainer/powershell/index\.json$' { return $MockPackages }
                '^https://api\.nuget\.org/v3/registration5-gz-semver2/(powershell(?:\.win-x64)?)/([0-9.a-z-]+)\.json$' {
                    return @{ listed = $MockPackages.Listed; catalogEntry = "https://api.nuget.org/v3/catalog0/data/2026.12.08.19.44.18/$($Matches[1]).$($Matches[2]).json" }
                }
                '^https://api\.nuget\.org/v3/catalog0/data/[0-9.]+/(powershell(?:\.win-x64)?)\.([0-9.a-z-]+)\.json$' {
                    $Id, $Release = $Matches[1], $Matches[2]
                    $Major = $MockFrameworks[$Release]
                    $Folder = if ($Id -eq 'powershell.win-x64') { "net$Major.0/win-x64" }
                    elseif ($Major -eq '11') { 'any/any' }
                    else { "net$Major.0/any" }
                    return @{
                        id = $Id
                        version = $Release
                        listed = $MockPackages.Listed
                        packageTypes = @(@{ name = if ($Id -eq 'powershell') { 'DotnetTool' } else { 'DotnetToolRidPackage' } })
                        packageEntries = @(@{ fullName = "tools/$Folder/DotnetToolSettings.xml" })
                    }
                }
                default { throw "Unexpected metadata request for $Uri" }
            }
        }
    }

    AfterEach {
        try {
            $PWD.Path | Should -Be $script:initialLocation
            $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH | Should -Be 'original'
            Get-Content -LiteralPath $DownloadPath | Should -Be 'keep'
            @(Get-ChildItem -LiteralPath $env:TEMP -Force).Count | Should -Be 1
        } finally {
            foreach ($name in $variables) {
                if ($null -eq $saved[$name]) { $saved[$name] = [NullString]::Value }
                [Environment]::SetEnvironmentVariable($name, $saved[$name])
            }
        }
    }

    Context 'Release selection and metadata' {
        It '<Choice> with <Before> and Update=<Consent> yields <Outcome>' -ForEach @(
            foreach ($Choice in 'Stable', 'LTS', 'Exact') {
                $Target = @{ Stable = '7.7.1'; LTS = '7.6.10'; Exact = '7.6.9' }[$Choice]
                foreach ($Consent in $false, $true) {
                    foreach ($Before in 'absent', $Target, '7.4.1', '7.8.0') {
                        $Outcome = switch ($Before) {
                            'absent' { 'Installed' }
                            $Target { 'Already installed' }
                            '7.4.1' { if ($Consent) { 'Updated' } else { 'Upgrade available' } }
                            '7.8.0' { 'No downgrade' }
                        }
                        @{ Choice = $Choice; Target = $Target; Consent = $Consent; Before = $Before; Outcome = $Outcome }
                    }
                }
            }
        ) {
            $Options = switch ($Choice) {
                'Stable' { @{ Stable = $true } }
                'LTS' { @{ LTS = $true } }
                'Exact' { @{ Version = $Target } }
            }
            if ($Consent) { $Options.Update = $true }
            if ($Before -ne 'absent') {
                Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value $Before
                Write-NativeStub $script:shim $LauncherBody
            }
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            $Result = & $script:scriptPath @Options
            $Result | Should -Match "$Choice.*$Target.*$Before.*$Outcome"
            $Calls = Get-Content $script:log
            $Writes = @($Calls -match ' tool (install|update) ')
            $After = $Before
            if ($Outcome -in 'Installed', 'Updated') {
                $After = $Target
                $Action = if ($Outcome -eq 'Installed') { 'install' } else { 'update' }
                $Writes | Should -HaveCount 1
                $Writes[0] | Should -BeExactly "$root/bin/dotnet.exe tool $Action --global PowerShell --version $Target"
            } else {
                $Writes | Should -HaveCount 0
                $env:PATH | Should -Be "$root/bin"
            }
            @($Calls -match ' tool list --global$') | Should -HaveCount (1 + $Writes.Count)
            $Checks = if ($Outcome -eq 'Updated') { 2 } else { 1 }
            @($Calls -ceq "$script:shim -NoLogo -NoProfile -NonInteractive -Command `$PSVersionTable.PSVersion.ToString(); `$PSHOME") | Should -HaveCount $Checks
            foreach ($Flag in '--list-sdks', '--list-runtimes', '--version', '--info') {
                @($Calls -ceq "$root/bin/dotnet.exe $Flag") | Should -HaveCount 1
            }
            $Result | Should -BeLike "*Verified PowerShell $After at '$script:shim'.*"
            if ($Outcome -eq 'Upgrade available') { $Result | Should -Match '-Update' }
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'uses a newly supported line when stable and LTS coincide' {
            $MockLifecycle += "`n| PowerShell 7.10 (LTS) | 01-Jan-2026 | 01-Jan-2099 | [.NET 12.0][01] |"
            $MockReleases.LTSReleaseTag = @('v7.10.9', 'v7.6.10', 'v7.10.10', 'v7.10.11-preview.1')
            $MockReleases.StableReleaseTag = 'v7.10.10'
            $MockPackages.versions += '7.10.10', '7.10.9', '7.10.11-preview.1'
            $MockFrameworks['7.10.10'] = '12'
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('11.0.', '12.0.')
            & $script:scriptPath -LTS | Should -Match 'LTS resolved to 7\.10\.10.*Installed'
            & $script:scriptPath -Stable | Should -Match 'Stable resolved to 7\.10\.10.*Already installed'
            @(Get-Content $script:log | Select-String ' tool (install|update) ') | Should -HaveCount 1
        }

        It 'stops before discovery for <Problem>' -ForEach @(
            @{ Problem = 'missing tags'; Expected = '*LTSReleaseTag*' }
            @{ Problem = 'malformed tag'; Expected = '*LTSReleaseTag*' }
            @{ Problem = 'only previews'; Expected = '*LTSReleaseTag*' }
            @{ Problem = 'expired LTS'; Expected = '*No supported LTS*' }
            @{ Problem = 'future LTS'; Expected = '*No supported LTS*' }
            @{ Problem = 'missing newest line'; Expected = '*LTSReleaseTag*7.6*' }
            @{ Problem = 'missing lifecycle'; Expected = '*lifecycle*' }
            @{ Problem = 'invalid dates'; Expected = '*lifecycle*' }
            @{ Problem = 'invalid stable tag'; Expected = '*StableReleaseTag*' }
            @{ Problem = 'unpublished patch'; Expected = '*unavailable*' }
            @{ Problem = 'missing exact version'; Expected = '*7.6.8*unavailable*' }
            @{ Problem = 'unknown framework'; Expected = '*framework*' }
            @{ Problem = 'missing package index'; Expected = '*NuGet*' }
            @{ Problem = 'malformed package index'; Expected = '*NuGet*' }
            @{ Problem = 'invalid catalog identity'; Expected = '*catalog*' }
            @{ Problem = 'unlisted package'; Expected = '*registration*' }
            @{ Problem = 'failed metadata lookup'; Expected = '*offline*' }
        ) {
            $Options = @{ LTS = $true }
            switch ($Problem) {
                'missing tags' { $MockReleases.LTSReleaseTag = $null }
                'malformed tag' { $MockReleases.LTSReleaseTag += 'v7.6.x' }
                'only previews' { $MockReleases.LTSReleaseTag = @('v7.6.11-preview.2') }
                'expired LTS' { $MockLifecycle = '| PowerShell 7.6 (LTS) | 01-Jan-2000 | 01-Jan-2001 | [.NET 10.0][07] |' }
                'future LTS' { $MockLifecycle = $MockLifecycle.Replace('2023', '2097').Replace('2026', '2097') }
                'missing newest line' { $MockReleases.LTSReleaseTag = @('v7.4.1') }
                'missing lifecycle' { $MockLifecycle = '' }
                'invalid dates' { $MockLifecycle = $MockLifecycle.Replace('Mar', 'Bad') }
                'invalid stable tag' { $Options = @{}; $MockReleases.StableReleaseTag = 'v7.7.1-preview.1' }
                'unpublished patch' { $MockReleases.LTSReleaseTag += 'v7.6.11' }
                'missing exact version' { $Options = @{ Version = '7.6.8' } }
                'unknown framework' { $MockFrameworks.Clear() }
                'missing package index' { $MockPackages.Clear() }
                'malformed package index' { $MockPackages.versions += '7.6.*' }
                'invalid catalog identity' {
                    Mock Invoke-RestMethod { @{ id = 'Other'; version = '7.6.10'; listed = $true } } -ParameterFilter { $Uri -like '*/catalog0/*' }
                }
                'unlisted package' {
                    Mock Invoke-RestMethod { @{ listed = $false } } -ParameterFilter { $Uri -like '*/registration5-*' }
                }
                'failed metadata lookup' { Mock Invoke-RestMethod { throw 'offline' } }
            }
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            { & $script:scriptPath @Options -Update } | Should -Throw $Expected
            Test-Path $script:log | Should -BeFalse
            Should -Not -Invoke Invoke-WebRequest
        }
    }

    Context 'Existing installations and update safety' {
        It 'rejects an unsafe update when <Problem>' -ForEach @(
            @{ Problem = 'SDK is too old'; Expected = '*SDK*11.0*'; Writes = 0 }
            @{ Problem = 'runtime is missing'; Expected = '*SDK*11.0*'; Writes = 0 }
            @{ Problem = 'launcher is missing'; Expected = '*launcher is missing*'; Writes = 0 }
            @{ Problem = 'launcher points elsewhere'; Expected = '*launcher link*'; Writes = 0 }
            @{ Problem = 'previous version differs'; Expected = '*Expected PowerShell 7.6.9*'; Writes = 0 }
            @{ Problem = 'upgrade fails'; Expected = '*7.6.9*update*exit code 32*'; Writes = 1 }
            @{ Problem = 'upgrade writes then fails'; Expected = '*7.6.9*update*exit code 34*'; Writes = 1 }
            @{ Problem = 'post-update package differs'; Expected = '*Expected package 7.7.1*7.7.0*'; Writes = 1 }
            @{ Problem = 'post-update version differs'; Expected = '*Expected PowerShell 7.7.1*7.6.9*'; Writes = 1 }
            @{ Problem = 'post-update launcher fails'; Expected = '*pwsh.cmd*exit code 44*'; Writes = 1 }
        ) {
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.6.9'
            Write-NativeStub $script:shim $LauncherBody
            switch ($Problem) {
                'SDK is too old' { $script:native = $script:native.Replace('11.0.101', '10.0.101') }
                'runtime is missing' { $script:native = $script:native.Replace('11.0.1 [', '10.0.1 [') }
                'launcher is missing' { Remove-Item -LiteralPath $script:shim }
                'launcher points elsewhere' {
                    Remove-Item -LiteralPath $script:shim
                    $null = New-Item -ItemType SymbolicLink -Path $script:shim -Target "$env:DOTNET_CLI_HOME/launcher"
                }
                'previous version differs' { Write-NativeStub $script:shim 'echo "PowerShell 7.6.10"' }
                'upgrade fails' { $script:native = $script:native.Replace('echo "$6"', 'exit 32') }
                'upgrade writes then fails' { $script:native = $script:native.Replace('/bin/cp', 'exit 34; /bin/cp') }
                'post-update package differs' { $script:native = $script:native.Replace('echo "$6"', 'echo 7.7.0') }
                'post-update version differs' { Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'echo "PowerShell 7.6.9"' }
                'post-update launcher fails' { Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'exit 44' }
            }
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            { & $script:scriptPath -Update } | Should -Throw $Expected
            @(Get-Content $script:log | Select-String ' tool (install|update) ') | Should -HaveCount $Writes
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'preserves the working runtime when a private SDK has <Problem>' -ForEach @(
            @{ Problem = 'no host'; Runtime = '8.0.1' }
            @{ Problem = 'no runtime'; Runtime = $null }
            @{ Problem = 'a different runtime'; Runtime = '9.0.1' }
            @{ Problem = 'only a preview'; Runtime = '8.0.1-preview.1' }
            @{ Problem = 'an empty runtime directory'; Runtime = '8.0.1' }
        ) {
            $Private = "$env:DOTNET_CLI_HOME/.dotnet/powershell-sdk-8-x64"
            $Store = "$env:DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/7.4.1"
            $null = New-Item -ItemType Directory -Path "$Store/powershell/7.4.1/tools/net8.0"
            if ($Problem -ne 'no host') { Write-NativeStub "$Private/dotnet.exe" 'exit 47' }
            if ($Runtime) {
                $Folder = "$Private/shared/Microsoft.NETCore.App/$Runtime"
                $null = New-Item -ItemType Directory -Path $Folder
                if ($Problem -ne 'an empty runtime directory') {
                    $null = New-Item -ItemType File -Path "$Folder/coreclr.dll"
                }
            }
            # The working SDK can list the current tool but cannot install the target.
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('11.0.', '8.0.')
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.4.1'
            Write-NativeStub $script:shim ('[ -z "$DOTNET_ROOT_X64" ] || exit 43' + "`n" + $LauncherBody)
            & $script:scriptPath | Should -Match 'Upgrade available.*Verified PowerShell 7\.4\.1'
            Get-Content $script:log | Should -Not -Match ' tool (install|update) '
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'keeps the private <Release> tool when switching release lines' -ForEach @(
            @{ Release = '7.6.10'; Major = 10; Options = @{ Update = $false }; Outcome = 'Upgrade available' }
            @{ Release = '7.7.1'; Major = 11; Options = @{ LTS = $true; Update = $true }; Outcome = 'No downgrade' }
        ) {
            $Private = "$env:DOTNET_CLI_HOME/.dotnet/powershell-sdk-$Major-x64"
            $null = New-Item -ItemType Directory "$env:DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/$Release/powershell/$Release/tools/net$Major.0"
            $Runtime = "$Private/shared/Microsoft.NETCore.App/$Major.0.1"
            $null = New-Item -ItemType Directory -Path $Runtime
            $null = New-Item -ItemType File -Path "$Runtime/coreclr.dll"
            Write-NativeStub "$Private/dotnet.exe" $script:native.Replace('11.0.', "$Major.0.")
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value $Release
            Write-NativeStub $script:shim @'
[ -x "$DOTNET_ROOT_X64/dotnet.exe" ] || exit 43
release=$(/bin/cat "$DOTNET_CLI_HOME/installed")
echo "$release"
echo "$DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/$release/tools"
'@
            & $script:scriptPath @Options | Should -Match "$Outcome.*Verified PowerShell $Release"
            Get-Content $script:log | Should -Not -Match ' tool (install|update) '
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'uses the LTS framework for a private SDK then repeats without a download' {
            Write-NativeStub "$env:DOTNET_CLI_HOME/host" $script:native.Replace('11.0.', '10.0.')
            Mock Invoke-WebRequest {
                Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
if ($Channel -ne '10.0') { throw 'Wrong LTS SDK channel' }
Copy-Item -LiteralPath "$env:DOTNET_CLI_HOME/host" -Destination "$InstallDir/dotnet.exe"
$null = New-Item -ItemType Directory -Path "$InstallDir/shared/Microsoft.NETCore.App/$Channel.1"
$null = New-Item -ItemType File -Path "$InstallDir/shared/Microsoft.NETCore.App/$Channel.1/coreclr.dll"
'@
            }
            & $script:scriptPath -LTS | Should -Match 'Installed.*Verified PowerShell 7\.6\.10'
            & $script:scriptPath -LTS | Should -Match 'Already installed'
            & $script:scriptPath -Stable | Should -Match 'Upgrade available'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            @(Get-Content $script:log | Select-String ' tool (install|update) ') | Should -HaveCount 1
        }

        It 'rejects duplicate or invalid PowerShell rows before updating' -ForEach @(
            @{ Rows = 'echo "powershell 7.7.0 pwsh"; echo "PowerShell 7.6.0 pwsh"' }
            @{ Rows = 'echo "PowerShell 7.6.x pwsh"' }
            @{ Rows = 'echo "powershell 7.6.0 unexpected"' }
        ) {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace("echo 'Package Id   Version   Commands'", $Rows)
            { & $script:scriptPath -Update } | Should -Throw '*global tool list*'
            Get-Content $script:log | Should -Not -Match ' tool (install|update) '
        }

        It 'does not bootstrap over an existing launcher without a usable SDK' {
            Write-NativeStub $script:shim 'exit 87'
            { & $script:scriptPath -Update } | Should -Throw '*launcher*SDK*'
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'preserves PATH and skips downloads on a matching WhatIf' {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.7.1'
            Write-NativeStub $script:shim $LauncherBody
            & $script:scriptPath -WhatIf | Should -Match 'Already installed'
            $env:PATH | Should -Be "$root/bin"
            Get-Content $script:log | Should -Not -Match ' tool (install|update) '
            Should -Not -Invoke Invoke-WebRequest
        }

        It 'checks the installed tool locally even with unrelated private SDK directories' {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            $null = New-Item -ItemType Directory "$env:DOTNET_CLI_HOME/.dotnet/powershell-sdk-8-x64"
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.6.9'
            Write-NativeStub $script:shim $LauncherBody
            Mock Invoke-RestMethod { throw 'unavailable old version' } -ParameterFilter { $Uri -like '*/7.6.9.json' }
            & $script:scriptPath | Should -Match 'Upgrade available'
            Should -Not -Invoke Invoke-RestMethod -ParameterFilter { $Uri -like '*/7.6.9.json' }
        }

        It 'rejects a shim forwarding to a same-version pwsh outside the package store' {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            Write-NativeStub "$env:PATH/pwsh" 'echo 7.7.1; echo "/other/pwsh"'
            Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'exec pwsh "$@"'
            { & $script:scriptPath } | Should -Throw '*unexpected PowerShell home*/other/pwsh*'
        }

        It 'allows an unlisted package only when pinned explicitly' {
            $MockPackages.Listed = $false
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            { & $script:scriptPath -LTS } | Should -Throw '*registration*'
            Test-Path $script:log | Should -BeFalse
            & $script:scriptPath -Version '7.6.9' | Should -Match 'Exact.*Verified PowerShell 7\.6\.9'
        }
    }

    Context 'Pins and parameter binding' {
        It 'handles an explicit <Pin> with <Previous> installed' -ForEach @(
            @{ Pin = '7.6.10-preview.2'; Previous = '7.6.10'; Outcome = 'No downgrade' }
            @{ Pin = '7.6.10-preview.10'; Previous = '7.6.10-preview.2'; Outcome = 'Updated' }
            @{ Pin = '7.6.10'; Previous = '7.6.10-rc.1'; Outcome = 'Updated' }
            @{ Pin = '7.6.10-rc.1'; Previous = '7.6.10-preview.3'; Outcome = 'Updated' }
            @{ Pin = '7.6.10-rc.1'; Previous = '7.6.10-rc.1'; Outcome = 'Already installed' }
        ) {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value $Previous
            Write-NativeStub $script:shim $LauncherBody
            $MockFrameworks[$Pin] = '10'
            $MockPackages.versions += $Pin
            & $script:scriptPath -Version $Pin -Update | Should -Match $Outcome
            if ($Outcome -eq 'Updated') {
                Get-Content $script:log | Should -Contain "$root/bin/dotnet.exe tool update --global PowerShell --version $Pin"
            } else {
                Get-Content $script:log | Should -Not -Match ' tool (install|update) '
            }
        }

        It 'pins the default stable tool package before invoking the SDK' {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            & $script:scriptPath | Should -Match 'Stable.*7\.7\.1.*Installed'
            @(Get-Content $script:log | Select-String 'tool install --global PowerShell --version 7\.7\.1$') | Should -HaveCount 1
        }

        It 'rejects conflicting selectors and invalid versions before discovery' {
            Write-NativeStub "$env:PATH/dotnet.exe" $script:native
            { & $script:scriptPath -Stable -LTS } | Should -Throw
            { & $script:scriptPath -LTS -Version 7.6.0 } | Should -Throw
            { & $script:scriptPath -Stable -Version 7.6.0 } | Should -Throw
            foreach ($Invalid in '', '7.6', 'v7.6.1', '7.6.*', '7.6.1.0', '7.06.1', '7.6.1 ', '7.6.1-preview.x', '7.6.2147483648') {
                { & $script:scriptPath -Version $Invalid } | Should -Throw
            }
            Test-Path $script:log | Should -BeFalse
            Should -Not -Invoke Invoke-WebRequest
            Should -Not -Invoke Invoke-RestMethod
        }
    }

    It 'keeps an existing tool with an older SDK, ignoring another pwsh on PATH' {
        Write-NativeStub "$env:PATH/dotnet.exe" @'
case "$*" in
    --list-sdks) echo "8.0.400 [/sdk]";;
    --list-runtimes) echo "Microsoft.NETCore.App 8.0.1 [/runtime]";;
    --version) echo 8.0.400;;
    --info) echo "RID: win-x64";;
    "tool list --global") echo "powershell  7.4.1   pwsh";;
    *) exit 17;;
esac
'@
        $script:shim = [IO.Path]::ChangeExtension($script:shim, 'exe')
        Write-NativeStub "$(Split-Path $script:shim)/pwsh" 'exit 9'
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.4.1'
        Write-NativeStub $script:shim $LauncherBody
        $result = & $script:scriptPath
        $result | Should -BeLike "*Verified PowerShell 7.4.1 at '$script:shim'. PATH resolves pwsh to '$root/bin/pwsh'."
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'explains how to retry an existing tool with a private runtime and leaves it intact' {
        $script:shim = [IO.Path]::ChangeExtension($script:shim, 'exe')
        $sdk = $script:native.Replace('7.7.1', '7.6.11').Replace('11.0.', '10.0.')
        Write-NativeStub "$env:DOTNET_INSTALL_DIR/dotnet.exe" $sdk
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.6.11'
        Write-NativeStub $script:shim @'
[ "$DOTNET_ROOT_X64" = "$DOTNET_INSTALL_DIR" ] && [ "${PATH%%:*}" = "$DOTNET_INSTALL_DIR" ] || exit 43
echo 7.6.11
echo "$DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/7.6.11/tools"
'@
        { & $script:scriptPath } | Should -Throw '*43*7.6.11*PATH*DOTNET_ROOT_X64*'
        $env:PATH | Should -Be "$root/bin"
        $env:PATH = $env:DOTNET_INSTALL_DIR + ":" + $env:PATH
        $env:DOTNET_ROOT = $env:DOTNET_ROOT_X64 = $env:DOTNET_INSTALL_DIR
        & $script:scriptPath | Should -Match '7\.6\.11'
        Get-Content $script:log | Should -Not -Match 'tool install'
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'preserves the generic runtime fallback for an existing launcher of another architecture' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.7.1'
        $env:DOTNET_ROOT = "$env:DOTNET_CLI_HOME/other-runtime"
        Write-NativeStub $script:shim @'
[ "$DOTNET_ROOT" = "$DOTNET_CLI_HOME/other-runtime" ] || exit 45
echo 7.7.1
echo "$DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/7.7.1/tools"
'@
        & $script:scriptPath | Should -Match '7\.7\.1'
        Get-Content $script:log | Should -Not -Match 'tool install'
    }

    It 'verifies a command shim and reports the other pwsh first on PATH' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        $result = & $script:scriptPath
        $result | Should -BeLike "*Verified PowerShell 7.7.1 at '$script:shim'. PATH resolves pwsh to '$root/bin/pwsh'."
    }

    It 'restores PATH if bare pwsh cannot be resolved after launcher verification' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        Remove-Item -LiteralPath "$env:PATH/pwsh"
        { & $script:scriptPath } | Should -Throw '*Cannot resolve pwsh*'
        $env:PATH | Should -Be "$root/bin"
    }

    It 'leaves an unlisted cmd shim untouched' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        Write-NativeStub $script:shim 'exit 7'
        { & $script:scriptPath } | Should -Throw '*does not account*pwsh.cmd*'
        Get-Content $script:log | Should -Not -Match 'tool install'
        Get-Content $script:shim | Should -Contain 'exit 7'
    }

    It 'refuses ambiguous launchers for the same tool' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.7.1'
        Write-NativeStub $script:shim 'exit 7'
        Write-NativeStub ([IO.Path]::ChangeExtension($script:shim, 'exe')) 'exit 8'
        { & $script:scriptPath } | Should -Throw '*both*pwsh.exe*pwsh.cmd*'
        Get-Content $script:log | Should -Not -Match 'tool install'
    }

    It 'finds an SDK off PATH under <directory> without downloading' -ForEach @(
        @{ directory = 'custom' }
        @{ directory = 'local/Microsoft/dotnet' }
        @{ directory = 'profile/.dotnet' }
    ) {
        Write-NativeStub "$root/$directory/dotnet.exe" $script:native
        & $script:scriptPath | Should -Match '7\.7\.1'
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'can list an existing tool with a different architecture SDK' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('win-x64', 'win-x86')
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value '7.7.1'
        Write-NativeStub $script:shim $LauncherBody
        & $script:scriptPath | Should -Match '7\.7\.1'
        Get-Content $script:log | Should -Not -Match 'tool install'
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'uses a compatible second host after a runtime-only host and verifies the tool' {
        Write-NativeStub "$env:PATH/dotnet.exe" 'case "$*" in --list-sdks|--list-runtimes) exit 0;; *) exit 19;; esac'
        Write-NativeStub "$root/second/dotnet.exe" $script:native
        $env:PATH += ":$root/second"
        & $script:scriptPath | Should -Match '7\.7\.1'
        @(Get-Content $script:log | Select-String 'tool install --global PowerShell --version 7\.7\.1$') | Should -HaveCount 1
        ($env:PATH -split ':')[-1] | Should -Be (Split-Path $script:shim)
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'stops on native failure at <stage> without changing PATH' -ForEach @(
        @{ stage = '--list-sdks' }
        @{ stage = '--list-runtimes' }
        @{ stage = '--version' }
        @{ stage = '--info' }
        @{ stage = 'tool list --global' }
        @{ stage = 'tool install --global PowerShell --version 7.7.1' }
    ) {
        Write-NativeStub "$env:PATH/dotnet.exe" (('[ "$*" = "{0}" ] && exit 31' -f $stage) + "`n" + $script:native)
        { & $script:scriptPath } | Should -Throw "*$stage*31*"
        $env:PATH | Should -Be "$root/bin"
        Test-Path $script:shim | Should -BeFalse
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'cleans up a partial script after a failed download' {
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value 'partial'
            throw 'Download failed'
        }
        { & $script:scriptPath } | Should -Throw '*Download failed*'
        Test-Path $script:shim | Should -BeFalse
    }

    It 'cleans up a failed SDK archive without touching another SDK' {
        $sentinel = "$env:DOTNET_CLI_HOME/.dotnet/other"
        $null = New-Item -Path $sentinel -ItemType File -Force
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
Set-Content -LiteralPath $ZipPath -Value 'partial'
throw 'Extraction failed'
'@
        }
        1..2 | ForEach-Object {
            { & $script:scriptPath } | Should -Throw '*Extraction failed*'
        }
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        Test-Path $sentinel | Should -BeTrue
        Test-Path $script:shim | Should -BeFalse
    }

    It 'preserves a partial SDK and the original error when cleanup encounters another file' {
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
Set-Content -LiteralPath "$InstallDir/partial" -Value 'preserve'
Set-Content -LiteralPath "$PSScriptRoot/other" -Value 'preserve'
throw 'Primary failure'
'@
        }
        { & $script:scriptPath -WarningAction Stop } | Should -Throw '*Primary failure*'
        $other = Get-ChildItem -LiteralPath $env:TEMP -Recurse -Filter 'other'
        Get-Content -LiteralPath $other.FullName | Should -Be 'preserve'
        (Get-ChildItem -LiteralPath $other.DirectoryName).Name | Should -Be 'other'
        Remove-Item -LiteralPath $other.FullName
        [IO.Directory]::Delete($other.DirectoryName)
        { & $script:scriptPath } | Should -Throw '*existing directory*'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        (Get-ChildItem -LiteralPath $env:DOTNET_CLI_HOME -Filter 'partial' -Recurse -Force).Count | Should -Be 1
    }

    It 'sets up a private SDK once with <hostType> and restores runtime settings' -ForEach @(
        @{ hostType = 'no host' }
        @{ hostType = 'runtime only' }
        @{ hostType = 'older SDK' }
        @{ hostType = 'preview runtime' }
        @{ hostType = 'wrong architecture' }
    ) {
        switch ($hostType) {
            'runtime only' { Write-NativeStub "$env:PATH/dotnet.exe" 'case "$*" in --list-*) exit 0;; *) exit 19;; esac' }
            'older SDK' { Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('11.0.101', '8.0.100') }
            'preview runtime' { Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('11.0.1 [', '11.0.1-preview [') }
            'wrong architecture' {
                $wrong = $script:native.Replace('win-x64', 'win-x86"; echo "DOTNET_ROOT_X64: C:\win-x64\dotnet')
                Write-NativeStub "$env:PATH/dotnet.exe" $wrong
            }
        }
        Write-NativeStub "$env:DOTNET_CLI_HOME/host" $script:native
        $env:DOTNET_ROOT = 'old'
        $env:DOTNET_ROOT_X64 = 'override'
        Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" @'
[ -x "$DOTNET_ROOT_X64/dotnet.exe" ] && [ "$DOTNET_ROOT" = "old" ] || exit 33
echo 7.7.1
echo "$DOTNET_CLI_HOME/.dotnet/tools/.store/powershell/7.7.1/tools"
'@
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
if (!$NoPath -or $Channel -ne '11.0' -or $Architecture -ne 'x64' -or (Split-Path $ZipPath) -ne $PSScriptRoot) {
    throw 'Unexpected installer arguments'
}
Set-Content -LiteralPath $ZipPath -Value 'archive'
Copy-Item -LiteralPath "$env:DOTNET_CLI_HOME/host" -Destination "$InstallDir/dotnet.exe"
$null = New-Item -ItemType Directory -Path "$InstallDir/shared/Microsoft.NETCore.App/$Channel.1"
$null = New-Item -ItemType File -Path "$InstallDir/shared/Microsoft.NETCore.App/$Channel.1/coreclr.dll"
'@
        }
        if ($hostType -eq 'no host') { Set-StrictMode -Version 2.0 }
        1..2 | ForEach-Object { & $script:scriptPath | Should -Match '7\.7\.1' }
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        @(Get-Content $script:log | Select-String 'tool install --global PowerShell --version 7\.7\.1$') | Should -HaveCount 1
        $env:DOTNET_ROOT | Should -Be 'old'
        $env:DOTNET_ROOT_X64 | Should -Be 'override'
        $env:PATH | Should -Be "$root/bin:$(Split-Path $script:shim)"
    }

    It 'fails closed after install when <problem>' -ForEach @(
        @{ problem = 'the tool is absent'; expected = '*not listed*' }
        @{ problem = 'the list fails'; expected = '*tool list*27*' }
        @{ problem = 'the shim is missing'; expected = '*missing*' }
        @{ problem = 'the shim fails'; expected = '*pwsh.cmd*37*' }
        @{ problem = 'the version differs'; expected = '*Expected PowerShell 7.7.1*7.5.0*' }
    ) {
        switch ($problem) {
            'the tool is absent' { $script:native = $script:native.Replace('echo "powershell   $(/bin/cat "$DOTNET_CLI_HOME/installed")   pwsh"', ':') }
            'the list fails' { $script:native = $script:native.Replace('echo "powershell   $(/bin/cat "$DOTNET_CLI_HOME/installed")   pwsh"', 'exit 27') }
            'the shim is missing' { $script:native = $script:native.Replace('/bin/cp', 'echo') }
            'the shim fails' { Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'exit 37' }
            'the version differs' { Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'echo "PowerShell 7.5.0"' }
        }
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        { & $script:scriptPath } | Should -Throw $expected
        $env:PATH | Should -Be "$root/bin"
        Test-Path Env:DOTNET_ROOT | Should -BeFalse
        Test-Path Env:DOTNET_ROOT_X64 | Should -BeFalse
    }

    It 'stops on an unsuccessful installer exit even if a host was written' {
        Write-NativeStub "$env:DOTNET_CLI_HOME/host" $script:native
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
Copy-Item -LiteralPath "$env:DOTNET_CLI_HOME/host" -Destination "$InstallDir/dotnet.exe"
exit 42
'@
        }
        { & $script:scriptPath } | Should -Throw '*SDK installation failed*'
        Test-Path $script:log | Should -BeFalse
    }

    It 'rejects a malformed list instead of assuming the tool is absent' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('-------------------------------', 'unrecognized')
        { & $script:scriptPath } | Should -Throw '*global tool list*'
        Get-Content $script:log | Should -Not -Match 'tool install'
    }

    It 'rechecks the new SDK before calling tool install' {
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
Copy-Item -LiteralPath "$env:DOTNET_CLI_HOME/host" -Destination "$InstallDir/dotnet.exe"
'@
        }
        Write-NativeStub "$env:DOTNET_CLI_HOME/host" $script:native.Replace('11.0.1 [', '10.0.1 [')
        { & $script:scriptPath } | Should -Throw '*runtime*'
        Get-Content $script:log | Should -Not -Match 'tool install'
    }
}
