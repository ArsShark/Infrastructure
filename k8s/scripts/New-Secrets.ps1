<#
.SYNOPSIS
  Creates or updates the Kubernetes Secrets of the system from the .env file of Docker Compose.

.DESCRIPTION
  The Secrets are never stored in Git: this script reads the same .env file as docker-compose.yml
  (copy .env.example to .env and set the passwords and the keys) and writes one Secret per owner,
  so that a pod reads only what it needs:

    auth-db, user-db, order-db      username, password       the PostgreSQL databases
    payment-mongo-root              username, password       the administrator of MongoDB
    payment-mongo-app               username, password       the MongoDB user of the application
    internal-api-key                INTERNAL_API_KEY         the key of the internal endpoints
    jwt-signing-key                 JWT_PRIVATE_KEY          the key that signs the tokens
    admin-credentials               ADMIN_LOGIN, ADMIN_PASSWORD   the first admin (both or neither)

  The values are never printed. They go through a temporary file (the command line of kubectl
  would show them to every process of the machine), which is deleted at the end. Running the script
  again updates the Secrets; a pod reads a Secret only when it starts, so restart the workloads
  that use a changed value ("kubectl rollout restart"). Changed database passwords change nothing
  in an existing database volume (the image reads them only for an empty one).

.PARAMETER EnvFile
  The Compose file with the values. The default is .env in the root of this repository.

.PARAMETER Namespace
  The namespace of the Secrets. The default is e-commerce.

.PARAMETER AnyContext
  Do not stop when the current kubectl context is not "minikube".
#>
[CmdletBinding()]
param(
  [string]$EnvFile = (Join-Path $PSScriptRoot '..\..\.env'),
  [string]$Namespace = 'e-commerce',
  [switch]$AnyContext
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-Context {
  $context = (kubectl config current-context)
  if ($LASTEXITCODE -ne 0) { throw 'kubectl cannot read its configuration. Is minikube started?' }
  if (-not $AnyContext -and $context -ne 'minikube') {
    throw "The current kubectl context is '$context', not 'minikube'. Switch it or use -AnyContext."
  }
}

# Reads KEY=VALUE lines like Docker Compose: blank lines and lines that start with # are ignored,
# a value in single or double quotes is taken as it is, an unquoted value ends at " #".
function Read-EnvFile([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) {
    throw "The file $Path does not exist. Copy .env.example to .env and set the values."
  }
  $values = @{}
  foreach ($raw in [IO.File]::ReadAllLines((Resolve-Path -LiteralPath $Path).Path)) {
    $line = $raw.Trim()
    if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
    $at = $line.IndexOf('=')
    if ($at -lt 1) { continue }
    $key = $line.Substring(0, $at).Trim()
    $value = $line.Substring($at + 1).Trim()
    if ($value.Length -ge 2 -and $value.StartsWith("'") -and $value.EndsWith("'")) {
      $value = $value.Substring(1, $value.Length - 2)
    } elseif ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
      $value = $value.Substring(1, $value.Length - 2)
    } else {
      $value = ($value -replace '\s+#.*$', '').Trim()
    }
    $values[$key] = $value
  }
  return $values
}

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

function Set-Secret([string]$Name, [System.Collections.Specialized.OrderedDictionary]$Pairs) {
  $temp = [IO.Path]::GetTempFileName()
  try {
    $lines = foreach ($entry in $Pairs.GetEnumerator()) { '{0}={1}' -f $entry.Key, $entry.Value }
    [IO.File]::WriteAllText($temp, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
    $manifest = kubectl create secret generic $Name --namespace $Namespace "--from-env-file=$temp" --dry-run=client -o yaml
    if ($LASTEXITCODE -ne 0) { throw "kubectl could not prepare the Secret $Name." }
    $manifest | kubectl apply -f -
    if ($LASTEXITCODE -ne 0) { throw "kubectl could not apply the Secret $Name." }
  } finally {
    Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
  }
}

Assert-Context

$settings = Read-EnvFile $EnvFile

# Secret name -> (key inside the Secret -> variable of .env)
$plan = [ordered]@{
  'auth-db'            = [ordered]@{ username = 'AUTH_DB_USERNAME'; password = 'AUTH_DB_PASSWORD' }
  'user-db'            = [ordered]@{ username = 'USER_DB_USERNAME'; password = 'USER_DB_PASSWORD' }
  'order-db'           = [ordered]@{ username = 'ORDER_DB_USERNAME'; password = 'ORDER_DB_PASSWORD' }
  'payment-mongo-root' = [ordered]@{ username = 'PAYMENT_DB_ROOT_USERNAME'; password = 'PAYMENT_DB_ROOT_PASSWORD' }
  'payment-mongo-app'  = [ordered]@{ username = 'PAYMENT_DB_USERNAME'; password = 'PAYMENT_DB_PASSWORD' }
  'internal-api-key'   = [ordered]@{ INTERNAL_API_KEY = 'INTERNAL_API_KEY' }
  'jwt-signing-key'    = [ordered]@{ JWT_PRIVATE_KEY = 'JWT_PRIVATE_KEY' }
}
$optional = @('ADMIN_LOGIN', 'ADMIN_PASSWORD')

$problems = New-Object System.Collections.Generic.List[string]
foreach ($secret in $plan.Keys) {
  foreach ($variable in $plan[$secret].Values) {
    if (-not $settings.ContainsKey($variable) -or [string]::IsNullOrEmpty($settings[$variable])) {
      $problems.Add("$variable is missing or empty")
    }
  }
}
if ($settings.ContainsKey('JWT_PRIVATE_KEY') -and $settings['JWT_PRIVATE_KEY'] -eq 'change-me') {
  $problems.Add('JWT_PRIVATE_KEY is still the placeholder: generate a key (see the README of the Authentication Service)')
}
$adminLogin = if ($settings.ContainsKey('ADMIN_LOGIN')) { $settings['ADMIN_LOGIN'] } else { '' }
$adminPassword = if ($settings.ContainsKey('ADMIN_PASSWORD')) { $settings['ADMIN_PASSWORD'] } else { '' }
if ([string]::IsNullOrEmpty($adminLogin) -ne [string]::IsNullOrEmpty($adminPassword)) {
  $problems.Add('ADMIN_LOGIN and ADMIN_PASSWORD must be both set or both empty')
}
if ($problems.Count -gt 0) {
  throw ("The file $EnvFile has problems:`n  " + ($problems -join "`n  "))
}

foreach ($variable in $settings.Keys) {
  if ($variable -like '*PASSWORD' -and $settings[$variable] -like 'change-me*') {
    Write-Warning "$variable still has the placeholder value of .env.example."
  }
}

if (-not (Test-Kubectl @('get', 'namespace', $Namespace))) {
  kubectl apply -f (Join-Path $PSScriptRoot '..\namespace.yaml')
  if ($LASTEXITCODE -ne 0) { throw 'kubectl could not create the namespace.' }
}

foreach ($secret in $plan.Keys) {
  $pairs = [ordered]@{}
  foreach ($key in $plan[$secret].Keys) { $pairs[$key] = $settings[$plan[$secret][$key]] }
  Set-Secret $secret $pairs
}
Set-Secret 'admin-credentials' ([ordered]@{ ADMIN_LOGIN = $adminLogin; ADMIN_PASSWORD = $adminPassword })

Write-Host 'The Secrets are in place. Their values were not printed.'
