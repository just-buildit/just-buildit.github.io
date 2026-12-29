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

# A line that is only a redraw: winget's spinner frame ("  - "), a progress
# bar of block characters with its count ("<bar>  1.20 MB / 5.00 MB",
# "<bar>  40%"), or blank. winget redraws them with a bare CR; PowerShell, reading a native
# program's output, ends a line at a bare CR too, so each redraw arrived as
# its own line. The bar glyphs are matched as any run of non-spaces, since
# their decoding follows the console's code page.
$JbProgressFrame = '^\s*(?:[-\\|/]|\S*\s*[\d.]+\s*[KMG]?B\s*/\s*[\d.]+\s*[KMG]?B|\S*\s*\d{1,3}%)?\s*$'

function Test-JbProgressFrame {
    <#
    .SYNOPSIS
        Is this line only a spinner frame, a progress bar or blank?
    .EXAMPLE
        Test-JbProgressFrame '  - '                        # True
        Test-JbProgressFrame 'Successfully installed'      # False
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Line)
    $Line -match $JbProgressFrame
}

function Invoke-JbWinget {
    <#
    .SYNOPSIS
        Run winget with Arguments, relaying its output to the host without
        the spinner and progress redraws. $LASTEXITCODE is winget's.
    .DESCRIPTION
        Every winget call whose output is shown goes through here, so none
        prints a spinner frame per line. Arguments is an array, not the
        remaining arguments: '--id' would otherwise bind as a parameter.
    .EXAMPLE
        Invoke-JbWinget -Winget winget -Arguments install, --id, Git.Git
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingWriteHost', '',
        Justification = 'console output by design; Write-Host keeps it capturable')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    # Write-Host, not Out-Host: the same console output, through the
    # information stream, so a test can capture what was shown.
    & $Winget @Arguments | ForEach-Object {
        $l = "$_"
        if (-not (Test-JbProgressFrame $l)) { Write-Host $l }
    }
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

        Says which winget it chose, on the information stream, in one line:
        `winget: found at <path>`, or, when it had to install it,
        `winget: not on PATH; installed App Installer; using <path>`. A
        hosted runner with no winget otherwise went on to install through
        one with no word of where it came from (#37).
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
    if ($have) {
        Write-Information "winget: found at $have"
        return $have
    }
    if (-not $Installer) {
        if ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET)) { return } # jb-compat
        $Installer = { Install-JbWingetFromStore }
    }
    try { & $Installer } catch {
        Write-Warning "could not install winget (App Installer): $($_.Exception.Message)"
        return
    }
    $now = Get-JbWinget
    # A fresh registration is an app-execution alias that this process's PATH
    # may predate.
    if (-not $now -and $env:LOCALAPPDATA) {
        $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $alias -PathType Leaf) { $now = $alias }
    }
    if ($now) {
        Write-Information "winget: not on PATH; installed App Installer; using $now"
        return $now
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

function Get-JbWingetVersion {
    <#
    .SYNOPSIS
        The installed version(s) of this exact winget id; nothing when
        winget's table cannot be read.
    .DESCRIPTION
        `winget list` has no machine-readable form, and its header is
        translated, so a row is read by the id itself: the version is what
        follows the id. A version winget could only place in a range is two
        words, "< 1.2", and is kept as such, so it equals no plain version.
        A row whose id was cut short to fit the table has no match, and
        returns nothing. pkg.sh's _winget_versions reads the same rows.
    .EXAMPLE
        Get-JbWingetVersion -Winget winget -Id Git.Git
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string]$Id
    )
    $row = "^(?:.*\s)?$([regex]::Escape($Id))\s+((?:[<>]\s+)?\S+)"
    # A redrawn progress line ends in a bare CR.
    & $Winget list --id $Id --exact --source winget `
        --accept-source-agreements --disable-interactivity 2> $null |
        ForEach-Object { "$_" -split "`r" } |
        ForEach-Object { if ($_ -cmatch $row) { $Matches[1] -replace '\s+', ' ' } }
}

function Test-JbWingetSameVersion {
    <#
    .SYNOPSIS
        Are these one version to winget, which reads 1.2 and 1.2.0 alike?
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Left,
        [Parameter(Mandatory)][string]$Right
    )
    ($Left -replace '(\.0)+$') -ceq ($Right -replace '(\.0)+$')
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

# The Visual Studio editions a winget id can install, by the name both
# winget and vswhere give them: winget's Microsoft.VisualStudio[.<year>].<E>
# installs vswhere's Microsoft.VisualStudio.Product.<E>. Held equal to
# pkg.sh's _JB_VS_EDITIONS by test/install-deps.Tests.ps1.
$JbVsEdition = @('BuildTools', 'Community', 'Professional', 'Enterprise')

function Get-JbVsProduct {
    <#
    .SYNOPSIS
        The Visual Studio product id (vswhere -products) that a winget id
        installs, or nothing when the id is not a Visual Studio edition.
    .DESCRIPTION
        A vs_requires table belongs to one winget package, so its probe and
        its modify must look at an instance of THAT product. Asked of every
        product (`-products *`), a newer Enterprise holding the component
        answered for a Build Tools table that lacked it: the run said
        "already installed" and installed nothing (#34). The year is
        optional because winget names both spellings
        (Microsoft.VisualStudio.2022.BuildTools and, for the current
        release, Microsoft.VisualStudio.BuildTools); it does not narrow the
        product, which vswhere names without one. Case-sensitive, like
        pkg.sh's _vs_product.
    .EXAMPLE
        Get-JbVsProduct Microsoft.VisualStudio.2022.BuildTools
        # Microsoft.VisualStudio.Product.BuildTools
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)
    $alt = $JbVsEdition -join '|'
    if ($Id -cmatch "^Microsoft\.VisualStudio\.(?:[0-9]{4}\.)?($alt)$") {
        "Microsoft.VisualStudio.Product.$($Matches[1])"
    }
}

function Get-JbVsInstance {
    <#
    .SYNOPSIS
        The installation path of an instance of Visual Studio product
        Product that has every required workload or component id, or
        nothing.
    .DESCRIPTION
        Only an instance of Product counts (see Get-JbVsProduct): another
        edition holding the ids is not the package the table names. With no
        -Require any instance of the product qualifies: the installer SHELL
        alone is one, which is what the modify step needs to find.
        `-requires` takes a workload and a component id alike.
    .EXAMPLE
        Get-JbVsInstance -Product Microsoft.VisualStudio.Product.BuildTools `
            -Require Microsoft.VisualStudio.Workload.VCTools
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Product,
        [string[]]$Require = @()
    )
    $vswhere = Get-JbVswhere
    if (-not $vswhere) { return }
    $a = @('-latest', '-products', $Product)
    if ($Require.Count -gt 0) { $a += '-requires'; $a += $Require }
    $a += @('-property', 'installationPath')
    $out = & $vswhere @a 2>$null
    if ($LASTEXITCODE -ne 0) { return }
    # vswhere prints one path per line; -latest leaves at most one.
    $out | Where-Object { $_ } | Select-Object -First 1
}

# The architecture names a bootstrap.toml may use: `arch = [...]` on a
# winget package table and the vs_requires_<arch> lists. Held equal to
# pkg.sh's _JB_ARCHES by test/install-deps.Tests.ps1.
$JbArch = @('x64', 'arm64')

function Assert-JbArch {
    <#
    .SYNOPSIS
        Throw unless every Name is one $JbArch knows. A misspelled name
        would otherwise match no host, and what it scopes would be skipped
        everywhere without a word.
    .PARAMETER Table
        The TOML table the names came from, for the message.
    .PARAMETER Key
        The key they came from, for the message.
    .EXAMPLE
        Assert-JbArch -Table 'dev.winget."X"' -Key arch -Name arm64
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Table,
        [Parameter(Mandatory)][string]$Key,
        [AllowEmptyString()][string[]]$Name = @()
    )
    foreach ($n in $Name) {
        if ($n -cnotin $JbArch) {
            throw "[$Table] $Key`: unknown architecture '$n' (known: $($JbArch -join ', '))"
        }
    }
}

function ConvertTo-JbArch {
    <#
    .SYNOPSIS
        An architecture as the OS spells it, in the name $JbArch uses:
        AMD64 and x86_64 are x64, ARM64 and aarch64 are arm64. Any other
        is returned lowercased, so a host it does not know matches nothing.
    .EXAMPLE
        ConvertTo-JbArch AMD64   # x64
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    switch -regex ($Name.ToLowerInvariant()) {
        '^(amd64|x86_64|x64)$' { return 'x64' }
        '^(arm64|aarch64)$' { return 'arm64' }
        default { return $_ }
    }
}

function Get-JbHostArch {
    <#
    .SYNOPSIS
        This machine's architecture, x64 or arm64, as the OS reports it,
        never as this process sees it.
    .DESCRIPTION
        An x64 PowerShell running under emulation on Windows on Arm sees
        PROCESSOR_ARCHITECTURE=AMD64 in its own environment, and would
        install x64-only tools on an ARM64 machine. The MACHINE environment
        (HKLM\...\Session Manager\Environment) holds the real one. Off
        Windows, where there is no machine environment, the runtime's
        OSArchitecture answers. JRX_HOST_ARCH overrides, for a test.
    .PARAMETER Machine
        The machine environment's PROCESSOR_ARCHITECTURE. Read from Windows
        by default; a test passes one.
    .EXAMPLE
        Get-JbHostArch   # arm64 on Windows on Arm, from any PowerShell
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Machine = [Environment]::GetEnvironmentVariable(
            'PROCESSOR_ARCHITECTURE', [EnvironmentVariableTarget]::Machine))
    if ($env:JRX_HOST_ARCH) { return ConvertTo-JbArch $env:JRX_HOST_ARCH }
    if ($Machine) { return ConvertTo-JbArch $Machine }
    ConvertTo-JbArch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString())
}

# The ONE elevation check. Test-JbElevated runs it in this process, and
# Get-JbAdminChannel sends its text to the far end of an ssh session, so
# "is this elevated?" cannot mean two different things in two places.
#
# ONE line on purpose: its text becomes part of a Windows command line.
$JbElevatedCheck = { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }

function Test-JbElevated {
    <#
    .SYNOPSIS
        Is this PowerShell running as an administrator?
    .DESCRIPTION
        JRX_WIN_ELEVATED=1 or 0 answers instead, for a test: CI's Windows
        runners are elevated, so a test that did not pin it would test the
        runner. setup-system.sh's win-elevated honours the same variable.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if ($env:JRX_WIN_ELEVATED -eq '1') { return $true }
    if ($env:JRX_WIN_ELEVATED -eq '0') { return $false }
    [bool](& $JbElevatedCheck)
}

function ConvertTo-JbArgument {
    <#
    .SYNOPSIS
        Quote one argument for a Windows command line, by the rules
        CommandLineToArgvW (and .NET on every OS) parse it back with.
    .EXAMPLE
        ConvertTo-JbArgument 'a b'   # "a b"
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    # Backslashes are literal except before a quote, where they double; a
    # quote is escaped; trailing backslashes double before the closing quote.
    $escaped = [regex]::Replace($Value, '(\\*)"', { param($m) $m.Groups[1].Value * 2 + '\"' })
    '"' + [regex]::Replace($escaped, '(\\+)$', '$1$1') + '"'
}

function Start-JbProcess {
    <#
    .SYNOPSIS
        Start a program with its stdout and stderr going to FILES; return
        the process.
    .DESCRIPTION
        Files, not pipes: Windows' ssh.exe, with its output on a pipe in a
        session that has no console (an ssh session, a hidden window), never
        exits. Measured 2026-12-21: every pipe form hung -- PowerShell
        capture, 2>&1, a .NET Process with stdin closed, ssh -n -- while the
        same call writing to a file answered in under half a second (#29).
        A .ps1 runs under this PowerShell, so a test can stand in a script
        for a program.
    .EXAMPLE
        $p = Start-JbProcess -FilePath ssh.exe -ArgumentList '-V' -StdOut o.txt -StdErr e.txt
    #>
    [CmdletBinding(SupportsShouldProcess = $false)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'starts a process; changes nothing itself')]
    [OutputType([Diagnostics.Process])]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory)][string]$StdOut,
        [Parameter(Mandatory)][string]$StdErr
    )
    if ($FilePath -like '*.ps1') {
        $ArgumentList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $FilePath) + $ArgumentList
        $FilePath = (Get-Process -Id $PID).Path
    }
    $line = ($ArgumentList | ForEach-Object { ConvertTo-JbArgument $_ }) -join ' '
    $start = @{ FilePath = $FilePath; PassThru = $true; NoNewWindow = $true
        RedirectStandardOutput = $StdOut; RedirectStandardError = $StdErr }
    if ($line) { $start.ArgumentList = $line }
    $p = Start-Process @start
    # Without the handle taken now, Windows PowerShell can report no
    # ExitCode once the process has gone.
    $null = $p.Handle
    $p
}

function Get-JbAdminChannel {
    <#
    .SYNOPSIS
        The ssh destination (user@host) of this machine's OWN sshd when it
        answers as this machine and elevated; nothing otherwise.
    .DESCRIPTION
        An administrator logged in by key over Windows OpenSSH gets the full
        elevated token, with no UAC prompt -- so once a machine's sshd is set
        up, an elevated step can run over this channel and nobody has to be
        at the desktop. setup-system.sh's win-admin-channel does the same from
        WSL (#29).

        The host is 127.0.0.1, or JRX_WIN_HOST. It is trusted only after one
        round trip shows the far end's COMPUTERNAME is this machine's and its
        session passes $JbElevatedCheck, so some other box is never mistaken
        for this one. BatchMode: a key that is not accepted fails at once
        instead of asking for a password.
    .PARAMETER Ssh
        The ssh client to run. Any command: a test passes a stub.
    .PARAMETER KeyPath
        The private key to offer (-i), when it exists.
    .PARAMETER TimeoutMs
        How long the far end has to answer before there is no channel.
    .EXAMPLE
        if ($d = Get-JbAdminChannel -Ssh ssh.exe) { ssh.exe $d whoami }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Ssh,
        [string]$KeyPath,
        [int]$TimeoutMs = 20000
    )
    $user = $env:USERNAME
    $name = $env:COMPUTERNAME
    if (-not $user -or -not $name) { return }
    $hostName = $(if ($env:JRX_WIN_HOST) { $env:JRX_WIN_HOST } else { '127.0.0.1' })
    $dest = "$user@$hostName"
    $opts = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
        '-o', 'StrictHostKeyChecking=accept-new')
    if ($KeyPath -and (Test-Path -LiteralPath $KeyPath -PathType Leaf)) {
        $opts += @('-i', $KeyPath)
    }
    $probe = '$env:COMPUTERNAME; & {' + $JbElevatedCheck.ToString().Trim() + '}'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('jrx-probe-' + [Guid]::NewGuid().ToString('N'))
    try {
        # A client that cannot run at all is "no channel", never an error:
        # the caller falls through to its next route.
        try {
            $p = Start-JbProcess -FilePath $Ssh -ArgumentList (@('-n') + $opts + @($dest, $probe)) `
                -StdOut "$tmp.out" -StdErr "$tmp.err"
        } catch { return }
        # ConnectTimeout bounds only the connect; a far end that takes the
        # session and never answers is bounded here.
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { $null = $_ }
            return
        }
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { return }
        $out = @(Get-Content -LiteralPath "$tmp.out" -ErrorAction SilentlyContinue |
                ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    } finally {
        Remove-Item -LiteralPath "$tmp.out", "$tmp.err" -Force -ErrorAction SilentlyContinue
    }
    if ($out.Count -eq 2 -and $out[0] -eq $name -and $out[1] -eq 'True') { $dest }
}

function Get-JbAdminRoute {
    <#
    .SYNOPSIS
        How a step that needs admin runs here: Route 'elevated', 'ssh' (with
        Dest), 'skip' or 'uac', first match wins.
    .DESCRIPTION
        The order setup-system.sh's win-admin-route takes: this shell is
        already elevated; else the admin ssh channel (no prompt); else, under
        -AssumeYes, skip (an unattended run must never sit on a hidden
        prompt); else one UAC prompt.
    .EXAMPLE
        $r = Get-JbAdminRoute -Ssh ssh.exe; $r.Route
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Ssh,
        [string]$KeyPath,
        [switch]$AssumeYes
    )
    if (Test-JbElevated) { return [pscustomobject]@{ Route = 'elevated'; Dest = $null } }
    if ($Ssh) {
        $d = Get-JbAdminChannel -Ssh $Ssh -KeyPath $KeyPath
        if ($d) { return [pscustomobject]@{ Route = 'ssh'; Dest = $d } }
    }
    if ($AssumeYes) { return [pscustomobject]@{ Route = 'skip'; Dest = $null } }
    [pscustomobject]@{ Route = 'uac'; Dest = $null }
}

function Wait-JbLoggedProcess {
    <#
    .SYNOPSIS
        Wait for Process, relaying each new line of Log as it is written;
        return the exit code.
    .DESCRIPTION
        An elevated run in a hidden window can only report through a file.
        Printed at the end, that file made a long run look hung (#29). The
        log is re-read on each poll with ReadWrite sharing, so the writer is
        never locked out; a UTF-8 byte-order mark is dropped.
    .PARAMETER OnLine
        Called with each new line.
    #>
    # $Log and $OnLine are read inside the $drain scriptblock, which the
    # analyzer does not follow.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSReviewUnusedParameter', 'Log', Justification = 'read in $drain')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSReviewUnusedParameter', 'OnLine', Justification = 'read in $drain')]
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$Log,
        [Parameter(Mandatory)][scriptblock]$OnLine,
        [int]$PollMs = 500
    )
    $null = $Process.Handle  # keeps ExitCode readable once it has gone
    $state = @{ Seen = 0 }
    # Relays the lines not yet relayed. Until the end, the last piece is a
    # line the writer may still be writing (the text does not end in a
    # newline yet), so it waits for a later poll; at the end it goes too.
    $drain = {
        param([bool]$Final)
        if (-not (Test-Path -LiteralPath $Log)) { return }
        try {
            $fs = [IO.File]::Open($Log, 'Open', 'Read', 'ReadWrite, Delete')
            try { $text = [IO.StreamReader]::new($fs, $true).ReadToEnd() }
            finally { $fs.Dispose() }
        } catch { return }
        $lines = $text.TrimStart([char]0xFEFF) -split "\r?\n"
        $upTo = $(if ($Final) { $lines.Count } else { $lines.Count - 1 })
        for ($k = $state.Seen; $k -lt $upTo; $k++) {
            if ($Final -and $k -eq $lines.Count - 1 -and -not $lines[$k]) { break }
            & $OnLine $lines[$k]
        }
        if ($state.Seen -lt $upTo) { $state.Seen = $upTo }
    }
    while (-not $Process.WaitForExit($PollMs)) { & $drain $false }
    $Process.WaitForExit()
    & $drain $true
    $Process.ExitCode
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
