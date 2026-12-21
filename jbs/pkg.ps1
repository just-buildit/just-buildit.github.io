#Requires -Version 7.0

<#
.SYNOPSIS
    winget and Visual Studio helpers, shared by install-deps.ps1 and
    setup-system.ps1. The PowerShell twin of the winget half of pkg.sh.

.DESCRIPTION
    Dot-source this file; it defines functions and runs nothing.

    winget is the only package manager on native Windows. Git Bash and
    MSYS2 are not supported, so there is no pacman branch and no uname
    probe: this file is only ever read by pwsh on Windows.

    Why a probe, not the install's exit code. winget returns HRESULTs and
    a caller sees them truncated to the low byte in some shells; `winget
    list` for an absent package exits 0x8A150014. Rather than decode, ask
    whether the id is installed and read 0 versus non-zero, which needs no
    decoding. Measured 2026-09-20 against winget v1.29.290 (pkg.sh).

    The flag list in Get-JbWingetFlag is held equal to pkg.sh's
    _WINGET_INSTALL_FLAGS and to get-jrx.ps1's copy by a test, and so is
    Install-JbWingetFromStore. get-jrx.ps1 is fetched on its own (irm | iex)
    and cannot dot-source this file, which is the only reason a second copy
    exists.

    Environment (tests):
      JRX_WINGET    use this winget; empty means "no winget"
      JRX_VSWHERE   use this vswhere; empty means "no Visual Studio"
#>

Set-StrictMode -Version Latest

function Get-JbWingetFlag {
    <#
    .SYNOPSIS
        The flags every winget install carries: no prompt for an
        agreement or a source, so a run never stops to ask.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    @('--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements',
        '--disable-interactivity')
}

function Get-JbWinget {
    <#
    .SYNOPSIS
        The winget to run, or nothing when there is none.
    .DESCRIPTION
        JRX_WINGET wins when it is set at all, including set to empty, which
        means "pretend there is no winget": that is how a test reaches the
        no-winget branch on a machine that has one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET)) { # jb-compat: set at all, either name
        $w = $(if (Test-Path Env:JRX_WINGET) { $env:JRX_WINGET } else { $env:JB_WINGET }) # jb-compat
        if ($w) { return $w }
        return
    }
    $cmd = Get-Command winget -CommandType Application `
        -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $cmd.Source }
}

function Install-JbWingetFromStore {
    <#
    .SYNOPSIS
        Put winget on this machine: register or download App Installer.
    .DESCRIPTION
        winget ships inside App Installer (Microsoft.DesktopAppInstaller).
        Two documented routes, cheapest first: register the copy Windows
        already carries for the user (a fresh profile or image often has the
        package but not its registration), else download the bundle from
        Microsoft's stable link and add it. Throws when neither works: Windows
        Server and LTSC have no Store and need the manual route.
    #>
    $ErrorActionPreference = 'Stop'
    $family = 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe'
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage $family
        return
    } catch {
        Write-Verbose "register by family name failed: $($_.Exception.Message)"
    }
    $bundle = Join-Path ([IO.Path]::GetTempPath()) "$family.msixbundle"
    try {
        [Net.ServicePointManager]::SecurityProtocol = `
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri 'https://aka.ms/getwinget' -OutFile $bundle -UseBasicParsing
        Add-AppxPackage -Path $bundle
    } finally {
        Remove-Item -LiteralPath $bundle -Force -ErrorAction SilentlyContinue
    }
}

function Install-JbWinget {
    <#
    .SYNOPSIS
        The winget to run, installing App Installer first when there is none.
        Nothing when it still cannot be had; the caller says what to do.
    .DESCRIPTION
        Never touches a machine that has winget. JRX_WINGET set at all (even
        to empty, "pretend there is none") means a test is steering, so the
        real installer is not run unless the test passes its own -Installer.
    .PARAMETER Installer
        What puts winget on the machine. Defaults to
        Install-JbWingetFromStore; a test passes a stub.
    .EXAMPLE
        $winget = Install-JbWinget
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([scriptblock]$Installer)
    $have = Get-JbWinget
    if ($have) { return $have }
    if (-not $Installer) {
        if ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET)) { return } # jb-compat
        $Installer = { Install-JbWingetFromStore }
    }
    try { & $Installer } catch {
        Write-Warning "could not install winget (App Installer): $($_.Exception.Message)"
        return
    }
    $now = Get-JbWinget
    if ($now) { return $now }
    # A fresh registration is an app-execution alias that this process's PATH
    # may predate.
    if ($env:LOCALAPPDATA) {
        $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $alias -PathType Leaf) { return $alias }
    }
}

function Test-JbWingetInstalled {
    <#
    .SYNOPSIS
        Is this exact winget id installed? True or false; an answer winget
        could not give is an error, never a false.
    .DESCRIPTION
        The probe asks the winget source only, with that source's agreement
        accepted: the same --source and --accept-source-agreements every
        install carries (Get-JbWingetFlag). Without --source, `winget list`
        opens EVERY configured source, msstore included, and on a machine
        where msstore's agreement was never accepted (a fresh box, a hosted
        runner) a non-interactive list fails with
        SOURCE_AGREEMENTS_NOT_ACCEPTED. That failure used to read as "not
        installed", so every package was reported failed after winget had
        installed it (just-buildit/just-bashit#312).

        A package installed some other way (a hosted runner's Git, a store
        app) is still listed under --source winget: winget matches what is
        installed against the source, not how it got there.

        Exit 0 is installed, NO_APPLICATIONS_FOUND (0x8A150014) is not.
        Anything else throws, naming the exit code, so a probe that could
        not answer stops the install instead of reinstalling over the top.
    .EXAMPLE
        Test-JbWingetInstalled -Winget winget -Id Git.Git
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string]$Id
    )
    & $Winget list --id $Id --exact --source winget `
        --accept-source-agreements --disable-interactivity *> $null
    $rc = $LASTEXITCODE
    if ($rc -eq 0) { return $true }
    # 0x8A150014, APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND.
    if ($rc -eq -1978335212) { return $false }
    throw ("winget list --id $Id could not answer (exit code $rc, " +
        "0x{0:X8}); not treating that as absent" -f $rc)
}

function Get-JbVswhere {
    <#
    .SYNOPSIS
        The path of vswhere.exe, or nothing when Visual Studio's installer
        is not on this machine.
    .DESCRIPTION
        The Visual Studio Installer puts vswhere at a fixed place under
        Program Files (x86) for every edition, which is how Microsoft
        documents finding it. JRX_VSWHERE overrides, for tests.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ((Test-Path Env:JRX_VSWHERE) -or (Test-Path Env:JB_VSWHERE)) { # jb-compat: set at all, either name
        $w = $(if (Test-Path Env:JRX_VSWHERE) { $env:JRX_VSWHERE } else { $env:JB_VSWHERE }) # jb-compat
        if ($w) { return $w }
        return
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if (-not $pf86) { return }
    $p = Join-Path $pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $p -PathType Leaf) { $p }
}

function Get-JbVsInstance {
    <#
    .SYNOPSIS
        The installation path of a Visual Studio instance that has every
        required workload or component id, or nothing.
    .DESCRIPTION
        With no -Require, any instance with the C++ tools qualifies: the
        installer SHELL (Microsoft.VisualStudio.BuildTools) alone is an
        instance, and that is what makes the bare-id probe wrong for it
        (see install-deps.ps1). `-requires` takes a workload and a
        component id alike.
    .EXAMPLE
        Get-JbVsInstance -Require Microsoft.VisualStudio.Workload.VCTools
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$Require = @())
    $vswhere = Get-JbVswhere
    if (-not $vswhere) { return }
    $a = @('-latest', '-products', '*')
    if ($Require.Count -gt 0) { $a += '-requires'; $a += $Require }
    $a += @('-property', 'installationPath')
    $out = & $vswhere @a 2>$null
    if ($LASTEXITCODE -ne 0) { return }
    # vswhere prints one path per line; -latest leaves at most one.
    $out | Where-Object { $_ } | Select-Object -First 1
}

function Test-JbElevated {
    <#
    .SYNOPSIS
        Is this PowerShell running as an administrator?
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Join-JbCommandLine {
    <#
    .SYNOPSIS
        Quote ARGUMENTS into one Windows command line, each one arriving as
        one argument in the child.
    .DESCRIPTION
        Start-Process -ArgumentList joins an array with spaces and quotes
        nothing, so "C:\Program Files (x86)\..." reaches the child as
        "C:\Program" and the rest. Pass this function's string as the whole
        -ArgumentList instead.

        The quoting is the one CommandLineToArgvW and the C runtime undo: an
        argument with no space, tab or quote (and not empty) is left bare;
        any other is wrapped in quotes, each embedded quote becomes \", and
        backslashes are doubled only where a quote follows them, the closing
        one included, so a path ending in \ still ends in \.
    .EXAMPLE
        Join-JbCommandLine 'modify', '--installPath', 'C:\Program Files\VS'
        # modify --installPath "C:\Program Files\VS"
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Argument)
    $parts = foreach ($a in $Argument) {
        if ($a -and $a -notmatch '[\s"]') { $a; continue }
        $sb = [Text.StringBuilder]::new('"')
        $bs = 0
        foreach ($c in $a.ToCharArray()) {
            if ($c -eq '\') { $bs++; continue }
            if ($c -eq '"') { [void]$sb.Append([char]'\', 2 * $bs + 1) }
            elseif ($bs) { [void]$sb.Append([char]'\', $bs) }
            $bs = 0
            [void]$sb.Append($c)
        }
        [void]$sb.Append([char]'\', 2 * $bs).Append('"')
        $sb.ToString()
    }
    $parts -join ' '
}
