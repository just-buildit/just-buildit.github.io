#Requires -Version 7
# Behavior of scripts/msvc-env.ps1, with a stub vcvarsall.bat passed through
# -VcvarsPath so each guard is exercised alone. Runs on Windows only (it
# drives cmd.exe); ci.yml's msvc-env-ps1 job is its execution home.
#
# Written with `if (...) { throw }` rather than `Should`, so it reads the same
# under Pester 3 and 5, whose assertion syntaxes differ.
#
#   Invoke-Pester tests/msvc-env.Tests.ps1

Describe 'msvc-env.ps1 guards' {
    BeforeEach {
        $script:envScript = Join-Path (Split-Path -Parent $PSScriptRoot) `
            'scripts/msvc-env.ps1'
        $script:dir = Join-Path ([IO.Path]::GetTempPath()) `
            "msvc-env-test.$([guid]::NewGuid())"
        $null = New-Item -ItemType Directory -Path $script:dir
        $script:saved = $env:VSCMD_ARG_TGT_ARCH
        $env:VSCMD_ARG_TGT_ARCH = $null

        # Runs msvc-env.ps1 against a stub vcvarsall.bat whose body is $Body.
        # Returns the exit code, the combined output and the lines the script
        # appended to $GITHUB_ENV.
        $script:Invoke = {
            param([string]$Body, [string]$Arch = 'x64')
            $stub = Join-Path $script:dir 'vcvarsall.bat'
            Set-Content -LiteralPath $stub -Value $Body
            $ghEnv = Join-Path $script:dir 'github_env'
            Set-Content -LiteralPath $ghEnv -Value @() -NoNewline
            $env:GITHUB_ENV = $ghEnv
            $out = & pwsh -NoProfile -File $script:envScript $Arch `
                -VcvarsPath $stub 2>&1 | Out-String
            $rc = $LASTEXITCODE
            $env:GITHUB_ENV = $null
            [pscustomobject]@{
                Rc = $rc
                Out = $out
                Exported = @(Get-Content -LiteralPath $ghEnv)
            }
        }
    }

    AfterEach {
        $env:VSCMD_ARG_TGT_ARCH = $script:saved
        Remove-Item -LiteralPath $script:dir -Recurse -Force `
            -ErrorAction SilentlyContinue
    }

    It 'exports what vcvarsall adds' {
        $r = & $script:Invoke "@set VSCMD_ARG_TGT_ARCH=x64`r`n@set MSVCTEST_FOO=1"
        if ($r.Rc -ne 0) { throw "exit $($r.Rc): $($r.Out)" }
        if ($r.Exported -notcontains 'MSVCTEST_FOO=1') {
            throw "MSVCTEST_FOO not exported: $($r.Exported -join '|')"
        }
        if ($r.Exported -notcontains 'VSCMD_ARG_TGT_ARCH=x64') {
            throw "arch not exported: $($r.Exported -join '|')"
        }
    }

    It 'refuses a vcvarsall that exits 1 with the right arch and a change' {
        # Only the exit-code guard can refuse this one: the arch readback and
        # the environment diff both look fine.
        $r = & $script:Invoke (
            "@set VSCMD_ARG_TGT_ARCH=x64`r`n@set MSVCTEST_FOO=1`r`n@exit /b 1")
        if ($r.Rc -eq 0) { throw "accepted: $($r.Out)" }
        if ($r.Out -notmatch 'vcvarsall\.bat x64 failed') {
            throw "wrong refusal: $($r.Out)"
        }
    }

    It 'refuses a vcvarsall that exits 1 but sets MSVCENV_RC=0' {
        # The marker is the FIRST MSVCENV_RC line; `set` prints a variable of
        # the same name after it, and that must not overwrite the exit code.
        $r = & $script:Invoke (
            "@set VSCMD_ARG_TGT_ARCH=x64`r`n@set MSVCENV_RC=0`r`n@exit /b 1")
        if ($r.Rc -eq 0) { throw "accepted: $($r.Out)" }
        if ($r.Out -notmatch 'vcvarsall\.bat x64 failed') {
            throw "wrong refusal: $($r.Out)"
        }
    }

    It 'refuses a vcvarsall that exits 0 with the wrong arch' {
        # Only the arch readback can refuse this one.
        $r = & $script:Invoke "@set VSCMD_ARG_TGT_ARCH=x86`r`n@set MSVCTEST_FOO=1"
        if ($r.Rc -eq 0) { throw "accepted: $($r.Out)" }
        if ($r.Out -notmatch "set target arch 'x86'") {
            throw "wrong refusal: $($r.Out)"
        }
    }

    It 'refuses a vcvarsall that sets no arch at all' {
        $r = & $script:Invoke '@set MSVCTEST_FOO=1'
        if ($r.Rc -eq 0) { throw "accepted: $($r.Out)" }
        if ($r.Out -notmatch "set target arch 'nothing'") {
            throw "wrong refusal: $($r.Out)"
        }
    }

    # vcvarsall accepts amd64 as an alias and reports it back as x64, so the
    # readback must not compare the argument's last field literally.
    # -TestCases rather than a foreach: Pester 5 runs an It body after the
    # discovery loop has ended, so a loop variable is not there to read.
    It 'accepts <alias>, which vcvarsall reports as x64' -TestCases @(
        @{ alias = 'x86_amd64' }
        @{ alias = 'amd64' }
        @{ alias = 'arm64_amd64' }
        @{ alias = 'X64' }
        @{ alias = 'AMD64' }
    ) {
        param($alias)
        $r = & $script:Invoke '@set VSCMD_ARG_TGT_ARCH=x64' $alias
        if ($r.Rc -ne 0) { throw "exit $($r.Rc): $($r.Out)" }
    }

    # The alias is amd64 and nothing else: an arch whose target is not x64
    # must still be refused when vcvarsall reports x64, or the readback
    # guard has been widened into one that accepts a wrong arch.
    It 'refuses <arch> when vcvarsall reports x64' -TestCases @(
        @{ arch = 'x86' }
        @{ arch = 'arm64' }
    ) {
        param($arch)
        $r = & $script:Invoke '@set VSCMD_ARG_TGT_ARCH=x64' $arch
        if ($r.Rc -eq 0) { throw "accepted $arch with x64: $($r.Out)" }
        if ($r.Out -notmatch "set target arch 'x64'") {
            throw "wrong refusal: $($r.Out)"
        }
    }

    It 'refuses an argument vcvarsall never accepted, despite a stale arch' {
        # vcvarsall's usage error leaves VSCMD_ARG_TGT_ARCH alone and exits 0.
        # With x64 inherited from an earlier step, the readback would pass
        # unless the script clears the variable before the call.
        $env:VSCMD_ARG_TGT_ARCH = 'x64'
        $r = & $script:Invoke '@rem usage error: sets nothing' 'bogus_x64'
        if ($r.Rc -eq 0) { throw "accepted bogus_x64: $($r.Out)" }
        if ($r.Out -notmatch "set target arch 'nothing'") {
            throw "wrong refusal: $($r.Out)"
        }
    }

    # A stub vswhere that knows one Visual Studio, with one component. Asking
    # for the other component finds nothing, so each arch is proven to ask for
    # its own: the x86/x64 id for an arm64 target is refused here.
    It 'finds the <has> tools for <arch>, and refuses without them' -TestCases @(
        @{ arch = 'arm64'; has = 'ARM64'; other = 'x86.x64' }
        @{ arch = 'x64_arm64'; has = 'ARM64'; other = 'x86.x64' }
        @{ arch = 'X64_ARM64'; has = 'ARM64'; other = 'x86.x64' }
        @{ arch = 'x64'; has = 'x86.x64'; other = 'ARM64' }
        @{ arch = 'arm64_amd64'; has = 'x86.x64'; other = 'ARM64' }
    ) {
        param($arch, $has, $other)
        $target = if ($has -eq 'ARM64') { 'arm64' } else { 'x64' }
        $build = Join-Path $script:dir 'VC/Auxiliary/Build'
        $null = New-Item -ItemType Directory -Path $build
        Set-Content -LiteralPath (Join-Path $build 'vcvarsall.bat') `
            -Value "@set VSCMD_ARG_TGT_ARCH=$target"
        $vswhere = Join-Path $script:dir 'vswhere.ps1'
        $prefix = 'Microsoft.VisualStudio.Component.VC.Tools.'

        foreach ($installed in $has, $other) {
            Set-Content -LiteralPath $vswhere -Value (
                "if (`$args -ccontains '$prefix$installed') { '$($script:dir)' }")
            $out = & pwsh -NoProfile -File $script:envScript $arch `
                -VswherePath $vswhere 2>&1 | Out-String
            $rc = $LASTEXITCODE
            if ($installed -eq $has) {
                if ($rc -ne 0) { throw "exit ${rc}: $out" }
            }
            elseif ($rc -eq 0) { throw "accepted $arch with $other only: $out" }
            elseif ($out -notmatch 'no Visual Studio with the C\+\+ tools') {
                throw "wrong refusal: $out"
            }
        }
    }

    It 'succeeds when the session already has the wanted arch' {
        # An idempotent re-run: vcvarsall sets the same arch again, so there
        # is nothing new to export, and that is fine.
        $env:VSCMD_ARG_TGT_ARCH = 'x64'
        $r = & $script:Invoke '@set VSCMD_ARG_TGT_ARCH=x64'
        if ($r.Rc -ne 0) { throw "exit $($r.Rc): $($r.Out)" }
        if ($r.Exported.Count -ne 0) {
            throw "exported on a no-op: $($r.Exported -join '|')"
        }
    }
}
