# Cilium as the cluster's CNI, as an overlay (VXLAN), without kube-proxy. Cilium is only the network layer here: pod networking,
# Services and network policies. Istio (ambient) does mutual TLS, who-calls-whom rules and ingress (docs/architecture.md).
#
# Why this lives in Terraform and not in Argo CD: nodes do not become Ready without a CNI, and Argo CD needs nodes. Cilium is the
# one piece of cluster software that has to exist before anything else (Argo CD is installed after it).

# --- Gateway API CRDs --------------------------------------------------------------------------------------------------------
# For Istio's gateways and waypoints (Cilium's own Gateway API support is off). They are installed here, with the cluster's first
# software, so that they exist before GitOps deploys Istio. The release asset is kept in charts/gateway-api-crds exactly as upstream
# publishes it, and its SHA-256 is checked, so what is installed is what was reviewed. They are installed with the Helm provider, not
# the kubectl provider: only the Helm provider can plan before the cluster exists.
resource "helm_release" "gateway_api_crds" {
  name      = "gateway-api-crds"
  chart     = "${path.module}/charts/gateway-api-crds"
  version   = trimprefix(var.gateway_api_version, "v")
  namespace = "kube-system"

  lifecycle {
    precondition {
      condition     = filesha256("${path.module}/charts/gateway-api-crds/templates/experimental-install.yaml") == var.gateway_crds_sha256
      error_message = "charts/gateway-api-crds/templates/experimental-install.yaml does not match gateway_crds_sha256 (Gateway API ${var.gateway_api_version}). Refusing to install it; use scripts/update-gateway-api-crds.sh."
    }
  }
}

# --- Cilium ------------------------------------------------------------------------------------------------------------------
# wait = false: there are no nodes yet, so nothing can become ready here. The node group (modules/eks-nodes) waits for its nodes to
# be Ready, and they only are once the Cilium agent runs on them, so a broken Cilium fails that step instead of this one.
resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io/"
  chart      = "cilium"
  version    = var.cilium_version
  namespace  = "kube-system"

  wait = false

  values = [yamlencode(merge({
    # Overlay: pod traffic between nodes is VXLAN-encapsulated, so pods need no VPC addresses and the VPC can stay small.
    routingMode    = "tunnel"
    tunnelProtocol = "vxlan"
    ipam = {
      mode = "cluster-pool"
      operator = {
        clusterPoolIPv4PodCIDRList = [var.pod_cidr]
        clusterPoolIPv4MaskSize    = var.pod_cidr_mask_size
      }
    }

    # No kube-proxy on this cluster: Cilium implements Services and reaches the API server by name.
    kubeProxyReplacement = true
    k8sServiceHost       = var.api_server_host
    k8sServicePort       = 443

    # Settings for Istio ambient next to kube-proxy replacement (Cilium's Istio guide):
    #  - socket load balancing only in the host namespace: otherwise Cilium translates a Service address inside the pod before
    #    ztunnel sees the connection, and Istio's capture and routing break,
    #  - Cilium does not own the CNI configuration: otherwise it removes Istio's CNI plugin from the chain.
    socketLB = {
      hostNamespaceOnly = true
    }
    cni = {
      exclusive = false
    }
    # bpf.masquerade stays unset (off, iptables masquerading): BPF masquerading breaks ambient health checks. CHECK in session 1.

    # Cilium's own Gateway API support and flow visibility (Hubble) are off. Istio's gateways serve ingress, and the Load Balancer
    # Controller registers the nodes with the ALB (modules/alb), so no Service of type LoadBalancer exists.
    gatewayAPI = {
      enabled = false
    }
    hubble = {
      enabled = false
    }

    # The operator runs on the platform nodes (the other pools are tainted). Setting tolerations replaces the chart's list, so the
    # entries that let it start on a node before its network is ready are repeated (it hands out the pod CIDRs); the chart adds the
    # toleration for Cilium's own agent-not-ready taint by itself. It also runs long before Istio does (cni.istio.io/not-ready,
    # modules/eks-nodes). The agent and Envoy DaemonSets tolerate every taint by default.
    operator = {
      replicas     = var.operator_replicas
      nodeSelector = { "kubernetes.io/os" = "linux", (var.pool_label_key) = var.operator_pool }
      tolerations = [
        { key = var.pool_label_key, operator = "Equal", value = var.operator_pool, effect = "NoSchedule" },
        { key = "node.kubernetes.io/not-ready", operator = "Exists" },
        { key = "node.cloudprovider.kubernetes.io/uninitialized", operator = "Exists" },
        { key = "cni.istio.io/not-ready", operator = "Exists" },
      ]
    }
  }))]
}
