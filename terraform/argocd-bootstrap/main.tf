###############################################################################
# Root 2 — ArgoCD bootstrap: repository connection + the root Application
#
# This is a separate root on purpose: kubernetes_manifest needs the ArgoCD
# CRDs (Application) to exist at plan time, and they are only installed by
# root 1. The setup script always runs root 1 first.
#
# What happens after apply:
#   root app "root" watches <gitea>/apps/  (app-of-apps pattern)
#     -> creates Application "floci" and Application "demo"
#        -> each syncs its manifests/ folder into the cluster
# From here on, you change things by pushing to the Gitea repo. No kubectl.
###############################################################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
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

variable "repo_name" {
  type    = string
  default = "homelab"
}

locals {
  context = "k3d-${var.cluster_name}"
  # In-cluster service DNS — ArgoCD talks to Gitea through the cluster network
  repo_url = "http://gitea-http.gitea.svc.cluster.local:3000/${var.gitea_admin_username}/${var.repo_name}.git"
}

provider "kubernetes" {
  config_path    = pathexpand("~/.kube/config")
  config_context = local.context
}

# ArgoCD learns about the Gitea repo through a labeled secret.
resource "kubernetes_secret" "gitea_repo" {
  metadata {
    name      = "repo-gitea"
    namespace = "argocd"
    labels = {
      "argocd.argoproj.io/secret-type" = "repository"
    }
  }

  # NOTE: the kubernetes provider has no string_data argument, and its
  # data values must be PLAINTEXT — the provider base64-encodes them
  # itself. Pre-encoding here double-encodes the secret and ArgoCD
  # fails against Gitea with "authentication required".
  data = {
    type     = "git"
    url      = local.repo_url
    username = var.gitea_admin_username
    password = var.gitea_admin_password
  }
}

resource "kubernetes_manifest" "argocd_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "Ingress"
    metadata = {
      name      = "argocd"
      namespace = "argocd"
    }
    spec = {
      ingressClassName = "traefik"
      # mkcert wildcard cert, pre-created by setup.sh (homelab-tls)
      tls = [{
        hosts      = ["argocd.homelab.local"]
        secretName = "homelab-tls"
      }]
      rules = [{
        host = "argocd.homelab.local"
        http = {
          paths = [{
            path     = "/"
            pathType = "Prefix"
            backend = {
              service = {
                name = "argocd-server"
                port = { number = 80 }
              }
            }
          }]
        }
      }]
    }
  }
}

# The root Application (app-of-apps): everything in apps/ flows from here.
resource "kubernetes_manifest" "root_app" {
  manifest = {
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name      = "root"
      namespace = "argocd"
    }
    spec = {
      project = "default"
      source = {
        repoURL        = local.repo_url
        targetRevision = "main"
        path           = "apps"
      }
      destination = {
        server    = "https://kubernetes.default.svc"
        namespace = "argocd"
      }
      syncPolicy = {
        automated = {
          prune    = true
          selfHeal = true
        }
      }
    }
  }

  depends_on = [kubernetes_secret.gitea_repo, kubernetes_manifest.argocd_ingress]
}

output "root_app" {
  value = "argocd app get root -n argocd"
}
