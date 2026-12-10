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
    _WINGET_INSTALL_FLAGS and to get-jb.ps1's copy by a test. get-jb.ps1 is
    fetched on its own (irm | iex) and cannot dot-source this file, which
    is the only reason a second copy exists.

    Environment (tests):
      JB_WINGET    use this winget; empty means "no winget"
      JB_VSWHERE   use this vswhere; empty means "no Visual Studio"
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
        JB_WINGET wins when it is set at all, including set to empty, which
        means "pretend there is no winget": that is how a test reaches the
        no-winget branch on a machine that has one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if (Test-Path Env:JB_WINGET) {
        if ($env:JB_WINGET) { return $env:JB_WINGET }
        return
    }
    $cmd = Get-Command winget -CommandType Application `
        -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $cmd.Source }
}

function Test-JbWingetInstalled {
    <#
    .SYNOPSIS
        Is this exact winget id installed? True or false, never an error.
    .EXAMPLE
        Test-JbWingetInstalled -Winget winget -Id Git.Git
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string]$Id
    )
    & $Winget list --id $Id --exact --disable-interactivity *> $null
    $LASTEXITCODE -eq 0
}

function Get-JbVswhere {
    <#
    .SYNOPSIS
        The path of vswhere.exe, or nothing when Visual Studio's installer
        is not on this machine.
    .DESCRIPTION
        The Visual Studio Installer puts vswhere at a fixed place under
        Program Files (x86) for every edition, which is how Microsoft
        documents finding it. JB_VSWHERE overrides, for tests.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if (Test-Path Env:JB_VSWHERE) {
        if ($env:JB_VSWHERE) { return $env:JB_VSWHERE }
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
