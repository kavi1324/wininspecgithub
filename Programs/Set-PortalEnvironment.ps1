<#
.SYNOPSIS
  One-time helper that stores the portal's credentials as environment variables.

.DESCRIPTION
  Prompts for the secrets (input is hidden) and saves them as persistent
  environment variables so main.ps1 can read them - nothing is written to
  source code, database.json or the logs.

  Run this AS THE ACCOUNT THAT RUNS THE PORTAL (the account used by the
  scheduled task / watchdog) when using -Scope User (recommended: only that
  account can read them).

  -Scope Machine makes them visible to every local user and process on the
  server - use only if the portal runs as SYSTEM.

  After running, RESTART the portal/watchdog scheduled task so the new values
  are picked up (environment variables are read when a process starts).

.EXAMPLE
  .\Set-PortalEnvironment.ps1
  .\Set-PortalEnvironment.ps1 -Scope Machine   # elevated PowerShell required
#>
param(
    [ValidateSet('User','Machine')]
    [string]$Scope = 'User'
)

$ErrorActionPreference = 'Stop'

function ConvertTo-PlainText([System.Security.SecureString]$Secure) {
    [System.Net.NetworkCredential]::new('', $Secure).Password
}

function Set-PortalVariable([string]$Name, [string]$Value) {
    [Environment]::SetEnvironmentVariable($Name, $Value, $Scope)
    Write-Host "  saved $Name ($Scope scope)"
}

Write-Host "Setting portal environment variables for scope: $Scope"
Write-Host "Running as: $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Write-Host "Press Enter to skip any value you do not want to change."
Write-Host ""

# --- Required: Automate token ---
$token = Read-Host "AUTOMATE_TOKEN (hidden)" -AsSecureString
if ($token.Length -gt 0) { Set-PortalVariable 'AUTOMATE_TOKEN' (ConvertTo-PlainText $token) }

# --- Optional: non-secret Automate settings ---
$url  = Read-Host "AUTOMATE_URL  (e.g. https://automate.example.com)"
if ($url)  { Set-PortalVariable 'AUTOMATE_URL'  $url }
$user = Read-Host "AUTOMATE_USER"
if ($user) { Set-PortalVariable 'AUTOMATE_USER' $user }

# --- Optional: default target-server credentials ---
$tsUser = Read-Host "Testserver_USERNAME (optional default for the web form)"
if ($tsUser) { Set-PortalVariable 'Testserver_USERNAME' $tsUser }
$tsPass = Read-Host "Testserver_PASSWORD (optional, hidden)" -AsSecureString
if ($tsPass.Length -gt 0) { Set-PortalVariable 'Testserver_PASSWORD' (ConvertTo-PlainText $tsPass) }

Write-Host ""
Write-Host "Done. Restart the portal / scheduled task so it picks up the new values."
