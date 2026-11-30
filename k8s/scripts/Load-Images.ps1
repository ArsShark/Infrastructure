<#
.SYNOPSIS
  Loads the images from the local Docker into minikube.

.DESCRIPTION
  The cluster uses images that already exist on this machine, so a start needs no internet and no
  login to GHCR. The images of the databases and of Kafka are loaded when minikube does not have
  them; the images of the applications (name:dev, built with "docker build -t <name>:dev ." in
  the repository of the service) are loaded every time and replace the image of the same name:
  rebuild an image, load it again, then "kubectl rollout restart deployment/<name>".

.PARAMETER Set
  data  postgres, mongo, redis and kafka
  apps  the five applications
  all   both (the default)

.PARAMETER Only
  Load only these images of the selected set, for example after a rebuild of one service:
  .\Load-Images.ps1 -Set apps -Only user-service:dev
#>
[CmdletBinding()]
param(
  [ValidateSet('data', 'apps', 'all')]
  [string]$Set = 'all',
  [string[]]$Only = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$dataImages = @('postgres:18', 'mongo:8', 'redis:7', 'apache/kafka:4.2.0')
$appImages = @(
  'api-gateway:dev', 'authentication-service:dev', 'user-service:dev',
  'order-service:dev', 'payment-service:dev'
)

$context = (kubectl config current-context)
if ($context -ne 'minikube') { throw "The current kubectl context is '$context', not 'minikube'." }

$wanted = @()
if ($Set -eq 'data' -or $Set -eq 'all') { $wanted += $dataImages | ForEach-Object { @{ Name = $_; Always = $false } } }
if ($Set -eq 'apps' -or $Set -eq 'all') { $wanted += $appImages | ForEach-Object { @{ Name = $_; Always = $true } } }

if ($Only.Count -gt 0) {
  $wanted = @($wanted | Where-Object { $Only -contains $_.Name })
  if ($wanted.Count -eq 0) { throw 'None of the names in -Only is in the selected set.' }
}

$missing = @()
foreach ($image in $wanted) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker image inspect $image.Name --format '{{.Id}}' 2>$null | Out-Null
    $found = ($LASTEXITCODE -eq 0)
  } finally {
    $ErrorActionPreference = $previous
  }
  if (-not $found) { $missing += $image.Name }
}
if ($missing.Count -gt 0) {
  throw ("These images are not in the local Docker: " + ($missing -join ', ') +
    ". Pull or build them first.")
}

$loaded = @(minikube image ls)
foreach ($image in $wanted) {
  $present = $loaded | Where-Object { $_ -eq $image.Name -or $_ -eq "docker.io/library/$($image.Name)" -or $_ -eq "docker.io/$($image.Name)" }
  if ($present -and -not $image.Always) {
    Write-Host ("already in minikube: {0}" -f $image.Name)
    continue
  }
  Write-Host ("loading {0} ..." -f $image.Name)
  minikube image load $image.Name
  if ($LASTEXITCODE -ne 0) { throw ("minikube could not load {0}." -f $image.Name) }
}
Write-Host 'Done.'
