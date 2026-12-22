#Requires -Version 7.0

<#
.SYNOPSIS
    Install a repo's system packages on native Windows from bootstrap.toml,
    through winget. The PowerShell twin of install-deps.sh.

.DESCRIPTION
    Reads the [GROUP.winget] tables of a bootstrap.toml and installs what
    they name, one package per winget call, skipping any id `winget list`
    already finds:

        [dev.winget]
        packages = ["Kitware.CMake", "Microsoft.VisualStudio.BuildTools"]

        [dev.winget."Microsoft.VisualStudio.BuildTools"]
        vs_requires = ["Microsoft.VisualStudio.Workload.VCTools",
                       "Microsoft.VisualStudio.Component.VC.Llvm.Clang"]

    The [dev.winget] table is the ONLY one read. [dev.apt], [dev.pacman]
    and the rest are for Linux and macOS and are left alone, and there is
    no [dev.msys2]: MSYS2 is not a supported Windows path.

    A package that provides Visual Studio workloads or components (a
    `vs_requires` table keyed by its id) is a different question. The id
    `Microsoft.VisualStudio.BuildTools` installs the Visual Studio
    Installer SHELL, and the C++ toolchain is a workload added to it, so
    `winget list` finding the id says nothing about clang-cl. Measured
    2026-10-31 (winget v1.29.380, install-deps.sh): the id was installed
    with no workload, `winget list` found it, and a bare entry would have
    been skipped forever. So such a package is probed with vswhere:

        probe passes         nothing runs
        id absent            winget install ... --override "--add <id>..."
        id present, probe    the Visual Studio Installer's `setup.exe
        fails                modify`, elevated

    The probe decides the OUTCOME too. After either install it runs again
    and only an instance with every id is success: an installer that exits
    0 without providing the workload is refused, and one that provides it
    under an unexpected code passes with a warning. A re-install of a
    present id is cancelled with -1978335135 (measured), which is why
    an install's exit code never decides whether to install.

    Groups: every group in the file, unless [tools.install-deps] sets
    `groups = [...]`, unless -Group names them.

.PARAMETER File
    The TOML file. Default: bootstrap.toml in the current directory.

.PARAMETER Group
    Install only these groups. Overrides the file's own default.

.PARAMETER DryRun
    Print the commands and run none of them. Probes are not run either, so
    the plan is the same whatever is installed.

.PARAMETER Yes
    Never raise a UAC prompt. A step that needs administrator rights runs
    when this shell is already elevated and is skipped, and the run fails,
    otherwise.

.EXAMPLE
    ./install-deps.ps1 -DryRun

    Print what bootstrap.toml in this directory would install.

.EXAMPLE
    ./install-deps.ps1 -File ~/doppler/bootstrap.toml -Group dev

.NOTES
    Exit status: 0 everything wanted is installed (or planned), 1 something
    could not be, 2 the file could not be read or names no winget packages.
#>

[CmdletBinding()]
param(
    [string]$File = 'bootstrap.toml',
    [string[]]$Group,
    [switch]$DryRun,
    [switch]$Yes
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

. (Join-Path $PSScriptRoot 'toml.ps1')
. (Join-Path $PSScriptRoot 'pkg.ps1')

# Exit codes that mean "reboot required": Windows' own
# ERROR_SUCCESS_REBOOT_REQUIRED (3010) and winget's three reboot HRESULTs as
# signed decimals, from winget-cli's AppInstallerErrors.h:
#   0x8A150109 INSTALL_REBOOT_REQUIRED_TO_FINISH
#   0x8A15010A INSTALL_REBOOT_REQUIRED_FOR_INSTALL
#   0x8A15010B INSTALL_REBOOT_INITIATED
# Same list as install-deps.sh's _REBOOT_CODES. The code only shapes the
# report; it never decides success.
$RebootCode = @(3010, -1978334967, -1978334966, -1978334965)

function Write-Plan {
    # One line of the plan. Write-Output, not Write-Information: a plan is
    # the OUTPUT of a dry run, and a caller pipes or captures it.
    param([Parameter(Mandatory)][string]$Line)
    [Console]::Out.WriteLine($Line)
}

function Write-Note {
    param([Parameter(Mandatory)][string]$Line)
    Write-Information "install-deps: $Line"
}

function Format-WingetLine {
    <#
    .SYNOPSIS
        The winget install command line for an id, as the plan prints it.
    #>
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string]$Id,
        [string]$Override
    )
    $line = "$Winget install --id $Id $((Get-JbWingetFlag) -join ' ')"
    if ($Override) { $line += " --override `"$Override`"" }
    $line
}

function Assert-VsId {
    # A vs_requires id is placed on a Windows command line, so it must be a
    # plain dotted name. Refused otherwise rather than quoted: a quoting bug
    # here is a command-injection bug.
    param([string]$Table, [string[]]$Id)
    foreach ($i in $Id) {
        if ($i -notmatch '^[A-Za-z0-9._-]+$') {
            throw "[$Table] vs_requires: not a workload or component id: $i"
        }
    }
}

function Install-JbWingetBare {
    <#
    .SYNOPSIS
        Install one winget id unless winget already lists it. $true when
        the id is there afterwards.
    #>
    param([string]$Winget, [string]$Id)
    if ($DryRun) {
        Write-Plan (Format-WingetLine -Winget $Winget -Id $Id)
        return $true
    }
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        Write-Note "$Id already installed"
        return $true
    }
    Write-Note "installing $Id"
    Invoke-JbWinget -Winget $Winget -Arguments (@('install', '--id', $Id) + @(Get-JbWingetFlag))
    $rc = $LASTEXITCODE
    # The list probe, not $rc, decides: see the .DESCRIPTION.
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        if ($rc -ne 0) { Write-Note "warning: $Id exit code $rc, but winget lists it: done" }
        return $true
    }
    Write-Error "$Id`: winget install failed, exit code $rc" -ErrorAction Continue
    $false
}

function Install-JbWingetVisualStudio {
    <#
    .SYNOPSIS
        Install a winget package so that Visual Studio provides every
        required id, by the three paths in the .DESCRIPTION. $true when the
        final probe passes.
    #>
    param([string]$Winget, [string]$Id, [string[]]$Require, [switch]$NoPrompt)
    $add = $Require | ForEach-Object { "--add $_" }
    $override = "--quiet --wait --norestart $($add -join ' ') --includeRecommended"
    if ($DryRun) {
        Write-Plan (Format-WingetLine -Winget $Winget -Id $Id -Override $override)
        Write-Plan "  or, when $Id is present without $($Require -join ' '), elevated:"
        Write-Plan ('  %ProgramFiles(x86)%\Microsoft Visual Studio\Installer\setup.exe ' +
            "modify --installPath <vswhere installationPath> $($add -join ' ') " +
            '--includeRecommended --quiet --norestart')
        return $true
    }
    if (-not (Get-JbVswhere)) {
        # No Visual Studio Installer yet: the winget install below brings it.
        Write-Note "no vswhere yet; $Id's installer will provide it"
    }
    if (Get-JbVsInstance -Require $Require) {
        Write-Note "$Id already installed (with $($Require -join ', '))"
        return $true
    }
    $rc = $null
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        $shell = Get-JbVsInstance
        if (-not $shell) {
            Write-Error "$Id`: winget lists it, but vswhere finds no instance" -ErrorAction Continue
            return $false
        }
        if (-not (Test-JbElevated)) {
            if ($NoPrompt) {
                Write-Error ("$Id is present without $($Require -join ' '): skipped. " +
                    'Run from an elevated PowerShell, or without -Yes to get a UAC prompt.') `
                    -ErrorAction Continue
                return $false
            }
        }
        $setup = Join-Path (Split-Path (Get-JbVswhere) -Parent) 'setup.exe'
        Write-Note "$Id is present without $($Require -join ', '); modifying $shell"
        $setupArgs = @('modify', '--installPath', $shell) + ($add | ForEach-Object { $_ -split ' ' }) +
            @('--includeRecommended', '--quiet', '--norestart')
        # One quoted string, not the array: Start-Process would split a
        # --installPath under "Program Files" at its space.
        $sp = @{ FilePath = $setup; ArgumentList = (Join-JbCommandLine $setupArgs); Wait = $true; PassThru = $true }
        if (-not (Test-JbElevated)) { $sp.Verb = 'RunAs' }
        $rc = (Start-Process @sp).ExitCode
    } else {
        Write-Note "installing $Id with $($Require -join ', ')"
        Invoke-JbWinget -Winget $Winget -Arguments (@('install', '--id', $Id) + @(Get-JbWingetFlag) + @('--override', $override))
        $rc = $LASTEXITCODE
    }
    if (Get-JbVsInstance -Require $Require) {
        if ($rc -in $RebootCode) {
            Write-Note "$Id`: done, reboot required (exit $rc)"
        } elseif ($rc -eq 0) {
            Write-Note "$Id`: done"
        } else {
            Write-Note "warning: $Id`: exit code $rc, but vswhere finds $($Require -join ', '): done"
        }
        return $true
    }
    Write-Error ("$Id`: failed, exit code $rc; vswhere finds no instance with " +
        ($Require -join ', ')) -ErrorAction Continue
    $false
}

# --- main ------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $File -PathType Leaf)) {
    [Console]::Error.WriteLine("install-deps: cannot read $File")
    exit 2
}
$doc = Read-JbToml -Path $File

# Default groups: the file's own list, else every group that has a table.
# `tools` and `baseline` are configuration and a scaffold, not groups.
if (-not $Group) {
    $Group = @(Get-JbTomlArray -Document $doc -Section tools, 'install-deps' -Key groups)
}
if (-not $Group) {
    $sep = [char]0x1F
    $Group = @($doc.Keys | Where-Object { $_ -ne '' } |
        ForEach-Object { ($_ -split $sep)[0] } |
        Where-Object { $_ -ne 'tools' } | Select-Object -Unique)
}

$winget = Get-JbWinget
if (-not $winget -and -not $DryRun) {
    # winget ships in App Installer, which a fresh image may lack: install it.
    $winget = Install-JbWinget
}
if (-not $winget -and -not $DryRun) {
    [Console]::Error.WriteLine(
        'install-deps: winget not found. Install "App Installer" from the ' +
        'Microsoft Store, or run: ' +
        'irm https://just-buildit.github.io/get-jrx.ps1 | iex')
    exit 1
}
if (-not $winget -and $DryRun -and -not ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET))) { # jb-compat
    Write-Note 'winget is missing: a real run would install App Installer first'
}
if (-not $winget) { $winget = 'winget' }

$planned = 0
$failed = 0
foreach ($g in $Group) {
    $packages = @(Get-JbTomlArray -Document $doc -Section $g, winget -Key packages)
    foreach ($id in $packages) {
        $planned++
        $require = @(Get-JbTomlArray -Document $doc -Section $g, winget, $id -Key vs_requires)
        try {
            if ($require.Count -gt 0) {
                Assert-VsId -Table "$g.winget.`"$id`"" -Id $require
                $ok = Install-JbWingetVisualStudio -Winget $winget -Id $id -Require $require -NoPrompt:$Yes
            } else {
                $ok = Install-JbWingetBare -Winget $winget -Id $id
            }
        } catch {
            [Console]::Error.WriteLine("install-deps: error: $($_.Exception.Message)")
            $ok = $false
        }
        if (-not $ok) { $failed++ }
    }
}

if ($planned -eq 0) {
    [Console]::Error.WriteLine(
        "install-deps: no [GROUP.winget] packages in $File " +
        "(groups: $($Group -join ', '))")
    exit 2
}
if ($failed -gt 0) { exit 1 }
exit 0
