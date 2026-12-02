# Trust ServerDesk lab nginx cert (SAN: pam.telesom.com). Run once per operator PC.
# Requires: copy serverdesk-lab-ca.crt from the API host (~/serverdesk/serverdesk-lab-ca.crt).
param(
    [string]$CertPath = (Join-Path $PSScriptRoot "certs/serverdesk-lab-ca.crt")
)

if (-not (Test-Path -LiteralPath $CertPath)) {
    Write-Error "Missing $CertPath — run: scp tlsadmin@10.9.0.197:~/serverdesk/serverdesk-lab-ca.crt $CertPath"
    exit 1
}
certutil -addstore -user Root $CertPath
Write-Host "Installed lab cert into Current User -> Trusted Root."
Write-Host "If https://pam.telesom.com still fails to connect, add to hosts (Admin PowerShell):"
Write-Host "  10.9.0.197  pam.telesom.com"