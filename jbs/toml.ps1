#Requires -Version 7.0

<#
.SYNOPSIS
    A reader for the subset of TOML that bootstrap.toml uses. The PowerShell
    twin of toml.sh.

.DESCRIPTION
    Dot-source this file; it defines functions and runs nothing.

        . ./toml.ps1
        $doc = Read-JbToml -Path bootstrap.toml
        Get-JbTomlArray -Document $doc -Section dev, winget -Key packages

    What it understands, because it is all bootstrap.toml needs:

      * [table] headers, including dotted ones and quoted segments such as
        [dev.winget."Microsoft.VisualStudio.BuildTools"], where the quoted
        segment holds dots that are NOT separators;
      * key = "string" and key = ["a", "b"], the array possibly spread over
        several lines, with a trailing comma, or with comments inside;
      * # comments, anywhere outside a quoted string.

    What it does not: numbers, booleans, dates, inline tables, multi-line
    strings, arrays of tables. A file using one is read past, not parsed,
    and its value comes back as the raw text. That is deliberate. A full
    TOML parser is a second implementation of something toml.sh already
    defines, and the two must agree on the subset both read; a test holds
    them equal on the repo's own bootstrap.toml.

    Why a document keyed by section path rather than nested hashtables:
    a segment may itself contain a dot (a winget id does), so any scheme
    that joins segments with '.' cannot tell [a."b.c"] from [a.b.c]. The
    key is the segments joined with U+001F, which no TOML key contains.

.NOTES
    Windows PowerShell 5.1 is out: this file is read only after jbx has
    installed pwsh 7, never during the 5.1 bootstrap.
#>

Set-StrictMode -Version Latest

# The package-manager table names a manifest may use: [GROUP.PM]. The same
# list as toml.sh's TOML_KNOWN_PMS, which a test holds this to. install-deps
# reads only winget here; setup-system needs the rest to accept a machine
# file written for every OS.
$script:JbTomlKnownPms = @('apt', 'pacman', 'brew', 'dnf', 'zypper', 'apk', 'winget')

# The separator between table-path segments in a document key. A control
# character: legal in no bare or quoted TOML key a repo here would write.
$script:JbTomlSep = [string][char]0x1F

function ConvertTo-JbTomlKey {
    <#
    .SYNOPSIS
        The document key for a table path.
    .EXAMPLE
        ConvertTo-JbTomlKey -Segment dev, winget
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Segment)
    $Segment -join $script:JbTomlSep
}

function Get-JbTomlCodePart {
    <#
    .SYNOPSIS
        A line with its trailing comment removed.
    .DESCRIPTION
        A '#' starts a comment only outside a double-quoted string, so a
        value such as "C#" survives. Escapes inside a string are honoured,
        so \" does not end it.
    .EXAMPLE
        Get-JbTomlCodePart -Line 'a = "x#y"  # note'   # a = "x#y"
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)
    $inString = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($inString) {
            if ($c -eq '\') { $i++ } elseif ($c -eq '"') { $inString = $false }
        } elseif ($c -eq '"') {
            $inString = $true
        } elseif ($c -eq '#') {
            return $Line.Substring(0, $i).TrimEnd()
        }
    }
    $Line.TrimEnd()
}

function Split-JbTomlHeader {
    <#
    .SYNOPSIS
        The segments of a [table] header's inside.
    .DESCRIPTION
        Splits on dots outside double quotes and drops the quotes, so
        'dev.winget."A.B"' is dev, winget, A.B.
    .EXAMPLE
        Split-JbTomlHeader -Text 'dev.winget."A.B"'
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)
    $parts = New-Object System.Collections.Generic.List[string]
    $cur = New-Object System.Text.StringBuilder
    $inString = $false
    foreach ($c in $Text.ToCharArray()) {
        if ($c -eq '"') {
            $inString = -not $inString
        } elseif ($c -eq '.' -and -not $inString) {
            $parts.Add($cur.ToString().Trim())
            [void]$cur.Clear()
        } else {
            [void]$cur.Append($c)
        }
    }
    $parts.Add($cur.ToString().Trim())
    , $parts.ToArray()
}

function Read-JbTomlString {
    <#
    .SYNOPSIS
        Every double-quoted string in a fragment of TOML, unescaped.
    .EXAMPLE
        Read-JbTomlString -Text '["a", "b\"c"]'   # a, then b"c
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $found = [regex]::Matches($Text, '"((?:[^"\\]|\\.)*)"')
    foreach ($m in $found) {
        [regex]::Replace($m.Groups[1].Value, '\\(.)', '$1')
    }
}

function Read-JbToml {
    <#
    .SYNOPSIS
        Parse TOML text, or a TOML file, into a document.
    .DESCRIPTION
        Returns an ordered dictionary: table key (see ConvertTo-JbTomlKey)
        to a dictionary of key to value. A value is a string[] for an array,
        a string for a quoted string, and the raw text for anything else.
        Keys before the first header live in the table with the empty key.
    .PARAMETER Path
        A TOML file.
    .PARAMETER Text
        TOML text, used instead of a file.
    .PARAMETER Strict
        Throw on a line that is neither a header nor KEY = VALUE, on an
        array of tables, and on an array that never closes, naming the line,
        as toml.sh's toml_records refuses them. Without it such lines are
        skipped, as install-deps has always read a manifest.
    .EXAMPLE
        Read-JbToml -Text "[dev.apt]`npackages = ['git']"
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Text')][string]$Text,
        [switch]$Strict
    )
    if ($PSCmdlet.ParameterSetName -eq 'Path') {
        $Text = Get-Content -LiteralPath $Path -Raw
    }
    $doc = [ordered]@{ '' = [ordered]@{} }
    $table = ''
    # Lines of an array whose closing bracket has not arrived yet.
    $pendingKey = $null
    $pending = ''
    $n = 0
    $start = 0
    foreach ($raw in ($Text -split "`r?`n")) {
        $n++
        $line = Get-JbTomlCodePart -Line $raw
        if ($null -ne $pendingKey) {
            $pending += ' ' + $line
            if ($line -match '\]\s*$') {
                $doc[$table][$pendingKey] = @(Read-JbTomlString -Text $pending)
                $pendingKey = $null
            }
            continue
        }
        $line = $line.Trim()
        if ($line -eq '') { continue }
        if ($Strict -and $line.StartsWith('[[')) {
            throw "toml: line ${n}: an array of tables ($line) is not supported"
        }
        if ($line -match '^\[([^\[].*)\]$') {
            $table = ConvertTo-JbTomlKey -Segment (Split-JbTomlHeader -Text $Matches[1])
            if (-not $doc.Contains($table)) { $doc[$table] = [ordered]@{} }
            continue
        }
        if ($line -match '^([A-Za-z0-9_.-]+|"[^"]*")\s*=\s*(.*)$') {
            $key = $Matches[1].Trim('"')
            $value = $Matches[2]
            if ($value.StartsWith('[')) {
                if ($value -match '\]\s*$') {
                    $doc[$table][$key] = @(Read-JbTomlString -Text $value)
                } else {
                    $pendingKey = $key
                    $pending = $value
                    $start = $n
                }
            } elseif ($value.StartsWith('"')) {
                $doc[$table][$key] = @(Read-JbTomlString -Text $value)[0]
            } else {
                $doc[$table][$key] = $value
            }
        } elseif ($Strict) {
            throw "toml: line ${n}: not a table header or KEY = VALUE: $line"
        }
    }
    if ($Strict -and $null -ne $pendingKey) {
        throw "toml: line ${start}: the array $pendingKey never closes"
    }
    $doc
}

function Get-JbTomlArray {
    <#
    .SYNOPSIS
        An array value from a document: nothing when the table or key is
        absent, never an error.
    .DESCRIPTION
        Absent is not an error here because toml.sh's toml_get_array is the
        same: a repo declares [dev.apt] and not [dev.pacman], and "no
        packages for this manager" is an answer.
    .EXAMPLE
        Get-JbTomlArray -Document $doc -Section dev, winget -Key packages
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Document,
        [Parameter(Mandatory)][string[]]$Section,
        [Parameter(Mandatory)][string]$Key
    )
    $t = ConvertTo-JbTomlKey -Segment $Section
    if (-not $Document.Contains($t)) { return @() }
    if (-not $Document[$t].Contains($Key)) { return @() }
    @($Document[$t][$Key])
}
