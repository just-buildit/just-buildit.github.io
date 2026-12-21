<#
.SYNOPSIS
    Put ~/.local/bin on the Windows USER Path for good. Native PowerShell
    port of update-path.sh's Windows half.

.DESCRIPTION
    ~/.local/bin is where uv, pipx and just-makeit's `jm` link their
    commands; it is on PATH by default almost nowhere. The entry is added to
    the USER Path in the registry only when no entry of it already expands
    to that directory. Every other entry, and the value's type
    (REG_EXPAND_SZ keeps its %VARS% unexpanded), is kept as it was:
    [Environment]::SetEnvironmentVariable would expand every %VAR% in it for
    good and write REG_SZ, so the value is read and written through the
    registry key.

    Run through jrx, the calling session gets the directory at once too:
    just-runit sets JRX_RELOAD_MARKER and this appends a `path DIR` line.
    New windows see it after Explorer is told the environment changed.

    There are no rc files to edit here: bash and zsh are the Linux/WSL
    script's (update-path.sh) business.

.PARAMETER Dir
    The directory to put on PATH. Default: ~/.local/bin.

.PARAMETER Front
    Put the directory FIRST on the user Path, moving it there when it is
    already further down, so it wins over every other user entry. For a
    directory that must shadow another one, such as a winget package's own
    directory ahead of winget's Links, whose symbolic links Windows refuses
    to follow in a non-interactive (ssh) session. Without it the directory
    is appended, and an entry already present anywhere is left alone.

.PARAMETER DryRun
    Say what would be done; change nothing.

.NOTES
    Environment:
      JRX_WIN_ENV_KEY  the registry key holding the user Path (default
                      HKCU:\Environment; tests point it at a scratch key,
                      which also skips the broadcast).

.EXAMPLE
    jrx update-path

.EXAMPLE
    jrx update-path -DryRun

.EXAMPLE
    jrx update-path -Dir C:/Tools/make/bin -Front
#>
[CmdletBinding()]
param(
    [string]$Dir = (Join-Path $HOME '.local\bin'),
    [switch]$Front,
    [switch]$DryRun
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-JbSay { param([string]$Text) [Console]::Out.WriteLine("update-path: $Text") }

function Write-JbUserPath {
    <#
    .SYNOPSIS
        Add Dir to the registry user Path once; returns 'present' or 'added'
        ('would add' under -DryRun). With -AtFront it must be the FIRST
        entry: 'present' only when it already is; otherwise every entry
        that expands to it is dropped and it is put first ('moved' when one
        was there, 'added' when none; 'would move'/'would add' to preview).
    #>
    param(
        [Parameter(Mandatory)][string]$Want, [Parameter(Mandatory)][string]$KeyPath,
        [switch]$Preview, [switch]$AtFront
    )
    $want = $Want.TrimEnd('\')
    if (-not (Test-Path -LiteralPath $KeyPath)) {
        if ($Preview) { return 'would add' }
        New-Item -Path $KeyPath -Force | Out-Null
    }
    $k = Get-Item -LiteralPath $KeyPath
    $raw = [string]$k.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $kind = 'ExpandString'
    if ($k.GetValueNames() -contains 'Path') { $kind = [string]$k.GetValueKind('Path') }
    $entries = @($raw -split ';' | Where-Object { $_ })
    $same = { param($e) [Environment]::ExpandEnvironmentVariables($e).TrimEnd('\') -eq $want }
    $found = @($entries | Where-Object { & $same $_ })
    if ($AtFront) {
        if ($entries.Count -and (& $same $entries[0])) { return 'present' }
        if ($Preview) { if ($found.Count) { return 'would move' } else { return 'would add' } }
        # Every other entry keeps its order and its unexpanded %VARS%.
        $rest = @($entries | Where-Object { -not (& $same $_) })
        $new = (@($want) + $rest) -join ';'
        New-ItemProperty -LiteralPath $KeyPath -Name Path -Value $new -PropertyType $kind -Force | Out-Null
        if ($found.Count) { return 'moved' } else { return 'added' }
    }
    if ($found.Count) { return 'present' }
    if ($Preview) { return 'would add' }
    $old = $raw.TrimEnd(';')
    $new = if ($old) { $old + ';' + $want } else { $want }
    New-ItemProperty -LiteralPath $KeyPath -Name Path -Value $new -PropertyType $kind -Force | Out-Null
    'added'
}

function Send-JbEnvironmentChange {
    # Tell running programs (Explorer, so new windows) the environment changed.
    $sig = '[DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern IntPtr ' +
        'SendMessageTimeout(IntPtr h, uint m, UIntPtr w, string l, uint f, uint t, out UIntPtr r);'
    $t = Add-Type -MemberDefinition $sig -Name JbSettingChange -Namespace JustBashit -PassThru
    $r = [UIntPtr]::Zero
    [void]$t::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$r)
}

# Dot-sourced by a test: define the functions, run nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

$key = if ($(if ($env:JRX_WIN_ENV_KEY) { $env:JRX_WIN_ENV_KEY } else { $env:JB_WIN_ENV_KEY })) { $(if ($env:JRX_WIN_ENV_KEY) { $env:JRX_WIN_ENV_KEY } else { $env:JB_WIN_ENV_KEY }) } else { 'HKCU:\Environment' }
$result = Write-JbUserPath -Want $Dir -KeyPath $key -Preview:$DryRun -AtFront:$Front
switch ($result) {
    'present' {
        if ($Front) { Write-JbSay "Windows user Path: $Dir is already first -- unchanged" }
        else { Write-JbSay "Windows user Path: already has $Dir -- unchanged" }
    }
    'would add' {
        if ($Front) { Write-JbSay "Windows user Path: would put $Dir first (dry run)" }
        else { Write-JbSay "Windows user Path: would append $Dir (dry run)" }
    }
    'would move' { Write-JbSay "Windows user Path: would move $Dir first (dry run)" }
    { $_ -in 'added', 'moved' } {
        if (-not $(if ($env:JRX_WIN_ENV_KEY) { $env:JRX_WIN_ENV_KEY } else { $env:JB_WIN_ENV_KEY })) { Send-JbEnvironmentChange }
        $verb = @{ added = $(if ($Front) { 'put first' } else { 'appended' }); moved = 'moved first' }[$_]
        Write-JbSay "Windows user Path: $verb $Dir (new windows see it)"
    }
}

if (-not $DryRun -and $(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER })) {
    Add-Content -LiteralPath $(if ($env:JRX_RELOAD_MARKER) { $env:JRX_RELOAD_MARKER } else { $env:JB_RELOAD_MARKER }) -Value "path $Dir"
    Write-JbSay "this session: jrx puts $Dir on PATH when this exits"
} elseif (-not $DryRun -and (($env:PATH -split ';') -notcontains $Dir)) {
    Write-JbSay 'this session: open a new window to see it (not run through jrx)'
}
exit 0
