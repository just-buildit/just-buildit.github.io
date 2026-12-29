#Requires -Version 7.0

<#
.SYNOPSIS
    Encrypted secrets for native Windows, gpg or age: the PowerShell twin of
    `just-runit secret`. No bash.

.DESCRIPTION
    Stores a secret encrypted under %LOCALAPPDATA%\just-runit\secrets\NAME.dpapi,
    NAME.gpg or NAME.age and hands it to one command, so a token no longer sits in a
    plaintext file or a profile that exports it to every process.

        just-runit secret set GH_TOKEN                  # no-echo prompt
        "$token" | just-runit secret set GH_TOKEN       # or from the pipeline
        just-runit secret run GH_TOKEN=GITHUB_TOKEN -Exec gh auth status
        just-runit secret get GH_TOKEN --clip           # to the clipboard
        just-runit secret list

    Commands (GNU-style options, as the bash tool takes them; the PowerShell
    spellings -Backend, -Show, -Clip and -To work too):

      set NAME [--backend dpapi|gpg|age]
                                     Encrypt the pipeline input, or what you
                                     type at a no-echo prompt. Never an
                                     argument. An empty value is refused and
                                     an existing secret is left as it was.
      get NAME --show | --clip       Print the value, or copy it to the
                                     clipboard. One of the two is required:
                                     through just-runit the script cannot tell a
                                     terminal from a pipe, so it never
                                     guesses.
      run NAME[=VAR]... -Exec CMD ARGS
                                     Run CMD with each secret in its
                                     environment as VAR (default NAME), and
                                     exit with CMD's status. `-Exec` is `--`
                                     under another name: PowerShell eats a
                                     bare `--` before the command sees it.
      list                           Names and backends, never values.
      rm NAME...                     Delete secrets.
      migrate NAME --to dpapi|gpg|age
                                     Re-encrypt with another backend.
      rekey [NAME...]                Re-encrypt to the current recipients.

    Files. The store is %LOCALAPPDATA%\just-runit\secrets (JRX_SECRETS_DIR), one
    NAME.gpg or NAME.age per secret; the extension IS the backend. The config
    is %APPDATA%\just-runit\secrets\recipients (JRX_SECRETS_CONFIG), one `KEY VALUE`
    per line, `#` starting a comment, in the bash tool's format:

        gpg 0123456789ABCDEF0123456789ABCDEF01234567
        age age1qyqszqgpqyqszqgp...
        age ~\.ssh\id_ed25519.pub
        identity ~\.config\just-runit\age.key
        default_backend age

    A gpg value is a full fingerprint; an age value is a recipient or an
    ABSOLUTE path (`~\` counts), never looked up relative to where you run
    from. An unknown key is an error, so a typo cannot drop a recipient.
    With no gpg line gpg encrypts to your own key; with no default_backend
    `set` uses gpg when you have a gpg secret key, else dpapi.

    The dpapi backend. Windows' Data Protection API encrypts the value to
    your Windows account: no key file, no recipients, no config, nothing
    to back up or leak, and no tool to install. Only you, on this machine,
    signed in as you, can decrypt it. That is also its limit: a profile
    that is reset, or the same secret wanted on another machine, needs a
    portable backend (age, gpg). With age, keep the identity out of a raw
    file by pointing `identity` at an age-plugin-tpm or ssh-agent-backed
    identity; dpapi needs none of that.

    Permissions. Windows has ACLs, not modes. The store and the files this
    writes are given an ACL that names only you. The config, and an identity
    file, are refused when someone other than you, SYSTEM or Administrators
    holds an ACE that lets them write (config) or read (identity), with the
    icacls line that fixes it.

    Tools. dpapi needs none. age is in the winget baseline; gpg comes with Git for Windows and
    is found under Git\usr\bin when it is not on PATH.

    Guarantees, as in bash: no value is ever an argument (of this script,
    gpg or age); the value travels on stdin into the encrypting tool and on
    a pipe out of the decrypting one; `run` decrypts every secret before it
    sets any, and only CMD is given them; `migrate` and `rekey` replace a
    file only once the new copy decrypts to the same bytes; `run` refuses a
    VAR that changes how CMD runs (PATH, PATHEXT, COMSPEC, PSModulePath ...).

    Differences from bash: values are text (UTF-8), and a UTF-8 byte-order
    mark at the front of piped input is dropped; `get` needs --show or
    --clip; a .cmd or .bat CMD is refused when an argument holds a cmd
    metacharacter, which cmd.exe would act on.

    Environment (tests): JRX_SECRETS_DIR, JRX_SECRETS_CONFIG, JRX_GPG, JRX_AGE.
#>

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Write-JbSecretError {
    <# .SYNOPSIS One error line, status 1: thrown, caught once at the bottom. #>
    param([Parameter(Mandatory)][string]$Message)
    throw [System.InvalidOperationException]::new($Message)
}

# --- places ------------------------------------------------------------------

function Get-JbSecretPlace {
    <#
    .SYNOPSIS
        Base\just-runit\Rest, or Base\jb\Rest, its place up to 0.25, while
        only that one is there. Nothing is moved: an older just-runit on the
        same machine would no longer find it.
    #>
    param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Rest)
    $new = Join-Path (Join-Path $Base 'just-runit') $Rest
    $old = Join-Path (Join-Path $Base 'jb') $Rest
    if (-not (Test-Path -LiteralPath $new) -and (Test-Path -LiteralPath $old)) { return $old }
    $new
}

function Write-JbSecretBoth {
    <# .SYNOPSIS Say so when an old place is there beside the new one: it is not read. #>
    foreach ($place in (Get-JbSecretDir), (Get-JbSecretConfig)) {
        $old = $place -replace '([\\/])just-runit([\\/]secrets([\\/]recipients)?)$', '$1jb$2'
        if ($old -ne $place -and (Test-Path -LiteralPath $place) -and (Test-Path -LiteralPath $old)) {
            [Console]::Error.WriteLine("secret: warning: using $place; $old is there too and is not read")
        }
    }
}

function Get-JbSecretDir {
    if ($(if ($env:JRX_SECRETS_DIR) { $env:JRX_SECRETS_DIR } else { $env:JB_SECRETS_DIR })) { return $(if ($env:JRX_SECRETS_DIR) { $env:JRX_SECRETS_DIR } else { $env:JB_SECRETS_DIR }) }
    Get-JbSecretPlace -Base $env:LOCALAPPDATA -Rest 'secrets'
}

function Get-JbSecretConfig {
    if ($(if ($env:JRX_SECRETS_CONFIG) { $env:JRX_SECRETS_CONFIG } else { $env:JB_SECRETS_CONFIG })) { return $(if ($env:JRX_SECRETS_CONFIG) { $env:JRX_SECRETS_CONFIG } else { $env:JB_SECRETS_CONFIG }) }
    Get-JbSecretPlace -Base $env:APPDATA -Rest (Join-Path 'secrets' 'recipients')
}

function Test-JbAbsolute {
    <# .SYNOPSIS A drive-letter or UNC path. `C:foo` and `\foo` are not. #>
    param([string]$Path)
    $Path -match '^([A-Za-z]:[\\/]|\\\\[^\\])'
}

function Expand-JbHome {
    param([string]$Path)
    if ($Path -match '^~[\\/]') { return Join-Path $HOME $Path.Substring(2) }
    $Path
}

# --- ACLs, in place of modes --------------------------------------------------

function Get-JbSelfSid {
    [Security.Principal.WindowsIdentity]::GetCurrent().User
}

function Grant-JbOwnerOnly {
    <#
    .SYNOPSIS
        Leave Path with an ACL that names only the current user: inheritance
        cut, one FullControl entry.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($r in @($acl.Access)) { [void]$acl.RemoveAccessRule($r) }
    $flags = if ($item.PSIsContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    $rule = [Security.AccessControl.FileSystemAccessRule]::new(
        (Get-JbSelfSid), 'FullControl', $flags, 'None', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Test-JbPrivate {
    <#
    .SYNOPSIS
        Refuse Path unless it is yours and nobody else can Write (or Read)
        it. SYSTEM and Administrators are the machine's own and allowed.
    .PARAMETER Access
        Write: the config, whose writer chooses who secrets are encrypted
        to. Read: an identity file, a private key.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('Write', 'Read')][string]$Access,
        [Parameter(Mandatory)][string]$What
    )
    $me = (Get-JbSelfSid).Value
    $ok = @($me, 'S-1-5-18', 'S-1-5-32-544')
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    $fix = "icacls `"$Path`" /inheritance:r /grant:r `"${env:USERNAME}:F`""
    if ($owner -notin $ok) {
        Write-JbSecretError "$Path is not owned by you; nothing in it is trusted: replace it with your own ($fix)"
    }
    $bad = if ($Access -eq 'Write') {
        [Security.AccessControl.FileSystemRights]'WriteData, AppendData, WriteAttributes, WriteExtendedAttributes, Delete, ChangePermissions, TakeOwnership'
    } else {
        [Security.AccessControl.FileSystemRights]'ReadData, ReadExtendedAttributes'
    }
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        if ($r.IdentityReference.Value -in $ok) { continue }
        if (($r.FileSystemRights -band $bad) -ne 0) {
            Write-JbSecretError "$Path is $What (to $($r.IdentityReference.Value)): $fix"
        }
    }
}

# --- config -------------------------------------------------------------------

function Get-JbSecretConf {
    <#
    .SYNOPSIS
        Every value the config gives Key, in order, with a leading ~\
        expanded. An unknown key is an error, not a skipped line.
    #>
    param([Parameter(Mandatory)][string]$Key)
    $file = Get-JbSecretConfig
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return }
    Test-JbPrivate -Path (Split-Path -Parent $file) -Access Write -What 'writable by others'
    Test-JbPrivate -Path $file -Access Write -What 'writable by others'
    $n = 0
    foreach ($line in [IO.File]::ReadAllLines($file)) {
        $n++
        if ($line -match '^\s*(#.*)?$') { continue }
        if ($line -notmatch '^\s*([A-Za-z_]+)\s+(.*\S)\s*$') {
            Write-JbSecretError "${file}:${n}: expected 'KEY VALUE'"
        }
        $k = $Matches[1]; $v = $Matches[2]
        if ($k -notin 'gpg', 'age', 'identity', 'default_backend') {
            Write-JbSecretError "${file}:${n}: unknown key '$k' (gpg, age, identity, default_backend)"
        }
        if ($k -eq $Key) { Expand-JbHome $v }
    }
}

# --- tools ---------------------------------------------------------------------

function Find-JbTool {
    <# .SYNOPSIS The gpg or age to run, or nothing. #>
    param([Parameter(Mandatory)][ValidateSet('gpg', 'age')][string]$Name)
    # JRX_GPG / JRX_AGE set at all (even empty) is a test steering: that file,
    # or no tool when it does not exist.
    if (Test-Path -LiteralPath "Env:JB_$($Name.ToUpper())") {
        $v = (Get-Item -LiteralPath "Env:JB_$($Name.ToUpper())").Value
        if ($v -and (Test-Path -LiteralPath $v -PathType Leaf)) { return $v }
        return
    }
    $c = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($c) { return $c.Source }
    # winget links a portable package (age) into this directory, and a
    # process started before the install does not have it on PATH yet.
    if ($Name -eq 'age' -and $env:LOCALAPPDATA) {
        $l = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\age.exe'
        if (Test-Path -LiteralPath $l -PathType Leaf) { return $l }
    }
    if ($Name -eq 'gpg') {
        $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $cands = @()
        if ($git) { $cands += Join-Path (Split-Path -Parent (Split-Path -Parent $git.Source)) 'usr\bin\gpg.exe' }
        $cands += Join-Path $env:ProgramFiles 'Git\usr\bin\gpg.exe'
        foreach ($p in $cands) { if (Test-Path -LiteralPath $p -PathType Leaf) { return $p } }
    }
}

function Assert-JbTool {
    param([string]$Name)
    if ($Name -eq 'dpapi') { return 'dpapi' }
    $t = Find-JbTool -Name $Name
    if (-not $t) {
        $pkg = if ($Name -eq 'gpg') { 'Git for Windows (it ships gpg)' } else { 'FiloSottile.age' }
        Write-JbSecretError "$Name is not installed: install $pkg (jrx setup-system -Steps deps)"
    }
    $t
}

function Invoke-JbTool {
    <#
    .SYNOPSIS
        Run Exe with Arguments, InputBytes on its stdin; return its status,
        stdout bytes and stderr text. Nothing touches an argument or a
        console, so a value is never visible to either.
    #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [byte[]]$InputBytes,
        # 0 waits forever: encrypt and decrypt may sit on a pinentry. The gpg
        # probe passes a short one, because a probe must never hang the CLI.
        [int]$TimeoutSec = 0
    )
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = [IO.MemoryStream]::new()
    $copy = $p.StandardOutput.BaseStream.CopyToAsync($out)
    $err = $p.StandardError.ReadToEndAsync()
    if ($InputBytes -and $InputBytes.Length) {
        # A tool that exits early closes its stdin; its status says why.
        try { $p.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length) }
        catch [IO.IOException] { Write-Verbose "stdin closed early: $($_.Exception.Message)" }
    }
    try { $p.StandardInput.Close() }
    catch [IO.IOException] { Write-Verbose "stdin closed early: $($_.Exception.Message)" }
    if ($TimeoutSec -gt 0) {
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            # A tool that never exits (gpg autostarting an agent) is killed with
            # its children, and reported as a status no real run produces.
            $p.Kill($true)
            return @{ Code = -999; Out = [byte[]]@(); Err = "$(Split-Path -Leaf $Exe) did not finish in $TimeoutSec s" }
        }
    } else {
        $p.WaitForExit()
    }
    # Bounded: a daemon the tool auto-starts (gpg-agent) inherits our
    # redirected pipes and holds them open after the tool itself exits, so an
    # unbounded wait would hang forever on a pipe nobody will close.
    $null = $copy.Wait(5000)
    $null = $err.Wait(5000)
    $errText = if ($err.IsCompleted) { $err.Result } else { '' }
    @{ Code = $p.ExitCode; Out = $out.ToArray(); Err = $errText }
}

# --- backends: the only code that differs between gpg and age -----------------

$script:JbProbeTimeoutSec = 10

function Test-JbGpgKey {
    $gpg = Find-JbTool -Name gpg
    if (-not $gpg) { return $false }
    # Any failure, a timeout included, means no usable key: the default falls
    # back to dpapi rather than hanging just-runit secret set.
    $r = Invoke-JbTool -Exe $gpg -Arguments '--batch', '--list-secret-keys', '--with-colons' -TimeoutSec $script:JbProbeTimeoutSec
    if ($r.Code -eq -999) { Write-Verbose "gpg probe: $($r.Err); treating as no gpg key" }
    $r.Code -eq 0 -and ([Text.Encoding]::UTF8.GetString($r.Out) -match '(?m)^sec')
}

function Get-JbRecipientArg {
    param([string]$Backend)
    $list = @(Get-JbSecretConf -Key $Backend)
    $cfg = Get-JbSecretConfig
    $a = @()
    if ($Backend -eq 'gpg') {
        foreach ($r in $list) {
            # Short key ids collide on purpose: only a whole fingerprint names one key.
            if ($r -notmatch '^(0x)?([0-9A-Fa-f]{40}|[0-9A-Fa-f]{64})$') {
                Write-JbSecretError "gpg recipient '$r' in $cfg is not a full fingerprint (40 hex digits): gpg --fingerprint '$r'"
            }
            $a += '--recipient', $r
        }
        if (-not $a) {
            if (-not (Test-JbGpgKey)) {
                Write-JbSecretError "no gpg recipients: add 'gpg FINGERPRINT' to $cfg, or create a key: gpg --quick-gen-key 'NAME <EMAIL>'"
            }
            $a = @('--default-recipient-self')
        }
        return $a
    }
    foreach ($r in $list) {
        if (Test-JbAbsolute $r) { $a += '-R', $r }
        elseif ($r -like 'age1*' -or $r -match '\s') { $a += '-r', $r }
        else {
            Write-JbSecretError "age recipient '$r' in $cfg is neither a recipient (age1..., an ssh public key) nor an absolute path: write ~\ or a drive letter in front of a file"
        }
    }
    if (-not $a) {
        Write-JbSecretError "no age recipients: add 'age RECIPIENT' (age-keygen's public key, or an ssh public key) to $cfg"
    }
    $a
}

function Get-JbWhy {
    <# .SYNOPSIS One error line from a tool's stderr: the line saying what failed. #>
    param($Backend, $Op, $Name, $Err)
    $why = ''
    foreach ($l in ($Err -split "\r?\n")) {
        if (-not $l.Trim()) { continue }
        $why = $l.Trim()
        if ($l -match 'error|failed') { break }
    }
    $why = $why -replace '^(gpg|age): ', '' -replace '^error: ', ''
    "$Backend could not $Op '$Name'" + $(if ($why) { ": $why" } else { '' })
}

$script:JbDpapiEntropy = [Text.Encoding]::UTF8.GetBytes('just-runit secret v1')

function Protect-JbDpapi {
    <# .SYNOPSIS The DPAPI blob for Bytes, bound to the current user. #>
    param([byte[]]$Bytes)
    [Security.Cryptography.ProtectedData]::Protect($Bytes, $script:JbDpapiEntropy,
        [Security.Cryptography.DataProtectionScope]::CurrentUser)
}

function Unprotect-JbDpapi {
    param([byte[]]$Blob)
    [Security.Cryptography.ProtectedData]::Unprotect($Blob, $script:JbDpapiEntropy,
        [Security.Cryptography.DataProtectionScope]::CurrentUser)
}

function Invoke-JbEncrypt {
    <# .SYNOPSIS Encrypt Bytes to the file Out with Backend; one error on failure. #>
    param([string]$Backend, [string]$Out, [byte[]]$Bytes)
    if ($Backend -eq 'dpapi') {
        [IO.File]::WriteAllBytes($Out, (Protect-JbDpapi $Bytes))
        return
    }
    $exe = Assert-JbTool -Name $Backend
    $recip = @(Get-JbRecipientArg -Backend $Backend)
    $a = if ($Backend -eq 'gpg') {
        @('--batch', '--yes', '--quiet', '--trust-model', 'always', '--encrypt') + $recip + @('--output', $Out)
    } else {
        @('--encrypt') + $recip + @('--output', $Out)
    }
    $r = Invoke-JbTool -Exe $exe -Arguments $a -InputBytes $Bytes
    if ($r.Code -ne 0) { Write-JbSecretError (Get-JbWhy $Backend 'encrypt' (Split-Path -Leaf $Out) $r.Err) }
}

function Invoke-JbDecrypt {
    <# .SYNOPSIS The decrypted bytes of File. #>
    param([string]$Backend, [string]$File)
    if ($Backend -eq 'dpapi') {
        try { return , (Unprotect-JbDpapi ([IO.File]::ReadAllBytes($File))) }
        catch { Write-JbSecretError "dpapi could not decrypt '$(Split-Path -Leaf $File)': it was protected by another account or machine" }
    }
    $exe = Assert-JbTool -Name $Backend
    if ($Backend -eq 'gpg') {
        $a = @('--batch', '--yes', '--quiet', '--decrypt', $File)
    } else {
        $ids = @()
        foreach ($i in @(Get-JbSecretConf -Key identity)) {
            if (-not (Test-JbAbsolute $i)) {
                Write-JbSecretError "identity '$i' in $(Get-JbSecretConfig) is not an absolute path: write ~\ or a drive letter in front of it"
            }
            if (Test-Path -LiteralPath $i -PathType Leaf) {
                Test-JbPrivate -Path $i -Access Read -What 'readable by others'
            }
            $ids += '-i', $i
        }
        if (-not $ids) {
            Write-JbSecretError "no age identity: add 'identity PATH' (an age-keygen key file, or an ssh private key) to $(Get-JbSecretConfig)"
        }
        $a = @('--decrypt') + $ids + @($File)
    }
    $r = Invoke-JbTool -Exe $exe -Arguments $a
    if ($r.Code -ne 0) { Write-JbSecretError (Get-JbWhy $Backend 'decrypt' (Split-Path -Leaf $File) $r.Err) }
    , $r.Out
}

# --- store ---------------------------------------------------------------------

$script:JbBackends = @('dpapi', 'gpg', 'age')

function Assert-JbSecretName {
    param([string]$Name)
    if ($Name -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$') {
        Write-JbSecretError "bad secret name '$Name': letters, digits, _ . - only, not starting with . or -"
    }
}

function Assert-JbBackend {
    param([string]$Backend)
    if ($Backend -notin 'dpapi', 'gpg', 'age') { Write-JbSecretError "unknown backend '$Backend' (dpapi, gpg or age)" }
}

function Get-JbSecretFile {
    <# .SYNOPSIS The one stored file for Name; its extension is the backend. #>
    param([string]$Name)
    Assert-JbSecretName $Name
    $dir = Get-JbSecretDir
    $found = @($script:JbBackends | ForEach-Object { Join-Path $dir "$Name.$_" } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    switch ($found.Count) {
        0 { Write-JbSecretError "no secret '$Name' (see: just-runit secret list)" }
        1 { return $found[0] }
        default {
            $ext = ($found | ForEach-Object { "$Name$([IO.Path]::GetExtension($_))" }) -join ' and '
            Write-JbSecretError "'$Name' is stored twice, as ${ext}: remove one file"
        }
    }
}

function Get-JbDefaultBackend {
    $b = @(Get-JbSecretConf -Key default_backend) | Select-Object -Last 1
    if ($b) { Assert-JbBackend $b; return $b }
    if (Test-JbGpgKey) { 'gpg' } else { 'dpapi' }
}

function Initialize-JbSecretDir {
    $dir = Get-JbSecretDir
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Grant-JbOwnerOnly -Path $dir
    }
    $dir
}

function Save-JbSecret {
    <#
    .SYNOPSIS
        Encrypt Bytes into NAME.BACKEND through a temp file beside it
        (ciphertext only), so a failure leaves the old value. The other
        backend's file goes once this one is in.
    #>
    param([string]$Name, [string]$Backend, [byte[]]$Bytes)
    $dir = Initialize-JbSecretDir
    $tmp = Join-Path $dir ".$Name.$Backend.$PID"
    try {
        Invoke-JbEncrypt -Backend $Backend -Out $tmp -Bytes $Bytes
        Grant-JbOwnerOnly -Path $tmp
        Move-Item -LiteralPath $tmp -Destination (Join-Path $dir "$Name.$Backend") -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    foreach ($other in $script:JbBackends | Where-Object { $_ -ne $Backend }) {
        Remove-Item -LiteralPath (Join-Path $dir "$Name.$other") -Force -ErrorAction SilentlyContinue
    }
}

# --- argument parsing -----------------------------------------------------------

function Read-JbOption {
    <#
    .SYNOPSIS
        Split Rest into positionals and options. Options named in WithValue
        take the next argument (or --opt=value); those in Flags do not. A
        bare `--` ends options; the rest are positionals. -Name and --name
        are the same option.
    #>
    param([string[]]$Rest, [string[]]$WithValue = @(), [string[]]$Flags = @(), [string]$Cmd)
    $pos = [Collections.Generic.List[string]]::new()
    $opt = @{}
    $i = 0
    while ($i -lt $Rest.Count) {
        $a = $Rest[$i]
        if ($a -eq '--') {
            $i++
            while ($i -lt $Rest.Count) { $pos.Add($Rest[$i]); $i++ }
            break
        }
        if ($a -match '^--?([A-Za-z][A-Za-z-]*)(=(.*))?$') {
            $n = $Matches[1].ToLowerInvariant()
            if ($n -in $WithValue) {
                if ($Matches[2]) { $opt[$n] = $Matches[3] }
                elseif ($i + 1 -lt $Rest.Count) { $opt[$n] = $Rest[$i + 1]; $i++ }
                else { Write-JbSecretError "--$n needs a value" }
            } elseif ($n -in $Flags) { $opt[$n] = $true }
            else { Write-JbSecretError "${Cmd}: unknown option '$a'" }
        } else { $pos.Add($a) }
        $i++
    }
    @{ Pos = @($pos); Opt = $opt }
}

# --- commands -------------------------------------------------------------------

function Read-JbSecretValue {
    <# .SYNOPSIS The value to store: pipeline input, else a no-echo prompt. #>
    param([string]$Name)
    if ([Console]::IsInputRedirected) {
        $ms = [IO.MemoryStream]::new()
        [Console]::OpenStandardInput().CopyTo($ms)
        $b = $ms.ToArray()
        # Windows PowerShell 5.1 prefixes a UTF-8 byte-order mark when it pipes
        # into a native program under a UTF-8 console (chcp 65001), whatever
        # $OutputEncoding says. A secret never begins with U+FEFF, and this is
        # the one place the value is made: drop it, or a stored token carries
        # three bytes in front and fails to authenticate.
        if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) {
            # Assigned, not an `if` expression: that would unroll an empty array to $null.
            if ($b.Length -gt 3) { $b = $b[3..($b.Length - 1)] } else { $b = [byte[]]::new(0) }
        }
        # PowerShell hands a string over as text plus a newline; that final
        # line ending is not part of the value (bash's `printf %s` has none).
        $n = $b.Length
        if ($n -ge 2 -and $b[$n - 2] -eq 13 -and $b[$n - 1] -eq 10) { $n -= 2 }
        elseif ($n -ge 1 -and $b[$n - 1] -eq 10) { $n -= 1 }
        $v = [byte[]]::new($n)
        [Array]::Copy($b, $v, $n)
        return , $v
    }
    $sec = Read-Host -Prompt $Name -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $text = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    , [Text.Encoding]::UTF8.GetBytes($text)
}

function Invoke-JbSecretSet {
    param([string[]]$Rest)
    $p = Read-JbOption -Rest $Rest -WithValue 'backend' -Cmd set
    if ($p.Pos.Count -ne 1) {
        Write-JbSecretError $(if ($p.Pos.Count) { 'set takes one NAME; the value comes from the pipeline or a prompt, never an argument' }
            else { 'usage: just-runit secret set NAME [--backend dpapi|gpg|age]' })
    }
    $name = $p.Pos[0]
    Assert-JbSecretName $name
    $backend = $p.Opt['backend']
    if (-not $backend) {
        # A secret already stored keeps its backend.
        foreach ($b in $script:JbBackends) {
            if (Test-Path -LiteralPath (Join-Path (Get-JbSecretDir) "$name.$b") -PathType Leaf) { $backend = $b }
        }
        if (-not $backend) { $backend = Get-JbDefaultBackend }
    }
    Assert-JbBackend $backend
    [void](Assert-JbTool -Name $backend)
    $bytes = Read-JbSecretValue -Name $name
    # Empty is refused before anything is written, so a stored secret
    # survives a mistaken empty pipe.
    if ($bytes.Length -eq 0) { Write-JbSecretError "empty value for '$name'; nothing stored" }
    Save-JbSecret -Name $name -Backend $backend -Bytes $bytes
    [Console]::Error.WriteLine("stored $name ($backend)")
}

function Get-JbSecretText {
    <# .SYNOPSIS A secret as text, trailing newlines dropped as $(...) drops them. #>
    param([string]$Name)
    $file = Get-JbSecretFile $Name
    $b = Invoke-JbDecrypt -Backend ([IO.Path]::GetExtension($file).TrimStart('.')) -File $file
    [Text.Encoding]::UTF8.GetString($b).TrimEnd("`r", "`n")
}

function Invoke-JbSecretGet {
    param([string[]]$Rest)
    $p = Read-JbOption -Rest $Rest -Flags 'show', 'clip' -Cmd get
    if ($p.Pos.Count -ne 1) { Write-JbSecretError 'usage: just-runit secret get NAME --show | --clip' }
    $name = $p.Pos[0]
    [void](Get-JbSecretFile $name)
    if (-not $p.Opt['show'] -and -not $p.Opt['clip']) {
        Write-JbSecretError "refusing to print secret '$name': pass --show to print it, or --clip to copy it to the clipboard"
    }
    $text = Get-JbSecretText $name
    if ($p.Opt['clip']) {
        Set-Clipboard -Value $text
        [Console]::Error.WriteLine("copied $name to the clipboard")
    } else {
        [Console]::Out.Write($text)
        [Console]::Out.WriteLine()
    }
}

$script:JbRunBlocked = @('PATH', 'PATHEXT', 'COMSPEC', 'PSMODULEPATH', 'SYSTEMROOT', 'WINDIR',
    'PSEXECUTIONPOLICYPREFERENCE', 'TEMP', 'TMP', 'USERPROFILE')

function Resolve-JbCommand {
    <# .SYNOPSIS The program for CMD: an application on PATH, or a path. #>
    param([string]$Cmd, [string[]]$CmdArgs)
    $c = Get-Command $Cmd -CommandType Application, ExternalScript -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $c) { Write-JbSecretError "run: '$Cmd' is not a program on PATH" }
    $path = $c.Source
    $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($ext -in '.cmd', '.bat') {
        # cmd.exe acts on these inside an argument, quoted or not.
        foreach ($a in $CmdArgs) {
            if ($a -match '[&|<>^%"!]') {
                Write-JbSecretError "run: '$Cmd' is a $ext file, and cmd.exe would act on a metacharacter in the argument '$a': run the program it wraps, or drop the character"
            }
        }
        return @{ Exe = (Get-Command cmd.exe -CommandType Application).Source; Pre = @('/d', '/c', $path) }
    }
    if ($ext -eq '.ps1') {
        return @{ Exe = (Get-Process -Id $PID).Path; Pre = @('-NoProfile', '-File', $path) }
    }
    @{ Exe = $path; Pre = @() }
}

function Invoke-JbSecretRun {
    param([string[]]$Rest)
    # PowerShell itself swallows a bare `--` when it calls a function or a
    # script, so through a function the separator is -Exec (or a quoted '--'); run
    # directly, `--` works as in bash.
    $specs = @(); $i = 0
    while ($i -lt $Rest.Count -and $Rest[$i] -ne '--' -and $Rest[$i] -notmatch '^--?exec$') { $specs += $Rest[$i]; $i++ }
    if ($i -ge $Rest.Count - 1 -or -not $specs) {
        Write-JbSecretError 'usage: just-runit secret run NAME[=VAR]... -Exec CMD [ARGS...]   (or --, when not run through a function)'
    }
    $cmdline = @($Rest[($i + 1)..($Rest.Count - 1)])
    $names = @(); $vars = @()
    foreach ($s in $specs) {
        $name = $s; $var = $s
        if ($s -match '^([^=]*)=(.*)$') { $name = $Matches[1]; $var = $Matches[2] }
        Assert-JbSecretName $name
        if ($var -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            Write-JbSecretError "'$var' is not an environment variable name; use NAME=VAR"
        }
        if ($var.ToUpperInvariant() -in $script:JbRunBlocked) {
            Write-JbSecretError "'$var' changes how CMD runs; it cannot hold a secret: use NAME=VAR with another VAR"
        }
        $names += $name; $vars += $var
    }
    # Every value is decrypted before any is set, so no gpg or age run here
    # sees another secret in its environment: only CMD does.
    $values = @($names | ForEach-Object { Get-JbSecretText $_ })
    $cmdArgs = @($cmdline | Select-Object -Skip 1)
    $cmd = Resolve-JbCommand -Cmd $cmdline[0] -CmdArgs $cmdArgs
    $psi = [Diagnostics.ProcessStartInfo]::new($cmd.Exe)
    foreach ($a in $cmd.Pre) { $psi.ArgumentList.Add($a) }
    foreach ($a in $cmdArgs) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    for ($k = 0; $k -lt $vars.Count; $k++) { $psi.Environment[$vars[$k]] = $values[$k] }
    $proc = [Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    exit $proc.ExitCode
}

function Invoke-JbSecretList {
    $dir = Get-JbSecretDir
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return }
    Get-ChildItem -LiteralPath $dir -File |
        Where-Object { $_.Extension.TrimStart('.') -in $script:JbBackends -and -not $_.Name.StartsWith('.') } |
        Sort-Object BaseName |
        ForEach-Object { "$($_.BaseName) $($_.Extension.TrimStart('.'))" }
}

function Invoke-JbSecretRm {
    param([string[]]$Rest)
    if (-not $Rest) { Write-JbSecretError 'usage: just-runit secret rm NAME...' }
    $dir = Get-JbSecretDir
    foreach ($name in $Rest) {
        Assert-JbSecretName $name
        $removed = $false
        foreach ($b in $script:JbBackends) {
            $f = Join-Path $dir "$name.$b"
            if (Test-Path -LiteralPath $f -PathType Leaf) { Remove-Item -LiteralPath $f -Force; $removed = $true }
        }
        if (-not $removed) { Write-JbSecretError "no secret '$name'" }
        [Console]::Error.WriteLine("removed $name")
    }
}

function Get-JbSha256 {
    param([byte[]]$Bytes)
    [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Invoke-JbReencrypt {
    <#
    .SYNOPSIS
        Decrypt Name and encrypt it again with To. The new file replaces the
        old only once it decrypts to the same bytes (compared by digest).
    #>
    param([string]$Name, [string]$To)
    $file = Get-JbSecretFile $Name
    $from = [IO.Path]::GetExtension($file).TrimStart('.')
    [void](Assert-JbTool -Name $from)
    [void](Assert-JbTool -Name $To)
    $dir = Get-JbSecretDir
    $tmp = Join-Path $dir ".$Name.$To.$PID"
    try {
        $plain = Invoke-JbDecrypt -Backend $from -File $file
        try { Invoke-JbEncrypt -Backend $To -Out $tmp -Bytes $plain }
        catch { Write-JbSecretError "'$Name' is unchanged: it could not be re-encrypted ($($_.Exception.Message))" }
        $want = Get-JbSha256 $plain
        $got = try { Get-JbSha256 (Invoke-JbDecrypt -Backend $To -File $tmp) } catch { '' }
        if ($want -ne $got) {
            Write-JbSecretError "'$Name' is unchanged: the re-encrypted copy does not decrypt to the same value with your keys (keep one of your own among the recipients)"
        }
        Grant-JbOwnerOnly -Path $tmp
        Move-Item -LiteralPath $tmp -Destination (Join-Path $dir "$Name.$To") -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    if ($To -ne $from) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Invoke-JbSecretMigrate {
    param([string[]]$Rest)
    $p = Read-JbOption -Rest $Rest -WithValue 'to' -Cmd migrate
    if ($p.Pos.Count -ne 1 -or -not $p.Opt['to']) { Write-JbSecretError 'usage: just-runit secret migrate NAME --to dpapi|gpg|age' }
    $name = $p.Pos[0]; $to = $p.Opt['to']
    Assert-JbBackend $to
    $file = Get-JbSecretFile $name
    $from = [IO.Path]::GetExtension($file).TrimStart('.')
    if ($from -eq $to) { [Console]::Error.WriteLine("$name is already $to"); return }
    Invoke-JbReencrypt -Name $name -To $to
    [Console]::Error.WriteLine("migrated ${name}: $from -> $to")
}

function Invoke-JbSecretRekey {
    param([string[]]$Rest)
    $names = @($Rest)
    if (-not $names) { $names = @(Invoke-JbSecretList | ForEach-Object { ($_ -split ' ')[0] }) }
    foreach ($name in $names) {
        $file = Get-JbSecretFile $name
        $b = [IO.Path]::GetExtension($file).TrimStart('.')
        Invoke-JbReencrypt -Name $name -To $b
        [Console]::Error.WriteLine("rekeyed $name ($b)")
    }
}

function Invoke-JbSecret {
    param([string[]]$Arguments)
    $cmd = if ($Arguments) { $Arguments[0] } else { '' }
    $rest = @($Arguments | Select-Object -Skip 1)
    if ($cmd -in 'set', 'get', 'run', 'list', 'rm', 'migrate', 'rekey') { Write-JbSecretBoth }
    switch ($cmd) {
        'set' { Invoke-JbSecretSet $rest }
        'get' { Invoke-JbSecretGet $rest }
        'run' { Invoke-JbSecretRun $rest }
        'list' { Invoke-JbSecretList }
        'rm' { Invoke-JbSecretRm $rest }
        'migrate' { Invoke-JbSecretMigrate $rest }
        'rekey' { Invoke-JbSecretRekey $rest }
        { $_ -in '', '-h', '--help', 'help', '-Help' } { Get-Help $PSCommandPath -Full | Out-Host }
        default { Write-JbSecretError "unknown command '$cmd' (set get run list rm migrate rekey; just-runit secret --help)" }
    }
}

# Dot-sourcing defines the functions and stops: how the tests reach them.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    Invoke-JbSecret -Arguments @($args)
} catch [System.InvalidOperationException] {
    [Console]::Error.WriteLine("secret: error: $($_.Exception.Message)")
    exit 1
}
