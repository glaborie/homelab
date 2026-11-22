# homelab

A fully self-contained home lab that runs on one machine (WSL2 + Docker
Desktop) and needs no external accounts — no GitHub, no AWS, no cloud. It
stands up a Kubernetes cluster that survives host reboots, bootstraps a GitOps
pipeline with an **in-cluster Gitea** as the Git source of truth, and runs
**floci** (a drop-in LocalStack replacement) so you can practice
"Terraform against AWS" entirely offline.

```
k3d cluster (1 server + 2 agents)
 └─ Terraform installs:      Gitea (Git) + ArgoCD (GitOps engine)
     └─ gitops-seed/ pushed into Gitea as repo "homelab"
         └─ ArgoCD root app (app-of-apps) watches apps/
             ├─ Application "floci"  → AWS emulator   (manifests/floci)
             └─ Application "demo"   → cluster status page (manifests/demo)
```

From bootstrap onwards you change the cluster by **pushing to Gitea** —
no `kubectl apply`. Terraform is bootstrap-only, by design.

## Quickstart

```bash
./setup.sh                   # create/refresh everything (idempotent)
./setup.sh --install-tools  # also install k3d/kubectl/helm/terraform first
./setup.sh --destroy        # back up floci S3, terraform destroy, delete cluster
```

First run takes ~5–10 minutes (image pulls) and ~8 GB of RAM. Requires
Docker Desktop running and ports 80/443 free on the host.

Why one server: k3d with several servers bootstraps embedded etcd with the
containers' Docker IPs. A host reboot can reassign those IPs, etcd loses
quorum and the whole control plane is dead (recoverable only via
`--cluster-reset`). A single server uses sqlite and has no membership to
corrupt, so a reboot just restarts it in place with its data. In-cluster
data still lives in the k3d containers — `./setup.sh --destroy` wipes it.
The exception is floci S3: teardown copies the buckets to
`~/.local/share/homelab-floci-backup` and the next run syncs them back
(the floci console sidecar container is removed on teardown and re-created
on demand). `FLOCI_BACKUP_DIR` overrides the backup location.

When it finishes, everything is reachable on `*.homelab.local` hostnames
(setup.sh adds them to `/etc/hosts`; for a Windows browser add the same
line to `C:\Windows\System32\drivers\etc\hosts`):

| URL | What | Credentials |
|-----|------|-------------|
| http://argocd.homelab.local | ArgoCD UI | `admin` / `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| http://gitea.homelab.local | Gitea (GitOps source of truth) | `gitea-admin` / `.homelab.env` |
| https://demo.homelab.local | cluster status page (nodes, pods, ArgoCD apps; read-only) | — |
| https://grafana.homelab.local | Grafana (Prometheus metrics, default dashboards) | `admin` / `.homelab.env` (`GRAFANA_PASS`) |
| http://floci.homelab.local | AWS emulator | any non-empty AWS key |

## Repository layout

```
setup.sh                     Orchestrator: cluster → terraform → seed → converge
k3d-config.yaml               k3d cluster: 1 server (sqlite) + 2
                             agents; host 80/443 → traefik LB; docker.sock → agent-0
.homelab.env                  Gitea/Dex/Grafana credentials (generated once, chmod 600)
gitops-seed/                  What gets pushed into Gitea — the live config
  apps/                       ArgoCD Applications (floci, demo, monitoring, alert-sink)
  manifests/floci/           floci: Deployment + ClusterIP Service + Ingress
  manifests/demo/            read-only status page: Namespace/RBAC/ConfigMap/Deployment/Service/Ingress
  manifests/alert-sink/      Alertmanager webhook receiver: ConfigMap/Deployment/Service
terraform/
  cluster-services/          Root 1: helm-release Gitea + ArgoCD, Gitea ingress
  argocd-bootstrap/           Root 2: ArgoCD repo secret + ingress + root Application
terraform-aws-demo/          Standalone root: S3 bucket + DynamoDB table via the
                             AWS provider pointed at floci (fake credentials)
```

Two Terraform roots exist on purpose: `argocd-bootstrap` uses
`kubernetes_manifest` for the `Application` CRD, which only exists after
root 1 has installed ArgoCD. `setup.sh` always applies them in order.

## What setup.sh does, in order

1. **Preflight** — checks Docker + CLIs are present (warns if 80/443/4566 busy).
2. **Cluster** — `k3d cluster create` from `k3d-config.yaml` unless it
   already exists, then waits for all 3 nodes Ready.
3. **Credentials** — generates the Gitea admin password, Dex/SSO secrets
   and the Grafana admin password once into `.homelab.env` (reused on re-runs).
4. **Hosts** — appends the `*.homelab.local` hostnames as `127.0.0.1`
   entries to `/etc/hosts` (needs sudo once).
5. **Helm repos** — adds gitea/argo/bitnami/dandydeveloper indexes. The
   helm provider resolves *every* chart in `Chart.lock`, including
   subcharts disabled in values, so all four must be cached first.
6. **`terraform/cluster-services`** — installs Gitea (chart-default
   postgresql-ha + valkey subcharts, data on local-path PVCs) and ArgoCD
   (insecure server, plain HTTP behind traefik), plus Gitea's ingress.
7. **Monitoring secrets** — creates the `monitoring` namespace plus
   `grafana-admin` and `homelab-tls` secrets *before* ArgoCD syncs, so
   Grafana can start on its first sync (otherwise convergence deadlocks).
8. **Seed** — creates the private repo `homelab` in Gitea via the API,
   then force-pushes `gitops-seed/` as branch `main`.
9. **`terraform/argocd-bootstrap`** — registers the Gitea repo with
   ArgoCD (labeled secret), adds ArgoCD's ingress, and creates the root
   `Application` that watches `apps/`.
10. **Wait for converge** — refreshes the root app, then polls until it
    reports Healthy/Synced.
11. **floci data** — syncs the S3 backup back into floci (if
    `~/.local/share/homelab-floci-backup` exists) and re-warms the console.
12. **SSO + summary** — publishes the TLS secrets, registers Dex in Gitea,
    then prints URLs, passwords and next steps.

Steady state: the root app syncs `apps/` → child Applications → each
child syncs its `manifests/` folder with `prune` + `selfHeal`. To change
anything running in the cluster, edit files under `gitops-seed/` and
re-run `./setup.sh` — it re-seeds their content into Gitea and waits for
convergence. Note the Gitea repo's root IS the contents of `gitops-seed/`
(`apps/`, `manifests/`), not this whole repo: pushing the full repo moves
those paths under `gitops-seed/` and every ArgoCD app fails with
"app path does not exist".

## Trying the AWS emulator

One-time setup on your machine — floci ignores the values, but the aws CLI
refuses to run without some credential config:

```bash
aws configure --profile floci   # any values, e.g. test / test / us-east-1
```

With any `aws` CLI:

```bash
aws --profile floci --endpoint-url http://floci.homelab.local s3 mb s3://test-bucket
aws --profile floci --endpoint-url http://floci.homelab.local s3 ls
```

Or provision "AWS" resources with Terraform:

```bash
cd terraform-aws-demo && terraform init && terraform apply
# creates bucket "homelab-demo-bucket" + DynamoDB "homelab-demo-table"
```

The AWS provider is pointed at floci via `endpoints` with `access_key =
"test"` — any non-empty credentials work; no real AWS account is touched.

## HTTPS

All `*.homelab.local` UIs serve TLS from a locally-trusted **mkcert**
wildcard certificate (`homelab.local` + `*.homelab.local`). Plain HTTP keeps
working — no forced redirects; the aws CLI endpoint and the floci console's
internal route stay on http.

One-time per machine:

```bash
# 1. CA + wildcard cert, generated OUTSIDE the repo (never commit keys)
mkcert -install
mkcert -cert-file ~/.local/share/homelab-tls/homelab.pem \
       -key-file  ~/.local/share/homelab-tls/homelab-key.pem \
       homelab.local "*.homelab.local"

# 2. trust the CA on the Windows side (browser), from PowerShell:
cp ~/.local/share/mkcert/rootCA.pem /mnt/c/Users/<you>/rootCA.pem
certutil -user -addstore Root C:\Users\<you>\rootCA.pem

# 3. publish the cert into the cluster (also done by every ./setup.sh run)
for ns in gitea argocd floci demo; do
  kubectl create secret tls homelab-tls -n "$ns" \
    --cert ~/.local/share/homelab-tls/homelab.pem \
    --key  ~/.local/share/homelab-tls/homelab-key.pem \
    --dry-run=client -o yaml | kubectl apply -f -
done
```

`setup.sh` re-publishes the `homelab-tls` Secret on every run; if the cert
files are missing it just warns and https falls back to traefik's
self-signed default. Certs expire after ~27 months — regenerate with the
same `mkcert` command and re-run `./setup.sh`. Firefox keeps its own trust
store: import the CA there (`about:certificates`) or accept per-site.

## Monitoring (Prometheus + Alertmanager + Grafana)

`kube-prometheus-stack` is deployed as a GitOps Application (chart pinned in
`gitops-seed/apps/monitoring.yaml`): Prometheus (7-day / 4 GB cap, 5 Gi PVC),
Alertmanager (1 replica), Grafana (1 Gi PVC), plus the chart's node-exporter
DaemonSet, kube-state-metrics, default rules and dashboards. The kubeadm-style
scrape jobs for kube-scheduler/kube-controller-manager/kube-proxy/etcd are
disabled: k3s exposes none of them and there is no etcd (sqlite), so they would
only produce permanent `TargetDown` alerts.

| UI | Access |
|---|---|
| Grafana | https://grafana.homelab.local — `admin` / `GRAFANA_PASS` in `.homelab.env` |
| Prometheus | `kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090` |
| Alertmanager | `kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093` |
| Alert sink | `kubectl -n monitoring port-forward deploy/alert-sink 8081:8080` → http://localhost:8081 |

Only Grafana is published through the ingress; Prometheus and Alertmanager stay
internal. `setup.sh` creates the `monitoring` namespace and the `grafana-admin` /
`homelab-tls` secrets before ArgoCD syncs, because Grafana cannot start without
them (and `wait_for_gitops` would otherwise deadlock).

**Alerting** — Alertmanager keeps its default inhibit rules and routes
Watchdog/InfoInhibitor to the null receiver; everything else goes to
`alert-sink` (`gitops-seed/manifests/alert-sink`), a small in-cluster webhook
receiver that keeps the newest 100 alerts in memory and renders them as a table
at `/`. Nothing leaves the machine. Chart-default rules cover node down,
crash loops, pending pods, disk filling, API-server errors, etc. The sink is
in-memory only (alerts are cleared by a restart); Alertmanager remains the
source of truth.

Grafana currently uses the local admin. Wiring it to Dex SSO is the natural
next step (a new static client + secret, like ArgoCD/Gitea).

Caveat: node-exporter runs inside the k3d node containers, so its filesystem
metrics describe the cluster's data volume — not the free space of the WSL /
Windows host disk.

## SSO (ArgoCD + Gitea)

Both UIs log in through the bundled **Dex**, exposed at
https://dex.homelab.local as a local OIDC identity provider with a single
static user. Password: `SSO_PASS` in `.homelab.env` (generated by
`setup.sh`, never committed).

- **ArgoCD** — "Login via Dex"; the dex user gets ArgoCD's default admin role.
- **Gitea** — "Sign in with dex" on the login page; first login auto-creates
  the account.
- Login identity: `glaborie@homelab.local`.

How it fits together (`terraform/cluster-services`): Dex serves the issuer
`https://dex.homelab.local` (mkcert TLS) with static clients for ArgoCD and
Gitea; ArgoCD trusts the TLS via `rootCA` in its `oidc.config`, Gitea via
the `gitea-ca-bundle` mount, and pods resolve `*.homelab.local` through the
`coredns-custom` drop-in (rewrite → traefik). `setup.sh` generates all
credentials and registers the Gitea auth source on every run.

Notes: Dex sessions are in-memory, so a dex-server restart just logs you
out. After the first dex login (remember-me is pre-checked) the dex session
cookie lasts 30d (7d idle) and is shared by both apps — logging into one
makes the other a single click ("LOGIN VIA DEX" / "Sign in with dex") with
no password. Each app still keeps its own app-session; that's normal OIDC.
floci and the demo app remain unauthenticated (localhost-only tools).

## Day-2 operations

```bash
k3d cluster stop homelab    # stop for the night (keeps all state)
k3d cluster start homelab   # resume next day
./setup.sh                  # safe to re-run any time (idempotent)
./setup.sh --destroy       # teardown (backs up floci S3, leaves /etc/hosts)
./setup.sh                 # ...and this rebuilds + restores that backup
```

## Caveats and sharp edges

- **Secrets in this repo**: `.homelab.env` (the Gitea admin password) is
  tracked in git — the `.gitignore` pattern `.env` does not match it.
  The password also lives in plaintext inside the committed
  `terraform.tfstate` files. Fine for an offline lab on one machine;
  strip/rotate both before this repo ever leaves it.
- **floci is single-replica and stateful-in-pod**: pinned to node
  `k3d-homelab-agent-0` (the only node with the Docker socket), state
  lives in the pod, and the image tag is unpinned (`latest`). Pod
  recreation or a node change loses emulator state.
- **Gitea data survives `cluster stop/start`** (local-path PVC) but is
  **lost on `cluster delete`** — re-running `setup.sh` re-seeds the repo
  from `gitops-seed/`, so only unpushed changes would be gone.
- **NodePort range**: floci's Service must stay ClusterIP (or use a
  NodePort within 30000–32767) — the API server rejects anything else
  and the ArgoCD app wedges on sync.
- **Fixed names**: cluster `homelab`, user `gitea-admin`, repo `homelab`
  are assumed by every file. Renaming means touching `setup.sh`,
  `k3d-config.yaml` and `gitops-seed/` together.
