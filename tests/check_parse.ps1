# Parses every .ps1 in the repo and exits 1 if any has a syntax error.
# Run from anywhere: pwsh -NoProfile -File tests/check_parse.ps1

$repoRoot = Split-Path -Parent $PSScriptRoot
$files    = Get-ChildItem -Path $repoRoot -Recurse -File -Filter '*.ps1'
$failed   = 0

foreach ($file in $files) {
    $tokens      = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors) | Out-Null

    foreach ($parseError in $parseErrors) {
        $failed++
        Write-Output "PARSE ERROR: $($file.Name):$($parseError.Extent.StartLineNumber) $($parseError.Message)"
    }
}

if ($failed -gt 0) {
    exit 1
}

Write-Output "OK: $($files.Count) files parse cleanly"
