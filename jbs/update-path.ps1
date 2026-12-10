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

    Run through jbx, the calling session gets the directory at once too:
    just-runit sets JB_RELOAD_MARKER and this appends a `path DIR` line.
    New windows see it after Explorer is told the environment changed.

    There are no rc files to edit here: bash and zsh are the Linux/WSL
    script's (update-path.sh) business.

.PARAMETER Dir
    The directory to put on PATH. Default: ~/.local/bin.

.PARAMETER DryRun
    Say what would be done; change nothing.

.NOTES
    Environment:
      JB_WIN_ENV_KEY  the registry key holding the user Path (default
                      HKCU:\Environment; tests point it at a scratch key,
                      which also skips the broadcast).

.EXAMPLE
    jbx update-path

.EXAMPLE
    jbx update-path -DryRun
#>
[CmdletBinding()]
param(
    [string]$Dir = (Join-Path $HOME '.local\bin'),
    [switch]$DryRun
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-JbSay { param([string]$Text) [Console]::Out.WriteLine("update-path: $Text") }

function Write-JbUserPath {
    <#
    .SYNOPSIS
        Add Dir to the registry user Path once; returns 'present' or 'added'
        ('would add' under -DryRun).
    #>
    param([Parameter(Mandatory)][string]$Want, [Parameter(Mandatory)][string]$KeyPath, [switch]$Preview)
    $want = $Want.TrimEnd('\')
    if (-not (Test-Path -LiteralPath $KeyPath)) {
        if ($Preview) { return 'would add' }
        New-Item -Path $KeyPath -Force | Out-Null
    }
    $k = Get-Item -LiteralPath $KeyPath
    $raw = [string]$k.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $kind = 'ExpandString'
    if ($k.GetValueNames() -contains 'Path') { $kind = [string]$k.GetValueKind('Path') }
    foreach ($e in ($raw -split ';')) {
        $x = [Environment]::ExpandEnvironmentVariables($e).TrimEnd('\')
        if ($x -and $x -eq $want) { return 'present' }
    }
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

$key = if ($env:JB_WIN_ENV_KEY) { $env:JB_WIN_ENV_KEY } else { 'HKCU:\Environment' }
$result = Write-JbUserPath -Want $Dir -KeyPath $key -Preview:$DryRun
switch ($result) {
    'present' { Write-JbSay "Windows user Path: already has $Dir -- unchanged" }
    'would add' { Write-JbSay "Windows user Path: would append $Dir (dry run)" }
    'added' {
        if (-not $env:JB_WIN_ENV_KEY) { Send-JbEnvironmentChange }
        Write-JbSay "Windows user Path: appended $Dir (new windows see it)"
    }
}

if (-not $DryRun -and $env:JB_RELOAD_MARKER) {
    Add-Content -LiteralPath $env:JB_RELOAD_MARKER -Value "path $Dir"
    Write-JbSay "this session: jbx puts $Dir on PATH when this exits"
} elseif (-not $DryRun -and (($env:PATH -split ';') -notcontains $Dir)) {
    Write-JbSay 'this session: open a new window to see it (not run through jbx)'
}
exit 0
