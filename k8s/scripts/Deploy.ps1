<#
.SYNOPSIS
  Applies the manifests of the system to the cluster, one stage at a time, and waits for them.

.DESCRIPTION
  Stage "data" applies the namespace, the ConfigMaps and the data layer (three PostgreSQL
  databases, MongoDB, Kafka, Redis) and waits until every pod is ready. The Secrets must exist
  first (scripts\New-Secrets.ps1) and the images must be in minikube (scripts\Load-Images.ps1).
  Waiting for the data layer before the applications start keeps them from crash-looping while
  their database is still starting.

.PARAMETER Stage
  data  the namespace, the configuration and the data layer

.PARAMETER TimeoutSeconds
  How long to wait for the pods to become ready.
#>
[CmdletBinding()]
param(
  [ValidateSet('data')]
  [string]$Stage = 'data',
  [int]$TimeoutSeconds = 300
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

Invoke-Kubectl apply -f (Join-Path $root 'namespace.yaml')

$secrets = @('auth-db', 'user-db', 'order-db', 'payment-mongo-root', 'payment-mongo-app')
$absent = @()
foreach ($secret in $secrets) {
  if (-not (Test-Kubectl @('get', 'secret', $secret, '--namespace', $namespace))) { $absent += $secret }
}
if ($absent.Count -gt 0) {
  throw ("These Secrets are missing: " + ($absent -join ', ') + ". Run scripts\New-Secrets.ps1 first.")
}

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
Invoke-Kubectl get pods --namespace $namespace
