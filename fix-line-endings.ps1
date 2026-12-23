# Fix Windows CRLF line endings to Unix LF for all shell scripts
# Run this on Windows before transferring files to Ubuntu

$files = @(
    "run.sh",
    "setup.sh",
    "start.sh",
    "stop.sh",
    "autorun.sh",
    "clear.sh",
    "fix.sh",
    "kill.sh",
    "kill-others.sh",
    "redo.sh"
)

foreach ($file in $files) {
    $path = Join-Path $PSScriptRoot $file
    if (Test-Path $path) {
        Write-Host "Converting $file to Unix line endings..."
        $content = Get-Content $path -Raw
        $content = $content -replace "`r`n", "`n"
        [System.IO.File]::WriteAllText($path, $content)
        Write-Host "  ✓ $file converted"
    } else {
        Write-Host "  ⊗ $file not found, skipping"
    }
}

Write-Host ""
Write-Host "Done! All shell scripts now have Unix (LF) line endings."
Write-Host "Transfer the files to Ubuntu and run again."
