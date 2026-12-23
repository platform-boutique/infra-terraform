# Argo CD, installed once by Terraform, which then hands the cluster over to Git.
#
# Terraform builds what has to exist before anything can be deployed from Git (network, control plane, Cilium, nodes, storage class) and
# installs ONLY Argo CD, the root Application and the two things Git cannot carry (see below). From the moment the root Application
# syncs, Git is the single source of truth: Argo CD re-applies its own full configuration (gitops/argocd/values.yaml: Dex single sign-on,
# RBAC, resources ...) and manages its own upgrades through the `argocd` Application of the Helm repository.
#
#   Terraform (this module)                              Git (platform-demo-helm, gitops/)
#   -----------------------                              ---------------------------------
#   namespaces argocd, external-secrets, karpenter,      apps/: projects, ApplicationSets, Kyverno, policies ...
#     stage-monitoring, prod-monitoring, monitoring,
#     prod-email-service
#   ServiceAccount external-secrets/external-secrets  -> apps/ (External Secrets Operator, serviceAccount.create=false)
#   ServiceAccounts of the LB Controller, Karpenter,  -> their charts, serviceAccount.create=false
#     observability backends, Grafana, the environments' SecretStores (external-secrets-<env>), prod email-service
#   helm release argocd (minimal bootstrap values)       apps/application-argocd.yaml: Argo CD manages itself
#   helm release argocd-root (AppProject + root app) ->  the root app syncs apps/
#
# Everything here is installed with the Helm provider only: it is the one that can plan before the cluster exists (kubernetes_manifest
# cannot). Hence the two tiny local charts in charts/. Nothing here creates an AWS resource from Kubernetes: Argo CD has no
# LoadBalancer Service and no Ingress, it is reached through the ALB and the ingress gateway (docs/alb-and-gateway.md).
#
# The cluster is brand new when this runs: no Kyverno (its policies and webhooks arrive later through Git), no External Secrets Operator,
# no Prometheus/monitoring CRDs, no Gateway. Nothing in the bootstrap depends on them (no ServiceMonitor, no ExternalSecret, no policy exception).

locals {
  # Names that Git refers to. They are fixed on purpose and must not be changed here alone: gitops/layers/platform/application-argocd.yaml has
  # releaseName `argocd` and destination namespace `argocd`, so the resources of the release below keep the names Argo CD will
  # re-apply them under (it adopts them instead of creating a second Argo CD next to the first one).
  argocd_namespace         = "argocd"
  argocd_release_name      = "argocd"
  external_secrets_ns      = split("/", var.external_secrets_service_account)[0]
  external_secrets_account = split("/", var.external_secrets_service_account)[1]

  # The other service accounts with an IAM role (namespace/name => role ARN), and those of their namespaces that do not exist yet.
  irsa_accounts = merge(
    {
      (var.load_balancer_controller_service_account) = var.load_balancer_controller_role_arn
      (var.karpenter_service_account)                = var.karpenter_role_arn
      (var.email_service_account)                    = var.email_service_role_arn
      (var.grafana_service_account)                  = var.grafana_role_arn
    },
    var.external_secrets_environment_role_arns,
    merge([for stack, accounts in var.observability_service_accounts : { for a in accounts : a => var.observability_role_arns[stack] }]...),
  )
  restricted_namespaces = sort(distinct([for a, _ in local.irsa_accounts : split("/", a)[0] if !contains(["kube-system", local.external_secrets_ns], split("/", a)[0])]))
}

# --- Namespaces and the service accounts with IAM roles ----------------------------------------------------------------------------
# Created here and not by Argo CD for two reasons:
#  - a service account carries its IAM role's ARN (eks.amazonaws.com/role-arn), which contains the AWS account id and is only known to
#    Terraform. Git is public and never holds it: the External Secrets, Load Balancer Controller, Karpenter, observability and
#    email-service charts in Git run with serviceAccount.create=false and simply use these accounts,
#  - the Pod Security labels are in place before the first pod is created.
# The Argo CD Applications may still use CreateNamespace/managedNamespaceMetadata on these namespaces: the labels are identical.
# Released in kube-system (a namespace that Helm does not manage), so that uninstalling the release can delete the namespaces it created.
resource "helm_release" "prerequisites" {
  name      = "bootstrap-prerequisites"
  chart     = "${path.module}/charts/prerequisites"
  namespace = "kube-system"

  # Do not wait for the namespaces to disappear on destroy: a namespace with a stuck finalizer would hang the destroy for nothing.
  wait    = false
  timeout = 120

  values = [yamlencode({
    argocd = {
      namespace = local.argocd_namespace
    }
    externalSecrets = {
      namespace      = local.external_secrets_ns
      serviceAccount = local.external_secrets_account
      roleArn        = var.external_secrets_role_arn
    }
    restrictedNamespaces = local.restricted_namespaces
    serviceAccounts = [
      for account, role_arn in local.irsa_accounts : {
        namespace = split("/", account)[0]
        name      = split("/", account)[1]
        roleArn   = role_arn
      }
    ]
  })]
}

# --- Argo CD, bootstrap only --------------------------------------------------------------------------------------------------------
# Chart version: the one gitops/layers/platform/application-argocd.yaml of the Helm repository pins (targetRevision). Keep the two in
# step: if they differ, the first sync of the `argocd` Application is an upgrade or downgrade of this release's resources.
#
# THE HAND-OVER. This release is bootstrap-only. After the root Application has synced, the Application `argocd` (releaseName argocd,
# same chart, values from Git) re-applies every resource of this release with the full configuration. Terraform and Argo CD must not
# fight over it, so Terraform stops managing the release after creating it:
#  - lifecycle.ignore_changes on `values` and `version`: a later edit of the bootstrap values below, or of argocd_chart_version, is
#    ignored by plan and apply. To change Argo CD, change the Helm repository; to run a new bootstrap, destroy and rebuild.
#  - Terraform never reads the live objects of the release (the Helm provider only compares the release record, a Secret that Argo CD
#    does not touch: it renders the chart with `helm template` and applies the result itself), so Argo CD's changes show up as no drift.
#  - destroy: scripts/destroy-prepare.sh removes the Argo CD Applications first; Terraform then uninstalls this release and, with the
#    cluster, everything else.
# Only what is needed to get in and to sync is set here. Everything else is Git's.
resource "helm_release" "argocd" {
  name       = local.argocd_release_name
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.argocd_chart_version
  namespace  = local.argocd_namespace

  # The namespace is created by the prerequisites release (with its labels), not by Helm.
  create_namespace = false

  # Wait until Argo CD is up: the root Application (next resource) needs its CRDs and controllers. The cluster has Ready nodes,
  # Cilium and CoreDNS by now, so a failure here is a real one.
  wait    = true
  timeout = 900

  values = [yamlencode({
    global = {
      domain = var.hostname

      # Every node is tainted by pool: Argo CD runs on the platform pool. It also tolerates the startup taint cni.istio.io/not-ready
      # (modules/eks-nodes), because it is what installs Istio, whose istiod removes that taint.
      nodeSelector = {
        "platform.demo/pool" = "platform"
      }
      tolerations = [
        { key = "platform.demo/pool", operator = "Equal", value = "platform", effect = "NoSchedule" },
        { key = "cni.istio.io/not-ready", operator = "Exists", effect = "NoSchedule" },
      ]

      # The chart's NetworkPolicy for the server admits every pod (`ingress: [{}]`), and allow rules add up, so it cancels the Cilium
      # policy that Git installs. The chart creates a component's policy when this OR the component's own switch is on: off here, on
      # below for every other component, off for the server (its default).
      networkPolicy = {
        create = false
      }
    }

    controller = {
      networkPolicy = { create = true }
    }
    repoServer = {
      networkPolicy = { create = true }
    }
    applicationSet = {
      networkPolicy = { create = true }
    }
    redis = {
      networkPolicy = { create = true }
    }

    configs = {
      params = {
        # TLS ends at the ALB; the ingress gateway talks plain HTTP to the server inside the cluster.
        "server.insecure" = true
        # As in gitops/argocd/values.yaml, from the first controller on: compared client-side, objects whose fields the API server
        # fills in (CRDs among them) show as OutOfSync.
        "controller.diff.server.side" = true
      }
      cm = {
        url = "https://${var.hostname}"

        # Same as gitops/argocd/values.yaml: no local accounts. Git switches it off in any case, so enabling it here is only a window
        # between the install and the first sync (minutes) in which the initial admin password exists: see argocd_admin_enabled.
        "admin.enabled" = tostring(var.admin_enabled)

        # Argo CD has no health for Applications, so the waves of the first sync would not wait for one another (F-07). The same text as
        # in gitops/argocd/values.yaml, which takes over once the root Application has synced.
        "resource.customizations.health.argoproj.io_Application" = file("${path.module}/application-health.lua")
      }
    }

    # Single sign-on is the standalone Dex that Git installs later; the Dex bundled with Argo CD and the notifications controller
    # are off in Git too, and must not start here only to be deleted again.
    dex = {
      enabled = false
    }
    notifications = {
      enabled = false
    }

    # Reached only through the Gateway: a ClusterIP Service (the chart's default, spelled out). Never a LoadBalancer, never an Ingress:
    # nothing in Kubernetes creates an AWS resource.
    server = {
      service = {
        type = "ClusterIP"
      }
    }
  })]

  lifecycle {
    ignore_changes = [values, version]
  }

  depends_on = [helm_release.prerequisites]
}

# --- The root Application ---------------------------------------------------------------------------------------------------------
# The AppProject platform-admin and the Application platform-root, the same objects as gitops/bootstrap/root.yaml of the Helm
# repository. The AppProject is ALSO declared in Git (gitops/apps/appproject-platform-admin.yaml, "adopted from bootstrap/root.yaml"):
# the copy here only lets the root Application start, the one in Git is the reviewed one; keep them identical.
# Needs the Argo CD CRDs, hence the dependency on the (waiting) Argo CD release.
resource "helm_release" "root" {
  name      = "argocd-root"
  chart     = "${path.module}/charts/root"
  namespace = local.argocd_namespace

  wait    = false
  timeout = 120

  values = [yamlencode({
    namespace = local.argocd_namespace
    repoURL   = var.git_repo_url
    revision  = var.git_revision
    path      = var.git_path
  })]

  depends_on = [helm_release.argocd]
}
