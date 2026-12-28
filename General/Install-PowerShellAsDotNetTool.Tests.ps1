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
    --list-runtimes) echo "Microsoft.NETCore.App 11.0.1 [/runtime]";;
    --version) echo 11.0.101;;
    --info) echo "RID: win-x64";;
    "tool list --global")
        echo 'Package Id   Version   Commands'
        echo '-------------------------------'
        if [ -f "$DOTNET_CLI_HOME/installed" ]; then echo "powershell   7.7.1   pwsh"; fi;;
    "tool install --global PowerShell")
        echo yes > "$DOTNET_CLI_HOME/installed"
        /bin/mkdir -p "$DOTNET_CLI_HOME/.dotnet/tools"
        /bin/cp "$DOTNET_CLI_HOME/launcher" "$DOTNET_CLI_HOME/.dotnet/tools/pwsh.cmd";;
    *) exit 17;;
esac
'@
        Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'echo "PowerShell 7.7.1"'
        Mock Invoke-WebRequest { throw 'Unexpected download' }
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
        Write-NativeStub $script:shim 'echo "PowerShell 7.4.1"'
        $result = & $script:scriptPath
        $result | Should -Be "Verified PowerShell 7.4.1 at '$script:shim'. PATH resolves pwsh to '$root/bin/pwsh'."
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'explains how to retry an existing tool with a private runtime and leaves it intact' {
        $script:shim = [IO.Path]::ChangeExtension($script:shim, 'exe')
        $sdk = $script:native.Replace('7.7.1', '7.6.11').Replace('11.0.', '10.0.')
        Write-NativeStub "$env:DOTNET_INSTALL_DIR/dotnet.exe" $sdk
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value 'yes'
        Write-NativeStub $script:shim @'
[ "$DOTNET_ROOT_X64" = "$DOTNET_INSTALL_DIR" ] && [ "${PATH%%:*}" = "$DOTNET_INSTALL_DIR" ] || exit 43
echo "PowerShell 7.6.11"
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
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value 'yes'
        $env:DOTNET_ROOT = "$env:DOTNET_CLI_HOME/other-runtime"
        Write-NativeStub $script:shim @'
[ "$DOTNET_ROOT" = "$DOTNET_CLI_HOME/other-runtime" ] || exit 45
echo "PowerShell 7.7.1"
'@
        & $script:scriptPath | Should -Match '7\.7\.1'
        Get-Content $script:log | Should -Not -Match 'tool install'
    }

    It 'verifies a command shim and reports the other pwsh first on PATH' {
        Write-NativeStub "$env:PATH/dotnet.exe" $script:native
        $result = & $script:scriptPath
        $result | Should -Be "Verified PowerShell 7.7.1 at '$script:shim'. PATH resolves pwsh to '$root/bin/pwsh'."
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
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value 'yes'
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
        Set-Content -LiteralPath "$env:DOTNET_CLI_HOME/installed" -Value 'yes'
        Write-NativeStub $script:shim 'echo "PowerShell 7.7.1"'
        & $script:scriptPath | Should -Match '7\.7\.1'
        Get-Content $script:log | Should -Not -Match 'tool install'
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'uses a compatible second host after a runtime-only host and verifies the tool' {
        Write-NativeStub "$env:PATH/dotnet.exe" 'case "$*" in --list-sdks|--list-runtimes) exit 0;; *) exit 19;; esac'
        Write-NativeStub "$root/second/dotnet.exe" $script:native
        $env:PATH += ":$root/second"
        & $script:scriptPath | Should -Match '7\.7\.1'
        (Get-Content $script:log | Select-String 'tool install --global PowerShell$').Count | Should -Be 1
        ($env:PATH -split ':')[-1] | Should -Be (Split-Path $script:shim)
        Should -Not -Invoke Invoke-WebRequest
    }

    It 'stops on native failure at <stage> without changing PATH' -ForEach @(
        @{ stage = '--list-sdks' }
        @{ stage = '--list-runtimes' }
        @{ stage = '--version' }
        @{ stage = '--info' }
        @{ stage = 'tool list --global' }
        @{ stage = 'tool install --global PowerShell' }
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
echo "PowerShell 7.7.1"
'@
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value @'
param($InstallDir, $Channel, $Architecture, [switch]$NoPath, $ZipPath)
if (!$NoPath -or $Channel -ne '11.0' -or $Architecture -ne 'x64' -or (Split-Path $ZipPath) -ne $PSScriptRoot) {
    throw 'Unexpected installer arguments'
}
Set-Content -LiteralPath $ZipPath -Value 'archive'
Copy-Item -LiteralPath "$env:DOTNET_CLI_HOME/host" -Destination "$InstallDir/dotnet.exe"
'@
        }
        1..2 | ForEach-Object { & $script:scriptPath | Should -Match '7\.7\.1' }
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        (Get-Content $script:log | Select-String 'tool install --global PowerShell$').Count | Should -Be 1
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
            'the tool is absent' { $script:native = $script:native.Replace('echo "powershell   7.7.1   pwsh"', ':') }
            'the list fails' { $script:native = $script:native.Replace('echo "powershell   7.7.1   pwsh"', 'exit 27') }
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
