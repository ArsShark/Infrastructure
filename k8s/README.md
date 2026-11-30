# Kubernetes

The whole system on a local Kubernetes cluster (minikube). The manifests are plain Kubernetes YAML
put together with Kustomize, which is part of `kubectl`: nothing else has to be installed. This
page describes the data layer, which is what exists so far; the applications and the Ingress are
added by the next pull request.

## Contents

| Path | What it is |
|---|---|
| `namespace.yaml` | The namespace `e-commerce` |
| `config/` | The ConfigMaps: `app-config` (the settings that are not secret) and `payment-mongo-init-script` |
| `data/` | The data layer: three PostgreSQL databases, MongoDB, Kafka and Redis, each with its Service |
| `scripts/New-Secrets.ps1` | Creates the Secrets from the `.env` file of Docker Compose |
| `scripts/Load-Images.ps1` | Loads the images from the local Docker into minikube |
| `scripts/Deploy.ps1` | Applies a stage of the manifests and waits until the pods are ready |

## One name for everything

A Service has the same name as the service of `docker-compose.yml`, so the `docker` profile of every
application, which expects these names, works in the cluster without a change.

| Compose service | Kubernetes object | Kind | Port |
|---|---|---|---|
| `auth-postgres` | `auth-postgres` | StatefulSet + Service | 5432 |
| `user-postgres` | `user-postgres` | StatefulSet + Service | 5432 |
| `order-postgres` | `order-postgres` | StatefulSet + Service | 5432 |
| `payment-mongodb` | `payment-mongodb` | StatefulSet + Service | 27017 |
| `kafka` | `kafka` | StatefulSet + Service | 19092 |
| `redis` | `redis` | Deployment + Service | 6379 |

The Compose variables of `.env.example` stay the same, too: the non-secret ones are in the
ConfigMap `app-config` (defaults in `config/kustomization.yaml`), the secret ones become Secrets.

| Secret | Keys | From the variables of `.env` |
|---|---|---|
| `auth-db`, `user-db`, `order-db` | `username`, `password` | `AUTH_DB_*`, `USER_DB_*`, `ORDER_DB_*` |
| `payment-mongo-root` | `username`, `password` | `PAYMENT_DB_ROOT_*` (the administrator) |
| `payment-mongo-app` | `username`, `password` | `PAYMENT_DB_USERNAME`, `PAYMENT_DB_PASSWORD` |
| `internal-api-key` | `INTERNAL_API_KEY` | `INTERNAL_API_KEY` |
| `jwt-signing-key` | `JWT_PRIVATE_KEY` | `JWT_PRIVATE_KEY` |
| `admin-credentials` | `ADMIN_LOGIN`, `ADMIN_PASSWORD` | the first admin (both or neither) |

One Secret per owner, so a pod receives only what it needs. Nothing secret is in Git.

## Create the cluster

Windows PowerShell, Docker Desktop running. The first start downloads about 1 GB; the cluster
itself needs about 6 GB of memory.

```powershell
minikube start --driver=docker --container-runtime=containerd --kubernetes-version=v1.35.0 --cpus=6 --memory=6144
minikube addons enable metrics-server
minikube addons enable traefik
kubectl get nodes
```

`kubectl` may differ from the cluster by one minor version at most, so version 1.35 is chosen for
a `kubectl` 1.34 (minikube 1.39 would take 1.37 by default). Containerd is the default runtime of
minikube 1.39; the flag only makes the choice visible. `minikube start` without flags starts an
existing cluster again, `minikube stop` keeps it.

## Deploy the data layer

From the root of this repository.

1. Copy `.env.example` to `.env` and set the values (the same file as for Compose; the passwords
   and the keys are needed, the placeholders of the passwords start the databases but are not safe).
2. Load the images from the local Docker (they are pulled once by Docker, minikube needs no
   internet for them):

   ```powershell
   docker pull postgres:18; docker pull mongo:8; docker pull redis:7; docker pull apache/kafka:4.2.0
   .\k8s\scripts\Load-Images.ps1 -Set data
   ```
3. Create the Secrets (the values are not printed):

   ```powershell
   .\k8s\scripts\New-Secrets.ps1
   ```
4. Apply the data layer and wait for it:

   ```powershell
   .\k8s\scripts\Deploy.ps1 -Stage data
   ```

Six pods, all `1/1 Running`: `auth-postgres-0`, `user-postgres-0`, `order-postgres-0`,
`payment-mongodb-0`, `kafka-0` and one `redis-...`. MongoDB and Kafka are the slowest, about a
minute.

### Check it

```powershell
kubectl get pods,svc,pvc -n e-commerce
'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select 1"' | kubectl exec -i -n e-commerce statefulset/auth-postgres -- sh
'mongosh --quiet -u "$MONGO_APP_USERNAME" -p "$MONGO_APP_PASSWORD" --authenticationDatabase admin --eval "db.adminCommand({ping: 1})"' | kubectl exec -i -n e-commerce statefulset/payment-mongodb -- sh
kubectl exec -n e-commerce statefulset/kafka -- /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:19092
kubectl exec -n e-commerce deploy/redis -- redis-cli ping
kubectl top pods -n e-commerce
```

The two commands with a quoted script go through a pipe on purpose: Windows PowerShell 5.1 strips
the double quotes from the arguments of a native program, which breaks `--eval "db.adminCommand(...)"`
with `Syntax error: "(" unexpected`. A script that is read from the standard input of `sh` reaches
the container as it is, and the variables are expanded by the shell of the container.

Expected: three PVCs `Bound` for the databases and one each for MongoDB and Kafka (five in all);
`select 1` returns one row; the MongoDB command prints `ok: 1` (so the init script created the
user of the application); the Kafka tool prints a line `kafka:19092 (id: 1 rack: null)` and the list
of supported APIs; Redis answers `PONG`. The topics do not exist yet: the applications declare them
when they start.

The names of the Services resolve from every pod of the namespace, for example
`kubectl run -n e-commerce --rm -it --restart=Never --image=busybox:1.37 probe -- nslookup kafka`
(this pulls an image that is not loaded, so it needs the internet).

## Decisions, and why

- **`enableServiceLinks: false` in every pod.** Kubernetes adds a variable for every Service of
  the namespace to every pod (`REDIS_PORT=tcp://10.x.x.x:6379`, `KAFKA_PORT=...`). The User Service
  reads its own `REDIS_PORT` as a number, and the Kafka image turns every variable that starts with
  `KAFKA_` into a broker setting. Service discovery here goes through DNS.
- **Kafka votes for itself as `localhost`.** The Compose file has `KAFKA_CONTROLLER_QUORUM_VOTERS=1@kafka:9093`.
  There the name always resolves. In Kubernetes a Service routes only to ready pods, so the broker
  would have to be ready before it could reach its own controller. The advertised listener stays
  `kafka:19092`, which is what the clients use.
- **Kafka has a volume** (the Compose file has none). The applications declare their topics only
  when they start; a broker that forgot them would break the consumers until the next restart.
- **Probes.** PostgreSQL: `pg_isready -h 127.0.0.1` for readiness (the temporary server of the
  first start listens only on a Unix socket), a TCP check for liveness: a database is not restarted
  for a slow answer. MongoDB and Kafka: a TCP check only. A `mongosh` or `kafka-broker-api-versions.sh`
  command per probe starts a whole process every few seconds; and the temporary MongoDB server of
  the first start (it runs the init script) listens on localhost only, so a TCP check on the address
  of the pod passes only for the final server.
- **Memory.** Every workload has a limit (see the files). PostgreSQL runs with `shared_buffers=64MB`
  and 50 connections, MongoDB with a WiredTiger cache of 0.25 GB, Kafka with a heap of 384 MB.
  Measure with `kubectl top pods -n e-commerce` before you change them.
- **The names of the ConfigMaps have no hash suffix** (`generatorOptions`), because the data layer
  and the applications are applied by separate commands and a hash would not reach the other one.
  A changed value needs `kubectl rollout restart` of the workloads that read it.
- **Secrets from `.env`, not from files in Git.** The script takes the quoting rules of Compose (a
  value in single quotes is taken as it is).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `New-Secrets.ps1`: "The current kubectl context is ..." | Another cluster is selected: `kubectl config use-context minikube` |
| A pod is `Pending`, `kubectl describe pod` says the PVC is not bound | The storage provisioner of minikube is not running: `kubectl get pods -n kube-system` and `minikube addons enable storage-provisioner` |
| `ErrImageNeverPull`, `ImagePullBackOff` or `ErrImagePull` | The image is not in minikube: `.\k8s\scripts\Load-Images.ps1 -Set data` (the manifests use `imagePullPolicy: IfNotPresent`) |
| `payment-mongodb-0` is ready but the application cannot log in | The init script runs only on the first start of an empty volume. After a change of the passwords delete the volume: `kubectl delete statefulset payment-mongodb -n e-commerce` and `kubectl delete pvc data-payment-mongodb-0 -n e-commerce`, then apply again |
| A database ignores the new password | PostgreSQL reads `POSTGRES_PASSWORD` only for an empty volume: delete the PVC (`data-<name>-0`) the same way |
| `kubectl` hangs or says it cannot connect | The cluster is stopped: `minikube start` |
| `docker` hangs, Docker Desktop stays "starting" and `wsl -l -v` shows `docker-desktop` `Stopped` | Docker Desktop is stuck (it waits for its own service for hours). Nothing is running in it, so stop it hard, from PowerShell as administrator, then start it again: see below |

Restart a stuck Docker Desktop (as administrator; only when no container has to be kept running):

```powershell
Get-Process | Where-Object { $_.Name -like 'com.docker*' -or $_.Name -like 'Docker Desktop*' -or $_.Name -like 'vpnkit*' } | Stop-Process -Force
Start-Sleep -Seconds 5
wsl --shutdown
Start-Sleep -Seconds 5
docker desktop start
Start-Sleep -Seconds 90
docker desktop status
```

## Known limits

- **No network policies.** The default network plugin of minikube (kindnet) does not enforce
  `NetworkPolicy` objects, so every pod can reach every other pod, the databases included. The
  Compose file separates them with an internal network; here the separation is a convention.
  Enforcing it needs another plugin (Calico or Cilium), which is not worth the memory on this
  machine.
- One replica of everything; the data lives on the hostPath volumes of the minikube node
  (`minikube delete` removes it).
- The Secrets are base64 in the etcd of the cluster, not encrypted.
- minikube and Docker Desktop keep their data on the disk of this machine; `minikube tunnel` (the
  Ingress) has to stay running in its own window.
