param(
    [Parameter(Mandatory=$true)]
    [string]$ComputerName,

    [Parameter(Mandatory=$true)]
    [string]$Username,

    [Parameter(Mandatory=$true)]
    [string]$Password,

    [Parameter(Mandatory=$true)]
    [string]$ReportPath,

    [Parameter(Mandatory=$true)]
    [string]$Filename
)

$securePassword = ConvertTo-SecureString $Password -AsPlainText -Force
$credential = New-Object System.Management.Automation.PSCredential ($Username, $securePassword)

try {
    $scriptBlock = {
        param($Path, $File)

        $fullPath = Join-Path $Path $File

        if (Test-Path $fullPath) {
            Get-Content -Path $fullPath -Raw -Encoding UTF8
        }
        else {
            $null
        }
    }

    $result = Invoke-Command `
        -ComputerName $ComputerName `
        -Credential $credential `
        -ScriptBlock $scriptBlock `
        -ArgumentList $ReportPath, $Filename `
        -ErrorAction Stop

    Write-Output $result
}
catch {
    Write-Error "Failed to retrieve report: $_"
    exit 1
}