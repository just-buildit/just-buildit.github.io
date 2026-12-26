<#
.SYNOPSIS
    just-runit (jrx) for native Windows: fetch a PowerShell script, run it,
    leave nothing behind. No bash.

.DESCRIPTION
    The PowerShell counterpart of the bash `just-runit`, for the one job
    native Windows needs it for: running just-runit's own PowerShell
    scripts and any .ps1 at a URL.

        jrx setup-system -DryRun
        jrx just-runit:install-deps -File bootstrap.toml
        jrx https://example.com/tool.ps1 -Some Args

    SPEC is one of

      NAME, just-runit:NAME   NAME.ps1 from the just-runit mirror
                               (https://just-buildit.github.io/jbs, or
                               JRX_JBS_BASE);
      http(s)://.../X.ps1      that script.

    Everything after SPEC goes to the script untouched. An argument that is
    an array (an unquoted `-Steps ssh,git` reaches here as one) is joined
    with commas, so it arrives as `ssh,git` and not as `ssh git`.

    What it is NOT: the bash tool's other half. A bash script, a function
    call (`jrx just-runit:datetime iso-8601-basic`) and a Python script have
    no meaning without bash; the error says so and points at WSL.

    How a script runs. As a CHILD pwsh, never dot-sourced into your session:
    a script may `exit`, may use $PSScriptRoot, and cannot leave variables or
    functions behind. The cost is that it cannot change your session's PATH
    directly, so JRX_RELOAD_MARKER names a temp file; any `path DIR` line a
    script appends to it is put on this session's PATH after it exits, and
    named on stderr. That is the protocol the bash jrx and its PowerShell
    function already share.

    Siblings. A script often dot-sources others (setup-system.ps1 reads
    toml.ps1 and pkg.ps1, and runs install-deps.ps1). They are found the
    way the script itself finds them -- beside it -- so every
    `Join-Path $PSScriptRoot 'X.ps1'` in a fetched script names a file that
    is fetched into the same directory. The dependency list is read out of
    the script, not kept in a manifest that could drift from it.

    just-runit's own scripts come from the folder of this release, and each
    is checked against the SHA-256 this file carries, every time it runs. One
    that differs is refused, and so is a redirect from that site.

    A script from a URL or from JRX_JBS_BASE is not checked. A sibling of it
    that cannot be fetched is a warning, not an error: the script fails
    itself, with its own message, if it truly needs it.

    Cache: %LOCALAPPDATA%\just-runit\jbs (JRX_CACHE_DIR). An unchecked file
    is reused for 24 hours (JRX_CACHE_TTL seconds); if refetching it fails,
    the cached copy is used, with a warning. -Refresh or --refresh refetches.

    Windows PowerShell 5.1 and PowerShell 7 both run this file, because
    get-jrx.ps1 bootstraps from 5.1 on a bare machine. The script it runs
    needs pwsh 7 when it says so (#Requires), and a machine without it is
    told the one winget command that fixes that.

    Never calls `exit`: it is run inside your session through the jrx
    function, where `exit` would close the window. The script's own exit
    status is left in $LASTEXITCODE, and this file `return`s.

.PARAMETER args
    Not declared: this file reads $args itself so that every argument after
    SPEC, including ones that look like PowerShell parameters, reaches the
    script unbound.

.EXAMPLE
    ./just-runit.ps1 --version

.EXAMPLE
    ./just-runit.ps1 setup-system -DryRun

.NOTES
    Environment:
      JRX_JBS_BASE    where scripts come from: an http(s) URL, a file:// URL
                     or a directory (tests)
      JRX_CACHE_DIR   the cache directory
      JRX_CACHE_TTL   seconds a cached file is reused (default 86400)
#>

# $args is read, not declared: see .PARAMETER above. A param() block would
# bind `-s` and `-DryRun` here and the script would never see them.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:RunitVersion = '0.24.0'
$script:SiteRoot = 'https://just-buildit.github.io'
# Each release has a folder of its own there, which never changes.
$script:DefaultBase = "$($script:SiteRoot)/jbs/v$($script:RunitVersion)"

# The SHA-256 of every PowerShell script this release ships. One from the
# default namespace is run only when it matches. Written by `make
# script-sums`; `make lint` fails when a script changed and this did not.
# script-sums: begin
$script:JbsSums = @{
    'get-jrx.ps1' = 'bb60c0ce2be8d89b2169658bc5c89f5c478c2a8e3ab24ba4773beaacb6241882'
    'install-deps.ps1' = 'f7b7a5b085a14b4d72cc19b751fce92a5e70021398bb3adef20d8fe0d70d4b8b'
    'pkg.ps1' = '55974e2865782acfbabc0036d17069b2acc7564b322656c2880a5226ff7dfb96'
    'profile-template.ps1' = '59b5d5d97554495e8efbefa3ccae281deee86ff4457ab533825fc84f506b14fe'
    'secret.ps1' = '00f485026a277b6d92908392170d5fdb47eeef8c97732d5983b0d8987f86a04c'
    'setup-system.ps1' = '2c72645abefefe4abcb8583806f72ad15518b1985ce64d0841bd93269da78e95'
    'toml.ps1' = '371b45ece8b3e4416ab31295557b6f2f1f53b7d90bde0d89e9514d5dd2103c31'
    'update-path.ps1' = '6cf50e299c644505778530b4217e830c5498d6b13f8e1476ac7010055e739905'
    'windows-folders.ps1' = 'd61b9dfdc83b5779b847ae34f7733d41894557e972f94155f1431e9d1f903fe9'
    'windows-sshd.ps1' = '2e9887ff87992c621b4e3ba6342667a40f19e3180fec7b7996c46bd50a64dc02'
}
# script-sums: end

function Get-JbBase {
    if ($(if ($env:JRX_JBS_BASE) { $env:JRX_JBS_BASE } else { $env:JB_JBS_BASE })) { return $(if ($env:JRX_JBS_BASE) { $env:JRX_JBS_BASE } else { $env:JB_JBS_BASE }).TrimEnd('/', '\') }
    $script:DefaultBase
}

function Get-JbCacheDir {
    if ($(if ($env:JRX_CACHE_DIR) { $env:JRX_CACHE_DIR } else { $env:JB_CACHE_DIR })) { return $(if ($env:JRX_CACHE_DIR) { $env:JRX_CACHE_DIR } else { $env:JB_CACHE_DIR }) }
    $root = $env:LOCALAPPDATA
    if (-not $root) { $root = Join-Path $HOME '.cache' }
    Join-Path (Join-Path $root 'just-runit') 'jbs'
}

function Get-JbCacheTtl {
    $ttl = 86400
    if ($(if ($env:JRX_CACHE_TTL) { $env:JRX_CACHE_TTL } else { $env:JB_CACHE_TTL }) -and ($(if ($env:JRX_CACHE_TTL) { $env:JRX_CACHE_TTL } else { $env:JB_CACHE_TTL }) -match '^\d+$')) { $ttl = [int]$(if ($env:JRX_CACHE_TTL) { $env:JRX_CACHE_TTL } else { $env:JB_CACHE_TTL }) }
    $ttl
}

function Get-JbRemoteFile {
    <#
    .SYNOPSIS
        Fetch Url to Dest, through a temp file so a failed fetch never
        leaves half a script where the next run would trust it.
    .DESCRIPTION
        An http(s) URL is downloaded. A file:// URL or a plain path is
        copied: that is how a test serves a namespace with no network.
        Throws on failure; the caller decides whether that is fatal.
    #>
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Dest)
    $dir = Split-Path -Parent $Dest
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Dest.new"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    try {
        if ($Url -match '^https?://') {
            # 5.1 defaults to protocols GitHub Pages refuses.
            [Net.ServicePointManager]::SecurityProtocol =
                [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            # The org's own pages never redirect, so one there is refused.
            if ($Url.StartsWith("$($script:SiteRoot)/")) {
                try {
                    Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -MaximumRedirection 0
                } catch {
                    # 5.1 says only "Operation is not valid" for a redirect.
                    throw "could not fetch $Url (a redirect there is refused): $($_.Exception.Message)"
                }
            } else {
                Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing
            }
        } else {
            $src = $Url -replace '^file:///', ''
            Copy-Item -LiteralPath $src -Destination $tmp
        }
        Move-Item -LiteralPath $tmp -Destination $Dest -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Get-JbSha256 {
    <#
    .SYNOPSIS
        The SHA-256 of a file, in lower case, or '' when there is no file.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([IO.File]::ReadAllBytes($Path))
    } finally { $sha.Dispose() }
    [BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
}

function Get-JbCachedFile {
    <#
    .SYNOPSIS
        The local path of Name from the namespace, fetched when the cache
        is missing, stale, or -Refresh was asked for.
    .DESCRIPTION
        From the default namespace, a file is this release's or it is
        refused: it is checked against JbsSums every time, whatever its age,
        and taken from beside this script when the right one is there (a
        checkout, a PyPI install). Another base is its owner's: a file from
        it is reused for the cache's lifetime and not checked.
    #>
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][string]$Name,
        [bool]$Refresh = $false
    )
    # Keyed by WHERE it came from as well as its name: a URL's tool.ps1 and
    # the mirror's tool.ps1 are different files, and a URL script's
    # toml.ps1 must never stand in for the trusted copy. One directory per
    # base keeps a script and its siblings together, which is where it
    # looks for them ($PSScriptRoot).
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Base))
    } finally { $sha.Dispose() }
    $key = ([BitConverter]::ToString($hash).Replace('-', '')).Substring(0, 16).ToLowerInvariant()
    $dest = Join-Path (Join-Path (Get-JbCacheDir) $key) $Name
    if ($Base -eq $script:DefaultBase) {
        $want = $script:JbsSums[$Name]
        if (-not $want) { throw "just-runit $($script:RunitVersion) has no script '$Name'" }
        if (-not $Refresh -and (Get-JbSha256 -Path $dest) -eq $want) { return $dest }
        $beside = Join-Path $PSScriptRoot $Name
        if ((Get-JbSha256 -Path $beside) -eq $want) {
            Get-JbRemoteFile -Url $beside -Dest $dest
            return $dest
        }
        Get-JbRemoteFile -Url "$Base/$Name" -Dest $dest
        if ((Get-JbSha256 -Path $dest) -ne $want) {
            Remove-Item -LiteralPath $dest -Force
            throw "$Base/$Name is not the file just-runit $($script:RunitVersion) was released with (sha256 mismatch); nothing was run"
        }
        return $dest
    }
    $fresh = $false
    if (Test-Path -LiteralPath $dest) {
        $age = ((Get-Date) - (Get-Item -LiteralPath $dest).LastWriteTime).TotalSeconds
        $fresh = ($age -lt (Get-JbCacheTtl))
    }
    if ($fresh -and -not $Refresh) { return $dest }
    $url = "$Base/$Name"
    try {
        Get-JbRemoteFile -Url $url -Dest $dest
    } catch {
        if (Test-Path -LiteralPath $dest) {
            Write-Warning "could not refetch $url ($($_.Exception.Message)); using the cached copy"
            return $dest
        }
        throw
    }
    $dest
}

function Get-JbSiblingName {
    <#
    .SYNOPSIS
        The .ps1 files a script names as beside itself.
    .DESCRIPTION
        Every `Join-Path $PSScriptRoot 'X.ps1'` in the text. A name with a
        path separator is refused rather than fetched: a sibling is a file
        NAME, and anything else would let a script write outside the cache.
        A reference preceded by a backtick (inside a here-string that
        WRITES a script, as setup-system.ps1's run.ps1 does) is that other
        script's, not this one's, and is not matched. Nor is one inside a
        single-quoted here-string, which is literal text.
    #>
    param([Parameter(Mandatory)][string]$Text)
    # A single-quoted here-string is a literal: whatever it holds is the
    # text of a script this one WRITES (setup-system.ps1's launch.ps1 names
    # run.ps1 beside itself), never a file this one reads.
    $code = [regex]::Replace($Text, "(?s)@'[ \t]*\r?\n.*?\r?\n'@", '')
    $found = [regex]::Matches($code, "Join-Path \`$PSScriptRoot '([A-Za-z0-9._-]+\.ps1)'")
    foreach ($m in $found) { $m.Groups[1].Value }
}

function Get-JbScriptSet {
    <#
    .SYNOPSIS
        Fetch NAME.ps1 and, recursively, every sibling it names. Returns
        the local path of NAME.ps1.
    #>
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][string]$Name,
        [bool]$Refresh = $false
    )
    $main = Get-JbCachedFile -Base $Base -Name $Name -Refresh $Refresh
    $seen = @{ $Name = $true }
    $queue = New-Object System.Collections.Generic.Queue[string]
    $queue.Enqueue($main)
    while ($queue.Count -gt 0) {
        $file = $queue.Dequeue()
        foreach ($sib in (Get-JbSiblingName -Text (Get-Content -LiteralPath $file -Raw))) {
            if ($seen.ContainsKey($sib)) { continue }
            $seen[$sib] = $true
            try {
                $queue.Enqueue((Get-JbCachedFile -Base $Base -Name $sib -Refresh $Refresh))
            } catch {
                # One of this release's own is missing or refused: stop.
                if ($Base -eq $script:DefaultBase) { throw }
                Write-Warning "$Name names $sib beside it, which could not be fetched: $($_.Exception.Message)"
            }
        }
    }
    $main
}

function Find-JbPwsh {
    <#
    .SYNOPSIS
        A PowerShell 7 executable, or nothing.
    .DESCRIPTION
        PATH first, then where the MSI and winget put it. A fresh install
        is not on a session's PATH yet (the machine PATH was read at
        startup), which is the usual reason a just-installed pwsh is
        "missing".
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

function Resolve-JbSpec {
    <#
    .SYNOPSIS
        Name and base for a SPEC, or throw naming what is unsupported.
    #>
    param([Parameter(Mandatory)][string]$Spec)
    if ($Spec -match '^https?://') {
        $leaf = ($Spec -split '/')[-1]
        if ($leaf -notmatch '^[A-Za-z0-9._-]+$') {
            throw "just-runit: '$leaf' is not a script name (no path separators, query or fragment)"
        }
        if ($leaf -notmatch '\.ps1$') {
            throw "just-runit: $Spec is not a PowerShell script (.ps1). On native Windows just-runit runs PowerShell scripts; for bash scripts use WSL."
        }
        return [pscustomobject]@{ Base = $Spec.Substring(0, $Spec.Length - $leaf.Length).TrimEnd('/'); Name = $leaf }
    }
    $name = $Spec
    if ($Spec -match '^([A-Za-z][A-Za-z0-9_-]*):(.+)$') {
        # just-bashit: is the old name, kept so existing calls work (just-bashit#308).
        if ($Matches[1] -notin 'just-runit', 'just-bashit') {
            throw "just-runit: unknown namespace '$($Matches[1])'. Only just-runit: and URLs are supported on native Windows."
        }
        $name = $Matches[2]
    }
    if ($name -notmatch '^[A-Za-z0-9._-]+$') {
        throw "just-runit: '$name' is not a script name"
    }
    if ($name -notmatch '\.ps1$') { $name = "$name.ps1" }
    [pscustomobject]@{ Base = (Get-JbBase); Name = $name }
}

function Invoke-JbRunit {
    param([object[]]$Arguments)
    $refresh = $false
    $rest = New-Object System.Collections.Generic.List[object]
    $spec = $null
    $i = 0
    # Options belong to just-runit only BEFORE the spec; after it, everything
    # is the script's, `-r` and `--refresh` included.
    while ($i -lt $Arguments.Count) {
        $a = $Arguments[$i]
        if ($null -eq $spec) {
            switch -Regex ("$a") {
                '^(--version|-V)$' { Write-Output "just-runit v$($script:RunitVersion) (native Windows)"; $global:LASTEXITCODE = 0; return }
                '^(--help|-h|-\?)$' { Get-Help $PSCommandPath -Detailed | Out-String | Write-Output; $global:LASTEXITCODE = 0; return }
                '^(--refresh|-r|-Refresh)$' { $refresh = $true; $i++; continue }
                '^cache$' {
                    if ($Arguments.Count -gt $i + 1 -and "$($Arguments[$i + 1])" -ne 'clear') {
                        throw "just-runit: unknown cache command '$($Arguments[$i + 1])' (try: cache clear)"
                    }
                    $dir = Get-JbCacheDir
                    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
                    Write-Output "just-runit: cleared $dir"
                    $global:LASTEXITCODE = 0
                    return
                }
                default { $spec = "$a"; $i++; continue }
            }
            continue
        }
        $rest.Add($a)
        $i++
    }
    if ($null -eq $spec) {
        throw 'just-runit: no script named. Usage: jrx SPEC [ARGS...]   (jrx --help)'
    }

    $r = Resolve-JbSpec -Spec $spec
    try {
        $scriptPath = Get-JbScriptSet -Base $r.Base -Name $r.Name -Refresh $refresh
    } catch {
        throw ("just-runit: cannot fetch $($r.Name) from $($r.Base) ($($_.Exception.Message)). " +
            'On native Windows just-runit runs PowerShell scripts; for bash scripts use WSL.')
    }

    $text = Get-Content -LiteralPath $scriptPath -Raw
    $pwsh = Find-JbPwsh
    if (-not $pwsh) {
        if ($text -match '(?m)^#Requires\s+-Version\s+7') {
            throw ("just-runit: $($r.Name) needs PowerShell 7, which is not installed. " +
                'Install it: winget install --id Microsoft.PowerShell -e')
        }
        $pwsh = (Get-Process -Id $PID).Path
    }

    # Arrays joined with commas: an unquoted `-Steps ssh,git` reaches here
    # as one array argument, and a native call would join it with a space.
    $argv = @($rest | ForEach-Object { if ($_ -is [array]) { $_ -join ',' } else { "$_" } })

    $marker = Join-Path ([IO.Path]::GetTempPath()) ('jbx-reload-' + [guid]::NewGuid().ToString('N'))
    $saved = @{}
    # Both names, so a script from before the rename still applies it.
    $set = @{ JRX_CALLER = 'pwsh'; JRX_CALLER_APPLIES = '1'; JRX_RELOAD_MARKER = $marker; JB_CALLER = 'pwsh'; JB_CALLER_APPLIES = '1'; JB_RELOAD_MARKER = $marker } # jb-compat
    foreach ($k in $set.Keys) {
        $saved[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $set[$k])
    }
    $eap = $ErrorActionPreference
    $enc = $OutputEncoding
    # Collected here, in the function's own scope, so it is read once.
    $piped = if ($MyInvocation.ExpectingInput) { @($input) } else { $null }
    try {
        # Windows PowerShell 5.1 turns anything a native program writes to
        # stderr into a terminating NativeCommandError when the preference
        # is Stop -- so a script that merely warned would kill the run.
        $ErrorActionPreference = "Continue"
        # Pipeline input (`"v" | just-runit secret set NAME`) goes to the script's
        # stdin; with none, the script keeps the console's.
        # UTF-8, without a byte-order mark, for the pipe: $OutputEncoding is
        # US-ASCII in Windows PowerShell 5.1, which turns every non-ASCII
        # character of a piped value into `?` without a word.
        if ($piped) {
            $OutputEncoding = [Text.UTF8Encoding]::new($false)
            $piped | & $pwsh -NoProfile -ExecutionPolicy Bypass -File $scriptPath @argv
        }
        else { & $pwsh -NoProfile -ExecutionPolicy Bypass -File $scriptPath @argv }
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $eap
        $OutputEncoding = $enc
        # A variable that was absent is REMOVED, not set to $null: pwsh 7
        # keeps a variable set that way, empty, and the next call would see
        # it.
        foreach ($k in $saved.Keys) {
            if ($null -eq $saved[$k]) { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
    }
    if (Test-Path -LiteralPath $marker) {
        $sep = [IO.Path]::PathSeparator
        foreach ($line in [IO.File]::ReadAllLines($marker)) {
            if ($line -notmatch '^path (.+)$') { continue }
            $dir = $Matches[1].Trim()
            if (@($env:PATH -split [regex]::Escape($sep)) -notcontains $dir) {
                $env:PATH = $dir + $sep + $env:PATH
                Write-Information "just-runit: applied to this session: PATH+=$dir" -InformationAction Continue
            }
        }
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    }
    $global:LASTEXITCODE = $rc
}

# Dot-sourcing defines the functions and stops, which is how the tests reach
# them without running anything.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($MyInvocation.ExpectingInput) { $input | Invoke-JbRunit -Arguments @($args) }
    else { Invoke-JbRunit -Arguments @($args) }
} catch {
    # One error, status 1. Re-thrown (not printed here) so a caller can
    # catch it and the message reaches the error stream a user redirects.
    $global:LASTEXITCODE = 1
    throw
}
