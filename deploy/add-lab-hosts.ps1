# Point pam.telesom.com at the lab API (until internal DNS is updated).
# Must run as Administrator.
#Requires -RunAsAdministrator
$hostsPath = "$env:Windir\System32\drivers\etc\hosts"
$line = "10.9.0.197 pam.telesom.com"
$lines = Get-Content -LiteralPath $hostsPath
$found = $false
$out = foreach ($l in $lines) {
    if ($l -match '\bpam\.telesom\.com\b') { $found = $true; $line } else { $l }
}
if (-not $found) { $out += "# ServerDesk lab"; $out += $line }
Set-Content -LiteralPath $hostsPath -Value $out -Encoding ascii
Write-Host "Updated hosts. Test: ping pam.telesom.com"