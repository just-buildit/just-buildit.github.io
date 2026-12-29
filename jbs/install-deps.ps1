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

    The probe and the modify look only at an instance of the product the
    winget id installs (Get-JbVsProduct: Microsoft.VisualStudio.BuildTools
    is Microsoft.VisualStudio.Product.BuildTools), so an Enterprise that
    has the ids never answers for Build Tools that lack them. Each message
    names the instance: its product and its installation path.

    Per architecture: `vs_requires_x64` and `vs_requires_arm64` are added
    to vs_requires on that host only, and `arch = ["arm64"]` installs the
    whole package there only. The host's architecture is the OS's, not
    this process's (Get-JbHostArch). Every entry left out is named, with
    why; an unknown architecture name is an error.

    `provided_by = ["Microsoft.Git"]` on a package's table names other
    winget ids that provide the same thing. When one of them is installed
    the package is left alone: Git.Git's installer refuses, unattended, to
    replace Microsoft's own build of Git.

    `version = "2.10.25"` on a package's table installs that version. It
    is not an upgrade or a downgrade: when another version is installed, a
    note names both and it is left alone. Not with vs_requires.

    A key of a package's table that this script does not know is named in a
    warning, so a misspelled option is not silently without effect.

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

# 0x8A150017 NO_MANIFEST_FOUND: the id exists, the --version asked for does
# not. install-deps.sh sees its low byte, 23.
$NoManifestCode = -1978335209

# Every key a [GROUP.winget."ID"] table may hold, vs_requires_<arch> aside.
# Any other is named in a warning. Same list as install-deps.sh's
# _WINGET_KEYS; a test holds the two equal.
$WingetKey = @('arch', 'provided_by', 'version', 'vs_requires')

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
        [string]$Version,
        [string]$Override
    )
    $line = "$Winget install --id $Id $((Get-JbWingetFlag) -join ' ')"
    if ($Version) { $line += " --version $Version" }
    if ($Override) { $line += " --override `"$Override`"" }
    $line
}

function Assert-VsId {
    # An id from a package's table is placed on a Windows command line, so it
    # must be a plain dotted name. Refused otherwise rather than quoted: a
    # quoting bug here is a command-injection bug.
    param([string]$Table, [string[]]$Id, [string]$Key = 'vs_requires', [string]$What = 'a workload or component id')
    foreach ($i in $Id) {
        if ($i -notmatch '^[A-Za-z0-9._-]+$') {
            throw "[$Table] ${Key}: not ${What}: $i"
        }
    }
}

function Get-WingetEntry {
    <#
    .SYNOPSIS
        What this host installs for winget package Id of Group: Skip when
        the package's `arch` list leaves this host out, else Require, the
        vs_requires ids that apply here, ProvidedBy, the other winget
        ids that will do in its place (`provided_by`), and Version, the
        pinned one, or empty. Each thing left out is named, with
        why, in the dry run and the real run alike, and so is each key that
        is not known.
    .DESCRIPTION
        vs_requires applies on every host; vs_requires_<arch> (one per name
        in $JbArch) only on that one, merged after it (#31):

            [dev.winget."Microsoft.VisualStudio.BuildTools"]
            vs_requires       = ["Microsoft.VisualStudio.Workload.VCTools"]
            vs_requires_arm64 = ["Microsoft.VisualStudio.Component.VC.Tools.ARM64"]

        `arch = ["arm64"]` on the same table installs the whole package on
        those hosts only. An architecture name that is not known, in either
        place, is an error.
    #>
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Document,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$HostArch
    )
    $where = "$Group.winget.`"$Id`""
    $section = @($Group, 'winget', $Id)
    $t = ConvertTo-JbTomlKey -Segment $section
    $keys = @(if ($Document.Contains($t)) { $Document[$t].Keys })
    $arch = @(Get-JbTomlArray -Document $Document -Section $section -Key arch)
    Assert-JbArch -Table $where -Key arch -Name $arch
    foreach ($k in $keys) {
        if ($k -clike 'vs_requires_*') {
            Assert-JbArch -Table $where -Key $k -Name $k.Substring('vs_requires_'.Length)
        } elseif ($k -cnotin $WingetKey) {
            Write-Note "warning: [$where] ${k}: unknown key, ignored (known: $($WingetKey -join ', '))"
        }
    }
    $version = ''
    if ('version' -cin $keys) {
        $v = @($Document[$t]['version'])
        # On a Windows command line, like an id: refused, never quoted.
        if ($v.Count -ne 1 -or $v[0] -notmatch '^[A-Za-z0-9._+-]+$') {
            throw "[$where] version: not one plain version: $($v -join ', ')"
        }
        $version = $v[0]
        if (@($keys | Where-Object { $_ -clike 'vs_requires*' }).Count -gt 0) {
            throw ("[$where] version: cannot be used with vs_requires, because " +
                'adding a workload to an installed Visual Studio does not choose its version')
        }
    }
    if ($arch.Count -gt 0 -and $HostArch -cnotin $arch) {
        Write-Note "skip $Id`: $($arch -join ', ') only; this host is $HostArch"
        return [pscustomobject]@{ Skip = $true; Require = @(); ProvidedBy = @(); Version = '' }
    }
    $require = @(Get-JbTomlArray -Document $Document -Section $section -Key vs_requires)
    Assert-VsId -Table $where -Id $require
    foreach ($a in $JbArch) {
        $ids = @(Get-JbTomlArray -Document $Document -Section $section -Key "vs_requires_$a")
        Assert-VsId -Table $where -Id $ids
        if ($a -ceq $HostArch) {
            $require += $ids
        } else {
            foreach ($i in $ids) { Write-Note "skip $i for $Id`: $a only; this host is $HostArch" }
        }
    }
    $by = @(Get-JbTomlArray -Document $Document -Section $section -Key provided_by)
    Assert-VsId -Table $where -Id $by -Key provided_by -What 'a winget id'
    [pscustomobject]@{ Skip = $false; Require = $require; ProvidedBy = $by; Version = $version }
}

function Install-JbWingetBare {
    <#
    .SYNOPSIS
        Install one winget id unless winget already lists it, or lists one
        of ProvidedBy, which is left as it is. $true when the id, or one
        that provides it, is there afterwards. With Version, that version is
        installed; another one already there is named and left as it is,
        since something else on the machine may want it.
    #>
    param([string]$Winget, [string]$Id, [string[]]$ProvidedBy = @(), [string]$Version)
    if ($DryRun) {
        Write-Plan (Format-WingetLine -Winget $Winget -Id $Id -Version $Version)
        return $true
    }
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        if (-not $Version) {
            Write-Note "$Id already installed"
            return $true
        }
        $have = @(Get-JbWingetVersion -Winget $Winget -Id $Id)
        if (@($have | Where-Object { Test-JbWingetSameVersion $_ $Version }).Count -gt 0) {
            Write-Note "$Id $Version already installed"
        } else {
            $what = $(if ($have.Count -gt 0) { $have -join ', ' } else { 'a version winget did not show' })
            Write-Note "warning: $Id is installed as $what, not the $Version asked for; left as it is"
        }
        return $true
    }
    foreach ($by in $ProvidedBy) {
        if (Test-JbWingetInstalled -Winget $Winget -Id $by) {
            Write-Note "$Id already provided by $by; left as it is"
            return $true
        }
    }
    $what = "$Id $Version".TrimEnd()
    Write-Note "installing $what"
    $pin = @(if ($Version) { '--version', $Version })
    Invoke-JbWinget -Winget $Winget -Arguments (@('install', '--id', $Id) + @(Get-JbWingetFlag) + $pin)
    $rc = $LASTEXITCODE
    # The list probe, not $rc, decides: see the .DESCRIPTION.
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        if ($rc -ne 0) { Write-Note "warning: $Id exit code $rc, but winget lists it: done" }
        return $true
    }
    if ($Version -and $rc -eq $NoManifestCode) {
        Write-Error "$Id`: winget has no version $Version" -ErrorAction Continue
        return $false
    }
    Write-Error "$what`: winget install failed, exit code $rc" -ErrorAction Continue
    $false
}

function Install-JbWingetVisualStudio {
    <#
    .SYNOPSIS
        Install a winget package so that Visual Studio provides every
        required id, by the three paths in the .DESCRIPTION. $true when the
        final probe passes.
    #>
    param([string]$Winget, [string]$Id, [string]$Product, [string[]]$Require, [switch]$NoPrompt)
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
    # Only an instance of the product the table names answers, for the
    # probe and the modify alike (#34); each message names it and its path.
    $have = Get-JbVsInstance -Product $Product -Require $Require
    if ($have) {
        Write-Note "$Id already installed (with $($Require -join ', ')): $Product at $have"
        return $true
    }
    $rc = $null
    if (Test-JbWingetInstalled -Winget $Winget -Id $Id) {
        $shell = Get-JbVsInstance -Product $Product
        if (-not $shell) {
            Write-Error "$Id`: winget lists it, but vswhere finds no $Product instance" -ErrorAction Continue
            return $false
        }
        if (-not (Test-JbElevated)) {
            if ($NoPrompt) {
                Write-Error ("$Id is present without $($Require -join ' '): skipped " +
                    "the modify of $Product at $shell. " +
                    'Run from an elevated PowerShell, or without -Yes to get a UAC prompt.') `
                    -ErrorAction Continue
                return $false
            }
        }
        $setup = Join-Path (Split-Path (Get-JbVswhere) -Parent) 'setup.exe'
        Write-Note "$Id is present without $($Require -join ', '); modifying $Product at $shell"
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
    if (Get-JbVsInstance -Product $Product -Require $Require) {
        if ($rc -in $RebootCode) {
            Write-Note "$Id`: done, reboot required (exit $rc)"
        } elseif ($rc -eq 0) {
            Write-Note "$Id`: done"
        } else {
            Write-Note "warning: $Id`: exit code $rc, but vswhere finds $($Require -join ', '): done"
        }
        return $true
    }
    Write-Error ("$Id`: failed, exit code $rc; vswhere finds no $Product instance with " +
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

# A real run says which winget it uses, installing App Installer first when
# a fresh image lacks it (#37). A dry run installs nothing.
$winget = $(if ($DryRun) { Get-JbWinget } else { Install-JbWinget })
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

# From the OS, not this process: see Get-JbHostArch.
$hostArch = Get-JbHostArch
$planned = 0
$failed = 0
foreach ($g in $Group) {
    $packages = @(Get-JbTomlArray -Document $doc -Section $g, winget -Key packages)
    foreach ($id in $packages) {
        # Counted even when skipped here: the file does name a package.
        $planned++
        try {
            $entry = Get-WingetEntry -Document $doc -Group $g -Id $id -HostArch $hostArch
            $require = @($entry.Require)
            if ($entry.Skip) {
                $ok = $true
            } elseif ($require.Count -gt 0) {
                $product = Get-JbVsProduct -Id $id
                if (-not $product) {
                    throw ("[$g.winget.`"$id`"] vs_requires: $id is not a Visual Studio " +
                        "edition's winget id (Microsoft.VisualStudio[.<year>]." +
                        "<$($JbVsEdition -join '|')>), so no instance can be probed for it")
                }
                $ok = Install-JbWingetVisualStudio -Winget $winget -Id $id -Product $product `
                    -Require $require -NoPrompt:$Yes
            } else {
                $ok = Install-JbWingetBare -Winget $winget -Id $id -ProvidedBy $entry.ProvidedBy `
                    -Version $entry.Version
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
