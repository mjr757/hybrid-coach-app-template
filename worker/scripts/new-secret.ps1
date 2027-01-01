# Creates a random secret, stores it in your Worker (run from the worker folder), and copies it to the clipboard
# so you can paste it once into the other service (e.g. Hevy's webhook header) and your password manager.
# The value is never printed.
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\new-secret.ps1 -Name HEVY_WEBHOOK_TOKEN
param([Parameter(Mandatory = $true)][string]$Name)

$bytes = New-Object byte[] 32
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$value = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')

$value | & 'C:\Program Files\nodejs\npx.cmd' --yes wrangler secret put $Name
if ($LASTEXITCODE -ne 0) { Write-Host "Storing the secret failed; nothing was copied." -ForegroundColor Red; exit 1 }

Set-Clipboard -Value $value
Remove-Variable value, bytes
Write-Host ""
Write-Host "$Name is stored in Cloudflare and copied to your clipboard." -ForegroundColor Green
Write-Host "Paste it where you need it now (and in your password manager), then copy something else to clear the clipboard."
