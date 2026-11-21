###############################################################################
# Root 1 — platform services: Gitea (Git) + ArgoCD (GitOps engine)
#
# Terraform's job here is *bootstrap only*: stand up the Git server and the
# GitOps engine. Everything deployed afterwards lives in Git and is
# reconciled by ArgoCD. Never point Terraform at app manifests — that's
# ArgoCD's job (that's the GitOps part).
#
# State is local (terraform.tfstate in this folder) — fine for a lab.
# Note: the Gitea admin password is stored in the state file.
###############################################################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.13"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.30"
    }
  }
}

variable "cluster_name" {
  type    = string
  default = "homelab"
}

variable "gitea_admin_username" {
  type    = string
  default = "gitea-admin"
}

variable "gitea_admin_password" {
  type      = string
  sensitive = true
}

locals {
  kubeconfig = pathexpand("~/.kube/config")
  context    = "k3d-${var.cluster_name}"
}

provider "kubernetes" {
  config_path    = local.kubeconfig
  config_context = local.context
}

provider "helm" {
  kubernetes {
    config_path    = local.kubeconfig
    config_context = local.context
  }
}

# ---------------------------------------------------------------------------
# Gitea — self-contained Git server, so the GitOps loop needs no external
# account (no GitHub, no PATs, works offline). Data on a local-path PVC:
# survives  k3d cluster stop/start, lost on  k3d cluster delete.
# ---------------------------------------------------------------------------
resource "helm_release" "gitea" {
  name             = "gitea"
  namespace        = "gitea"
  create_namespace = true
  repository       = "https://dl.gitea.com/charts/"
  chart            = "gitea"
  # pinned to the deployed version — floating chart versions silently
  # shift values keys (this release runs the chart-default subcharts)
  version = "12.7.0"

  wait    = true
  timeout = 600

  values = [yamlencode({
    # keep the footprint small for a lab: sqlite instead of subcharts
    postgresql = { enabled = false }
    redis      = { enabled = false }
    memcached  = { enabled = false }

    persistence = {
      enabled = true
      size    = "5Gi" # k3s ships local-path as the default StorageClass
    }

    service = {
      http = { type = "ClusterIP" }
    }

    gitea = {
      admin = {
        username = var.gitea_admin_username
        password = var.gitea_admin_password
      }
    }
  })]
}

# ---------------------------------------------------------------------------
# ArgoCD — the GitOps engine
# ---------------------------------------------------------------------------
resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  # pinned to the deployed version — chart 10 dropped the legacy
  # server.insecure values key, which broke the http ingress (see below)
  version = "10.18.2"

  wait    = true
  timeout = 900

  values = [yamlencode({
    # plain HTTP behind the traefik ingress on localhost:80. ArgoCD v3
    # reads this from the cmd-params ConfigMap; the legacy top-level
    # server.insecure key is ignored by chart >= 10 and the server
    # falls back to secure mode (http->https redirect loop).
    configs = {
      params = {
        "server.insecure" = true
      }
    }
  })]
}

# ---------------------------------------------------------------------------
# Ingresses (plain manifests instead of chart values — one less values-dialect
# to keep track of). Traefik comes bundled with k3s.
# ---------------------------------------------------------------------------
resource "kubernetes_manifest" "gitea_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "Ingress"
    metadata = {
      name      = "gitea"
      namespace = "gitea"
    }
    spec = {
      ingressClassName = "traefik"
      # mkcert wildcard cert, pre-created by setup.sh (homelab-tls)
      tls = [{
        hosts      = ["gitea.homelab.local"]
        secretName = "homelab-tls"
      }]
      rules = [{
        host = "gitea.homelab.local"
        http = {
          paths = [{
            path     = "/"
            pathType = "Prefix"
            backend = {
              service = {
                name = "gitea-http"
                port = { number = 3000 }
              }
            }
          }]
        }
      }]
    }
  }

  depends_on = [helm_release.gitea]
}

output "gitea_url" {
  value = "http://gitea.homelab.local (user: ${var.gitea_admin_username})"
}

output "argocd_ui" {
  value = "http://argocd.homelab.local"
}
