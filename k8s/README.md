# Kubernetes

The whole system on a local Kubernetes cluster (minikube). The manifests are plain Kubernetes YAML
put together with Kustomize, which is part of `kubectl`: nothing else has to be installed. This
page describes all of it: the data layer, the five applications and the Ingress.

## Contents

| Path | What it is |
|---|---|
| `namespace.yaml` | The namespace `e-commerce` |
| `config/` | The ConfigMaps: `app-config` (the settings that are not secret) and `payment-mongo-init-script` |
| `data/` | The data layer: three PostgreSQL databases, MongoDB, Kafka and Redis, each with its Service |
| `apps/` | The five applications (a Deployment and a Service each) and the Ingress |
| `scripts/New-Secrets.ps1` | Creates the Secrets from the `.env` file of Docker Compose |
| `scripts/Load-Images.ps1` | Loads the images from the local Docker into minikube |
| `scripts/Deploy.ps1` | Applies a stage (`data`, `apps` or `all`) and waits until it is ready |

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

## Deploy the applications

The images of the applications are built from the repositories of the services and loaded from the
local Docker, like the ones of the data layer. Build each one in the root of its repository, from
the branch that has the probes (the manifests probe `/actuator/health/...`):

```powershell
docker build -t api-gateway:dev .              # ApiGateway
docker build -t authentication-service:dev .   # AuthenticationService
docker build -t user-service:dev .             # UserService
docker build -t order-service:dev .            # OrderService
docker build -t payment-service:dev .          # PaymentService
```

Then, from the root of this repository:

```powershell
.\k8s\scripts\Load-Images.ps1 -Set apps
.\k8s\scripts\Deploy.ps1 -Stage apps
```

`Deploy.ps1` checks that the Secrets, the data layer and the images are there, applies `apps/` and
waits until every Deployment is available (a cold start of five JVMs takes two to four minutes).
`-Stage all`, the default, runs the data layer and then the applications in one command.

Five more pods, `1/1 Running`, and the Ingress `api-gateway`. The Ingress controller (the
`traefik` addon) listens on the port 80 of the cluster; on Windows with the Docker driver that port
is reachable only through a tunnel, which has to stay open in its own window **as administrator**:

```powershell
minikube tunnel
```

```powershell
curl.exe --noproxy "*" -i http://localhost/api/users/1
curl.exe --noproxy "*" -i http://localhost/actuator/env
curl.exe --noproxy "*" -i http://localhost/actuator/health/liveness
```

The first two are `401 Authentication is required`: the requests went through the Ingress to the
Gateway, which is closed by default. The third is `200 {"status":"UP"}`, the liveness probe of
the Gateway itself (it needs no token, because the kubelet has none, and says nothing else).
Then run the collection of the Gateway repository with the environment
`postman/ApiGateway_kubernetes_environment.json`: 102 requests, 227 checks, the same as against
Compose; only `baseUrl` is `http://localhost`.

### After a change of a service

```powershell
docker build -t user-service:dev .
.\k8s\scripts\Load-Images.ps1 -Set apps -Only user-service:dev
kubectl rollout restart deployment/user-service -n e-commerce
kubectl rollout status deployment/user-service -n e-commerce
```

A changed Secret or ConfigMap is read only when a pod starts: restart the Deployments that use it.

### Use the images of GHCR instead

The CI of every service publishes `ghcr.io/arsshark/<name>` (packages must be public). Kustomize
can swap the images without editing the manifests; add to `apps/kustomization.yaml`:

```yaml
images:
  - name: user-service
    newName: ghcr.io/arsshark/userservice
    newTag: latest
```

(and the same for the other four: `apigateway`, `authenticationservice`, `orderservice`,
`paymentservice`). Then the cluster needs the internet at the start, and `imagePullPolicy:
IfNotPresent` keeps an image that is already in the node; use a `sha-<commit>` tag, not `latest`,
for a reproducible state.

## The whole demo, from a cold machine

```powershell
docker desktop status                         # must be "running"; if it is stuck, see Troubleshooting
minikube start
.\k8s\scripts\Deploy.ps1                      # data and applications; safe to repeat
minikube tunnel                               # in a second window as administrator, leave it open
kubectl get pods -n e-commerce                # 11 pods, all Running 1/1
kubectl top pods -n e-commerce
```

Then Postman with the Kubernetes environment. Things worth showing:

```powershell
kubectl describe deployment user-service -n e-commerce | Select-String "Liveness|Readiness|Startup"
kubectl get endpoints -n e-commerce           # a Service lists only ready pods
kubectl scale statefulset user-postgres -n e-commerce --replicas=0
kubectl get pods -n e-commerce -w             # user-service becomes 0/1 (not ready) but is not restarted
kubectl scale statefulset user-postgres -n e-commerce --replicas=1
```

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
- **Applications:** `Recreate` instead of a rolling update (one replica and little memory: the old pod
  stops before the new one starts); a startup probe of up to 3 minutes, so a slow first start is not
  a restart loop; liveness never looks at a store, readiness looks at the own database (see the
  README of each service). Memory: a request of 256 MiB and a limit of 640 MiB (512 MiB for the
  Gateway) each; the JVM takes 75 percent of the limit for the heap (the Dockerfile).
- **Images are `name:dev` and never pulled**, so the cluster works without the internet and with the
  code of the branch that is checked out, not of `latest` on GHCR.
- **Ingress: every path goes to the Gateway.** Like the published port 8080 of the Compose setup:
  the Gateway is closed by default and is the one that decides, so the same Postman collection,
  including its checks of `/internal`, the key set and the other closed paths, runs in both setups
  (an Ingress that routed only `/api` would answer 404 itself and the checks would test the
  Ingress, not the Gateway). The price: the two probe paths of the Gateway are reachable from
  outside; they answer only `{"status":"UP"}` or a failure.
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
| An application pod is `CrashLoopBackOff` | `kubectl logs <pod> -n e-commerce --tail=80` (and `--previous`). Usual causes: a wrong password in `.env` after the volume was created (`New-Secrets.ps1` changed it, the database kept the old one: see above), a missing `JWT_PRIVATE_KEY`, `OOMKilled` in `kubectl describe pod` (raise the memory limit) |
| An application pod is `Running` but `0/1` for a long time | The readiness probe fails: `kubectl describe pod <pod> -n e-commerce` shows the answer; `/actuator/health/readiness` is 503 when the own database does not answer |
| Every request through the Ingress is 401 | The services cannot reach the key set of the Authentication Service (`authentication-service:8081`) or the issuer differs; look for `A token could not be verified` in the log of the service |
| `http://localhost/...` does not answer | `minikube tunnel` is not running (administrator window), or another program uses port 80 (`netstat -ano \| findstr ":80 "`) |
| A pod does not start after `minikube start` | Wait: the data layer comes first, the applications retry. `kubectl get pods -n e-commerce -w` |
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
