param(
  [Parameter(Mandatory = $true)][string]$Repo,      # owner/name
  [ValidateSet("private", "public")][string]$Visibility = "private"
)

$ErrorActionPreference = "Stop"
$owner, $name = $Repo.Split("/")
if (-not $owner -or -not $name) { throw "Repo must be owner/name" }

$secure = Read-Host -AsSecureString "GitHub PAT (Contents + Administration write)"
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try {
  $token = [Runtime.InteropServices.Marshal]::PtrToStringAuto($ptr)
} finally {
  [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
}

$headers = @{
  Authorization          = "Bearer $token"
  Accept                 = "application/vnd.github+json"
  "User-Agent"           = "saveinstance-pro"
  "X-GitHub-Api-Version" = "2022-11-28"
}

try {
  Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$name" -Headers $headers | Out-Null
  Write-Host "repo exists: $owner/$name"
} catch {
  $body = @{ name = $name; private = ($Visibility -eq "private") } | ConvertTo-Json
  Invoke-RestMethod -Uri "https://api.github.com/user/repos" -Headers $headers -Method Post -Body $body -ContentType "application/json" | Out-Null
  Write-Host "repo created: $owner/$name ($Visibility)"
}

git remote remove origin 2>$null | Out-Null
git remote add origin "https://$owner`:$token@github.com/$owner/$name.git"
git push -u origin HEAD:main
git remote set-url origin "https://github.com/$owner/$name.git"

Write-Host ""
Write-Host "loadstring:"
Write-Host ("loadstring(game:HttpGet(`"https://raw.githubusercontent.com/{0}/main/SaveInstancePro.lua`"))()" -f $Repo)
