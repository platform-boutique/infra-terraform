# Architecture

## Stacks

Three Terraform projects with separate state, split by how long their contents live:

| Stack | Contains | Lives | Applied by |
|---|---|---|---|
| `stacks/bootstrap` | state bucket and its KMS key, GitHub OIDC provider, the plan and apply roles | forever | a person, with `scripts/bootstrap.sh` (the pipeline's own roles live here) |
| `stacks/foundation` | the ACM certificate for the domain, the SES domain identity with DKIM, the S3 buckets of the observability stacks | forever | the Foundation workflow |
| `stacks/platform` | network, EKS, Cilium, nodes, the gp3 StorageClass, the gp3 StorageClass, Argo CD (bootstrap), ALB, DNS records, the databases and caches, the External Secrets roles | hours, then destroyed | the Deploy and Destroy workflows |

A destroy of the platform therefore cannot touch the certificate, the hosted zone, the state or the roles. Every value of the
environment is in `stacks/<stack>/<stack>.auto.tfvars`; modules have no environment defaults, so there is one place to change a size,
a zone or a version. Provider versions are pinned exactly in each stack's `versions.tf` (the modules state only a lower bound).

## Network

| | Zone a | Zone b | Zone c |
|---|---|---|---|
| Public subnet (ALB, NAT gateway) | 10.0.0.0/24 | 10.0.1.0/24 | 10.0.2.0/24 |
| Private subnet (nodes) | 10.0.10.0/24 | 10.0.11.0/24 | 10.0.12.0/24 |

Each private subnet routes outbound traffic through the NAT gateway of its own zone, so the loss of a zone does not cut the others off.
There is one NAT gateway per zone on purpose (INFRA-PLAN I-06): one gateway would be about 0.09 USD per hour cheaper, but a zone outage would
then cut every private subnet off. There is no switch for it.
A gateway endpoint for S3 (free) is added to the private route tables, so traffic to S3 (ECR image layers, the observability buckets) does not pass the NAT gateways, which bill per GiB.
The subnets are carved out of the VPC CIDR with `cidrsubnet`; the module only accepts a VPC CIDR between /8 and /16, so that every subnet is a /24.
The default security group allows nothing.

## Cluster, and why there are several modules for it

The community EKS module cannot create the cluster, Cilium and the nodes in one go:

1. **`eks-cluster`**: the control plane with *no* add-ons. EKS does not install the AWS VPC CNI, kube-proxy or CoreDNS here.
2. **`cilium`**: the Gateway API CRDs for Istio (experimental channel, vendored unchanged in `modules/cilium/charts/gateway-api-crds`, checked against a SHA-256 and installed with the Helm provider, the only one that can plan before the cluster exists), then Cilium. It has to come before the nodes: a managed node group only becomes active when its
   nodes are Ready, and a node is not Ready until a CNI runs. Argo CD cannot do this job, because it needs nodes.
3. **`eks-nodes`**: the three Spot node groups (one per pool), CoreDNS and the EBS CSI driver (both need nodes).
   Beside it, **`karpenter`** creates the AWS side of Karpenter (see [Karpenter](#karpenter-the-aws-side)).
4. **`storage-class`**: the default `gp3` StorageClass, after the EBS CSI driver.
5. **`argocd-bootstrap`**: Argo CD, the root Application, the namespaces and service accounts that carry an IAM role. Then Git takes over.

## How a cluster is bootstrapped, and where Terraform stops

```text
Terraform (stacks/platform)                                                      Git (platform-demo-helm, gitops/)
---------------------------                                                      ---------------------------------
network -> eks-cluster (control plane, access entries)
        -> cilium (Gateway API CRDs, Cilium)
        -> eks-nodes (Spot nodes Ready, CoreDNS, EBS CSI)
        -> storage-class (gp3 default, gp2 demoted)
        -> argocd-bootstrap
             namespaces argocd, external-secrets, karpenter, stage- and prod-monitoring, monitoring, prod-email-service
             ServiceAccounts with IAM role annotations: External Secrets, LB Controller, Karpenter, observability, Grafana, email-service
             helm release "argocd"       minimal values, bootstrap only
             helm release "argocd-root"  AppProject platform-admin + Application platform-root ---> platform-root syncs gitops/apps
        -> alb, dns (independent of the above)                                                          |
                                                                                                        v
                                                       Application argocd: Argo CD re-applies its OWN full values (Dex, RBAC ...)
                                                       External Secrets Operator (serviceAccount.create=false, name=external-secrets)
                                                       Kyverno and policies, Gateway and HTTPRoutes, Dex, Backstage, the shop ...
```

**What Terraform installs, and why only that.** Argo CD cannot install itself on nodes that do not exist, so the cluster, the CNI, the
nodes and the storage class come first, then Argo CD and the one object that starts everything else. Everything else (Kyverno, the
External Secrets Operator, the Gateway, the shop) is Git's. Only the Helm provider is used for this (plus one Kubernetes-provider
annotation, see Storage): it is the one that can plan before the cluster exists.

**The hand-over, and why Terraform and Argo CD do not fight.** The Helm release `argocd` is *bootstrap only*. Its values are the
minimum needed to get in (platform pool placement, public URL, plain HTTP behind the ALB, no Dex, no notifications, a `ClusterIP` Service). After the root
Application syncs, the Application `argocd` of the Helm repository (same release name and namespace, same chart version, values from
Git) re-applies every resource of the release with the full configuration and from then on manages and upgrades Argo CD. To keep
Terraform out of the way:

- `ignore_changes = [values, version]` on the release: editing the bootstrap values or the chart version in Terraform does nothing after
  the first install. Change Argo CD in Git.
- The Helm provider only compares the release record (a Secret that Argo CD never touches, because it renders the chart itself and
  applies the result), so Argo CD's changes are not drift for Terraform.
- The chart version (`argocd_chart_version`) must equal `targetRevision` in `gitops/layers/platform/application-argocd.yaml`, or the first sync is an
  up- or downgrade.
- The AppProject `platform-admin` exists twice on purpose: Terraform's copy lets the root Application start, the copy in Git
  (`appproject-platform-admin.yaml`) is the reviewed one. Keep them identical.
- The namespaces `argocd`, `external-secrets`, `karpenter`, `stage-monitoring`, `prod-monitoring`, `monitoring` and `prod-email-service` and those service accounts are Terraform's; the `CreateNamespace` /
  `managedNamespaceMetadata` of Argo CD's Applications set the same labels.
- On destroy `scripts/destroy-prepare.sh` removes the Applications first (without letting Argo CD prune itself), then Terraform
  uninstalls both releases.

**Why these service accounts are created here.** An `eks.amazonaws.com/role-arn` annotation contains the AWS account id,
which must not be in a public Git repository. The charts in Git run with `serviceAccount.create=false`:
`external-secrets/external-secrets`, `kube-system/aws-load-balancer-controller`, `karpenter/karpenter`, the environments' `external-secrets/external-secrets-<env>`, prod's `prod-email-service/email-service` (`email_service_account`) the observability backends'
(`observability_service_accounts`) and Grafana's (`grafana_service_account`). The platform tenant's role in `secrets_access` trusts exactly `external-secrets/external-secrets` (`external_secrets_service_account`). The other tenants' roles trust `external-secrets/external-secrets-<env>` (see [Secrets](secrets.md#one-role-per-tenant)).

**Argo CD is reached only through the Gateway.** Its Service is `ClusterIP`; there is no `LoadBalancer` and no Ingress, so Kubernetes
creates no AWS resource. `https://argocd.platform-demo.click` works once Git has created the Gateway and the HTTPRoute (`argocd` is in
`hostnames`, so the DNS record exists from the start).

**Getting in.** There is no local account: Git disables `admin`, and so does the bootstrap install (`argocd_admin_enabled = false`), so
no password exists. A person signs in with GitHub through Dex, which needs the External Secrets Operator and the OAuth App secrets
([Secrets](secrets.md)). Until then, or if Dex is broken, the break-glass path is `argocd --core`: it talks to the Kubernetes API with
the person's own IAM identity (cluster-admin through `admin_user_names`) and needs no password. See
[Operations](operations.md#getting-into-argo-cd).

## Storage

EKS ships only the legacy `gp2` StorageClass. `modules/storage-class` creates `gp3` (EBS CSI driver, encrypted, `WaitForFirstConsumer`,
expandable, reclaim `Delete`) through a tiny local Helm chart and makes it the only default. EKS owns `gp2`, so Helm cannot edit it: its
default annotation is turned off with the Kubernetes provider's `kubernetes_annotations`, the only use of that provider in the stack.
EBS volumes belong to one zone: a pod with a volume (Loki, Mimir, Grafana) can only restart in that zone.

Volumes the cluster creates are not Terraform resources. `scripts/destroy-prepare.sh` deletes the claims and waits for the driver to
delete the volumes; `scripts/destroy-verify.sh` lists what is left. Databases on RDS are Terraform resources and are destroyed by it.

## Cilium

Cilium is only the network layer: pod networking, Services and network policies. Istio (ambient) does mutual TLS, who-calls-whom
rules and ingress.

| Setting | Value | Why |
|---|---|---|
| Routing | tunnel (VXLAN, UDP 8472) | pods need no VPC addresses; the VPC stays small |
| Pod CIDR | 10.244.0.0/16, a /24 per node | must not overlap the VPC (10.0.0.0/16) or services (172.20.0.0/16) |
| kube-proxy | replaced | Cilium implements Services; it reaches the API server by its DNS name |
| `socketLB.hostNamespaceOnly` | `true` | with kube-proxy replacement, Istio ambient needs Services translated outside the pod's namespace |
| `cni.exclusive` | `false` | otherwise Cilium removes Istio's CNI plugin |
| `bpf.masquerade` | unset (off) | BPF masquerading breaks ambient health checks; check in session 1 |
| Gateway API | off in Cilium | Istio's gateways take over; only the CRDs are installed here |
| Operator | 2 replicas on the `platform` pool | nodeSelector and toleration for `platform.demo/pool=platform`; the other pools are tainted |

There is no encryption or authentication in Cilium: Istio mTLS encrypts what is in the mesh. Traffic outside the mesh is not
encrypted between nodes, so every namespace that talks must be enrolled. Flow visibility (Hubble) is not installed; for a blocked
connection run `cilium-dbg monitor --type drop` in the Cilium pod on the node.

### Risks of the first Deploy with these settings

None of this could be tested without building the cluster.

1. **Webhooks and the overlay.** The EKS control plane cannot reach pod addresses (the pod CIDR is not routed in the VPC). Every admission webhook of a
   component installed through Git (Kyverno, External Secrets, istiod, the Load Balancer Controller ...) must run with `hostNetwork: true` on a port the node security
   group opens from the control plane, or the API server cannot call it. The community module's rules open 443, 4443, 6443, 8443, 9443,
   10250 and 10251; `modules/eks-cluster` adds 15017 (istiod) and 9444 (Load Balancer Controller).
2. **Cilium with Istio ambient.** The combination of kube-proxy replacement, the overlay, `socketLB.hostNamespaceOnly` and ambient health
   checks is untested here; the first Deploy proves it.
3. **Operator placement.** The operator hands out the pod CIDRs, so it must start on a platform node before the other nodes are ready; it
   tolerates the not-ready taints for that reason.

## Observability storage

Stage and prod each get their own observability stack (INFRA-PLAN OB-8). Their data is in S3 and survives a destroy of the platform:

- **Buckets** (`stacks/foundation`, `modules/observability-buckets`): one per stack and backend, `platform-demo-obs-<stack>-<backend>-7211f98b`
  for the backends `mimir-blocks`, `mimir-ruler`, `mimir-alertmanager`, `loki`, `tempo` and `pyroscope` (12 buckets). Encrypted (SSE-S3),
  all public access blocked, TLS only, no versioning. Objects expire after **5 days** (`observability_expiry_days`): the backends keep 3 days
  themselves, the bucket rule is the safety net while the cluster is off.
- **Roles** (`stacks/platform`): one IAM role per stack, `<cluster>-observability-<stack>`, that read and write only that stack's buckets. They
  live in the platform stack because they trust the cluster's OIDC provider, which is new on every build. The service accounts they trust are
  `observability_service_accounts` in `platform.auto.tfvars` (the backends in `<stack>-monitoring`); the charts must use the same names.
- **Grafana** has its own read-only role, `<cluster>-grafana-cloudwatch`, for the CloudWatch data source: metrics and alarms, and log queries on the
  cluster's control plane logs and the databases' logs only. Its service account is `grafana_service_account` (`monitoring/grafana`).

The suffix is a fixed value (`observability_bucket_suffix`, in both stacks' tfvars) and not the account id, so that the Helm repository can
name the buckets. The names are built by the same rule in both stacks; if the rule changes, change it in `modules/observability-buckets`, in
`stacks/platform/main.tf` and in the Helm repository's values.

## Nodes

Three managed node groups, one per pool (INFRA-PLAN 5.2), Amazon Linux 2023, **Spot** (every node), a 50 GiB gp3 encrypted root volume each
(INFRA-PLAN I-06: smaller than the old 100 GiB; persistent data lives on PVCs). Instance types of each pool are in several families (m6i, m6a, m5, m5a, m7i, m7a) of the
same size, so Spot takes whichever is cheapest and available. Session Manager (no SSH) gives a shell. A Spot interruption replaces the node
in the same group; Karpenter (installed through Git) only adds capacity beyond these fixed nodes.

| Pool | Nodes | Size | Zones | Runs |
|---|---|---|---|---|
| `prod` | 3 | `xlarge` (4 vCPU, 16 GiB) | a, b, c | prod services, Kafka, waypoint and gateway |
| `nonprod` | 2 | `xlarge` | a, b | dev and stage |
| `platform` | 2 | `2xlarge` (8 vCPU, 32 GiB) | a, b | Argo CD, Backstage, Kyverno, istiod, Karpenter, CoreDNS, observability ... |

A group spreads its nodes over its subnets but does not guarantee one node per zone (Spot shortages): check the layout after the first deploy.

**Pool labels, taints and security groups.** Every node of a pool has

- the label `platform.demo/pool=<pool>`, which workloads select on (the only pool key: the managed node group API may reject keys under
  `kubernetes.io/`, so `node-restriction.kubernetes.io/pool` is not used),
- the taint `platform.demo/pool=<pool>:NoSchedule`, because a label alone does not keep other pods away; Kyverno adds the
  matching `nodeSelector` and toleration from the namespace and rejects other tolerations,
- the startup taint `node.cilium.io/agent-not-ready=true:NoExecute`, which the Cilium agent removes when it is ready, so no pod starts
  before the pod network works,
- the startup taint `cni.istio.io/not-ready=true:NoSchedule` (INFRA-PLAN I-13), which istiod removes when the Istio CNI agent on the node is
  ready, so that pods are captured by the mesh from their start. Istio arrives through Argo CD, so everything that has to run before it
  tolerates this taint: the Cilium operator, CoreDNS, the EBS CSI driver and Argo CD (all set here), istiod and the CNI agent, and whatever
  Argo CD syncs before Istio (Helm repository). Both taints are put on a node when it joins; EKS does not add them back after their owner
  has removed them (an update of a node group's taints does change running nodes),
- the cluster's node security group (nodes allow each other, the control plane and the ALB reach them) **and** a security group of its pool,
  `<name>-pool-<pool>`, tagged `platform.demo/pool=<pool>`. The pool group has no rules; it is the identity the databases and caches admit
  (prod's only prod nodes, dev's and stage's only nonprod, Backstage's only platform: INFRA-PLAN MT-9). Karpenter's nodes of a pool get the same group.

CoreDNS and the EBS CSI controller are EKS add-ons configured to run on the `platform` pool (selector and tolerations); the EBS CSI node
plugin tolerates every taint and runs on every node. Argo CD's bootstrap install is placed on the `platform` pool the same way.

**Hardening.** The instance metadata service requires IMDSv2 with a hop limit of 1, so a pod cannot reach the node role's credentials
(the node's own processes still can). Pods that need AWS use IAM roles for service accounts (the EBS CSI driver, the External Secrets
role, Karpenter and the Load Balancer Controller, which also get the region and how to find the VPC as settings); Cilium runs in the host network and is not affected. The EBS CSI driver may log that it cannot reach the
metadata service and falls back to the Kubernetes API for the node's zone and instance ID; it still works. The root volume is encrypted
(gp3, the account's default EBS key).

**Not verified before the first deploy** (INFRA-PLAN P2-17 checks them):

1. That both startup taints, set through the node group, are removed (by the Cilium agent and by istiod) and stay removed.
2. That the EBS CSI add-on accepts the `controller` and `node` settings above (its schema: `aws eks describe-addon-configuration`).

Pod limit: the AWS AMI derives it from the instance's network interfaces (58 on `m5.xlarge`). It is not needed for Cilium's overlay;
raise it with a kubelet setting if the cluster ever runs out of pod slots.

## Karpenter, the AWS side

Karpenter only adds capacity beyond the fixed node groups (prod up to 2 `xlarge`, platform up to 1 `2xlarge`, none for nonprod; INFRA-PLAN
NP-6). Terraform (`modules/karpenter`, community module `eks//modules/karpenter`) creates what it needs in AWS; the controller, the
NodePools and the EC2NodeClass are installed through Git (platform-demo-helm).

| What | Name / value |
|---|---|
| Controller role (IRSA, trusts only the service account `karpenter_service_account`, `karpenter/karpenter`) | `<name>-karpenter-controller` |
| Node role of the instances Karpenter launches, with an EKS access entry (`EC2_LINUX`); no CNI policy, Session Manager policy | `<name>-karpenter-node` |
| Interruption queue (SQS, encrypted with an SQS-managed key) and EventBridge rules for Spot interruption, rebalance, health events and instance state changes | `<name>-karpenter` |
| Discovery tag `karpenter.sh/discovery=<name>` | the three private subnets and the cluster's node security group |
| Pool security groups (`modules/eks-nodes`), tag `platform.demo/pool=<pool>` | selected by that tag, so a prod node of Karpenter's gets the prod group |

An EC2NodeClass therefore selects subnets by the discovery tag, security groups by the discovery tag (the cluster's node group) **and** by
`platform.demo/pool=<pool>` (two terms: they are alternatives), and uses `spec.role` = the node role's name. The Terraform outputs
`karpenter_controller_role_arn`, `karpenter_queue_name`, `karpenter_node_role_name`, `karpenter_node_role_arn`, `karpenter_discovery_tag`
and `node_pool_security_group_ids` carry these values. The nodes' metadata hop limit stays 1 (INFRA-PLAN I-04): set it in the
EC2NodeClass too. The instances Karpenter launches are not in the Terraform state: `scripts/destroy-prepare.sh` deletes the NodePools and
waits for them to go, and `scripts/destroy-verify.sh` lists any that are left ([Operations](operations.md#destroy)).

## Access

EKS access entries, no `aws-auth` ConfigMap. Cluster-admin: the apply role (`admin_role_names`) and the users in
`admin_user_names`; the identity that creates the cluster gets nothing extra, so a laptop and the pipeline build the same cluster. The plan role may only read (Terraform refreshes the Helm releases, which live in Secrets). The IAM roles `<name>-developer`, `-operator` and `-viewer` (`access.tf`) get an access entry with a Kubernetes group and no access policy
([Operations](operations.md#kubernetes-access-roles)). The public API endpoint
is open to every address (`api_allowed_cidrs`) and every request is authenticated by IAM; the private endpoint is on for the nodes.
Secrets are encrypted with a customer-managed KMS key. The control plane logs (all five types) go to CloudWatch for 7 days.

## Databases

**RDS for PostgreSQL** (not Aurora), `modules/database`, four instances:

| Instance | Used by | Class | Multi-AZ | 5432 from the pool |
|---|---|---|---|---|
| `<name>-backstage` | Backstage's catalog | `db.t4g.small` | yes | `platform` |
| `<name>-dev` | dev's services | `db.t4g.micro` | no | `nonprod` |
| `<name>-stage` | stage's services | `db.t4g.micro` | no | `nonprod` |
| `<name>-prod` | prod's services | `db.t4g.small` | yes | `prod` |

The environment instances (`data.tf`, `data.auto.tfvars`) hold one database and user per service; an in-cluster job creates them (RDS is
private), so the instances are created empty and their master user is `postgres`. An environment has a database and a cache only
while it has an entry in `data_environments`. The other settings are the same for all four:

| Setting | Value | Why |
|---|---|---|
| Engine | PostgreSQL 17 (`17.11`), minor upgrades automatic | the newest 17.x RDS offers; later minors are applied in the maintenance window |
| Storage | gp3 20 GiB growing to 50, encrypted with a customer-managed KMS key per instance | the same key encrypts the backups and the master password secret |
| Availability | Multi-AZ (Backstage, prod): a synchronous standby in a second zone, automatic failover | survives the loss of a zone |
| Network | DB subnet group on the private subnets, not public; 5432 only from **one node pool's security group** | pods use the Cilium overlay and leave through the node, so the node's security groups are the source |
| TLS | required (`rds.force_ssl = 1` in the parameter group) | clients use `sslmode=require` or stricter |
| Backups, logs | 7 days of automated backups with point-in-time recovery; the `postgresql` log exported to CloudWatch (7 days) | |
| Authentication | master user `backstage` or `postgres`, password generated and kept by RDS in Secrets Manager; IAM database authentication on | the password never reaches the state |
| Off | Performance Insights, enhanced monitoring | cost; accepted risks are written next to the resources (inline `#checkov:skip`) |

The environment is ephemeral and destroyed on purpose, so `database_deletion_protection = false` and `database_skip_final_snapshot = true`
in `platform.auto.tfvars`. **A production environment sets `database_deletion_protection = true` and `database_skip_final_snapshot = false`**
(the final snapshot is then named `<instance>-final`; delete or rename it before recreating the database with the same name). How the
cluster gets the connection details and the password: [Secrets and the database](secrets.md).

## Caches

One **ElastiCache Serverless** cache, engine Valkey, for each environment of `data_environments` (today dev; `modules/valkey`,
`<name>-<environment>`); Backstage has none. Carts are the only data.

| Setting | Value |
|---|---|
| Network | private subnets of the three zones; 6379 (and the reader port 6380) only from the environment's node pool |
| TLS | always on (serverless); clients speak cluster mode |
| Access | a Valkey user group with one user, `<name>-<environment>`, rules `valkey_access_string`; a Valkey group needs no `default` user |
| Password | generated by Terraform as an ephemeral value, written only to the user and to the Secrets Manager secret `platform-demo/<environment>/valkey`; never in the state |
| Encryption at rest | a customer-managed KMS key per cache, also used for that secret |

A new password: raise `valkey_password_version` in `data.auto.tfvars` and apply. Do the same if an apply failed between writing the user and
writing the secret (the two would not match). Not tested before the first deploy: the access rules on ElastiCache and cart-service against a
serverless cache.
