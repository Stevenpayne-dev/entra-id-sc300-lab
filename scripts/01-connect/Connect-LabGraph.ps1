#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication

<#
.SYNOPSIS
    Connects to Microsoft Graph for the SC-300 lab tenant using only the
    delegated scopes the chosen task needs, and verifies WHO signed in.

.DESCRIPTION
    Least privilege, applied to scripting: each task requests its own
    minimal scope set instead of reusing broad permissions.

    Delegated permissions are the INTERSECTION of:
      1. the scopes granted to this session, and
      2. the signed-in user's Entra role.

    Identity check: Get-MgContext can leave the Account field blank
    (seen with personal Microsoft account admins). So after connecting,
    the script asks Graph directly who the signed-in user is (/me) and
    refuses to continue if it's the emergency access account.

    The emergency account's UPN is read from an environment variable,
    not hard-coded, so the identifier never lands in the public repo.

.PARAMETER Task
    ReadOnly    - read users, groups, and directory role assignments
    ManageUsers - update existing users (e.g. set usage location)
    BulkUsers   - create users and add them to groups

.PARAMETER TenantId
    Tenant to connect to. Pinned so the script can't run against a
    different (e.g. work) tenant by accident.

.PARAMETER BlockedUpn
    UPN that must never be used for routine work. Defaults to the
    LAB_EMERGENCY_UPN environment variable.

.EXAMPLE
    .\Connect-LabGraph.ps1 -Task ReadOnly
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('ReadOnly', 'ManageUsers', 'BulkUsers')]
    [string]$Task,

    [string]$TenantId = 'paynecyberoutlook.onmicrosoft.com',

    [string]$BlockedUpn = $env:LAB_EMERGENCY_UPN
)

$ErrorActionPreference = 'Stop'

# Minimum delegated scopes per task.
# Every set includes a User.* scope, which also permits reading /me.
$scopeMap = @{
    ReadOnly    = @('User.Read.All', 'Group.Read.All', 'RoleManagement.Read.Directory')
    ManageUsers = @('User.ReadWrite.All')
    BulkUsers   = @('User.ReadWrite.All', 'GroupMember.ReadWrite.All')
}
$requested = $scopeMap[$Task]

if (-not $BlockedUpn) {
    Write-Warning 'LAB_EMERGENCY_UPN is not set, so the emergency-account guard is OFF for this run.'
}

# Start clean so a previous session's token isn't silently reused
if (Get-MgContext) {
    Disconnect-MgGraph | Out-Null
    Write-Host 'Disconnected previous Graph session.' -ForegroundColor DarkGray
}

Write-Host "Connecting to $TenantId for task '$Task'" -ForegroundColor Cyan
Write-Host "Requesting scopes: $($requested -join ', ')"

Connect-MgGraph -TenantId $TenantId -Scopes $requested -NoWelcome

$ctx = Get-MgContext
if (-not $ctx) {
    throw 'Connection failed: no Microsoft Graph context was created.'
}

# --- Identity check: ask Graph who actually signed in ---
try {
    $me = Invoke-MgGraphRequest -Method GET `
        -Uri 'v1.0/me?$select=id,displayName,userPrincipalName' -OutputType PSObject
}
catch {
    Disconnect-MgGraph | Out-Null
    throw "Connected, but could not identify the signed-in user (/me failed): $($_.Exception.Message). Disconnected for safety."
}

if ($BlockedUpn -and $me.userPrincipalName -ieq $BlockedUpn) {
    Disconnect-MgGraph | Out-Null
    throw "Signed in as the EMERGENCY ACCESS account ($($me.displayName)). Routine work is not allowed with this account. Session disconnected. Sign in as your normal admin."
}

# --- Scope check: requested vs. what the token actually carries ---
$standard = @('openid', 'profile', 'offline_access', 'email')
$missing  = $requested   | Where-Object { $_ -notin $ctx.Scopes }
$extra    = $ctx.Scopes  | Where-Object { $_ -notin $requested -and $_ -notin $standard }

Write-Host ''
Write-Host 'Connected.' -ForegroundColor Green
[pscustomobject]@{
    SignedInAs = $me.displayName
    UPN        = $me.userPrincipalName
    ObjectId   = $me.id
    TenantId   = $ctx.TenantId
    Task       = $Task
    Scopes     = ($ctx.Scopes | Sort-Object) -join ', '
} | Format-List

if ($missing) {
    Write-Warning "Requested but NOT granted: $($missing -join ', '). Commands needing these will fail with 403."
}
if ($extra) {
    Write-Warning ("Token carries scopes beyond this task: $($extra -join ', '). " +
        'Delegated tokens include every scope previously consented for this app and user.')
}

Write-Host 'Confirm SignedInAs is who you expect before running anything else.' -ForegroundColor Yellow
Write-Host 'When finished: Disconnect-MgGraph' -ForegroundColor DarkGray
