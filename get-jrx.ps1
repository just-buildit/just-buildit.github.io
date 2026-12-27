<#
.SYNOPSIS
    Install jrx (just-runit) on native Windows from PowerShell. No bash, no
    Git for Windows, no MSYS2.

.DESCRIPTION
    The PowerShell front door:

        irm https://just-buildit.github.io/get-jrx.ps1 | iex
        jrx setup-system

    This script:

      1. Makes sure PowerShell 7 is here, installing Microsoft.PowerShell
         with winget when it is not. The scripts jrx runs need it, and this
         script itself runs in Windows PowerShell 5.1 on a bare machine, so
         it cannot assume it.
      2. Downloads just-runit.ps1 -- the native jrx -- from the same mirror
         the scripts come from, to %LOCALAPPDATA%\just-runit\.
      3. Writes jrx and just-runit FUNCTIONS into a marked block of the
         PowerShell profile, and defines them in this session too. Each is
         one line: it calls just-runit.ps1 with the arguments it was given.

    Re-running is how you update: just-runit.ps1 is downloaded again and the
    profile block is rewritten in place, never duplicated.

    Safe to `iex`: nothing here calls `exit`, its helper functions are
    removed again when it finishes, and a failure is one thrown error that
    names what to do -- your session stays open either way.

    What is NOT installed, deliberately: bash, Git for Windows, and uv. An
    earlier version of this script found Git for Windows' bash (installing
    it when absent), ran get-jrx.sh in it and forwarded every jrx call into
    it through environment variables to survive MSYS's argument mangling.
    All of that is gone: just-runit.ps1 runs PowerShell scripts directly.
    A bash script or a function call has no meaning without bash and is
    refused with a pointer to WSL. `jrx setup-system` installs git and uv.

    The profile. $PROFILE.CurrentUserAllHosts differs between Windows
    PowerShell 5.1 (Documents\WindowsPowerShell\profile.ps1) and PowerShell
    7 (Documents\PowerShell\profile.ps1), so the block is written to BOTH:
    a machine that only has 5.1 today gets pwsh 7 from this script, and
    jrx should work there the moment it is installed. Documents is always
    the LOCAL one, %USERPROFILE%\Documents, never a folder OneDrive
    redirects it to: OneDrive is unreliable, and a profile there can be an
    online-only placeholder nothing can read (#202). While Documents is
    still redirected, PowerShell reads its profile from there instead, so
    a warning names `jrx setup-system -Steps folders`, which moves it back
    (#204). JRX_PS_PROFILE names the file to use instead (tests, or a
    custom profile).

    A profile that cannot be read is never written: its content may exist
    nowhere else. The usual case is a OneDrive online-only file under a
    Documents folder OneDrive still redirects after it was uninstalled --
    reading it needs OneDrive, and it is not running (#202). Each such
    profile is named on one line with the fix; the other profile, the
    runner and this session's jrx are still set up, and the run then ends
    in one thrown error naming every profile it skipped.

    Upgrading from the old bash-backed runner. The marked block is replaced
    in place, so a profile that has the old block gets the new one. The old
    launcher in ~/.local/bin and the Git for Windows it ran in are left
    alone: Git Bash users still use them.

    Environment:
      JRX_PS_PROFILE   the profile file(s) to write, separated like PATH
                      (default: both editions')
      JRX_JBS_BASE     where just-runit.ps1 comes from: an http(s) URL, a
                      file:// URL or a directory (tests)
                      (default https://just-buildit.github.io/jbs)
      JRX_VERSION      install this release, like 1.2.3 (default: the latest)
      JRX_SHA256       install only the just-runit.ps1 with this SHA-256;
                      anything else is refused and what is installed stays
      JRX_RUNNER_DIR   where just-runit.ps1 is installed
                      (default %LOCALAPPDATA%\just-runit)
      JRX_WINGET       use this winget; empty means "no winget" (tests)

.EXAMPLE
    irm https://just-buildit.github.io/get-jrx.ps1 | iex

    Install, then `jrx setup-system` sets up the rest of the machine.

.NOTES
    Windows PowerShell 5.1 runs a profile only when the execution policy
    allows scripts, and on a fresh Windows client it does not (Restricted).
    The script says so, with the one command that fixes it; it does not
    change a security setting on its own. pwsh 7's default (RemoteSigned)
    already allows it.
#>

# Every name below is removed again when the script finishes (see the end
# of the file), because `irm | iex` defines them in the caller's session.
# The old markers are how a re-run finds the block a release up to 0.25
# wrote; it is replaced by one between the new ones.
$JbBlockBegin = '# >>> just-runit get-jrx.ps1 >>>'
$JbBlockEnd = '# <<< just-runit get-jrx.ps1 <<<'
$JbOldBlockBegin = '# >>> just-bashit get-jb.ps1 >>>'
$JbOldBlockEnd = '# <<< just-bashit get-jb.ps1 <<<'
$JbDefaultBase = 'https://just-buildit.github.io/jbs'

function Get-JbWingetFlag {
    <#
    .SYNOPSIS
        The flags every winget install carries: no prompt for an agreement
        or a source, so a run never stops to ask.
    .DESCRIPTION
        The same set as pkg.sh's _WINGET_INSTALL_FLAGS; a test
        holds the two equal, since this file is fetched on its own and
        cannot source that one.
    #>
    @('--exact', '--source', 'winget', '--silent', '--accept-package-agreements',
        '--accept-source-agreements', '--disable-interactivity')
}

function Test-JbWindows {
    <#
    .SYNOPSIS
        True on Windows, in 5.1 (which has no $IsWindows) and in 7.
    #>
    [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
}
function Find-JbWinget {
    <#
    .SYNOPSIS
        The winget to run, or nothing. JRX_WINGET overrides; set and empty
        means there is none.
    #>
    if ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET)) { return $(if (Test-Path Env:JRX_WINGET) { $env:JRX_WINGET } else { $env:JB_WINGET }) } # jb-compat
    $w = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($w) { $w.Source }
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

function Install-JbWingetPackage {
    <#
    .SYNOPSIS
        winget install one id with the shared flags. The caller decides
        success by probing for what it needed, not by winget's exit code,
        which is an HRESULT with no stable meaning for "already present".
    #>
    param([Parameter(Mandatory)][string]$Winget, [Parameter(Mandatory)][string]$Id)
    $flags = @(Get-JbWingetFlag)
    Write-Information "  ->  winget install --id $Id"
    & $Winget install --id $Id @flags
}

function Find-JbPwsh {
    <#
    .SYNOPSIS
        A PowerShell 7 executable, or nothing.
    .DESCRIPTION
        PATH first, then where the MSI and winget put it: a pwsh installed
        a moment ago is not on this session's PATH yet (the machine PATH
        was read at startup), which is the usual reason a fresh install
        looks "missing". just-runit.ps1 has the same lookup; this file is
        fetched on its own and cannot share it.
    #>
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($base in $env:ProgramFiles, $env:ProgramW6432) {
        if (-not $base) { continue }
        $p = Join-Path (Join-Path (Join-Path $base 'PowerShell') '7') 'pwsh.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
}

function Get-JbRunnerPath {
    <#
    .SYNOPSIS
        Where just-runit.ps1 is installed. -Old: where releases up to 0.25
        put it, or nothing when JRX_RUNNER_DIR names the place.
    #>
    param([switch]$Old)
    $dir = $(if ($env:JRX_RUNNER_DIR) { $env:JRX_RUNNER_DIR } else { $env:JB_RUNNER_DIR })
    if ($Old -and $dir) { return }
    if (-not $dir) {
        $base = $env:LOCALAPPDATA
        if (-not $base) { $base = Join-Path $HOME '.local/share' }
        $dir = Join-Path $base $(if ($Old) { 'just-bashit' } else { 'just-runit' })
    }
    Join-Path $dir 'just-runit.ps1'
}

function Clear-JbOldRunner {
    <#
    .SYNOPSIS
        Remove the runner a release up to 0.25 installed, the bash driver
        (jbx-ps.sh) of releases before that, and their directory when
        nothing else is in it.
    .DESCRIPTION
        Called once the new runner has answered. Kept while any profile in
        Path still calls it, or cannot be read to tell: that profile's jrx
        would stop working. A window opened before keeps its old function,
        so the line says to open a new one.
    #>
    param([Parameter(Mandatory)][string[]]$Path)
    $runner = Get-JbRunnerPath -Old
    if (-not $runner) { return }
    $dir = Split-Path -Parent $runner
    foreach ($old in $runner, (Join-Path $dir 'jbx-ps.sh')) {
        if (-not (Test-Path -LiteralPath $old)) { continue }
        $user = $null
        foreach ($p in $Path) {
            if (-not (Test-Path -LiteralPath $p)) { continue }
            try { $text = (Read-JbProfile -Path $p).Text } catch { $text = $old }
            if ($text.IndexOf($old, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $user = $p; break }
        }
        if ($user) { Write-Warning "kept $old -- $user still calls it"; continue }
        try {
            Remove-Item -LiteralPath $old -Force
            Write-Information "  ok  removed the old $old; windows already open need reopening"
        } catch {
            Write-Warning "could not remove the old ${old}: $($_.Exception.Message)"
        }
    }
    try {
        if ((Test-Path -LiteralPath $dir) -and -not @(Get-ChildItem -LiteralPath $dir -Force).Count) {
            Remove-Item -LiteralPath $dir -Force
        }
    } catch {
        Write-Warning "could not remove the old ${dir}: $($_.Exception.Message)"
    }
}

function Invoke-JbDownload {
    <#
    .SYNOPSIS
        Fetch Url to Path through a temp file, so a failed fetch never
        replaces a runner that works.
    .DESCRIPTION
        An http(s) URL is downloaded; a file:// URL or a directory path is
        copied, which is how a test serves the mirror with no network.
        With Sha256 or Version, a just-runit.ps1 that has another one is
        not moved into place.
    #>
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Path, [string]$Sha256, [string]$Version)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.new"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    try {
        if ($Url -match '^https?://') {
            # Windows PowerShell 5.1 still defaults to protocols GitHub
            # Pages refuses; TLS 1.2 by hand.
            [Net.ServicePointManager]::SecurityProtocol =
                [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            # Our own pages never redirect, so one there is refused.
            $redir = @{}
            if ($Url.StartsWith('https://just-buildit.github.io/')) { $redir = @{ MaximumRedirection = 0 } }
            Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing @redir
        } else {
            Copy-Item -LiteralPath ($Url -replace '^file:///', '') -Destination $tmp
        }
        if ($Sha256) {
            # .NET's, not Get-FileHash: 5.1 started from pwsh 7 can fail to
            # load the module that has it (see Get-ExecutionPolicy below).
            $sha = [Security.Cryptography.SHA256]::Create()
            $got = [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($tmp))) -replace '-', ''
            if ($got -ne $Sha256) { throw "it is not the file JRX_SHA256 names: got $($got.ToLowerInvariant())" }
        }
        if ($Version) {
            $has = [regex]::Match([IO.File]::ReadAllText($tmp), "(?m)^\`$script:RunitVersion = '([^']*)'").Groups[1].Value
            if ($has -ne $Version) { throw "it is v$has, not v$Version" }
        }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Install-JbRunner {
    <#
    .SYNOPSIS
        Download just-runit.ps1 to Path; return Path.
    .DESCRIPTION
        Unblocked after the download: a file that carries a Mark of the Web
        is refused by the RemoteSigned policy pwsh 7 defaults to, and the
        profile function would then fail on every call with a security
        error that names no cause.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $base = $(if ($env:JRX_JBS_BASE) { $env:JRX_JBS_BASE } else { $env:JB_JBS_BASE })
    if (-not $base) { $base = $JbDefaultBase }
    # Each release keeps a folder of its own; without a version, the latest.
    $version = "$($env:JRX_VERSION)" -replace '^v', ''
    if ($version -and $version -notmatch '^\d+\.\d+\.\d+$') {
        throw "get-jrx.ps1: JRX_VERSION=$version is not a version like 1.2.3; just-runit.ps1 was not installed"
    }
    # Set but empty is a hash that got lost, not nobody asking for one.
    # (Before PowerShell 7.5 an empty variable is an unset one.)
    if ($null -ne $env:JRX_SHA256 -and $env:JRX_SHA256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw 'get-jrx.ps1: JRX_SHA256 is not a SHA-256 (64 hex digits); just-runit.ps1 was not installed'
    }
    $url = $base.TrimEnd('/', '\') + $(if ($version) { "/v$version" }) + '/just-runit.ps1'
    try {
        Invoke-JbDownload -Url $url -Path $Path -Sha256 $env:JRX_SHA256 -Version $version
    } catch {
        throw "get-jrx.ps1: could not download $url ($($_.Exception.Message))"
    }
    Unblock-File -LiteralPath $Path -ErrorAction SilentlyContinue
    $Path
}

function Get-JbProfileBlock {
    <#
    .SYNOPSIS
        The lines between the markers: jrx and just-runit as functions that
        call just-runit.ps1.
    .DESCRIPTION
        One line each, forwarding pipeline input when there is any, `global:` so the same text defines them in this
        session (from inside a function) and in a profile. The function
        takes no param block on purpose: `$args` then carries every
        argument exactly as typed, so `jrx setup-system -DryRun` reaches
        the script with -DryRun still a plain string, not bound to
        anything here, and an unquoted `-Steps ssh,git` arrives as an
        array that just-runit.ps1 joins with a comma.

        The runner sets $LASTEXITCODE to the script's status and never
        calls `exit`, so calling it from a function leaves the session
        alone and the status readable afterwards.
    .EXAMPLE
        Get-JbProfileBlock -Runner 'C:\Users\me\AppData\Local\just-runit\just-runit.ps1'
    #>
    param([Parameter(Mandatory)][string]$Runner)
    $r = $Runner -replace "'", "''"
    $lines = @(
        '# jrx runs PowerShell scripts through just-runit.ps1; no bash is involved.'
        '# Written by get-jrx.ps1 (https://just-buildit.github.io/get-jrx.ps1);'
        '# re-run it to refresh this block, or delete the block to remove jrx.'
    )
    foreach ($name in 'jrx', 'jbx', 'just-runit') {
        # Pipeline input reaches the runner only when there is some: a bare
        # `$input | & ...` would also close the script's stdin, and a script
        # that prompts (just-runit secret set) would read an empty one.
        $lines += "function global:$name { if (`$MyInvocation.ExpectingInput) { `$input | & '$r' @args } else { & '$r' @args } }"
    }
    , $lines
}

function Get-JbProfilePath {
    <#
    .SYNOPSIS
        The profile files the jrx block goes in.
    .DESCRIPTION
        JRX_PS_PROFILE, when set, names the only ones: one path, or several
        separated like PATH (`;` on Windows, `:` elsewhere). On Windows,
        otherwise, the CurrentUserAllHosts profile of both editions -- 5.1
        and 7 read different files -- under the LOCAL Documents,
        %USERPROFILE%\Documents, whatever Windows resolves Documents to:
        nothing is ever written under OneDrive (#202). Elsewhere (pwsh on
        Linux or macOS), this host's own.

        -Documents names the Documents folder instead, and then only it
        decides: both editions' profiles under it, whatever JRX_PS_PROFILE
        says. windows-folders.ps1 asks this way about a Documents folder
        Windows may not resolve yet -- the local one it moves Documents
        back to, or the OneDrive one it cannot move (#204) -- so the
        edition-relative names are declared here and nowhere else.
    .EXAMPLE
        Get-JbProfilePath -Documents 'C:\Users\me\Documents'
    #>
    param([string]$Documents)
    if (-not $Documents) {
        if ($(if ($env:JRX_PS_PROFILE) { $env:JRX_PS_PROFILE } else { $env:JB_PS_PROFILE })) {
            return @($(if ($env:JRX_PS_PROFILE) { $env:JRX_PS_PROFILE } else { $env:JB_PS_PROFILE }) -split [regex]::Escape([IO.Path]::PathSeparator) |
                Where-Object { $_ })
        }
        if (-not (Test-JbWindows)) { return $PROFILE.CurrentUserAllHosts }
        $Documents = Join-Path $env:USERPROFILE 'Documents'
    }
    foreach ($edition in 'WindowsPowerShell', 'PowerShell') {
        Join-Path (Join-Path $Documents $edition) 'profile.ps1'
    }
}

function Merge-JbProfileBlock {
    <#
    .SYNOPSIS
        Replace the marked block in a profile's lines with Body; keep every
        other line exactly as it was.
    .DESCRIPTION
        The contract windows-sshd.ps1's Merge-ManagedBlock keeps (this file
        is fetched alone and cannot share it): a profile with no block yet
        takes the same path as one being refreshed, trailing blank lines are
        trimmed so re-runs do not grow the file, and the block ends the
        file. Stricter in one way: a profile holding more than one block, or
        a begin with no end, is refused rather than guessed at -- that is a
        hand edit, and splicing over it could delete the user's own lines.
    .EXAMPLE
        Merge-JbProfileBlock -Existing @('Set-Alias ll ls') -Body @('function global:jbx {}')
    #>
    param(
        [AllowEmptyCollection()][string[]]$Existing,
        [Parameter(Mandatory)][string[]]$Body
    )
    $begins = @($Existing | Where-Object { $_ -in $JbBlockBegin, $JbOldBlockBegin }).Count
    $ends = @($Existing | Where-Object { $_ -in $JbBlockEnd, $JbOldBlockEnd }).Count
    if ($begins -gt 1 -or $begins -ne $ends) {
        throw ("get-jrx.ps1: the profile holds $begins '$JbBlockBegin' and " +
            "$ends '$JbBlockEnd' lines; expected one of each or none. " +
            "Refusing to guess -- remove the extra lines and re-run.")
    }
    $kept = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in @($Existing)) {
        if ($line -in $JbBlockBegin, $JbOldBlockBegin) { $skip = $true; continue }
        if ($line -in $JbBlockEnd, $JbOldBlockEnd) { $skip = $false; continue }
        if (-not $skip) { $kept.Add($line) }
    }
    while ($kept.Count -gt 0 -and $kept[$kept.Count - 1].Trim() -eq '') {
        $kept.RemoveAt($kept.Count - 1)
    }
    if ($kept.Count -gt 0) { $kept.Add('') }
    $kept.Add($JbBlockBegin)
    foreach ($line in $Body) { $kept.Add($line) }
    $kept.Add($JbBlockEnd)
    , $kept.ToArray()
}

function Read-JbProfile {
    <#
    .SYNOPSIS
        A profile's text and encoding; throws when the file cannot be read.
    .DESCRIPTION
        Its own function so a test can make the read fail: there is no
        portable way to make a real OneDrive placeholder (#202).
    #>
    param([Parameter(Mandatory)][string]$Path)
    # Strict UTF-8 (throw on a bad byte). A profile with no BOM that is not
    # valid UTF-8 is ANSI, which Windows PowerShell 5.1's Set-Content
    # writes; decoding it leniently would turn every accented character
    # into U+FFFD and the rewrite would corrupt the user's own lines. It is
    # read as Latin-1 instead, which maps every byte to one char and back,
    # so what is not ours is written out byte for byte.
    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    $reader = New-Object System.IO.StreamReader($Path, $strict, $true)
    try {
        $text = $reader.ReadToEnd()
        return [pscustomobject]@{ Text = $text; Encoding = $reader.CurrentEncoding }
    } catch [System.Text.DecoderFallbackException] {
        $latin1 = [Text.Encoding]::GetEncoding(28591)
        return [pscustomobject]@{ Text = $latin1.GetString([IO.File]::ReadAllBytes($Path)); Encoding = $latin1 }
    } finally { $reader.Dispose() }
}

function Get-JbUnreadableReason {
    <#
    .SYNOPSIS
        One line naming an unreadable profile, why, and what to do.
    .DESCRIPTION
        A OneDrive online-only file is told apart from any other failure
        two ways, either enough: its attributes (RecallOnDataAccess
        0x400000 or Offline 0x1000, read with GetAttributes, which does not
        open the file and so recalls nothing), or the error itself being
        ERROR_CLOUD_FILE_PROVIDER_NOT_RUNNING (0x8007016A) anywhere in the
        exception chain.

        The attributes alone are not a reason to skip a file unread: with
        OneDrive running, reading a placeholder downloads it and works, and
        nothing here can tell that OneDrive is the provider or that it runs.
        So the read is always tried, and the attributes only word the
        failure.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Exception)
    $cloud = $false
    try {
        $attr = [int][IO.File]::GetAttributes($Path)
        if ($attr -band (0x400000 -bor 0x1000)) { $cloud = $true }
    } catch { $cloud = $false }
    $e = $Exception
    $detail = $Exception.Message
    while ($e) {
        if ($e.HResult -eq -2147024534) { $cloud = $true }
        $detail = $e.Message
        $e = $e.InnerException
    }
    if ($cloud) {
        return ("get-jrx.ps1: skipped $Path -- it is an online-only OneDrive " +
            "file and OneDrive is not running or is uninstalled, so it cannot " +
            "be read, and jb never overwrites a profile it cannot read. To fix: " +
            "recover it from onedrive.com if you want its content, then delete " +
            "the placeholder (or reinstall OneDrive to download it), and re-run " +
            "the one-liner.")
    }
    "get-jrx.ps1: skipped $Path -- it could not be read ($($detail.Trim())), " +
        "and jb never overwrites a profile it cannot read. Fix what stops it " +
        "being read, then re-run the one-liner."
}

function Write-JbProfile {
    <#
    .SYNOPSIS
        Write the block into one profile file, keeping its encoding and its
        line endings. Returns why it did not, or nothing.
    .DESCRIPTION
        Windows PowerShell 5.1's `>` writes UTF-16, and a profile may be
        UTF-8 with or without a BOM; whatever the file is, it stays that.
        A new file is UTF-8 without a BOM (the block is ASCII, which every
        edition reads the same way).

        A file that exists and cannot be read is left exactly as it is, and
        the one-line reason is returned for the caller to report (#202):
        writing would replace content that may live only in the cloud.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$Body)
    $enc = New-Object System.Text.UTF8Encoding($false)
    $nl = [Environment]::NewLine
    $existing = @()
    if (Test-Path -LiteralPath $Path) {
        try {
            $read = Read-JbProfile -Path $Path
        } catch {
            return (Get-JbUnreadableReason -Path $Path -Exception $_.Exception)
        }
        $text = $read.Text
        $enc = $read.Encoding
        if ($text -match "`r`n") { $nl = "`r`n" } elseif ($text -match "`n") { $nl = "`n" }
        $existing = @($text -split "`r?`n")
    } else {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    # A hand-edited profile (two blocks, a begin with no end) is refused
    # like an unreadable one: reported, left alone, the rest of the install
    # carried on, and the run failed at the end.
    try {
        $lines = Merge-JbProfileBlock -Existing $existing -Body $Body
    } catch {
        return "skipped $Path -- $($_.Exception.Message)"
    }
    [IO.File]::WriteAllText($Path, (($lines -join $nl) + $nl), $enc)
}

function Write-JbProfileAll {
    <#
    .SYNOPSIS
        Write the block into each profile; return the ones skipped.
    .DESCRIPTION
        One unreadable profile does not stop the others: each is reported
        as it is met, and the caller fails the run once the rest of the
        install is done. A profile that did not exist is created, and the
        line says so: a fresh box has none, and the file it now has should
        not come as a surprise.
    #>
    param([Parameter(Mandatory)][string[]]$Path, [Parameter(Mandatory)][string[]]$Body)
    foreach ($p in $Path) {
        $created = -not (Test-Path -LiteralPath $p)
        $why = Write-JbProfile -Path $p -Body $Body
        if ($why) {
            Write-Warning $why
            $p
        } elseif ($created) {
            Write-Information "  ok  created local profile $p, with the jrx function"
        } else {
            Write-Information "  ok  jrx function in $p"
        }
    }
}

function Write-JbBanner {
    <#
    .SYNOPSIS
        The same disclaimer get-jrx.sh prints, naming this script's URL.
    #>
    $box = @(
        '  +----------------------------------------------------------+'
        '  |  This script is provided AS IS, without warranty of any  |'
        '  |  kind. Review the source before running:                 |'
        '  |  https://just-buildit.github.io/get-jrx.ps1               |'
        '  |                                                          |'
        '  |  The tool it installs fetches and executes arbitrary     |'
        '  |  code from URLs you provide. It performs no review,      |'
        '  |  scanning, or sandboxing. You are solely responsible     |'
        '  |  for what you choose to run.                             |'
        '  |                                                          |'
        '  |  Use at your own risk.                                   |'
        '  +----------------------------------------------------------+'
    )
    foreach ($l in $box) { Write-Information $l }
    Write-Information ''
}

function Install-JustBashit {
    <#
    .SYNOPSIS
        The whole install; see the script's own help.
    #>
    # Scoped to this function, so `iex` leaves the caller's settings alone.
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    # Write-Information rather than Write-Host, as windows-sshd.ps1 does:
    # progress a caller can still capture or silence.
    $InformationPreference = 'Continue'

    Write-JbBanner
    $winget = Find-JbWinget
    # No winget: put App Installer there, unless JRX_WINGET is set (a test
    # steering, or "no winget" on purpose). Failure is not fatal; the pwsh
    # warning below names the manual command.
    if (-not $winget -and -not ((Test-Path Env:JRX_WINGET) -or (Test-Path Env:JB_WINGET))) { # jb-compat
        Write-Information '  ->  winget is missing; installing App Installer'
        try { Install-JbWingetFromStore } catch {
            Write-Warning "could not install winget (App Installer): $($_.Exception.Message)"
        }
        $winget = Find-JbWinget
        if (-not $winget -and $env:LOCALAPPDATA) {
            $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
            if (Test-Path -LiteralPath $alias -PathType Leaf) { $winget = $alias }
        }
    }

    # -- PowerShell 7 ---------------------------------------------------------
    # The scripts jrx runs need it. Not fatal when it cannot be had here: jrx
    # itself works from 5.1, and the error a script gives names the command.
    $pwsh = Find-JbPwsh
    if ($pwsh) {
        Write-Information "  ok  pwsh: $pwsh"
    } elseif ($winget) {
        Install-JbWingetPackage -Winget $winget -Id 'Microsoft.PowerShell'
        $pwsh = Find-JbPwsh
        if ($pwsh) {
            Write-Information "  ok  pwsh: $pwsh"
        } else {
            Write-Warning ('PowerShell 7 was installed but is not found yet; open a new ' +
                'window if jrx then says it needs PowerShell 7')
        }
    } else {
        Write-Warning ('PowerShell 7 is not installed and there is no winget to install ' +
            'it with. jrx runs scripts that need it: winget install --id Microsoft.PowerShell -e')
    }

    # -- just-runit.ps1 ---------------------------------------------------------
    $runner = Install-JbRunner -Path (Get-JbRunnerPath)
    Write-Information "  ok  just-runit.ps1: $runner"

    # -- the profile ------------------------------------------------------------
    $block = Get-JbProfileBlock -Runner $runner
    $skipped = @(Write-JbProfileAll -Path @(Get-JbProfilePath) -Body $block)
    . ([scriptblock]::Create($block -join "`n"))

    if ((Test-JbWindows) -and -not $(if ($env:JRX_PS_PROFILE) { $env:JRX_PS_PROFILE } else { $env:JB_PS_PROFILE })) {
        # The profile went in the local Documents; PowerShell reads the one
        # under Documents as Windows resolves it. Different means a
        # redirect (OneDrive's Known Folder Move) is still in place.
        $local = Join-Path $env:USERPROFILE 'Documents'
        $resolved = [Environment]::GetFolderPath('MyDocuments')
        if ($resolved -and ($resolved.TrimEnd('\') -ne $local.TrimEnd('\'))) {
            Write-Warning ("Documents is redirected to $resolved, so new PowerShell " +
                "sessions will not load jrx from $local. Move it back: " +
                'jrx setup-system -Steps folders')
        }
    }
    $policy = $null
    if (Test-JbWindows) {
        # Advisory only, so it must never abort the install. Windows
        # PowerShell 5.1 started from pwsh 7 (as CI does) inherits a
        # PSModulePath that puts pwsh 7's modules first; Get-ExecutionPolicy
        # then autoloads pwsh 7's Microsoft.PowerShell.Security, which 5.1
        # refuses, and the command is "not found".
        try { $policy = Get-ExecutionPolicy } catch { $policy = $null }
        if ($policy -eq 'Restricted' -or $policy -eq 'AllSigned' -or $policy -eq 'Undefined') {
            Write-Warning ("this PowerShell's execution policy ($policy) will not run " +
                'your profile or just-runit.ps1, so new sessions will not have jrx. ' +
                'To allow it: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned')
        }
    }

    # -- prove it ---------------------------------------------------------------
    # just-runit, not jrx: the subcommands (--version, cache, ...) are the
    # just-runit name's alone, and this proves the second function too.
    # Under a policy that blocks scripts the session cannot load the runner
    # at all and the call throws; the warning above already said why, and
    # the install is otherwise complete, so say so rather than end on a raw
    # PSSecurityException.
    $proven = $true
    $blocked = $policy -eq 'Restricted' -or $policy -eq 'AllSigned' -or $policy -eq 'Undefined'
    $global:LASTEXITCODE = 0
    try {
        just-runit --version
    } catch {
        # PSSecurityException, whatever Get-ExecutionPolicy answered: it is
        # $null in exactly the case that matters (5.1 started from a parent
        # whose PSModulePath puts pwsh 7's modules first).
        $denied = $_.Exception -is [System.Management.Automation.PSSecurityException] -or
            "$($_.FullyQualifiedErrorId)" -match 'UnauthorizedAccess'
        if (-not ($blocked -or $denied)) { throw }
        $proven = $false
        $shown = if ($policy) { $policy } else { 'unknown' }
        Write-Warning ("installed, but this session's execution policy ($shown) " +
            'blocks the runner, so jrx was not tried. Run: ' +
            'Set-ExecutionPolicy -Scope CurrentUser RemoteSigned   then open a new window.')
        $global:LASTEXITCODE = 0
    }
    if ($LASTEXITCODE -ne 0) {
        throw "get-jrx.ps1: just-runit.ps1 was installed but did not run (exit $LASTEXITCODE)."
    }
    if ($proven) { Clear-JbOldRunner -Path @(Get-JbProfilePath) }
    if ($skipped.Count -gt 0) {
        throw ("get-jrx.ps1: jrx works in this session, but its function was " +
            "NOT added to $($skipped -join ', ') (see the warning above), so " +
            "new sessions reading that profile will not have it. Fix it as " +
            "the warning says and re-run.")
    }
    Write-Information ''
    Write-Information '  just-runit is ready, in this session and in new ones.'
    Write-Information ''
    Write-Information '  jrx setup-system -DryRun                  see the plan for this machine'
    Write-Information '  jrx setup-system                          set up this machine'
    Write-Information ''
}

# Dot-sourcing defines the functions and stops here, which is how the tests
# reach them without installing anything.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    Install-JustBashit
} finally {
    # `irm | iex` runs in the caller's scope: leave only jrx and just-runit
    # behind.
    foreach ($f in 'Get-JbWingetFlag', 'Test-JbWindows', 'Find-JbWinget',
        'Install-JbWingetPackage', 'Find-JbPwsh', 'Get-JbRunnerPath', 'Clear-JbOldRunner',
        'Invoke-JbDownload', 'Install-JbRunner', 'Get-JbProfilePath',
        'Get-JbProfileBlock', 'Merge-JbProfileBlock', 'Read-JbProfile',
        'Get-JbUnreadableReason', 'Write-JbProfile', 'Write-JbProfileAll',
        'Write-JbBanner', 'Install-JustBashit') {
        Remove-Item -Path "Function:\$f" -ErrorAction SilentlyContinue
    }
    Remove-Variable -Name JbBlockBegin, JbBlockEnd, JbOldBlockBegin, JbOldBlockEnd, JbDefaultBase -ErrorAction SilentlyContinue
}
