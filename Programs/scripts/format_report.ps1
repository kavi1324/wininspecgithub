<#
.SYNOPSIS
    Formats / brands an InSpec HTML report (Optum Windows Standards Report).

.DESCRIPTION
    main.ps1 now calls this exact file directly (via
    Invoke-Command -FilePath, run against the target server) as the last
    step of every InSpec scan - see Invoke-ProcessReport in main.ps1. There
    is no separate copy of this formatting logic anywhere else.

    You can also run it by hand - e.g. to reformat an older report, or to
    test formatting changes without triggering a full scan through the web
    app.

    It is safe to run more than once on the same file: unmatched Replace()
    calls simply do nothing.

.PARAMETER ReportPath
    Full path to the InSpec HTML report file to format.

.PARAMETER Hostname
    Hostname to show in the report header table. Defaults to the local
    computer name.

.EXAMPLE
    .\format_report.ps1 -ReportPath "C:\inspec\reports\SERVER01.html"

.EXAMPLE
    .\format_report.ps1 -ReportPath "C:\inspec\reports\SERVER01_20260723_120000.html" -Hostname "SERVER01"
#>

param(
    [Parameter(Mandatory=$true)]
    [string]$ReportPath,

    [Parameter(Mandatory=$false)]
    [string]$Hostname = $env:COMPUTERNAME, 

    [Parameter(Mandatory=$false)]
    [bool]$PendingReboot = $false
)

if (-not (Test-Path $ReportPath)) {
    Write-Error "Report not found: $ReportPath"
    exit 1
}

# Wait until the file is fully released (e.g. InSpec might still be writing it)
$fileReady = $false
$waitAttempts = 0

do {
    try {
        $stream = [System.IO.File]::Open($ReportPath, 'Open', 'ReadWrite', 'None')
        $stream.Close()
        $fileReady = $true
    }
    catch {
        $fileReady = $false
        Start-Sleep -Milliseconds 500
        $waitAttempts++
    }
} until ($fileReady -or $waitAttempts -ge 40)

if (-not $fileReady) {
    Write-Error "Report file did not release in time: $ReportPath"
    exit 1
}

# Get server details
$OS        = Get-CimInstance Win32_OperatingSystem
$OSCaption = $OS.Caption
$OSVersion = $OS.Version

# Read report
$content = [System.IO.File]::ReadAllText($ReportPath)

# Extract profile version from control output
$ProfileVersion = "Unknown"

if ($content -match 'Optum Windows Standard Profile Version\s+([0-9\.]+)') {
    $ProfileVersion = $matches[1]
}

# Report generation date/time
$ReportDateTime = (Get-Item $ReportPath).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")

# Increase header height
$content = $content.Replace(
    'background: #65C400; color: #fff; height: 4em;',
    'background: #EDED28; color: #000; height: 270px;'
)

# Keep the main Optum report header yellow even when InSpec has failures
$content = $content -replace `
    '(?s)(\?s)?#rspec-header\.failed\s*\{.*?\}', `
    '#rspec-header.failed { color: #000000; background: #EDED28; }'

# Fix header title positioning
$content = $content.Replace(
    'position: absolute;',
    'position: relative;'
)

# Center Passed / Failed / Skipped counters
$content = $content.Replace(
    'padding: 28px 0 0 40%;',
    'padding:0; position:absolute; left:50%; top:4px; transform:translateX(-50%);'
)

# Move summary top right
$content = $content.Replace(
    'padding: 5px 10px;',
    'padding: 10px 15px 0 0; color:black;'
)

# Replace default report title with branded header + details table
$content = $content.Replace(
    '<h1>RSpec Code Examples</h1>',
    @"
<div style='padding:10px 15px 30px 15px;'>

<div style='font-family:Arial;
            font-size:18pt;
            font-weight:bold;
            color:black;
            margin-bottom:10px;'>
Optum Windows Standards Report
</div>

<table style='font-family:Arial;
            font-size:11pt;
            color:black;
            border-collapse:collapse;
            margin-top:5px;'>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Hostname:</td>
<td style='padding:4px 0;'>$Hostname</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Profile:</td>
<td style='padding:4px 0;'>optum_windows_standard_profile</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Profile Version:</td>
<td style='padding:4px 0;'>$ProfileVersion</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Operating System:</td>
<td style='padding:4px 0;'>$OSCaption</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>OS Version:</td>
<td style='padding:4px 0;'>$OSVersion</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Generated On:</td>
<td style='padding:4px 0;'>$ReportDateTime</td>
</tr>

<tr>
<td style='width:180px;font-weight:bold;padding:4px 0;'>Pending Windows Reboot:</td>

<td style='padding:4px 0;'>
$(if ($PendingReboot) {
"<span style='color:red;font-weight:bold;'>FAIL - Restart Required</span>"
}
else {
"<span style='color:green;font-weight:bold;'>PASS</span>"
})
</td>

</tr>

</table>

<div style='height:20px;'></div>

</div>
"@
)

# Change "Pending" wording to "Skipped"
$content = $content.Replace("Pending</label>","Skipped</label>")
$content = $content.Replace(" pending"," skipped")
$content = $content.Replace("PENDING:","SKIPPED:")

# Format report summary as separate lines
# Failure count is red only when failures are greater than 0

$content = $content -replace `
    'document\.getElementById\(["'']totals["'']\)\.innerHTML = "(\d+) examples, (\d+) failures, (\d+) skipped";', `
    'var exampleCount = $1; var failureCount = $2; var skippedCount = $3; var failureColor = (parseInt(failureCount) > 0) ? "red" : "black"; document.getElementById("totals").innerHTML = exampleCount + " examples<br>" + "<span style=\"color:" + failureColor + ";\">" + failureCount + " failures</span><br>" + skippedCount + " skipped";'

# Save report
[System.IO.File]::WriteAllText($ReportPath, $content)

Write-Host "Report updated successfully: $ReportPath"
