<#
.SYNOPSIS
  Applies the manifests of the system to the cluster, one stage at a time, and waits for them.

.DESCRIPTION
  Stage "data" applies the namespace, the ConfigMaps and the data layer (three PostgreSQL
  databases, MongoDB, Kafka, Redis) and waits until every pod is ready.

  Stage "apps" applies the five applications and the Ingress and waits until every Deployment is
  available. It needs the data layer, the Secrets and the images of the applications in minikube.

  Stage "all" (the default) runs both, in this order. Waiting for the data layer before the
  applications start keeps them from crash-looping while their database is still starting.

  Before the first run: scripts\New-Secrets.ps1 (the Secrets) and scripts\Load-Images.ps1 (the
  images). Running a stage again is safe: unchanged objects stay as they are.

.PARAMETER Stage
  data, apps or all.

.PARAMETER TimeoutSeconds
  How long to wait for each stage to become ready.
#>
[CmdletBinding()]
param(
  [ValidateSet('data', 'apps', 'all')]
  [string]$Stage = 'all',
  [int]$TimeoutSeconds = 600
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$namespace = 'e-commerce'
$root = Join-Path $PSScriptRoot '..'

$context = (kubectl config current-context)
if ($context -ne 'minikube') { throw "The current kubectl context is '$context', not 'minikube'." }

# True when the kubectl command succeeds. The error output is dropped on purpose; Windows
# PowerShell 5.1 would turn it into an exception while ErrorActionPreference is Stop.
function Test-Kubectl([string[]]$Arguments) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & kubectl @Arguments 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
  } finally {
    $ErrorActionPreference = $previous
  }
}

function Invoke-Kubectl {
  & kubectl @args
  if ($LASTEXITCODE -ne 0) { throw ("kubectl {0} failed." -f ($args -join ' ')) }
}

function Assert-Secrets([string[]]$Names) {
  $absent = @()
  foreach ($secret in $Names) {
    if (-not (Test-Kubectl @('get', 'secret', $secret, '--namespace', $namespace))) { $absent += $secret }
  }
  if ($absent.Count -gt 0) {
    throw ("These Secrets are missing: " + ($absent -join ', ') + ". Run scripts\New-Secrets.ps1 first.")
  }
}

function Deploy-Data {
  Assert-Secrets @('auth-db', 'user-db', 'order-db', 'payment-mongo-root', 'payment-mongo-app')
  Invoke-Kubectl apply -k (Join-Path $root 'config')
  Invoke-Kubectl apply -k (Join-Path $root 'data')

  # The pods appear a moment after the apply; "kubectl wait" fails when it finds none.
  $selector = 'app.kubernetes.io/component in (database,broker,cache)'
  $expected = 6
  $deadline = (Get-Date).AddSeconds(60)
  do {
    $count = 0
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $count = @(& kubectl get pods --namespace $namespace --selector $selector --no-headers 2>$null).Count
    } finally {
      $ErrorActionPreference = $previous
    }
    if ($count -ge $expected) { break }
    Start-Sleep -Seconds 2
  } while ((Get-Date) -lt $deadline)

  Invoke-Kubectl wait --namespace $namespace --for=condition=ready pod --selector $selector "--timeout=$($TimeoutSeconds)s"
}

function Deploy-Apps {
  Assert-Secrets @('internal-api-key', 'jwt-signing-key', 'admin-credentials')

  # The data layer must be there: the applications fail at start without their database.
  if (-not (Test-Kubectl @('get', 'statefulset', 'auth-postgres', '--namespace', $namespace))) {
    throw 'The data layer is not deployed. Run this script with -Stage data first.'
  }

  # The manifests never pull: a missing image would be ErrImageNeverPull in every pod.
  $loaded = @(minikube image ls)
  $missing = @()
  foreach ($image in @('api-gateway', 'authentication-service', 'user-service', 'order-service', 'payment-service')) {
    $present = $loaded | Where-Object { $_ -eq "${image}:dev" -or $_ -eq "docker.io/library/${image}:dev" }
    if (-not $present) { $missing += "${image}:dev" }
  }
  if ($missing.Count -gt 0) {
    throw ("These images are not in minikube: " + ($missing -join ', ') + ". Build them and run scripts\Load-Images.ps1 -Set apps.")
  }

  Invoke-Kubectl apply -k (Join-Path $root 'apps')

  & kubectl wait --namespace $namespace --for=condition=available deployment --all "--timeout=$($TimeoutSeconds)s"
  if ($LASTEXITCODE -ne 0) {
    & kubectl get pods --namespace $namespace
    throw ("Not every Deployment became available. See: kubectl describe pod <name> -n $namespace " +
      "and kubectl logs <name> -n $namespace --tail=80")
  }
}

Invoke-Kubectl apply -f (Join-Path $root 'namespace.yaml')

if ($Stage -eq 'data' -or $Stage -eq 'all') { Deploy-Data }
if ($Stage -eq 'apps' -or $Stage -eq 'all') { Deploy-Apps }

Invoke-Kubectl get pods --namespace $namespace
if ($Stage -ne 'data') { Invoke-Kubectl get ingress --namespace $namespace }
