[CmdletBinding()]
param(
    [string]$SourceRoot,
    [Parameter(Mandatory = $true)]
    [string]$OutputPath,
    [string]$BaseCommit,
    [string]$TargetCommit,
    [ValidateRange(1000, 200000)]
    [int]$MaxDiffCharacters = 100000
)

$ErrorActionPreference = 'Stop'
$utf8Encoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = $utf8Encoding

# Resolve source repository.
if ([string]::IsNullOrWhiteSpace($SourceRoot)) {
    $SourceRoot = Join-Path `
        (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) `
        'EmbedFAST-SDK'
}

if ([string]::IsNullOrWhiteSpace($SourceRoot) -or
    !(Test-Path -LiteralPath $SourceRoot -PathType Container)) {
    throw "Source repository not found: '$SourceRoot'"
}

# Pipeline mode requires both commit references.
if ([bool]$BaseCommit -ne [bool]$TargetCommit) {
    throw "BaseCommit and TargetCommit must be provided together."
}

if ($BaseCommit -and $BaseCommit -notmatch '^[0-9a-fA-F]{40}$') {
    throw "Invalid BaseCommit: provide a full 40-character hexadecimal commit hash."
}

if ($TargetCommit -and $TargetCommit -notmatch '^[0-9a-fA-F]{40}$') {
    throw "Invalid TargetCommit: provide a full 40-character hexadecimal commit hash."
}

function Invoke-Git {
    param(
        [string[]]$Arguments
    )

    $gitPath = (Get-Command git -CommandType Application -ErrorAction Stop |
        Select-Object -First 1).Source

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $gitPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    foreach ($argument in (@('-C', $SourceRoot) + $Arguments)) {
        [void]$startInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) {
            throw "Could not start Git."
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()

        $output = $stdoutTask.GetAwaiter().GetResult()
        $errorOutput = $stderrTask.GetAwaiter().GetResult()

        if ($process.ExitCode -ne 0) {
            throw "Git command failed: git $($Arguments -join ' ')`n$output$errorOutput"
        }

        if (-not [string]::IsNullOrWhiteSpace($errorOutput)) {
            Write-Warning $errorOutput.TrimEnd()
        }

        if ([string]::IsNullOrEmpty($output)) {
            return @()
        }

        return @($output.TrimEnd([char[]]"`r`n") -split '\r?\n')
    }
    finally {
        $process.Dispose()
    }
}

# Resolve repository root.
$repositoryRoot = (
    Invoke-Git -Arguments @('rev-parse', '--show-toplevel') |
    Select-Object -First 1
).Trim()

if (-not $repositoryRoot) {
    throw "Could not resolve Git repository."
}

# Generate snapshot using the selected comparison mode.
$sections = [System.Collections.Generic.List[string]]::new()

$sections.Add("# EmbedFAST source diff")
$sections.Add("")
$sections.Add("- Repository: ``$repositoryRoot``")

if ($BaseCommit -and $TargetCommit) {

    # Pipeline mode.
    $base = (Invoke-Git -Arguments @(
        'rev-parse', '--verify', "$BaseCommit^{commit}"
    ) | Select-Object -First 1).Trim()

    $target = (Invoke-Git -Arguments @(
        'rev-parse', '--verify', "$TargetCommit^{commit}"
    ) | Select-Object -First 1).Trim()

    # Ensure the target commit is the same as or a descendant of the base commit.
    & git -C $SourceRoot merge-base --is-ancestor $base $target
    $mergeBaseExitCode = $LASTEXITCODE

    if ($mergeBaseExitCode -eq 1) {
        throw "Invalid commit range: Target commit must be the same as or a descendant of the base commit."
    }

    if ($mergeBaseExitCode -ne 0) {
        throw "Unable to validate the relationship between the base and target commits."
    }

    # The target must also belong to the history of the selected SDK branch.
    & git -C $SourceRoot merge-base --is-ancestor $target HEAD
    $targetBranchExitCode = $LASTEXITCODE

    if ($targetBranchExitCode -eq 1) {
        throw "Target commit is not on the checked-out SDK branch."
    }

    if ($targetBranchExitCode -ne 0) {
        throw "Unable to verify that the target commit is on the checked-out SDK branch."
    }

    $comparison = "$base..$target"

    $sections.Add("- Mode: Pipeline")
    $sections.Add("- Base commit: ``$base``")
    $sections.Add("- Target commit: ``$target``")
    $sections.Add("- Comparison: Target commit against base commit.")

    $changedPaths = @(Invoke-Git -Arguments @(
        'diff', '--name-only', $comparison, '--'
    ))
}
else {

    # Local pre-commit mode.
    $sections.Add("- Mode: Local")
    $sections.Add("- Comparison: Staged index against HEAD.")
    $sections.Add("- Unstaged and untracked changes are excluded.")

    $changedPaths = @(Invoke-Git -Arguments @(
        'diff', '--cached', '--name-only',
        'HEAD', '--'
    ))
}

$sections.Add("")

$usefulChangedPaths = @(
    $changedPaths | Where-Object {
        $path = ([string]$_).Replace('\', '/')
        $fileName = [System.IO.Path]::GetFileName($path)
        $isTestFile = $fileName -cmatch '^(Test[^/]*|[^/]*Test(?:s)?)\.cs$'
        $isGeneratedFile = $fileName -match '(?i)\.(?:g|generated|designer)\.cs$|^TemporaryGeneratedFile_'
        [System.IO.Path]::GetExtension($path) -ieq '.cs' -and
        $path -notmatch '(?i)(^|/)(tests?|[^/]+\.tests?)(/|$)|(^|/)(bin|obj|generated)(/|$)' -and
        !$isTestFile -and
        !$isGeneratedFile
    }
)

if ($usefulChangedPaths.Count -eq 0) {
    $sections.Add("No source changes found.")
}
else {
    $sections.Add("## Changed files")
    $sections.Add("")

    foreach ($path in $usefulChangedPaths) {
        $sections.Add("- ``$path``")
    }

    $sections.Add("")
    $sections.Add("## Source patch")
    $sections.Add("")

    # Batch pathspecs to keep each Git command below Windows' command-line limit.
    $pathspecs = @($usefulChangedPaths | ForEach-Object { ":(literal)$_" })
    $pathspecBatches = [System.Collections.Generic.List[string[]]]::new()
    $currentBatch = [System.Collections.Generic.List[string]]::new()
    $currentBatchLength = 0
    $maxBatchArgumentLength = 12000

    foreach ($pathspec in $pathspecs) {
        $argumentLength = $pathspec.Length + 4

        if ($argumentLength -gt $maxBatchArgumentLength) {
            throw "A changed file path is too long to pass to Git: '$pathspec'"
        }

        if ($currentBatch.Count -gt 0 -and
            ($currentBatchLength + $argumentLength) -gt $maxBatchArgumentLength) {
            $pathspecBatches.Add($currentBatch.ToArray())
            $currentBatch = [System.Collections.Generic.List[string]]::new()
            $currentBatchLength = 0
        }

        $currentBatch.Add($pathspec)
        $currentBatchLength += $argumentLength
    }

    if ($currentBatch.Count -gt 0) {
        $pathspecBatches.Add($currentBatch.ToArray())
    }

    if ($BaseCommit -and $TargetCommit) {
        $diffPrefix = @(
            'diff', '--no-ext-diff', '--no-color', '--unified=3',
            $comparison, '--'
        )
    }
    else {
        $diffPrefix = @(
            'diff', '--cached', '--no-ext-diff', '--no-color',
            '--unified=3', 'HEAD', '--'
        )
    }

    $diffLines = [System.Collections.Generic.List[string]]::new()

    foreach ($pathspecBatch in $pathspecBatches) {
        $batchDiff = Invoke-Git -Arguments ($diffPrefix + $pathspecBatch)

        foreach ($line in $batchDiff) {
            $diffLines.Add([string]$line)
        }
    }

    $stagedDiff = $diffLines.ToArray()

    if ($stagedDiff.Count -gt 0) {
        $sections.Add(
            ($stagedDiff -join [Environment]::NewLine)
        )
    }
    else {
        $sections.Add("(No patch available.)")
    }
}

# Fail rather than send an incomplete snapshot to Copilot.
$content = $sections -join [Environment]::NewLine

if ($content.Length -gt $MaxDiffCharacters) {
    throw "Diff snapshot exceeds the $MaxDiffCharacters character limit. Narrow the commit range or increase MaxDiffCharacters."
}

# Create output directory.
$outputDirectory = Split-Path -Parent $OutputPath

if ($outputDirectory -and
    !(Test-Path -LiteralPath $outputDirectory)) {

    New-Item -ItemType Directory `
        -Path $outputDirectory `
        -Force | Out-Null
}

# Write snapshot.
Set-Content `
    -LiteralPath $OutputPath `
    -Value $content `
    -Encoding utf8

Write-Output (Resolve-Path -LiteralPath $OutputPath).Path
