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
        foreach ($name in 'OS', 'PATH', 'TMPDIR', 'TEMP', 'DOTNET_CLI_HOME', 'DOTNET_ROOT', 'DOTNET_ROOT_X64', 'DOTNET_ADD_GLOBAL_TOOLS_TO_PATH') {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:OS = 'Windows_NT'
        $env:DOTNET_ROOT = $env:DOTNET_ROOT_X64 = $null
        $env:DOTNET_CLI_HOME = "$root/user home"
        $env:TMPDIR = $env:TEMP = "$root/temp"
        $null = New-Item -ItemType Directory -Path $env:TEMP, $env:DOTNET_CLI_HOME
        $DownloadPath = "$env:TEMP/dotnet-install.ps1"
        Set-Content -LiteralPath $DownloadPath -Value 'keep'
        $env:PATH = "$root/bin"
        $script:shim = "$env:DOTNET_CLI_HOME/.dotnet/tools/pwsh.exe"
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
        /bin/cp "$DOTNET_CLI_HOME/launcher" "$DOTNET_CLI_HOME/.dotnet/tools/pwsh.exe";;
    *) exit 17;;
esac
'@
        Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" 'echo "PowerShell 7.7.1"'
        Mock Invoke-WebRequest { throw 'Unexpected download' }
    }

    AfterEach {
        try {
            Get-Content -LiteralPath $DownloadPath | Should -Be 'keep'
            @(Get-ChildItem -LiteralPath $env:TEMP -Force).Count | Should -Be 1
        } finally {
            foreach ($name in $saved.Keys) {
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
        Write-NativeStub "$env:PATH/pwsh.exe" 'exit 8'
        Write-NativeStub $script:shim 'echo "PowerShell 7.4.1"'
        & $script:scriptPath | Should -Match '7\.4\.1'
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
        { & $script:scriptPath } | Should -Throw '*Extraction failed*'
        Test-Path $sentinel | Should -BeTrue
        Test-Path $script:shim | Should -BeFalse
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
            'wrong architecture' { Write-NativeStub "$env:PATH/dotnet.exe" $script:native.Replace('win-x64', 'win-x86') }
        }
        Write-NativeStub "$env:DOTNET_CLI_HOME/host" $script:native
        $env:DOTNET_ROOT = 'old'
        $env:DOTNET_ROOT_X64 = 'override'
        Write-NativeStub "$env:DOTNET_CLI_HOME/launcher" @'
[ -x "$DOTNET_ROOT_X64/dotnet.exe" ] && [ "$DOTNET_ROOT" = "$DOTNET_ROOT_X64" ] || exit 33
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
        @{ problem = 'the shim fails'; expected = '*pwsh.exe*37*' }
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
        $env:DOTNET_ROOT | Should -BeNullOrEmpty
        $env:DOTNET_ROOT_X64 | Should -BeNullOrEmpty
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
