# One check for the whole repo: builds the solution, runs its tests, and ends with ONE line saying
# PASS or FAIL. Detail is printed (above that line) only for a step that failed, so a session or a
# git pre-commit hook reads one line instead of a build log. Exit code 0 on pass, 1 on fail, 2 when
# the check itself could not run (no solution found).
#
# The same file works unchanged in every repo: it finds the solution (.slnx, else .sln) in the
# folder above tools\, wherever the repo is.
#
#   -Format      also runs dotnet format --verify-no-changes
#   -Ascii       also scans text files for the characters the writing rules ban: dash glyphs, smart
#                quotes, the ellipsis glyph, non-breaking spaces (same list as the ascii hook)
#   -Conventions also scans for the csharp.md rules an analyzer cannot see: #region outside test
#                projects, test projects not named Tests.*, xunit or NUnit instead of MSTest, a
#                RootNamespace that differs from the project name, and more than one top-level
#                class, record or struct in a file (test projects excepted)
#   -ShipShape   also runs the ShipShapeCode CLI and fails on a High or Critical finding; skipped
#                (and said so) when the CLI is not built. It uses the CLI as last built: rebuild it
#                in the ShipShapeCode repo first if its rules changed.
#   -Configuration  Debug by default
#
# If the repo has its own tools\Check\check.ps1, that runs the build and test steps (it knows the
# repo's test projects and what locks them), and the switches above still apply on top of it.
#
# Run from anywhere:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\check.ps1 [-Format] [-Ascii] [-Conventions] [-ShipShape]
#
# Output, last line:
#   PASS Name: build, tests (567), format (4.2s)
#   FAIL Name: tests (2 failed); ok: build (9.8s)
#   PASS Name: build, tests (567); skipped: shipshape (CLI not built) (6.1s)

param(
    [switch]$Format,
    [switch]$Ascii,
    [switch]$Conventions,
    [switch]$ShipShape,
    [string]$Configuration = 'Debug'
)

$ErrorActionPreference = 'Continue'
$started = Get-Date
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$solution = @(Get-ChildItem -Path $repo -Filter '*.slnx' -File) + @(Get-ChildItem -Path $repo -Filter '*.sln' -File)
if ($solution.Count -eq 0) {
    Write-Output "FAIL $(Split-Path $repo -Leaf): no .slnx or .sln in $repo"
    exit 2
}
$match = @($solution | Where-Object { $_.BaseName -eq (Split-Path $repo -Leaf) })
if ($match.Count -gt 0) { $solution = $match }
$solutionPath = $solution[0].FullName
$name = $solution[0].BaseName

$passed = New-Object System.Collections.Generic.List[string]
$failed = New-Object System.Collections.Generic.List[string]
$skipped = New-Object System.Collections.Generic.List[string]

# Runs a command line through cmd so stderr merges into the output without PowerShell turning it
# into error records (Windows PowerShell 5.1 does that), and returns the lines. The exit code is
# left in $script:exitCode.
function Invoke-Native([string]$commandLine) {
    $lines = cmd /c "$commandLine 2>&1"
    $script:exitCode = $LASTEXITCODE
    return @($lines | ForEach-Object { "$_" })
}

# Prints each distinct line once (repo path stripped, the trailing [project] MSBuild adds removed).
function Show-Lines($lines, [int]$limit = 20) {
    $seen = @{}
    $shown = 0
    foreach ($line in $lines) {
        $text = ($line -replace '\s+\[[^\]]+\.\w+proj\]$', '').Replace("$repo\", '').Trim()
        if (-not $text -or $seen.ContainsKey($text)) { continue }
        $seen[$text] = $true
        if ($shown -ge $limit) { Write-Output '... and more'; break }
        Write-Output $text
        $shown++
    }
}

function Test-Locked($lines) {
    if (@($lines | Where-Object { $_ -match 'being used by another process|MSB3021|MSB3027' }).Count -gt 0) {
        Write-Output 'A file is locked, probably Visual Studio, Godot or another build. Not retrying.'
    }
}

$builtOk = $false
$ownCheck = Join-Path $repo 'tools\Check\check.ps1'

if (Test-Path $ownCheck) {
    # The repo's own check does the build and the tests, and prints only what went wrong.
    $out = Invoke-Native "powershell -NoProfile -ExecutionPolicy Bypass -File `"$ownCheck`""
    if ($script:exitCode -eq 0) {
        $last = @($out | Where-Object { $_ -match '^OK:' } | Select-Object -Last 1)
        if ($last.Count -gt 0) { $passed.Add(($last[0] -replace '^OK:\s*', '')) } else { $passed.Add('build, tests') }
        $builtOk = $true
    }
    else {
        Show-Lines $out 40
        $failed.Add('build/tests (tools\Check)')
    }
}
else {
    # A Visual Studio extension has to be built by Visual Studio's MSBuild; dotnet build cannot.
    $buildCommand = "dotnet build `"$solutionPath`" -c $Configuration -nologo -v q"
    $vsix = @(Get-ChildItem -Path $repo -Filter '*.vsixmanifest' -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(bin|obj)\\' })
    if ($vsix.Count -gt 0) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        $msbuild = $null
        if (Test-Path $vswhere) {
            $msbuild = @(& $vswhere -latest -prerelease -requires Microsoft.Component.MSBuild -find 'MSBuild\**\Bin\MSBuild.exe') | Select-Object -First 1
        }
        if ($msbuild) { $buildCommand = "`"$msbuild`" `"$solutionPath`" -restore -p:Configuration=$Configuration -nologo -v:q" }
    }
    $out = Invoke-Native $buildCommand
    if ($script:exitCode -eq 0) {
        $passed.Add('build')
        $builtOk = $true
    }
    else {
        $errors = @($out | Where-Object { $_ -match '\berror\s+[A-Za-z]+\d+' })
        if ($errors.Count -eq 0) { $errors = $out }
        Show-Lines $errors
        Test-Locked $out
        $failed.Add('build')
    }

    if ($builtOk) {
        # Failed tests' details come only at minimal verbosity.
        $out = Invoke-Native "dotnet test `"$solutionPath`" -c $Configuration --no-build -nologo -v m"
        $testCode = $script:exitCode
        $total = 0
        foreach ($line in $out) {
            if ($line -match '^(Passed|Failed)!.*Passed:\s+(\d+)') { $total += [int]$Matches[2] }
            elseif ($line -match '^\s*total:\s*(\d+)') { $total += [int]$Matches[1] }
        }
        if ($testCode -eq 0) {
            if ($total -gt 0) { $passed.Add("tests ($total)") } else { $passed.Add('tests (none)') }
        }
        else {
            $failedTests = @($out | Where-Object { $_ -match '^\s*(Failed|failed) \S' })
            Show-Lines $failedTests 15
            if ($failedTests.Count -eq 0) { Show-Lines $out 15 }
            $failed.Add("tests ($($failedTests.Count) failed)")
        }
    }
}

if ($Format) {
    if (-not $builtOk) { $skipped.Add('format (build failed)') }
    else {
        $out = Invoke-Native "dotnet format `"$solutionPath`" --verify-no-changes --no-restore -v q"
        if ($script:exitCode -eq 0) { $passed.Add('format') }
        else {
            Show-Lines $out
            $failed.Add('format')
        }
    }
}

if ($Ascii) {
    # Built from code points so this file stays plain ASCII.
    $banned = @{
        0x2014 = 'em dash'; 0x2013 = 'en dash'; 0x2012 = 'figure dash'; 0x2015 = 'horizontal bar'
        0x2212 = 'minus sign'; 0x2018 = 'smart quote'; 0x2019 = 'smart quote'; 0x201C = 'smart quote'
        0x201D = 'smart quote'; 0x2026 = 'ellipsis glyph'; 0x00A0 = 'non-breaking space'
    }
    $extensions = '.cs', '.md', '.ps1', '.json', '.xaml', '.csproj', '.props', '.targets', '.slnx', '.sln', '.yml', '.yaml', '.txt', '.razor', '.html', '.css', '.js', '.gdshader', '.tscn', '.cfg'
    $files = @()
    $git = Invoke-Native "git -C `"$repo`" ls-files -co --exclude-standard"
    if ($script:exitCode -eq 0) {
        $files = @($git | Where-Object { $extensions -contains [System.IO.Path]::GetExtension($_).ToLowerInvariant() })
    }
    if ($files.Count -eq 0) { $skipped.Add('ascii (not a git repo)') }
    else {
        $hits = New-Object System.Collections.Generic.List[string]
        foreach ($file in $files) {
            $full = Join-Path $repo $file
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $lineNumber = 0
            foreach ($line in [System.IO.File]::ReadLines($full, [System.Text.Encoding]::UTF8)) {
                $lineNumber++
                $names = @()
                foreach ($ch in $line.ToCharArray()) {
                    if ($banned.ContainsKey([int]$ch) -and $names -notcontains $banned[[int]$ch]) { $names += $banned[[int]$ch] }
                }
                if ($names.Count -gt 0) { $hits.Add("${file}:${lineNumber} ($($names -join ', '))") }
            }
        }
        if ($hits.Count -eq 0) { $passed.Add('ascii') }
        else {
            Show-Lines $hits 20
            if ($hits.Count -gt 20) { Write-Output "$($hits.Count) lines in all" }
            $failed.Add("ascii ($($hits.Count) lines)")
        }
    }
}

if ($Conventions) {
    $git = Invoke-Native "git -C `"$repo`" ls-files -co --exclude-standard"
    if ($script:exitCode -ne 0) { $skipped.Add('conventions (not a git repo)') }
    else {
        $generated = '.g.cs', '.g.i.cs', '.designer.cs', '.generated.cs'
        $files = @($git | Where-Object {
            $rel = $_.Replace('\', '/')
            $lower = $rel.ToLowerInvariant()
            if ($rel -match '(^|/)(bin|obj|tools|Migrations)/') { return $false }
            foreach ($suffix in $generated) { if ($lower.EndsWith($suffix)) { return $false } }
            return $true
        } | ForEach-Object { $_.Replace('\', '/') })
        $hits = New-Object System.Collections.Generic.List[string]

        # Test projects: a folder holding Tests.*.csproj, or a csproj that references a test framework.
        $testDirs = New-Object System.Collections.Generic.List[string]
        $frameworkPattern = '(Include|Sdk)\s*=\s*"(Microsoft\.NET\.Test\.Sdk|MSTest|xunit|NUnit)'
        foreach ($file in @($files | Where-Object { $_.EndsWith('.csproj', [System.StringComparison]::OrdinalIgnoreCase) })) {
            $full = Join-Path $repo $file
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $text = [System.IO.File]::ReadAllText($full)
            $projectName = [System.IO.Path]::GetFileNameWithoutExtension($file)
            $isTests = $projectName.StartsWith('Tests.', [System.StringComparison]::Ordinal)
            $isTestProject = $isTests -or ($text -match $frameworkPattern)
            if ($isTestProject) {
                $dir = ''
                if ($file.Contains('/')) { $dir = $file.Substring(0, $file.LastIndexOf('/') + 1) }
                $testDirs.Add($dir)
                if (-not $isTests) { $hits.Add("${file} (test project not named Tests.*)") }
                if ($text -match '(?i)Include\s*=\s*"(xunit|NUnit)[^"]*"') { $hits.Add("${file} (references $($Matches[1]); the standard is MSTest)") }
            }
            $rootNamespace = [regex]::Match($text, '<RootNamespace>\s*([^<]*?)\s*</RootNamespace>')
            if ($rootNamespace.Success -and $rootNamespace.Groups[1].Value -notmatch '\$\(') {
                # The default root namespace is the project name, whatever AssemblyName says.
                if ($rootNamespace.Groups[1].Value -cne $projectName) {
                    $hits.Add("${file} (RootNamespace $($rootNamespace.Groups[1].Value) is not the project name $projectName)")
                }
            }
        }

        $regionPattern = '^\s*#\s*region\b'
        $typePattern = '^(?<indent>[ \t]*)(?:(?:public|internal|private|protected|static|sealed|abstract|partial|readonly|ref|unsafe|file|new)\s+)*(?:class|record\s+class|record\s+struct|record|struct)\s+\w+'
        foreach ($file in @($files | Where-Object { $_.EndsWith('.cs', [System.StringComparison]::OrdinalIgnoreCase) })) {
            $full = Join-Path $repo $file
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $inTests = $false
            foreach ($dir in $testDirs) {
                if ($dir -eq '' -or $file.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase)) { $inTests = $true; break }
            }
            if ($inTests) { continue }

            $lines = [System.IO.File]::ReadAllLines($full)
            $fileScoped = $false
            foreach ($line in $lines) {
                if ($line -match '^namespace\s+[\w.]+\s*;') { $fileScoped = $true; break }
            }
            $blockNamespace = (-not $fileScoped) -and (@($lines | Where-Object { $_ -match '^namespace\s+[\w.]+\s*(\{.*)?$' }).Count -gt 0)

            $inComment = $false
            $types = New-Object System.Collections.Generic.List[string]
            $secondLine = 0
            $lineNumber = 0
            foreach ($raw in $lines) {
                $lineNumber++
                $line = $raw
                if ($inComment) {
                    $end = $line.IndexOf('*/')
                    if ($end -lt 0) { continue }
                    $line = $line.Substring($end + 2)
                    $inComment = $false
                }
                $line = [regex]::Replace($line, '/\*.*?\*/', ' ')
                $start = $line.IndexOf('/*')
                if ($start -ge 0) { $line = $line.Substring(0, $start); $inComment = $true }
                if ($line -match '^\s*//') { continue }

                if ($line -match $regionPattern) { $hits.Add("${file}:${lineNumber} (#region)"); continue }

                $m = [regex]::Match($line, $typePattern)
                if (-not $m.Success) { continue }
                $indent = $m.Groups['indent'].Value
                if ($blockNamespace) { $topLevel = ($indent -eq '    ' -or $indent -eq "`t") } else { $topLevel = ($indent.Length -eq 0) }
                if ($topLevel) {
                    $types.Add(($m.Value.Trim() -split '\s+' | Select-Object -Last 1))
                    if ($types.Count -eq 2) { $secondLine = $lineNumber }
                }
            }
            if ($types.Count -gt 1) { $hits.Add("${file}:${secondLine} ($($types.Count) top-level types: $($types -join ', '))") }
        }

        if ($hits.Count -eq 0) { $passed.Add('conventions') }
        else {
            Show-Lines $hits 20
            if ($hits.Count -gt 20) { Write-Output "$($hits.Count) findings in all" }
            $failed.Add("conventions ($($hits.Count) findings)")
        }
    }
}

if ($ShipShape) {
    $cli = Get-ChildItem 'D:\Development\Active\Percogna\ShipShapeCode\ShipShapeCode.Cli\bin\Release\*\shipshape.exe' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $cli) { $skipped.Add('shipshape (CLI not built)') }
    else {
        $out = Invoke-Native "`"$($cli.FullName)`" `"$solutionPath`" --exclude-tests --skip-history --quiet --fail-on High"
        if ($script:exitCode -eq 0) { $passed.Add('shipshape') }
        else {
            if ($script:exitCode -eq 1) {
                # Only the gating findings: the rule line and the message under it.
                $gating = foreach ($i in 0..($out.Count - 1)) {
                    if ($out[$i] -match '^(High|Critical)\s') { $out[$i]; if ($i + 1 -lt $out.Count) { $out[$i + 1] } }
                }
                Show-Lines $gating 20
                $failed.Add('shipshape (High or Critical findings)')
            }
            else { $failed.Add("shipshape (tool failure, exit $($script:exitCode))") }
        }
    }
}

$seconds = '{0:0.0}s' -f ((Get-Date) - $started).TotalSeconds
$tail = ''
if ($skipped.Count -gt 0) { $tail = "; skipped: $($skipped -join ', ')" }

if ($failed.Count -gt 0) {
    $ok = ''
    if ($passed.Count -gt 0) { $ok = "; ok: $($passed -join ', ')" }
    Write-Output "FAIL ${name}: $($failed -join ', ')$ok$tail ($seconds)"
    exit 1
}
Write-Output "PASS ${name}: $($passed -join ', ')$tail ($seconds)"
exit 0
