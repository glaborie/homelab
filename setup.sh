#!/usr/bin/env bash
# ============================================================================
# Home lab on WSL2 + Docker Desktop
#   k3d (1 server + 2 agents, sqlite; survives host reboots)
#   + Terraform (bootstrap only) + ArgoCD + GitOps
#   with an in-cluster Gitea (self-contained Git source of truth)
#   and the floci AWS emulator deployed as plain GitOps-managed manifests.
#
# Usage:
#   ./setup.sh                  create/refresh everything (idempotent)
#   ./setup.sh --install-tools  also install missing CLI tools first
#   ./setup.sh --destroy        back up floci S3, terraform destroy + delete the cluster
#
# floci S3 buckets are copied to ~/.local/share/homelab-floci-backup before a
# teardown and synced back after the next setup run; the floci console sidecar
# container is removed on teardown and re-created on demand afterwards.
#
# First run takes ~5-10 minutes (image pulls) and about 8 GB of your 24 GB.
#
# Names are deliberately fixed (cluster "homelab", git user "gitea-admin",
# repo "homelab") so that every file in this kit agrees. To rename anything,
# change it consistently here, in k3d-config.yaml and in gitops-seed/.
# ============================================================================
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="homelab"
GITEA_USER="gitea-admin"
REPO_NAME="homelab"
K3D_CONTEXT="k3d-${CLUSTER_NAME}"
ENV_FILE="${SCRIPT_DIR}/.homelab.env"
HOSTS_LINE="127.0.0.1 gitea.homelab.local argocd.homelab.local demo.homelab.local floci.homelab.local dex.homelab.local grafana.homelab.local"
FLOCI_ENDPOINT="http://floci.homelab.local"
# floci's S3 buckets are the only stateful data in the lab; keep their copy on
# the host (not in the repo: it is data, not config) so --destroy + setup
# survives a teardown.
FLOCI_BACKUP_DIR="${FLOCI_BACKUP_DIR:-$HOME/.local/share/homelab-floci-backup}"

log()  { printf '\033[1;34m[homelab]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
usage: ./setup.sh [--install-tools] [--destroy]

  (no args)        create/refresh the whole home lab (idempotent, safe to re-run)
  --install-tools  install missing CLIs (k3d, kubectl, helm, terraform) first
  --destroy        terraform destroy + delete the k3d cluster
USAGE
}

ACTION="setup"
INSTALL_TOOLS=false
for arg in "$@"; do
  case "$arg" in
    --install-tools) INSTALL_TOOLS=true ;;
    --destroy)       ACTION="destroy" ;;
    -h|--help)       usage; exit 0 ;;
    *)               usage; die "unknown argument: $arg" ;;
  esac
done

# ----------------------------------------------------------------------------
# Tools
# ----------------------------------------------------------------------------
install_tools() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch="amd64" ;;
    aarch64) arch="arm64" ;;
    *) die "unsupported architecture: $arch" ;;
  esac
  mkdir -p "$HOME/.local/bin"

  if ! command -v k3d >/dev/null 2>&1; then
    log "installing k3d"
    curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | bash
  fi
  if ! command -v kubectl >/dev/null 2>&1; then
    log "installing kubectl"
    local kv
    kv="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
    curl -fsSLo "$HOME/.local/bin/kubectl" "https://dl.k8s.io/release/${kv}/bin/linux/${arch}/kubectl"
    chmod +x "$HOME/.local/bin/kubectl"
  fi
  if ! command -v helm >/dev/null 2>&1; then
    log "installing helm"
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 \
      | USE_SUDO=false HELM_INSTALL_DIR="$HOME/.local/bin" bash
  fi
  if ! command -v terraform >/dev/null 2>&1; then
    log "installing terraform (1.9.8 — swap for any newer version you like)"
    command -v unzip >/dev/null 2>&1 || sudo apt-get install -y unzip
    local tmp
    tmp="$(mktemp -d)"
    curl -fsSLo "$tmp/tf.zip" "https://releases.hashicorp.com/terraform/1.9.8/terraform_1.9.8_linux_${arch}.zip"
    unzip -oq "$tmp/tf.zip" -d "$HOME/.local/bin"
    rm -rf "$tmp"
  fi
  if ! command -v kube-burner >/dev/null 2>&1; then
    log "installing kube-burner (2.8.7 — used by stress/)"
    local kb_arch="x86_64" tmp
    [ "$arch" = "arm64" ] && kb_arch="arm64"
    tmp="$(mktemp -d)"
    curl -fsSLo "$tmp/kb.tgz" \
      "https://github.com/kube-burner/kube-burner/releases/download/v2.8.7/kube-burner-V2.8.7-linux-${kb_arch}.tar.gz"
    tar -xzf "$tmp/kb.tgz" -C "$tmp"
    install -m 755 "$tmp/kube-burner" "$HOME/.local/bin/"
    rm -rf "$tmp"
  fi
}

preflight() {
  local missing=() c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    if [ "$INSTALL_TOOLS" = true ]; then
      install_tools
      for c in "${missing[@]}"; do
        command -v "$c" >/dev/null 2>&1 || die "$c still missing after install — check ~/.local/bin is on PATH"
      done
    else
      die "missing tools: ${missing[*]} — re-run with --install-tools"
    fi
  fi
  if [ "$ACTION" = "setup" ]; then
    docker info >/dev/null 2>&1 || die "Docker daemon not reachable — start Docker Desktop first"
    if command -v ss >/dev/null 2>&1; then
      if ss -ltnH 2>/dev/null | awk '{print $4}' | grep -Eq ':(80|443|4566)$'; then
        warn "something already listens on port 80, 443 or 4566 — Docker port publishing may fail"
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------
# Cluster
# ----------------------------------------------------------------------------
ensure_cluster() {
  if k3d cluster list 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$CLUSTER_NAME"; then
    log "cluster '$CLUSTER_NAME' already exists — reusing it"
  else
    log "creating k3d cluster: 1 server + 2 agents — first run pulls images"
    k3d cluster create --config "$SCRIPT_DIR/k3d-config.yaml"
  fi
  kubectl config use-context "$K3D_CONTEXT" >/dev/null

  log "waiting for all 3 nodes to register and become Ready"
  local i
  for i in $(seq 1 30); do
    [ "$(kubectl get nodes -o name 2>/dev/null | wc -l)" -ge 3 ] && break
    sleep 2
  done
  kubectl wait --for=condition=Ready node --all --timeout=600s >/dev/null
  log "nodes ready"
}

# ----------------------------------------------------------------------------
# Gitea admin password (generated once, reused on re-runs)
# ----------------------------------------------------------------------------
ensure_credentials() {
  if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    [ -n "${GITEA_PASS:-}" ] || die "$ENV_FILE exists but GITEA_PASS is empty — delete it and re-run"
  else
    if command -v openssl >/dev/null 2>&1; then
      GITEA_PASS="$(openssl rand -hex 16)"
    else
      GITEA_PASS="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    fi
    printf 'GITEA_PASS=%s\n' "$GITEA_PASS" > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    log "generated Gitea admin password (saved to .homelab.env)"
  fi

  # SSO: static Dex user + client secrets (generated once, reused)
  if [ -z "${SSO_PASS:-}" ]; then
    command -v htpasswd >/dev/null 2>&1 \
      || die "htpasswd (apache2-utils) is required for SSO credentials: sudo apt-get install -y apache2-utils"
    SSO_PASS="$(openssl rand -hex 12)"
    DEX_ARGOCD_SECRET="$(openssl rand -hex 16)"
    DEX_GITEA_SECRET="$(openssl rand -hex 16)"
    # 32-byte AES key for the dex SSO session cookie (16 bytes hex-encoded)
    DEX_SESSION_KEY="$(openssl rand -hex 16)"
    # bcrypt via htpasswd; normalize $2y$ -> $2a$ for dex's golang bcrypt
    SSO_PASS_HASH="$(htpasswd -bnBC 10 "" "$SSO_PASS" | tr -d ':\n' | sed 's/^\$2y\$/\$2a\$/')"
    # single-quote the hash: bcrypt values contain $, which bash would
    # otherwise expand when .homelab.env is sourced (corrupting the hash)
    printf "SSO_PASS=%s\nSSO_PASS_HASH='%s'\n" "$SSO_PASS" "$SSO_PASS_HASH" >> "$ENV_FILE"
    printf 'DEX_ARGOCD_SECRET=%s\nDEX_GITEA_SECRET=%s\nDEX_SESSION_KEY=%s\n' "$DEX_ARGOCD_SECRET" "$DEX_GITEA_SECRET" "$DEX_SESSION_KEY" >> "$ENV_FILE"
    log "generated SSO credentials (saved to .homelab.env)"
  fi

  # Grafana local admin (dex SSO can replace it later); generated once
  if [ -z "${GRAFANA_PASS:-}" ]; then
    GRAFANA_PASS="$(openssl rand -hex 12)"
    printf 'GRAFANA_PASS=%s\n' "$GRAFANA_PASS" >> "$ENV_FILE"
    log "generated Grafana admin password (saved to .homelab.env)"
  fi
  chmod 600 "$ENV_FILE"
}

ensure_hosts() {
  # grafana is the newest hostname; using it as the probe makes existing
  # /etc/hosts files pick up a line that predates it (duplicate lines are
  # harmless, same address)
  if grep -q "grafana.homelab.local" /etc/hosts 2>/dev/null; then return 0; fi
  log "adding *.homelab.local hostnames to /etc/hosts (needs sudo)"
  if echo "$HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null; then
    log "hosts entry added"
  else
    die "could not edit /etc/hosts — add this line manually and re-run: $HOSTS_LINE"
  fi
}

# ----------------------------------------------------------------------------
# Helm repositories
# ----------------------------------------------------------------------------
# terraform-provider-helm resolves EVERY dependency locked in a chart's
# Chart.lock, even subcharts we disable in values (gitea -> bitnami
# postgresql/redis/memcached, argo-cd -> dandydeveloper redis-ha). It does
# NOT register those repos itself — they must exist in helm's local cache
# before `terraform apply`, or every helm_release fails with
# "no cached repo found".
prepare_helm_repos() {
  log "caching helm repository indexes"
  helm repo add gitea https://dl.gitea.com/charts/ --force-update >/dev/null
  helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
  helm repo add bitnami https://charts.bitnami.com/bitnami --force-update >/dev/null
  helm repo add dandydeveloper https://dandydeveloper.github.io/charts/ --force-update >/dev/null
  helm repo update >/dev/null
  log "helm repos ready (gitea, argo, bitnami, dandydeveloper)"
}

# ----------------------------------------------------------------------------
# Terraform
# ----------------------------------------------------------------------------
tf_apply_root() {
  local dir="$1"
  log "terraform apply: $dir"
  (
    cd "$SCRIPT_DIR/terraform/$dir"
    terraform init -input=false >/dev/null
    export TF_VAR_gitea_admin_password="$GITEA_PASS"
    # SSO values (empty on pre-SSO env files — the vars default to "")
    export TF_VAR_dex_argocd_client_secret="${DEX_ARGOCD_SECRET:-}"
    export TF_VAR_dex_gitea_client_secret="${DEX_GITEA_SECRET:-}"
    export TF_VAR_dex_user_password_hash="${SSO_PASS_HASH:-}"
    export TF_VAR_dex_session_key="${DEX_SESSION_KEY:-}"
    terraform apply -auto-approve -input=false
  )
}

tf_destroy_root() {
  local dir="$1"
  log "terraform destroy: $dir"
  (
    cd "$SCRIPT_DIR/terraform/$dir"
    terraform init -input=false >/dev/null
    export TF_VAR_gitea_admin_password="${GITEA_PASS:-dummy}"
    terraform destroy -auto-approve -input=false
  )
}

# ----------------------------------------------------------------------------
# Seed the GitOps repo in Gitea, then let ArgoCD converge
# ----------------------------------------------------------------------------
seed_gitops_repo() {
  log "waiting for Gitea to answer on http://gitea.homelab.local"
  local i
  for i in $(seq 1 60); do
    curl -sf -o /dev/null http://gitea.homelab.local/ && break
    [ "$i" = 60 ] && die "Gitea not reachable after 5 min — inspect: kubectl -n gitea get pods"
    sleep 5
  done

  log "creating Git repo '$REPO_NAME' in Gitea (ignored if it already exists)"
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -u "$GITEA_USER:$GITEA_PASS" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"$REPO_NAME\",\"private\":true,\"default_branch\":\"main\",\"auto_init\":false}" \
    'http://gitea.homelab.local/api/v1/user/repos' || echo 000)"
  case "$code" in
    201|409) ;;
    *) die "Gitea repo creation failed (HTTP $code) — credentials are in $ENV_FILE" ;;
  esac

  log "pushing the gitops-seed manifests to Gitea"
  local build
  build="$(mktemp -d)"
  cp -r "$SCRIPT_DIR/gitops-seed/." "$build/"
  git -C "$build" init -q -b main
  git -C "$build" add -A
  git -C "$build" -c user.name=homelab -c user.email=homelab@local commit -qm "gitops seed"
  git -C "$build" remote add origin \
    "http://${GITEA_USER}:${GITEA_PASS}@gitea.homelab.local/${GITEA_USER}/${REPO_NAME}.git"
  git -C "$build" push -q --force -u origin main
  rm -rf "$build"
  log "pushed: http://gitea.homelab.local/$GITEA_USER/$REPO_NAME"
}

# ----------------------------------------------------------------------------
# TLS: publish the mkcert wildcard cert as 'homelab-tls' in the app namespaces
# ----------------------------------------------------------------------------
ensure_tls_secrets() {
  local tls_dir="$HOME/.local/share/homelab-tls" ns
  if [ ! -f "$tls_dir/homelab.pem" ]; then
    warn "no mkcert cert in $tls_dir — https keeps the self-signed default (see README: HTTPS)"
    return 0
  fi
  log "publishing the mkcert wildcard cert as secret 'homelab-tls'"
  for ns in gitea argocd floci demo monitoring; do
    kubectl create secret tls homelab-tls -n "$ns" \
      --cert="$tls_dir/homelab.pem" \
      --key="$tls_dir/homelab-key.pem" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  done
}

# ----------------------------------------------------------------------------
# Monitoring namespace + Grafana credentials, created before ArgoCD syncs the
# monitoring app. If they only appeared after the sync, wait_for_gitops would
# deadlock: the app cannot be Healthy until Grafana starts, and Grafana cannot
# start without its admin secret.
# ----------------------------------------------------------------------------
ensure_monitoring_secrets() {
  local ns=monitoring tls_dir="$HOME/.local/share/homelab-tls"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  kubectl -n "$ns" create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="${GRAFANA_PASS:?missing GRAFANA_PASS in $ENV_FILE}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  if [ -f "$tls_dir/homelab.pem" ]; then
    kubectl -n "$ns" create secret tls homelab-tls \
      --cert="$tls_dir/homelab.pem" \
      --key="$tls_dir/homelab-key.pem" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  else
    warn "no mkcert cert in $tls_dir — Grafana keeps traefik's default certificate"
  fi
}

# ----------------------------------------------------------------------------
# floci: S3 backup/restore + console lifecycle
# The console is a sibling Docker container that floci creates on demand and
# that outlives the cluster (it keeps host port 4500), so it is explicitly
# removed on teardown and re-warmed after a rebuild.
# ----------------------------------------------------------------------------
floci_aws() {
  # floci accepts any non-empty credentials; avoid depending on an aws profile
  AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1 \
    aws --endpoint-url "$FLOCI_ENDPOINT" "$@"
}

floci_backup_s3() {
  command -v aws >/dev/null 2>&1 || { warn "aws CLI missing — skipping floci S3 backup"; return 0; }
  curl -sf -o /dev/null --max-time 5 "$FLOCI_ENDPOINT/" \
    || { warn "floci unreachable — skipping S3 backup"; return 0; }
  local buckets bucket
  buckets="$(floci_aws s3api list-buckets --query 'Buckets[].Name' --output text 2>/dev/null || true)"
  if [ -z "$buckets" ]; then
    log "floci has no buckets to back up"
    return 0
  fi
  mkdir -p "$FLOCI_BACKUP_DIR"
  chmod 700 "$FLOCI_BACKUP_DIR"
  for bucket in $buckets; do
    log "backing up floci bucket: $bucket"
    floci_aws s3 sync "s3://$bucket" "$FLOCI_BACKUP_DIR/$bucket" --only-show-errors \
      || warn "backup of bucket $bucket failed"
  done
}

floci_stop_ui() {
  command -v docker >/dev/null 2>&1 || return 0
  if docker ps -a --format '{{.Names}}' | grep -qx "floci-aws-ui"; then
    log "removing the floci console container (it would hold host port 4500)"
    docker rm -f floci-aws-ui >/dev/null 2>&1 || warn "could not remove floci-aws-ui"
  fi
}

floci_restore_s3() {
  command -v aws >/dev/null 2>&1 || { warn "aws CLI missing — skipping floci S3 restore"; return 0; }
  [ -d "$FLOCI_BACKUP_DIR" ] || return 0
  local buckets bucket i
  buckets="$(find "$FLOCI_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null || true)"
  [ -z "$buckets" ] && return 0
  log "waiting for floci to answer on $FLOCI_ENDPOINT"
  for i in $(seq 1 30); do
    curl -sf -o /dev/null --max-time 3 "$FLOCI_ENDPOINT/" && break
    if [ "$i" = 30 ]; then
      warn "floci unreachable — skipping S3 restore"
      return 0
    fi
    sleep 2
  done
  for bucket in $buckets; do
    log "restoring floci bucket: $bucket"
    floci_aws s3 mb "s3://$bucket" >/dev/null 2>&1 || true
    floci_aws s3 sync "$FLOCI_BACKUP_DIR/$bucket" "s3://$bucket" --only-show-errors \
      || warn "restore of bucket $bucket failed"
  done
}

floci_start_ui() {
  # floci spawns the console sidecar on the first request to /_floci/ui
  log "warming the floci console"
  curl -s -o /dev/null -L --max-time 60 "$FLOCI_ENDPOINT/_floci/ui" \
    || warn "floci console not responding yet — open it once floci is ready"
}

wait_for_gitops() {
  log "waiting for the ArgoCD root app to sync floci + demo (GitOps converge)"
  local i h s
  for i in $(seq 1 90); do
    h="$(kubectl -n argocd get application root -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
    s="$(kubectl -n argocd get application root -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
    if [ "$h" = "Healthy" ] && [ "$s" = "Synced" ]; then
      log "GitOps converged — everything is in sync"
      return 0
    fi
    if [ "$i" = 90 ]; then
      warn "root app not fully synced yet (health=${h:-?} sync=${s:-?}) — watch it at http://argocd.homelab.local"
      return 0
    fi
    sleep 10
  done
}

# ----------------------------------------------------------------------------
# SSO: register Dex as an OIDC auth source in Gitea (idempotent)
# ----------------------------------------------------------------------------
ensure_sso_gitea() {
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  if kubectl -n gitea exec deploy/gitea -- gitea admin auth list 2>/dev/null | grep -qw dex; then
    return 0
  fi
  log "registering Dex as an OIDC auth source in Gitea (SSO)"
  kubectl -n gitea exec deploy/gitea -- gitea admin auth add-oauth \
    --name dex \
    --provider openidConnect \
    --key gitea \
    --secret "${DEX_GITEA_SECRET:?missing DEX_GITEA_SECRET in $ENV_FILE}" \
    --auto-discover-url "https://dex.homelab.local/.well-known/openid-configuration" \
    || warn "Gitea OIDC registration failed — add it via Site Administration -> Authentication Sources (see README: SSO)"
}

print_summary() {
  local argopass
  argopass="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
  command -v aws >/dev/null 2>&1 || warn "aws CLI not found — install it to poke floci (pipx install awscli)"
  cat <<EOF

----------------------------------------------------------------------
 Home lab is up!   (cluster: $CLUSTER_NAME — 1 server + 2 agents)

   ArgoCD UI    http://argocd.homelab.local
                  user: admin   password: $argopass
   Gitea        http://gitea.homelab.local
                  user: $GITEA_USER   password: see .homelab.env
   Demo app     http://demo.homelab.local
   floci (AWS)  http://floci.homelab.local

 Try the AWS emulator (one-time: aws configure --profile floci,
   any values work, e.g. test / test / us-east-1):
   aws --profile floci --endpoint-url http://floci.homelab.local s3 mb s3://test-bucket
   aws --profile floci --endpoint-url http://floci.homelab.local s3 ls

 Or provision "AWS" resources with Terraform against floci:
   cd "$SCRIPT_DIR/terraform-aws-demo" && terraform init && terraform apply

 To open the UIs from a Windows browser, add this line to
 C:\\Windows\\System32\\drivers\\etc\\hosts (elevated PowerShell):
   $HOSTS_LINE

 Stop for the night (keeps all state):   k3d cluster stop $CLUSTER_NAME
 Resume next day:                        k3d cluster start $CLUSTER_NAME
 Full teardown:                          ./setup.sh --destroy
----------------------------------------------------------------------
EOF
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
  if [ "$ACTION" = "destroy" ]; then
    preflight terraform kubectl k3d
    # floci data and its sibling console container live outside the cluster
    floci_backup_s3
    floci_stop_ui
    tf_destroy_root argocd-bootstrap || warn "argocd-bootstrap destroy failed — continuing"
    tf_destroy_root cluster-services  || warn "cluster-services destroy failed — continuing"
    k3d cluster delete "$CLUSTER_NAME" || warn "k3d cluster delete failed — is it running?"
    log "teardown complete (/etc/hosts entries were left in place, they are harmless)"
    exit 0
  fi

  preflight docker kubectl k3d terraform helm git curl
  ensure_cluster
  ensure_credentials
  ensure_hosts
  prepare_helm_repos
  tf_apply_root cluster-services     # root 1: Gitea + ArgoCD + ingresses
  ensure_monitoring_secrets          # Grafana secret must exist before the app syncs
  seed_gitops_repo                   # create repo + push the seed
  tf_apply_root argocd-bootstrap     # root 2: repo connection + root app
  # the seed force-pushes a new commit; poke ArgoCD so it does not wait for
  # its 3-minute poll and wait_for_gitops sees newly added apps immediately
  kubectl -n argocd annotate application root argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true
  wait_for_gitops
  floci_restore_s3
  floci_start_ui
  # TLS first: Gitea's OIDC discovery goes through the dex ingress, and
  # without the mkcert secret traefik answers with its default
  # *.traefik.default cert -> registration fails the SAN check
  ensure_tls_secrets
  ensure_sso_gitea
  print_summary
}

main "$@"
