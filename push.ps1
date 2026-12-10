param(
  [string]$Repo,      # owner/name
  [ValidateSet("private", "public")][string]$Visibility
)

$ErrorActionPreference = "Stop"
if (-not $Repo) {
  $Repo = (Read-Host "GitHub repo (owner/name, e.g. yourname/SaveInstancePro)").Trim()
}
$owner, $name = $Repo.Split("/")
if (-not $owner -or -not $name) { throw "Repo must be owner/name" }

if (-not $Visibility) {
  $visInput = (Read-Host "Visibility (public/private) [public - needed for game:HttpGet loadstring]").Trim().ToLower()
  if ($visInput -eq "private") { $Visibility = "private" } else { $Visibility = "public" }
}

$secure = Read-Host -AsSecureString "GitHub PAT (Contents + Administration write)"
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try {
  $token = [Runtime.InteropServices.Marshal]::PtrToStringAuto($ptr)
} finally {
  [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
}
if (-not $token) { throw "GitHub PAT cannot be empty" }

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

$loadstring = ("loadstring(game:HttpGet(`"https://raw.githubusercontent.com/{0}/main/SaveInstancePro.lua`"))()" -f $Repo)
try { Set-Clipboard -Value $loadstring } catch {}

Write-Host ""
Write-Host "loadstring (copied to clipboard):"
Write-Host $loadstring
