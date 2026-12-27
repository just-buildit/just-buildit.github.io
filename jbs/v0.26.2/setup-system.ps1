#Requires -Version 7.3

<#
.SYNOPSIS
    Take a fresh native-Windows machine to a working one, from PowerShell 7,
    with no bash anywhere. The PowerShell twin of setup-system.sh.

.DESCRIPTION
    Runs these steps in order, and every one is safe to re-run:

      deps     winget packages: a baseline toolchain (CMake, Git, PowerShell
               7, gh, age, GNU make, and Visual Studio Build Tools with the
               C++ workload and clang-cl); then a `python3` that RUNS (see
               Install-JbPython3: Python itself only when none is here);
               then the [GROUP.winget] tables of any bootstrap.toml
               in the current directory (install-deps.ps1). A package winget
               linked as a SYMBOLIC link (make) has its own directory put
               first on the user Path: Windows refuses to follow that link
               in a non-interactive session, so over ssh `make` failed with
               "untrusted mount point" while hard-linked uv ran.
      folders  Documents, Desktop, Pictures, Music and Videos back from
               OneDrive to the local profile (windows-folders.ps1).
      ssh      An ed25519 key named after this machine, unless a key is
               already here; tested against GitHub.
      sshd     Windows' OpenSSH server as a boot-time service, key-only,
               and the box key in the ssh-agent service (windows-sshd.ps1).
               Needs administrator rights; see -Yes.
      git      Global defaults that are not already set, and Windows'
               own ssh.exe as core.sshCommand.
      tools    uv, and this repo's pre-commit hooks when it has any.
      pwsh     The PSScriptAnalyzer module (PowerShell 7 is what is
               running this).
      claude   Claude Code.

    NOT here, on purpose: setup-system.sh's `shell` step (bash dotfiles) and
    `certs` step (WSL trust store). Native Windows has no bash to configure.
    Naming either with -Steps is an error, not a silent skip.

    Why a port and not a call into setup-system.sh through Git Bash: Git
    Bash resolves $HOME its own way and path-converts arguments, and every
    workaround for that (MSYS2_ARG_CONV_EXCL, cygpath, win-exe) exists only
    to cross a boundary this script does not have. Here $HOME, paths and
    arguments are PowerShell's, and nothing is quoted across a process
    boundary except the one UAC hop in the sshd step.

    Output follows setup-system.sh: `==> step - title`, indented detail, and
    a closing `summary` with one line per step.

.PARAMETER DryRun
    Print what would happen; change nothing.

.PARAMETER Yes
    Never prompt. A new ssh key gets an EMPTY passphrase, an unset git
    identity is warned about and not asked for, and the sshd step runs only
    from an already-elevated PowerShell: it never raises a UAC prompt.

.PARAMETER Steps
    The steps to run, instead of the default (all of them).

.PARAMETER Skip
    Steps to leave out.

.PARAMETER KeyName
    The ssh key's file name. Default: this machine's lower-case name.

.PARAMETER GitHubUser
    sshd: authorize github.com/NAME.keys. Default: the account gh is
    signed in to.

.PARAMETER SshdAllow
    sshd: addresses the firewall admits to port 22, e.g.
    100.64.0.0/10,fd7a:115c:a1e0::/48 for a Tailscale tailnet only, or
    `any`. Omitted, an existing rule keeps its addresses and a new one
    admits any.

.EXAMPLE
    ./setup-system.ps1 -DryRun

    The whole plan, nothing changed.

.PARAMETER MachineFile
    A machine file: a bootstrap.toml whose [tools.setup-system] says what
    this machine gets (steps, skip, key_name, github_user, sshd_allow), with
    git defaults under [tools.setup-system.git] and package groups the deps
    step installs. Default: $HOME\.config\just-runit\setup.toml when it
    exists. A parameter beats the file; the file beats the defaults. The
    same file setup-system.sh reads: its steps that mean nothing here are
    skipped, with a note. An unknown table or key is refused.

.PARAMETER Init
    Write a machine file holding today's defaults to MachineFile, or to
    stdout, to edit.

.EXAMPLE
    ./setup-system.ps1 -Steps ssh,git

.EXAMPLE
    ./setup-system.ps1 -Init $HOME\.config\just-runit\setup.toml

.NOTES
    Exit status: 0 every step ok or skipped, 1 at least one step failed,
    2 a bad argument.

    Not ported from setup-system.sh yet: the `installed` report at the end.
#>

[CmdletBinding()]
# The step functions below read these through script scope, which the
# analyzer cannot see: it reports Yes, KeyName and GitHubUser as unused.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSReviewUnusedParameter', '',
    Justification = 'read by the step functions through script scope')]
param(
    [Parameter(Position = 0)][string]$MachineFile,
    [switch]$Init,
    [switch]$DryRun,
    [switch]$Yes,
    [string[]]$Steps,
    [string[]]$Skip,
    [string]$KeyName,
    [string]$GitHubUser,
    [string[]]$SshdAllow
)

Set-StrictMode -Version Latest
# 7.3+ passes an empty string argument to a native program as an empty
# argument (ssh-keygen -N ""), where earlier releases dropped it.
$PSNativeCommandArgumentPassing = 'Standard'
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

. (Join-Path $PSScriptRoot 'toml.ps1')
. (Join-Path $PSScriptRoot 'pkg.ps1')

# The one declaration of the step order. Packages first (later steps want
# git and the OpenSSH client), ssh before sshd (the agent step wants the
# key), tools and pwsh before claude.
$StepsAll = @('deps', 'folders', 'ssh', 'sshd', 'git', 'tools', 'pwsh', 'claude')

# setup-system.sh's steps that mean nothing here, named so that asking for
# one says why rather than "unknown step".
$StepsNotHere = @{
    shell = 'bash dotfiles: native Windows has no bash to configure'
    certs = 'the WSL distro trust store: not a Windows concern'
    gh    = 'gh is in the winget baseline here'
}

# What a machine file's own tables may hold, "TABLE KEY KIND": the same rows
# as setup-system.sh's _MACHINE_KEYS, which a test holds this to. A KEY of *
# is any key.
$MachineKeys = @(
    'tools.setup-system source string'
    'tools.setup-system steps array'
    'tools.setup-system skip array'
    'tools.setup-system key_name string'
    'tools.setup-system github_user string'
    'tools.setup-system sshd_allow string'
    'tools.setup-system.git * string'
)

# The git step's defaults, each set only where the user has none; a machine
# file's [tools.setup-system.git] replaces a value or adds a key. No
# core.editor guess: see Invoke-GitStep.
$GitDefaults = [ordered]@{
    'init.defaultBranch'   = 'main'
    'pull.rebase'          = 'true'
    'rebase.autoStash'     = 'true'
    'push.default'         = 'simple'
    'push.autoSetupRemote' = 'true'
    'fetch.prune'          = 'true'
    'diff.colorMoved'      = 'zebra'
    'color.ui'             = 'auto'
}

# What the machine file set, filled by Read-JbMachineFile.
$script:MachineGit = [ordered]@{}
$script:MachinePath = $null
$script:MachineHasGroups = $false

# The PowerShell release windows-sshd.ps1 installs for the login shell. The
# same pin setup-system.sh's _PS_VER names; a test holds the two equal.
$PwshVersion = '7.6.6'

# Winget ids the deps step installs before anything a bootstrap.toml adds.
# The one declaration of the Windows baseline: setup-system.sh has no
# [baseline.winget] table (a test holds it to that).
$BaselineToml = @'
[baseline.winget]
packages = ["Kitware.CMake", "Git.Git", "Microsoft.PowerShell", "GitHub.cli", "Microsoft.VisualStudio.BuildTools", "FiloSottile.age", "ezwinports.make"]

[baseline.winget."Git.Git"]
provided_by = ["Microsoft.Git"]

[baseline.winget."Microsoft.VisualStudio.BuildTools"]
vs_requires = ["Microsoft.VisualStudio.Workload.VCTools", "Microsoft.VisualStudio.Component.VC.Llvm.Clang"]
'@

# The winget id the deps step installs when no working Python answers:
# python.org's installer, the one the ARM64 test machines run. It ships python.exe but no
# python3.exe; Install-JbPython3 adds that (it was added by hand on
# one of them, 2026-12-19, before this did it).
$PythonWingetId = 'Python.Python.3.14'

$script:Results = New-Object System.Collections.Generic.List[string]

function Write-Head { param([string]$Text) [Console]::Out.WriteLine("`n==> $Text") }
function Write-Info { param([string]$Text) [Console]::Out.WriteLine("    $Text") }
function Write-Warn { param([string]$Text) [Console]::Out.WriteLine("    warning: $Text") }
function Add-Result { param([string]$Line) $script:Results.Add($Line) }

function Get-PwshExe {
    # The pwsh running this script, by full path, so a child never resolves
    # a different pwsh from PATH.
    (Get-Process -Id $PID).Path
}

function Invoke-Child {
    <#
    .SYNOPSIS
        Run a .ps1 in a child pwsh, relaying its output indented. Returns
        the exit code and the script's `result:` line, if it printed one.
    .DESCRIPTION
        A child, not dot-sourcing, because install-deps.ps1 and
        windows-folders.ps1 call `exit`, which would end this run.
    #>
    param([string]$Script, [string[]]$Arguments = @())
    $result = $null
    $lines = & (Get-PwshExe) -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1
    $rc = $LASTEXITCODE
    foreach ($l in $lines) {
        $t = "$l".TrimEnd()
        # A child's winget relays its redraws as lines too; drop them here.
        if (Test-JbProgressFrame $t) { continue }
        if ($t -match '^result: (.*)$') { $result = $Matches[1] }
        elseif ($t -ne '') { Write-Info $t }
    }
    [pscustomobject]@{ Code = $rc; Result = $result }
}

function Get-JbWindowsOpenSsh {
    # Windows' own OpenSSH client program (ssh.exe, ssh-add.exe,
    # ssh-keygen.exe), by full path, never a PATH lookup: Git for Windows
    # puts its own MSYS ssh first on PATH, and that ssh reaches no agent.
    # JRX_WIN_OPENSSH names the directory instead, for a test.
    param([Parameter(Mandatory)][string]$Name)
    $dir = $(if ($env:JRX_WIN_OPENSSH) { $env:JRX_WIN_OPENSSH } else { $env:JB_WIN_OPENSSH })
    if (-not $dir) { $dir = Join-Path $env:SystemRoot 'System32\OpenSSH' }
    $p = Join-Path $dir $Name
    if (Test-Path -LiteralPath $p -PathType Leaf) { $p }
}

function Get-JbKeyName {
    if ($KeyName) { return $KeyName }
    $n = ([Environment]::MachineName).ToLowerInvariant()
    if ($n) { $n } else { 'id_ed25519' }
}

function Get-JbGitHubUser {
    if ($GitHubUser) { return $GitHubUser }
    if (Get-Command gh -ErrorAction SilentlyContinue) {
        $u = & gh api user --jq .login 2>$null
        if ($LASTEXITCODE -eq 0 -and $u) { return "$u".Trim() }
    }
}

# --- steps -------------------------------------------------------------------

function Invoke-DepsStep {
    Write-Head 'deps - winget packages'
    $installer = Join-Path $PSScriptRoot 'install-deps.ps1'
    $flags = @()
    if ($DryRun) { $flags += '-DryRun' }
    if ($Yes) { $flags += '-Yes' }

    $base = Join-Path ([IO.Path]::GetTempPath()) "jb-baseline-$PID.toml"
    Set-Content -LiteralPath $base -Value $BaselineToml
    try {
        Write-Info 'installing the baseline toolchain'
        $r = Invoke-Child -Script $installer -Arguments (@('-File', $base, '-Group', 'baseline') + $flags)
    } finally {
        Remove-Item -LiteralPath $base -Force -ErrorAction SilentlyContinue
    }
    # Before the failure is looked at: the later steps need the packages that
    # ARE there. One failed package used to skip this, and over ssh the tools
    # step then stopped at uv, a winget link Windows refuses there.
    Add-JbWingetSymlinkDir
    if ($r.Code -ne 0) {
        Add-Result 'deps:    failed (baseline toolchain; see above)'
        return
    }
    $py = Install-JbPython3
    if ($py) {
        Add-Result "deps:    failed ($py)"
        return
    }
    if (Test-Path -LiteralPath 'bootstrap.toml' -PathType Leaf) {
        Write-Info "installing the packages of $((Get-Location).Path)\bootstrap.toml"
        $r = Invoke-Child -Script $installer -Arguments (@('-File', 'bootstrap.toml') + $flags)
        # 2 is "no [GROUP.winget] packages": a repo that declares only Linux
        # tables has nothing for Windows to do, which is not a failure.
        if ($r.Code -notin 0, 2) {
            Add-Result "deps:    failed (bootstrap.toml install exited $($r.Code); see above)"
            return
        }
    }
    if ($script:MachineHasGroups) {
        Write-Info "installing the packages of $script:MachinePath"
        $r = Invoke-Child -Script $installer -Arguments (@('-File', $script:MachinePath) + $flags)
        if ($r.Code -notin 0, 2) {
            Add-Result "deps:    failed ($script:MachinePath install exited $($r.Code); see above)"
            return
        }
    }
    Add-Result 'deps:    ok'
}

# --- the machine file (just-runit#2) -------------------------------------------

function Get-JbMachineTable {
    # What bootstrap.toml has a place for: own (setup-system's tables), pkg
    # ([GROUP.PM]), other ([project], another tool, a package's own table),
    # or $null for a table it has no place for.
    param([string[]]$Segment)
    $name = $Segment -join '.'
    if ($name -in 'tools.setup-system', 'tools.setup-system.git') { return 'own' }
    if ($name -eq 'project' -or $Segment[0] -eq 'tools') { return 'other' }
    if ($Segment.Count -ge 2 -and $Segment[1] -in $script:JbTomlKnownPms) {
        if ($Segment.Count -eq 2) { return 'pkg' } else { return 'other' }
    }
    $null
}

function Get-JbMachineKind {
    param([string]$Table, [string]$Key)
    foreach ($row in $MachineKeys) {
        $t, $k, $kind = $row -split ' '
        if ($t -eq $Table -and ($k -eq '*' -or $k -eq $Key)) { return $kind }
    }
    $null
}

function Read-JbMachineFile {
    # Validate the machine file at Path and return what it sets. Throws, with
    # the file and the table or key named, on the first refusal.
    param([string]$Path)
    $doc = Read-JbToml -Path $Path -Strict
    $out = @{ Steps = $null; Skip = $null; Values = @{}; Git = [ordered]@{}; HasGroups = $false }
    foreach ($tkey in $doc.Keys) {
        $seg = @($tkey -split [string][char]0x1F)
        $table = $seg -join '.'
        if ($tkey -eq '') {
            if ($doc[$tkey].Count) { throw "${Path}: '$(@($doc[$tkey].Keys)[0])' is outside any table" }
            continue
        }
        $where = Get-JbMachineTable -Segment $seg
        if (-not $where) {
            throw ("${Path}: [$table] is not a bootstrap.toml table`n" +
                "       it may hold [tools.setup-system], [tools.setup-system.git],`n" +
                "       [project], [tools.NAME] and [GROUP.PM] for PM in: $($script:JbTomlKnownPms -join ' ')")
        }
        if ($where -eq 'other') { continue }
        foreach ($key in $doc[$tkey].Keys) {
            $value = $doc[$tkey][$key]
            if ($where -eq 'pkg') {
                if ($key -notin 'packages', 'cmd') {
                    throw "${Path}: [$table] $key is not a package-group key (packages, cmd)"
                }
                $out.HasGroups = $true
                continue
            }
            $want = Get-JbMachineKind -Table $table -Key $key
            if (-not $want) {
                throw ("${Path}: [$table] $key is not a setup-system setting`n" +
                    '       [tools.setup-system] may hold: source steps skip key_name github_user sshd_allow')
            }
            $isArray = $value -is [array]
            if (($want -eq 'array') -ne $isArray) {
                $what = if ($want -eq 'array') { 'an array' } else { 'a string' }
                throw "${Path}: [$table] $key must be $what"
            }
            if ($table -eq 'tools.setup-system.git') { $out.Git[$key] = $value; continue }
            switch ($key) {
                'steps' { $out.Steps = @($value) }
                'skip' { $out.Skip = @($value) }
                'source' { }
                default { $out.Values[$key] = $value }
            }
        }
    }
    $out
}

function Get-JbMachineInit {
    # A machine file holding exactly today's defaults on this platform.
    $steps = ($StepsAll | ForEach-Object { '"' + $_ + '"' }) -join ', '
    $host_ = ([Environment]::MachineName).ToLowerInvariant()
    $lines = @(
        '# setup.toml -- what `jrx setup-system` makes true on this machine.'
        "# Every value here is today's default: change one, or delete it to"
        '# keep the default. A parameter on the command line beats this file.'
        '# It is a bootstrap.toml: `jrx install-deps` reads its package groups.'
        ''
        '[tools.setup-system]'
        "steps = [$steps]"
        'skip = []'
        "# key_name = `"$host_`"   # ssh key; default: this machine's name"
        '# github_user = "you"           # sshd authorizes github.com/you.keys'
        '# sshd_allow = "100.64.0.0/10"  # addresses the firewall admits to port 22'
        ''
        '[tools.setup-system.git]   # each set only where you have no value yet'
    )
    foreach ($k in $GitDefaults.Keys) { $lines += "`"$k`" = `"$($GitDefaults[$k])`"" }
    $lines += @(
        '# "core.editor" = "code --wait"   # default: $VISUAL or $EDITOR, else Git''s own'
        ''
        '# Packages beyond the baseline: any [GROUP.PM] group, as in a repo.'
        '# [machine.winget]'
        '# packages = ["BurntSushi.ripgrep.MSVC"]'
    )
    $lines
}

function Invoke-JbPython {
    <#
    .SYNOPSIS
        Run one Python command; its output and exit code. $null when the
        command does not resolve.

        Always with -c: the Microsoft Store's python.exe/python3.exe
        aliases in WindowsApps resolve, and with no arguments open the
        Store; given -c they exit 9009 with "Python was not found"
        (measured). A Store-INSTALLED Python's alias in the same directory
        runs, so where a command lives decides nothing: only running it does.
    #>
    param([string[]]$Command, [string]$Code)
    $cmd = Get-Command $Command[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return $null }
    $rest = @($Command | Select-Object -Skip 1)
    $out = & $cmd.Source @rest -c $Code 2>$null
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = ("$out").Trim() }
}

function Test-JbPython3 {
    # "python3 -> <version>" when `python3` runs, else $null.
    $r = Invoke-JbPython -Command 'python3' -Code 'import sys; print(sys.version.split()[0])'
    if ($r -and $r.Code -eq 0 -and $r.Out -match '^\d+\.\d+') { return "python3 -> $($r.Out)" }
    $null
}

function Get-JbPythonExe {
    # The python.exe of the first Python that runs (python, then py -3), or
    # of the newest python.org install the registry names; $null when none.
    foreach ($c in @(@('python'), @('py', '-3'))) {
        $r = Invoke-JbPython -Command $c -Code 'import sys; print(sys.executable)'
        if ($r -and $r.Code -eq 0 -and $r.Out -and (Test-Path -LiteralPath $r.Out)) { return $r.Out }
    }
    $core = 'HKCU:\Software\Python\PythonCore'
    if (Test-Path $core) {
        foreach ($k in @(Get-ChildItem $core | Sort-Object { [version]($_.PSChildName -replace '[^\d.].*$', '') } -Descending)) {
            $ip = Join-Path $k.PSPath 'InstallPath'
            if (-not (Test-Path $ip)) { continue }
            $exe = Join-Path ((Get-ItemProperty $ip).'(default)') 'python.exe'
            if (Test-Path -LiteralPath $exe) { return $exe }
        }
    }
    $null
}

function Install-JbPython3 {
    <#
    .SYNOPSIS
        Make `python3` run: what standard.mk calls by default (its
        STD_PYTHON), and what the Store's alias answers on a fresh box.
        Returns $null when it runs (or would, under -DryRun), else why not.

    .DESCRIPTION
        1. `python3` already runs: nothing to do.
        2. No Python runs at all: install $PythonWingetId with winget.
        3. python.org's installer ships python.exe and no python3.exe, so
           hard-link one beside it (a hard link: Windows refuses a symbolic
           one over ssh, see Add-JbWingetSymlinkDir).
        4. Put that directory first on the user Path (update-path.ps1
           -Front) and this process's PATH, ahead of WindowsApps, whose
           python3.exe is the Store alias.
        Then `python3` must run, or this says why not.
    #>
    $have = Test-JbPython3
    if ($have) { Write-Info "python: $have"; return $null }
    $exe = Get-JbPythonExe
    if (-not $exe) {
        $winget = Get-JbWinget
        if (-not $winget) { return 'python3 does not run, no Python is installed, and winget is not available' }
        $line = "$winget install --id $PythonWingetId $((Get-JbWingetFlag) -join ' ')"
        if ($DryRun) {
            Write-Info "python3 does not run and no Python is installed; would run: $line"
            Write-Info 'would then add python3.exe beside its python.exe and put that directory first on the user Path'
            return $null
        }
        Write-Info "no Python runs: installing $PythonWingetId"
        $before = @(Get-JbRegistryPathEntry)
        Invoke-JbWinget -Winget $winget -Arguments (@('install', '--id', $PythonWingetId) + @(Get-JbWingetFlag))
        # The installer writes the user Path, which this process predates.
        Add-JbNewPathEntry -Before $before
        $exe = Get-JbPythonExe
        if (-not $exe) { return "winget ran, but no Python runs ($PythonWingetId)" }
    }
    $dir = Split-Path -Parent $exe
    $p3 = Join-Path $dir 'python3.exe'
    if ($DryRun) {
        if (-not (Test-Path -LiteralPath $p3)) { Write-Info "would hard-link $p3 to $exe" }
        Write-Info "would put $dir first on the user Path"
        return $null
    }
    if (-not (Test-Path -LiteralPath $p3)) {
        New-Item -ItemType HardLink -Path $p3 -Target $exe | Out-Null
        Write-Info "python3: hard-linked $p3 to python.exe"
    }
    $r = Invoke-Child -Script (Join-Path $PSScriptRoot 'update-path.ps1') -Arguments @('-Dir', $dir, '-Front')
    if ($r.Code -ne 0) { return "update-path could not put $dir first" }
    $rest = @($env:PATH -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ne $dir.TrimEnd('\') })
    $env:PATH = (@($dir) + $rest) -join ';'
    $have = Test-JbPython3
    if (-not $have) { return "python3 still does not run after putting $dir first" }
    Write-Info "python: $have"
    $null
}

function Add-JbWingetSymlinkDir {
    <#
    .SYNOPSIS
        For each SYMBOLIC link in winget's Links directory, keep the
        directory it points into ahead of Links on the user Path
        (update-path.ps1 -Before, one call for all of them) and on this
        process's PATH. Package directories an upgrade removed are dropped.

        winget links most portable packages as hard links (uv, age), and
        some as symbolic links (ezwinports.make). A process in a
        non-interactive session -- an ssh login -- is refused the symbolic
        one: "The path cannot be traversed because it contains an untrusted
        mount point" (measured on Windows 11 ARM64 over ssh, 2026-12-20),
        while the hard-linked uv runs. The package's own directory, ahead
        of Links, is found first and needs no link at all.
    #>
    $links = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    if (-not (Test-Path -LiteralPath $links)) { return }
    $dirs = @(Get-ChildItem -LiteralPath $links -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LinkType -eq 'SymbolicLink' -and $_.Target } |
        ForEach-Object { Split-Path -Parent ([string]@($_.Target)[0]) } | Select-Object -Unique)
    if (-not $dirs.Count) { return }
    $flags = @('-Dir', ($dirs -join ';'), '-Before', $links,
        '-Prune', (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'))
    if ($DryRun) { $flags += '-DryRun' }
    $r = Invoke-Child -Script (Join-Path $PSScriptRoot 'update-path.ps1') -Arguments $flags
    if ($r.Code -ne 0) { Write-Warn "update-path could not put winget's package directories ahead of $links"; return }
    # This process only, so in a dry run too: its later steps run uv.
    $rest = @($env:PATH -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -notin $dirs })
    $env:PATH = ($dirs + $rest) -join ';'
}

function Invoke-FoldersStep {
    Write-Head 'folders - Windows known folders back from OneDrive'
    $script = Join-Path $PSScriptRoot 'windows-folders.ps1'
    $a = @()
    if ($DryRun) { $a += '-DryRun' }
    $r = Invoke-Child -Script $script -Arguments $a
    if ($r.Result) { Add-Result "folders: $($r.Result)" }
    else { Add-Result 'folders: failed (windows-folders.ps1 gave no result; see above)' }
}

function Invoke-JbBounded {
    <#
    .SYNOPSIS
        Run Exe with Arguments, stdin closed, stdout and stderr captured,
        and never wait past TimeoutSec: a program that does not finish is
        killed with its children. Returns TimedOut, Code and Text.
    .DESCRIPTION
        For a probe that must not stall setup. Run bare in an editor's
        terminal (VS Code's), a native program inherits the console as its
        stdin and its pipeline never ends if it waits on either; a closed
        stdin and a deadline make that a named result instead.
    #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 30
    )
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Close()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        $p.Kill($true)
        return [pscustomobject]@{ TimedOut = $true; Code = -999; Text = '' }
    }
    # A child the program left behind can hold the pipes open: take what
    # arrived and move on.
    $text = ''
    if ($o.Wait(5000)) { $text += $o.Result }
    if ($e.Wait(5000)) { $text += $e.Result }
    [pscustomobject]@{ TimedOut = $false; Code = $p.ExitCode; Text = $text }
}

function Test-JbGitHubKey {
    # Ask GitHub whether it accepts this key, unattended (BatchMode). ssh
    # signs only after the server has accepted the public key, so a signing
    # that the agent refused means GitHub knows it: the Windows agent does
    # that in an ssh session. Any other refusal is either "not registered" or
    # "a passphrase key the agent does not hold"; the two look the same from
    # here, so the message names both.
    param([string]$Key)
    if ($(if ($env:JRX_SSH_GITHUB_CHECK) { $env:JRX_SSH_GITHUB_CHECK } else { $env:JB_SSH_GITHUB_CHECK }) -eq '0') { return }
    if ($DryRun) { Write-Info "would test $Key against git@github.com"; return }
    $ssh = Get-JbWindowsOpenSsh -Name 'ssh.exe'
    if (-not $ssh) { Add-Result 'github:  not tested (no Windows OpenSSH client)'; return }
    $r = Invoke-JbBounded -Exe $ssh -TimeoutSec 30 -Arguments '-T', '-i', $Key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new', 'git@github.com'
    if ($r.TimedOut) {
        Write-Warn 'ssh to github.com did not answer in 30 s and was stopped; try it by hand: ssh -T git@github.com'
        Add-Result 'github:  not tested (ssh to github.com timed out)'
        return
    }
    $out = $r.Text
    $name = Split-Path $Key -Leaf
    if ($out -match 'Hi ([^!]+)! You.ve successfully authenticated') {
        Write-Info "GitHub accepts $Key (account $($Matches[1]))"
        Add-Result "github:  ok ($name authenticates as $($Matches[1]))"
    } elseif ($out -match 'agent refused operation') {
        Write-Warn "GitHub knows $Key, but the Windows agent refused to sign with it, as it can in an ssh session; to check it, at the machine itself: ssh -T git@github.com"
        Add-Result "github:  not tested ($name is on GitHub, but the agent refused to sign; check at the machine itself)"
    } elseif ($out -match 'Permission denied') {
        Write-Warn "GitHub did not accept $Key (not registered, or a passphrase key the agent does not hold); to register: gh ssh-key add $Key.pub --title '$name'"
        Add-Result "github:  NOT confirmed (not registered? gh ssh-key add $Key.pub --title '$name')"
    } else {
        Add-Result 'github:  not tested (github.com unreachable over ssh)'
    }
}

function Invoke-SshStep {
    Write-Head 'ssh - agent keys'
    $dir = Join-Path $HOME '.ssh'
    if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $name = Get-JbKeyName
    $key = Join-Path $dir $name

    # Any private key with a matching .pub counts: a machine that already
    # has an identity does not need another one. The box key wins when it is
    # among them, else the last one found.
    $found = $null
    if (Test-Path -LiteralPath $dir) {
        foreach ($pub in Get-ChildItem -LiteralPath $dir -Filter '*.pub' -File -ErrorAction SilentlyContinue) {
            $priv = $pub.FullName.Substring(0, $pub.FullName.Length - 4)
            if (Test-Path -LiteralPath $priv -PathType Leaf) { $found = $priv }
        }
    }
    if ($found) {
        if ((Test-Path -LiteralPath $key) -and (Test-Path -LiteralPath "$key.pub")) { $found = $key }
        Write-Info "existing key(s) found in $dir - not generating another"
        Add-Result 'ssh:     ok (existing key)'
        Test-JbGitHubKey -Key $found
        return
    }
    $keygen = Get-JbWindowsOpenSsh -Name 'ssh-keygen.exe'
    if (-not $keygen) {
        Write-Info "Windows' OpenSSH client not found - skipping key generation"
        Add-Result 'ssh:     skipped (no Windows OpenSSH client)'
        return
    }
    Write-Info "generating ed25519 key $key"
    $comment = "$($env:USERNAME)@$name"
    if ($DryRun) {
        Write-Info "would run: $keygen -t ed25519 -C $comment -f $key"
        Add-Result 'ssh:     ok (dry run)'
        return
    }
    if ($Yes) {
        Write-Warn '-Yes: creating the key with an EMPTY passphrase'
        & $keygen -q -t ed25519 -C $comment -f $key -N ''
    } else {
        Write-Info 'you will be prompted for a passphrase (empty = no passphrase)'
        & $keygen -t ed25519 -C $comment -f $key
    }
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath "$key.pub")) {
        Add-Result "ssh:     failed (ssh-keygen exit $LASTEXITCODE)"
        return
    }
    Write-Info 'public key - add it to GitHub:'
    Write-Info ''
    [Console]::Out.WriteLine((Get-Content -LiteralPath "$key.pub" -Raw).TrimEnd())
    Write-Info ''
    Write-Info "gh ssh-key add $key.pub --title '$name'"
    Add-Result "ssh:     ok (created $key)"
    Test-JbGitHubKey -Key $key
}

function Add-JbAgentKey {
    # Put the box key into Windows' ssh-agent service, as the user. The
    # service keeps it across reboots, so a later run finds it listed and
    # changes nothing. The service itself (Automatic, started) is
    # windows-sshd.ps1's -SshAgent, inside the sshd step's one elevated run.
    $add = Get-JbWindowsOpenSsh -Name 'ssh-add.exe'
    $keygen = Get-JbWindowsOpenSsh -Name 'ssh-keygen.exe'
    if (-not $add -or -not $keygen) {
        Write-Warn "Windows' OpenSSH client (System32\OpenSSH) not found"
        Add-Result 'agent:   skipped (no Windows OpenSSH client)'
        return
    }
    $name = Get-JbKeyName
    $key = Join-Path (Join-Path $HOME '.ssh') $name
    if (-not (Test-Path -LiteralPath $key) -or -not (Test-Path -LiteralPath "$key.pub")) {
        Write-Info "no box key at $key - the ssh step makes one"
        Add-Result "agent:   skipped (no key $key)"
        return
    }
    if ($DryRun) {
        Write-Info "would add $key to the Windows ssh-agent service ($add)"
        Add-Result 'agent:   ok (dry run)'
        return
    }
    # ssh-add -l: 0 lists keys, 1 the agent holds none, 2 no agent to ask.
    $listed = & $add -l 2>$null | Out-String
    if ($LASTEXITCODE -ge 2) {
        Write-Warn "the Windows ssh-agent service is not running - the sshd step's elevated run starts it"
        Add-Result 'agent:   skipped (ssh-agent service not running)'
        return
    }
    $fp = ((& $keygen -lf "$key.pub" 2>$null | Out-String).Trim() -split '\s+')[1]
    if ($fp -and $listed -match [regex]::Escape($fp)) {
        Write-Info "$name is already in the Windows agent"
        Add-Result "agent:   ok ($name already in the Windows agent)"
        return
    }
    # An empty passphrase opens an unprotected key and fails on any other.
    & $keygen -y -P '' -f $key *> $null
    if ($LASTEXITCODE -ne 0) {
        if ($Yes -or [Console]::IsInputRedirected) {
            Write-Warn "$name has a passphrase - add it once, from PowerShell: ssh-add '$key'"
            Add-Result "agent:   skipped (passphrase key: run ssh-add '$key')"
            return
        }
        Write-Info "$name has a passphrase: ssh-add asks for it once, and the agent keeps it"
    }
    & $add $key
    if ($LASTEXITCODE -eq 0) { Add-Result "agent:   ok ($name added to the Windows agent)" }
    else { Add-Result "agent:   failed (ssh-add '$key')" }
}

function Invoke-SshdStep {
    Write-Head 'sshd - Windows OpenSSH server, started at boot'
    $user = Get-JbGitHubUser
    if (-not $user) {
        Write-Warn 'no GitHub user: pass -GitHubUser NAME, or sign in to gh'
        Add-Result 'sshd:    skipped (no GitHub user)'
        Add-JbAgentKey
        return
    }
    # Both values reach a command line; checked against what they can
    # legitimately hold so neither can carry a quote into it.
    if ($user -notmatch '^[A-Za-z0-9-]+$') {
        Write-Warn "not a GitHub user name: $user"
        Add-Result 'sshd:    failed (bad -GitHubUser)'
        return
    }
    foreach ($a in $SshdAllow) {
        if ($a -notmatch '^[0-9A-Za-z.:/-]+$') {
            Write-Warn "not an address: $a"
            Add-Result 'sshd:    failed (bad -SshdAllow)'
            return
        }
    }
    $script = Join-Path $PSScriptRoot 'windows-sshd.ps1'
    $argList = @('-GitHubUser', $user, '-PwshVersion', $PwshVersion, '-SshAgent')
    if ($SshdAllow) { $argList += @('-RemoteAddress', ($SshdAllow -join ',')) }
    # As PowerShell source, one string for the dry run and both routes. A list
    # is an array literal: '1.2.3.4','::1' is two addresses to a [string[]]
    # parameter, '1.2.3.4,::1' is one that Windows refuses.
    $callArgs = ($argList | ForEach-Object {
            if ($_ -match '^-') { $_ } else { ($_ -split ',' | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ',' }
        }) -join ' '
    # How it elevates, first match wins (Get-JbAdminRoute, the order
    # setup-system.sh takes): this shell already is; the admin ssh channel to
    # this machine's own sshd -- every run after a box's first, no prompt
    # (#29); under -Yes, not at all; else one UAC prompt.
    # JRX_WIN_ADMIN_SSH=0 takes the channel off the ladder: the tests pin it,
    # so a test run on a box whose sshd is set up never really elevates.
    $sshExe = $(if ($env:JRX_WIN_ADMIN_SSH -ne '0') { Get-JbWindowsOpenSsh -Name 'ssh.exe' })
    $keyPath = Join-Path (Join-Path $HOME '.ssh') (Get-JbKeyName)
    $route = Get-JbAdminRoute -Ssh "$sshExe" -KeyPath $keyPath -AssumeYes:$Yes
    $uacHint = 'approve the UAC prompt on the Windows desktop to continue ' +
    '(no dialog? it waits as a flashing shield on the taskbar: click it)'

    if ($DryRun) {
        switch ($route.Route) {
            'elevated' { Write-Info 'would run windows-sshd.ps1 here, already elevated, no prompt:' }
            'ssh' { Write-Info "would run windows-sshd.ps1 over the admin ssh channel ($($route.Dest)), no UAC prompt:" }
            'skip' {
                Write-Info 'would skip it under -Yes: not elevated, and -Yes never raises a UAC prompt'
                Add-Result 'sshd:    skipped (not elevated; -Yes) (dry run)'
                Add-JbAgentKey
                return
            }
            default { Write-Info 'would raise a UAC prompt and run windows-sshd.ps1, elevated:' }
        }
        Write-Info "  windows-sshd.ps1 $callArgs"
        Add-Result 'sshd:    ok (dry run)'
        Add-JbAgentKey
        return
    }
    if ($route.Route -eq 'skip') {
        Write-Warn '-Yes never raises a UAC prompt, and this shell is not elevated'
        Add-Result 'sshd:    skipped (not elevated; run from an administrator PowerShell)'
        Add-JbAgentKey
        return
    }

    # The elevated body goes to a file beside a copy of the script. A
    # command string would cross three quoting rules (this script's,
    # Start-Process's argument list, and the new process's own). An elevated
    # process cannot be relied on to read a \\wsl.localhost path, so the copy
    # is local. A fresh, unpredictably named directory each run, not a fixed
    # one a process could be waiting to write into between the copy and the
    # elevated run. It narrows the window; it is not a boundary against a
    # hostile process of the same user, which could still race it.
    $leaf = 'jb-windows-sshd-' + [Guid]::NewGuid().ToString('N')
    $work = Join-Path ([IO.Path]::GetTempPath()) $leaf
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    Copy-Item -LiteralPath $script -Destination (Join-Path $work 'windows-sshd.ps1') -Force
    $log = Join-Path $work 'log.txt'
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue

    if ($route.Route -eq 'ssh') {
        Write-Info "running over the admin ssh channel ($($route.Dest)) - no UAC prompt"
        # The far end is this user on this machine, so the same TEMP: the
        # copy is named by its leaf, a GUID, never a spliced-in path. Its
        # output goes to the log FILE (Start-JbProcess says why not a pipe)
        # and is relayed from there while it runs.
        $remote = "& (Join-Path ([IO.Path]::GetTempPath()) '$leaf\windows-sshd.ps1') $callArgs"
        $opts = @('-n', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
            '-o', 'StrictHostKeyChecking=accept-new')
        if (Test-Path -LiteralPath $keyPath -PathType Leaf) { $opts += @('-i', $keyPath) }
        $p = Start-JbProcess -FilePath $sshExe -ArgumentList ($opts + @($route.Dest, $remote)) `
            -StdOut $log -StdErr "$log.err"
        $rc = Wait-JbLoggedProcess -Process $p -Log $log -OnLine { param($l) Write-Info $l }
        if ($rc -ne 0) {
            Get-Content -LiteralPath "$log.err" -ErrorAction SilentlyContinue |
                Where-Object { $_ -and $_ -notmatch '^\*\* ' } | ForEach-Object { Write-Warn $_ }
        }
    } else {
        # Windows PowerShell 5.1 runs the elevated body, whichever pwsh runs
        # this: windows-sshd.ps1 is written for 5.1, and its DISM cmdlets are
        # 5.1's own. Elevating this process's own exe elevated the Store
        # PowerShell when that was the one running, and DISM's COM classes
        # are not registered there ("Class not registered", #29). Each line
        # is appended as it comes, so the log can be relayed while it runs.
        $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        @"
`$log = Join-Path `$PSScriptRoot 'log.txt'
try {
    & (Join-Path `$PSScriptRoot 'windows-sshd.ps1') $callArgs *>&1 | ForEach-Object {
        Add-Content -LiteralPath `$log -Value ((`$_ | Out-String).TrimEnd()) -Encoding UTF8
    }
    exit 0
} catch {
    Add-Content -LiteralPath `$log -Value ((`$_ | Out-String).TrimEnd()) -Encoding UTF8
    exit 1
}
"@ | Set-Content -LiteralPath (Join-Path $work 'run.ps1') -Encoding utf8
        # A declined UAC prompt is a NON-terminating error: without Stop the
        # launcher runs on to `exit $null.ExitCode`, which is exit 0 - success.
        @'
$ErrorActionPreference = 'Stop'
$run = Join-Path $PSScriptRoot 'run.ps1'
$ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$p = Start-Process $ps51 -Verb RunAs -PassThru -WindowStyle Hidden `
    -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$run`""
$p.WaitForExit()
exit $p.ExitCode
'@ | Set-Content -LiteralPath (Join-Path $work 'launch.ps1') -Encoding utf8

        $entry = $(if ($route.Route -eq 'elevated') { 'run.ps1' } else { 'launch.ps1' })
        if ($route.Route -eq 'elevated') { Write-Info 'already elevated - running it here, no UAC prompt' }
        else { Write-Info $uacHint }
        $p = Start-Process $ps51 -PassThru -NoNewWindow -ArgumentList '-NoProfile',
        '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $work $entry)`""
        $rc = Wait-JbLoggedProcess -Process $p -Log $log -OnLine { param($l) Write-Info $l }
    }

    $logged = Test-Path -LiteralPath $log
    if ($rc -eq 0) {
        $how = $(if ($route.Route -eq 'ssh') { ', over ssh' } else { '' })
        Add-Result "sshd:    ok (keys from github.com/$user.keys$how)"
    } elseif (-not $logged -and $route.Route -eq 'elevated') {
        Write-Warn "run.ps1 did not start (exit $rc)"
        Add-Result 'sshd:    failed (see above)'
    } elseif (-not $logged -and $route.Route -eq 'uac') {
        Write-Warn 'the elevated run did not start - was the UAC prompt declined?'
        Add-Result 'sshd:    failed (not elevated)'
    } elseif ($logged -and (Get-Content -LiteralPath $log -Raw) -match 'reboot pending:') {
        Add-Result 'sshd:    failed (Windows reboot pending: reboot, then re-run setup-system -Steps sshd)'
    } else {
        Add-Result 'sshd:    failed (see the log above)'
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    # Whatever became of the server: the agent service may already be
    # running from an earlier run, and the key belongs in it either way.
    Add-JbAgentKey
}

function Get-JbGitConfig {
    param([string]$Key)
    $v = & git config --global --get $Key 2>$null
    if ($LASTEXITCODE -eq 0 -and $v) { "$v".Trim() }
}

function Write-JbGitConfig {
    param([string]$Key, [string]$Value)
    Write-Info "git config --global $Key $Value"
    if (-not $DryRun) { & git config --global $Key $Value }
}

function Request-JbGitIdentity {
    # An unset identity is filled rather than left for later: tools that
    # decide what a machine is FOR from `git config --global user.email`
    # see nothing and quietly do nothing, and a first commit goes out under
    # a guessed user@host. Order: already set (left alone), the environment
    # (git's own GIT_AUTHOR_* names), a prompt (a terminal, no -Yes), else a
    # warning naming the command. Never a guess. Returns $true when it set.
    param([string]$Key, [string]$FromEnv, [string]$Label)
    if (Get-JbGitConfig -Key $Key) { return $false }
    $value = $FromEnv
    if (-not $value) {
        if ($Yes -or [Console]::IsInputRedirected) {
            Write-Warn "$Key is not set - run: git config --global $Key `"$Label`""
            return $false
        }
        if ($DryRun) { Write-Info "would ask for $Label (git $Key is not set)"; return $false }
        $value = Read-Host "    git $Key is not set - $Label (empty to skip)"
        if (-not $value) { Write-Warn "$Key left unset"; return $false }
    }
    Write-JbGitConfig -Key $Key -Value $value
    $true
}

function Invoke-GitStep {
    Write-Head 'git - global defaults'
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Write-Info 'git not installed - skipping'
        Add-Result 'git:     skipped (no git)'
        return
    }
    $pairs = [ordered]@{}
    foreach ($k in $GitDefaults.Keys) { $pairs[$k] = $GitDefaults[$k] }
    # No core.editor guess. setup-system.sh falls back to `vi`, which is
    # wrong here: Git for Windows ships its own default and a hard-coded
    # `vi` can shadow a better one. Set only what the user has named.
    $editor = if ($env:VISUAL) { $env:VISUAL } else { $env:EDITOR }
    if ($editor) { $pairs['core.editor'] = $editor }
    foreach ($k in $script:MachineGit.Keys) { $pairs[$k] = $script:MachineGit[$k] }

    $set = 0
    foreach ($k in $pairs.Keys) {
        if (Get-JbGitConfig -Key $k) { continue }
        Write-JbGitConfig -Key $k -Value $pairs[$k]
        $set++
    }
    $who = 0
    if (Request-JbGitIdentity -Key user.name -FromEnv $env:GIT_AUTHOR_NAME -Label 'your name') { $who++ }
    if (Request-JbGitIdentity -Key user.email -FromEnv $env:GIT_AUTHOR_EMAIL -Label 'your email') { $who++ }

    # Windows' own ssh.exe: the client that talks to the Windows ssh-agent
    # service the sshd step puts the box key in, so Git for Windows, pwsh
    # and VS Code share one agent. Git for Windows' bundled MSYS ssh reaches
    # no agent. Only where the GLOBAL value is unset: --global is read, never
    # the effective value, because the Git for Windows installer may set it
    # in the system gitconfig and that must not stop the user's own.
    $note = ''
    $current = Get-JbGitConfig -Key core.sshCommand
    $ssh = Get-JbWindowsOpenSsh -Name 'ssh.exe'
    if ($current) { $note = "core.sshCommand kept: $current"; Write-Info $note }
    elseif (-not $ssh) { $note = "core.sshCommand not set: no Windows ssh.exe" }
    else {
        # Forward slashes: git hands core.sshCommand to a shell, which eats
        # backslashes.
        $value = $ssh -replace '\\', '/'
        if ($value -match '\s') { $value = "'$value'" }
        Write-JbGitConfig -Key core.sshCommand -Value $value
        $note = "core.sshCommand set: $value"
    }
    Add-Result "git:     ok ($set default(s) set, $who identity value(s) set; $note)"
}

function Get-JbRegistryPathEntry {
    # Every directory on the Machine and User Path, as the registry holds
    # them now (a process only sees the Path it started with).
    foreach ($scope in 'Machine', 'User') {
        $v = [Environment]::GetEnvironmentVariable('Path', $scope)
        if ($v) { $v -split ';' | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') } }
    }
}

function Add-JbNewPathEntry {
    # Directories a step put on the Machine or User Path since Before was
    # taken (git, gh, cmake, age, ... are installed machine-wide by winget).
    # They go on this process's PATH and, through the reload marker, on the
    # calling session's, so the tools work without a new window.
    param([string[]]$Before)
    $have = @($env:PATH -split ';' | ForEach-Object { $_.TrimEnd('\') })
    foreach ($d in @(Get-JbRegistryPathEntry | Select-Object -Unique)) {
        if ($d -in $Before -or $d -in $have) { continue }
        $env:PATH = "$env:PATH;$d"
        if ($(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER })) { Add-Content -LiteralPath $(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER }) -Value "path $d" }
    }
}

function Add-JbWingetLinkDir {
    # winget links a portable package into its Links directory and adds it
    # to the USER path, which this process (and the session that ran it)
    # predates. Put it on this process's PATH, and tell the calling session
    # through the reload marker just-runit set, so `uv` and `claude` work in
    # it without a new window.
    $links = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    if ($env:PATH -notlike "*$links*") { $env:PATH = "$links;$env:PATH" }
    if ($(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER })) {
        Add-Content -LiteralPath $(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER }) -Value "path $links"
    }
}

function Invoke-ToolsStep {
    Write-Head 'tools - dev bootstrap'
    $winget = Get-JbWinget
    if (-not $winget -and -not $DryRun -and -not (Get-Command uv -ErrorAction SilentlyContinue)) {
        Write-Info 'winget is missing: installing App Installer'
        $winget = Install-JbWinget
    }
    if (Get-Command uv -ErrorAction SilentlyContinue) {
        Write-Info "uv already installed ($((& uv --version) -join ' '))"
    } elseif (-not $winget) {
        Write-Warn 'uv is missing and winget is not available'
        Add-Result 'tools:   failed (no uv, no winget)'
        return
    } else {
        $line = "$winget install --id astral-sh.uv $((Get-JbWingetFlag) -join ' ')"
        if ($DryRun) { Write-Info "would run: $line" }
        else {
            Write-Info 'installing uv'
            Invoke-JbWinget -Winget $winget -Arguments (@('install', '--id', 'astral-sh.uv') + @(Get-JbWingetFlag))
            # winget links a portable package into its Links directory and
            # adds it to the USER path, which this process predates.
            Add-JbWingetLinkDir
            if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
                Write-Warn 'winget did not install uv'
                Add-Result 'tools:   failed (uv not installed)'
                return
            }
        }
    }
    if ((Test-Path -LiteralPath '.pre-commit-config.yaml') -and (Test-Path -LiteralPath '.git')) {
        Write-Info "installing pre-commit hooks in $((Get-Location).Path)"
        if ($DryRun) { Write-Info 'would run: uv tool run pre-commit install' }
        elseif (Get-Command pre-commit -ErrorAction SilentlyContinue) { & pre-commit install }
        elseif (Get-Command uv -ErrorAction SilentlyContinue) { & uv tool run pre-commit install }
        else { Write-Warn 'neither pre-commit nor uv available - hooks not installed' }
    }
    Add-Result 'tools:   ok'
}

function Invoke-PwshStep {
    Write-Head 'pwsh - PowerShell and PSScriptAnalyzer'
    Write-Info "pwsh already installed (PowerShell $($PSVersionTable.PSVersion))"
    if (Get-Module -ListAvailable PSScriptAnalyzer) {
        Write-Info 'PSScriptAnalyzer already installed'
        Add-Result 'pwsh:    ok'
        return
    }
    if ($DryRun) {
        Write-Info 'would run: Install-Module PSScriptAnalyzer -Scope CurrentUser -Force'
        Add-Result 'pwsh:    ok (dry run)'
        return
    }
    try {
        Install-Module PSScriptAnalyzer -Scope CurrentUser -Force -AcceptLicense
        Add-Result 'pwsh:    ok (installed PSScriptAnalyzer)'
    } catch {
        Write-Warn "PSScriptAnalyzer was not installed: $($_.Exception.Message)"
        Add-Result 'pwsh:    failed (PSScriptAnalyzer)'
    }
}

function Invoke-ClaudeStep {
    Write-Head 'claude - Claude Code'
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        Write-Info 'claude already installed'
        Add-Result 'claude:  ok (already installed)'
        return
    }
    $winget = Get-JbWinget
    $id = 'Anthropic.ClaudeCode'
    # winget first, the same shape as uv: it resolves the machine's native
    # build by itself (win32-arm64 on an ARM64 box) and links the portable
    # exe into its Links directory. A WinGet install does not update itself:
    # `winget upgrade Anthropic.ClaudeCode`.
    if ($winget) {
        Write-Info 'installing Claude Code'
        if ($DryRun) {
            Write-Info "would run: $winget install --id $id $((Get-JbWingetFlag) -join ' ')"
            Add-Result 'claude:  ok (dry run)'
            return
        }
        Invoke-JbWinget -Winget $winget -Arguments (@('install', '--id', $id) + @(Get-JbWingetFlag))
        if (Test-JbWingetInstalled -Winget $winget -Id $id) {
            Add-JbWingetLinkDir
            Write-Info "run 'claude' to sign in"
            Add-Result 'claude:  ok (installed)'
            return
        }
        Write-Warn "winget did not install $id; falling back to install.ps1"
    }
    if ($DryRun) {
        Write-Info 'would run: irm https://claude.ai/install.ps1 | iex, with PROCESSOR_ARCHITECTURE set to the machine arch'
        Add-Result 'claude:  ok (dry run)'
        return
    }
    try {
        # Downloaded to a file and run, not piped into Invoke-Expression: the
        # file can be read if the install misbehaves, and no string the
        # network returned is ever evaluated in this session.
        $installer = Join-Path ([IO.Path]::GetTempPath()) "claude-install-$PID.ps1"
        try {
            Invoke-WebRequest 'https://claude.ai/install.ps1' -OutFile $installer
            # install.ps1 picks its build from $env:PROCESSOR_ARCHITECTURE
            # alone, and an x64 pwsh emulated on ARM64 reports AMD64 there.
            # The child sets it to the MACHINE's value (Get-MachineArch reads
            # a registry value emulation does not virtualise) for itself only.
            $lib = (Join-Path $PSScriptRoot 'windows-sshd.ps1').Replace("'", "''")
            $file = $installer.Replace("'", "''")
            $child = ". '$lib'; `$env:PROCESSOR_ARCHITECTURE = @{ arm64 = 'ARM64'; x64 = 'AMD64' }[(Get-MachineArch)]; `$global:LASTEXITCODE = 0; & '$file'; exit `$global:LASTEXITCODE"
            & (Get-PwshExe) -NoProfile -ExecutionPolicy Bypass -Command $child
            if ($LASTEXITCODE -ne 0) { throw "install.ps1 exited $LASTEXITCODE" }
        } finally {
            Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
        }
        Write-Info "run 'claude' to sign in"
        Add-Result 'claude:  ok (installed)'
    } catch {
        Write-Warn "the Claude Code installer failed: $($_.Exception.Message)"
        Add-Result 'claude:  failed'
    }
}

# --- main --------------------------------------------------------------------

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    [Console]::Error.WriteLine(
        'setup-system.ps1 is for native Windows. On Linux, macOS and WSL use setup-system.sh (jrx setup-system).')
    exit 2
}

if ($Init) {
    $text = (Get-JbMachineInit) -join "`n"
    if ($MachineFile) {
        # UTF-8 without a BOM on 5.1 too: Set-Content -Encoding UTF8 writes one.
        [IO.File]::WriteAllText($MachineFile, $text + "`n", (New-Object Text.UTF8Encoding $false))
        [Console]::Error.WriteLine("wrote $MachineFile")
    } else {
        [Console]::Out.WriteLine($text)
    }
    exit 0
}

# Which machine file, if any: the one named, else the per-user default.
$configHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
$machineDefault = Join-Path (Join-Path $configHome 'just-runit') 'setup.toml'
$machine = $null
if ($MachineFile) {
    if ($MachineFile -match '^[a-z][a-z0-9+.-]*://') {
        [Console]::Error.WriteLine(
            "setup-system: a machine file by URL is not read on native Windows yet; download it and name the file")
        exit 2
    }
    if (-not (Test-Path -LiteralPath $MachineFile -PathType Leaf)) {
        [Console]::Error.WriteLine("setup-system: no machine file $MachineFile")
        exit 2
    }
    $script:MachinePath = $MachineFile
} elseif (Test-Path -LiteralPath $machineDefault -PathType Leaf) {
    $script:MachinePath = $machineDefault
}
if ($script:MachinePath) {
    try {
        $machine = Read-JbMachineFile -Path $script:MachinePath
    } catch {
        [Console]::Error.WriteLine("setup-system: $($_.Exception.Message)")
        exit 2
    }
    $script:MachineGit = $machine.Git
    $script:MachineHasGroups = $machine.HasGroups
    # A parameter beats the file.
    if (-not $PSBoundParameters.ContainsKey('KeyName') -and $machine.Values['key_name']) {
        $KeyName = $machine.Values['key_name']
    }
    if (-not $PSBoundParameters.ContainsKey('GitHubUser') -and $machine.Values['github_user']) {
        $GitHubUser = $machine.Values['github_user']
    }
    if (-not $PSBoundParameters.ContainsKey('SshdAllow') -and $machine.Values['sshd_allow']) {
        $SshdAllow = @($machine.Values['sshd_allow'])
    }
}

# -SshdAllow takes a comma-separated list, as setup-system.sh's --sshd-allow
# does; -File hands "a,b" over as ONE string, so split it here.
$SshdAllow = @($SshdAllow | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

# The file's steps and skip, unless a parameter named them. A step it names
# that means nothing here (shell, certs, gh) is noted and dropped: one file
# serves every OS. Named with -Steps, the same step is still an error.
$notes = @()
function Get-JbMachineStep {
    param([string[]]$List, [string]$From)
    foreach ($s in $List) {
        if ($StepsNotHere.ContainsKey($s)) {
            $script:notes += "${From}: $s skipped here ($($StepsNotHere[$s]))"
            continue
        }
        $s
    }
}
$selected = if ($Steps) { @($Steps | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) }
elseif ($machine -and $null -ne $machine.Steps) { @(Get-JbMachineStep -List $machine.Steps -From 'steps') }
else { $StepsAll }
$skipped = if ($Skip) { @($Skip | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) }
elseif ($machine -and $null -ne $machine.Skip) { @(Get-JbMachineStep -List $machine.Skip -From 'skip') }
else { @() }

# Validate before doing anything: a typo should not leave a machine half
# configured.
foreach ($s in @($selected) + $skipped) {
    if ($StepsNotHere.ContainsKey($s)) {
        [Console]::Error.WriteLine("setup-system: step '$s' does not exist on native Windows ($($StepsNotHere[$s]))")
        exit 2
    }
    if ($s -notin $StepsAll) {
        [Console]::Error.WriteLine("setup-system: unknown step '$s' (steps: $($StepsAll -join ' '))")
        exit 2
    }
}

[Console]::Out.WriteLine('just-runit setup-system (native Windows)')
if ($DryRun) { [Console]::Out.WriteLine('dry run - nothing will be changed') }
if ($script:MachinePath) {
    [Console]::Out.WriteLine("machine file: $script:MachinePath")
    Write-Info "steps: $(@($selected) -join ',')"
    if ($skipped) { Write-Info "skip:  $(@($skipped) -join ',')" }
    if ($KeyName) { Write-Info "ssh key name: $KeyName" }
    if ($GitHubUser) { Write-Info "sshd github user: $GitHubUser" }
    if ($SshdAllow) { Write-Info "sshd allow: $($SshdAllow -join ',')" }
    foreach ($k in $script:MachineGit.Keys) { Write-Info "git $k = $($script:MachineGit[$k])" }
    if ($script:MachineHasGroups) { Write-Info 'package groups: installed by the deps step' }
    foreach ($n in $notes) { Write-Info $n }
}

$pathBefore = @(Get-JbRegistryPathEntry)
foreach ($s in $StepsAll) {
    if ($s -notin $selected -or $s -in $skipped) { continue }
    try {
        & ("Invoke-" + [char]::ToUpperInvariant($s[0]) + $s.Substring(1) + "Step")
    } catch {
        Write-Warn "$s stopped: $($_.Exception.Message)"
        Add-Result ("{0}failed ({1})" -f "$s`:".PadRight(9), $_.Exception.Message)
    }
}

if (-not $DryRun) { Add-JbNewPathEntry -Before $pathBefore }

[Console]::Out.WriteLine("`nsummary")
foreach ($r in $script:Results) { [Console]::Out.WriteLine("    $r") }
if ($script:Results | Where-Object { $_ -match '^\S+:\s+failed' }) { exit 1 }
exit 0
