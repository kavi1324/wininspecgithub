param(
    [Parameter(Mandatory=$true)]
    [string]$ComputerName,

    [Parameter(Mandatory=$true)]
    [string]$Username,

    [Parameter(Mandatory=$true)]
    [string]$Password,

    [Parameter(Mandatory=$true)]
    [string]$ReportPath
)

$securePassword = ConvertTo-SecureString $Password -AsPlainText -Force
$credential = New-Object System.Management.Automation.PSCredential ($Username, $securePassword)

try {
    $scriptBlock = {
        param($Path)

        if (Test-Path $Path) {
            Get-ChildItem -Path $Path -Filter "*.html" |
            Select-Object Name, Length, LastWriteTime |
            ConvertTo-Json
        }
        else {
            @() | ConvertTo-Json
        }
    }

    $result = Invoke-Command `
        -ComputerName $ComputerName `
        -Credential $credential `
        -ScriptBlock $scriptBlock `
        -ArgumentList $ReportPath `
        -ErrorAction Stop

    Write-Output $result
}
catch {
    Write-Error "Failed to connect to remote computer: $_"
    exit 1
}