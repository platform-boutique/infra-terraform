# Operations

## Credentials

Terraform, the AWS CLI and the providers read the standard credential chain, so nothing in this repository holds a key: put the
access key of an administrator in `~/.aws/credentials` (profile `default`, or any name plus `export AWS_PROFILE=<name>`) and the region
in `~/.aws/config`. Never put it in a `.tf` or `.tfvars` file: the repository is public. Use it only for `scripts/bootstrap.sh` and local
work; the pipeline uses its OIDC roles. Turn on MFA for that user, or use IAM Identity Center (SSO).

## First build

1. `scripts/bootstrap.sh` (once): the state bucket, the OIDC provider and the two roles. It shows the plan and asks. Then set the
   repository variables it prints ([Pipeline](pipeline.md)).
2. Actions -> **Foundation** (the certificate and the SES domain identity; needs the registered domain's hosted zone).
3. Actions -> **Deploy**, read the plan on the run page, approve. About 20 minutes: network 2, control plane 10, nodes 5, add-ons 3 (the databases and caches build in parallel).
4. The same run then waits until everything Argo CD deploys is Healthy (`scripts/deploy-verify.sh`, at most 25 minutes). **Green means the
   platform works.** Red with "not Healthy in Argo CD" means Terraform may well be done: the run page lists the Applications and why, and
   Argo CD keeps trying. The wait also ends 55 minutes after the job started, because the AWS session lasts an hour.

Order of creation: network, control plane, Gateway API CRDs, Cilium, nodes (they become Ready because Cilium runs
on them), CoreDNS, EBS CSI, the gp3 StorageClass, Argo CD with the root Application, ALB, DNS; the databases and caches are created beside these (they need only the network and the pool security groups) and a Multi-AZ database takes about 10 minutes. If the node group fails to become active, look
at Cilium first: `kubectl -n kube-system get pods -l k8s-app=cilium` and `kubectl -n kube-system logs ds/cilium`. See also
[Architecture](architecture.md#risks-of-the-first-deploy-with-these-settings).

### What a freshly built cluster looks like

Terraform is done after about 20 minutes, but the cluster is not: Git still has to deploy everything else (the Deploy run waits for it).

| Minutes after the apply | What you see |
|---|---|
| 0 | `argocd` namespace with Argo CD running, Application `platform-root` appears; Cilium agents run on every node, the operator on the platform nodes |
| 1-3 | `platform-root` syncs the projects, the ApplicationSets and the Application `argocd` (Argo CD re-applies its own full configuration; a short restart of its pods is normal) |
| 3-10 | Kyverno, the External Secrets Operator, Istio, the gateways and the routes arrive |
| until then | `https://argocd.platform-demo.click` answers `503` from the ALB (no gateway yet, no targets registered), and the Dex sign-in does not work until the OAuth App secrets in Parameter Store have been turned into Secrets by the operator |

Watch it with `kubectl -n argocd get applications` (or `argocd app list --core`). To check Cilium: `kubectl -n kube-system exec ds/cilium -- cilium-dbg status`.

### Getting into Argo CD

There is no local account, so nobody has a password. Terraform's bootstrap install disables `admin` just as Git does
(`argocd_admin_enabled = false`); the least risky option, because no credential ever exists that could leak or be forgotten.

1. **Normal**: `https://argocd.platform-demo.click` -> "Log in via Dex" -> GitHub. Members of `platform-boutique:maintainers` administer.
   This works when the Gateway, Dex and the External Secrets Operator are up and the secrets in [Secrets](secrets.md) exist.
2. **Break-glass, no Dex, no password**: Argo CD's CLI in core mode uses your own cluster-admin identity against the Kubernetes API:

   ```bash
   $(terraform output -raw kubeconfig_command)
   kubectl config set-context --current --namespace=argocd
   argocd app list --core
   argocd app sync platform-root --core        # or: kubectl -n argocd annotate application platform-root argocd.argoproj.io/refresh=hard --overwrite
   ```

   Needs your IAM user in `admin_user_names` (or the apply role). Nothing is exposed and nothing is changed in the cluster to do it.
3. **Only if you really need the UI before Dex works**: set `argocd_admin_enabled = true` *before the first Deploy*. The bootstrap install then
   keeps the admin account until Git switches it off (a few minutes) and `argocd-initial-admin-secret` holds the password; delete that Secret
   afterwards. The setting is ignored once the release exists (the release is bootstrap-only), and Git's configuration wins anyway.
   `terraform output argocd_initial_access` repeats this.

Argo CD is never exposed with a LoadBalancer or an Ingress; the only way in from outside is the ALB and the Gateway.

## Working locally

```bash
cd stacks/platform
terraform init -backend-config="bucket=$(../../scripts/state-bucket.sh)" -backend-config="region=us-east-1"
echo 'alb_allowed_cidrs = ["203.0.113.7/32"]' > local.auto.tfvars     # your address: curl -s https://checkip.amazonaws.com
terraform plan
$(terraform output -raw kubeconfig_command) && kubectl get nodes
```

Your user gets cluster-admin if it is listed in `admin_user_names` in `platform.auto.tfvars`.

## Kubernetes access roles

Besides being cluster-admin as themselves, the users of `admin_user_names` can sign in with less, through three IAM roles
(`stacks/platform/access.tf`). A role has no AWS permission: its EKS access entry puts it in a Kubernetes group, and the role bindings of
that group (chart `cluster-bootstrap` of the Helm repository) are all it may do. Whoever may assume a role has it; GitHub teams are not read.

| IAM role (Kubernetes group) | dev | stage | prod | Platform namespaces, cluster objects |
|---|---|---|---|---|
| `platform-demo-developer` (`platform-boutique:developer`) | read, logs, delete pods, exec | read, logs | read | nothing |
| `platform-demo-operator` (`platform-boutique:operator`) | read | read, logs, delete pods | read, logs, delete pods | nothing |
| `platform-demo-viewer` (`platform-boutique:viewer`) | read | read | read | read |

"Read" leaves out Secrets and pod logs. developer and operator reach the service, Kafka and waypoint namespaces of the environments only,
so they always name one (`-n dev-frontend`); `get pods -A` is refused.

One kubeconfig context per role. `--user-alias` is needed: without it all of them, and your own context, share the one user entry named
after the cluster, and everything signs in as whichever was written last.

```bash
account="$(aws sts get-caller-identity --query Account --output text)"
for role in developer operator viewer; do
  aws eks update-kubeconfig --name platform-demo --region us-east-1 --role-arn "arn:aws:iam::$account:role/platform-demo-$role" \
    --alias "platform-demo-$role" --user-alias "platform-demo-$role"
done
aws eks update-kubeconfig --name platform-demo --region us-east-1   # back to yourself: each call makes its context the current one
```

Check what each one may do (`auth whoami` shows the group it signed in with):

```bash
kubectl --context platform-demo-developer auth whoami
kubectl --context platform-demo-developer -n dev-frontend auth can-i create pods --subresource=exec   # yes; in stage-frontend: no
kubectl --context platform-demo-operator -n prod-frontend auth can-i delete pods                      # yes; in dev-frontend: no
kubectl --context platform-demo-viewer get pods -A                                                    # works; get secrets -A: refused
```

## Changing things

- **Your IP changed:** update the repository variable `ALB_ALLOWED_CIDRS` (and your `local.auto.tfvars`), then plan and apply.
- **More nodes / other instance types / Kubernetes version:** edit `stacks/platform/platform.auto.tfvars`, open a pull request. Keep the
  instance types at 4 vCPU / 16 GiB; upgrade Kubernetes one minor version at a time, and only to a version Cilium documents.
- **Gateway API version:** `scripts/update-gateway-api-crds.sh vX.Y.Z`, then put the printed version and checksum in the tfvars. The
  CRDs are the **experimental** channel (a superset of the standard one; Istio's `HTTPRoute` retries need it). Pin the version Istio
  was built and documented against: Istio 1.32 uses Gateway API v1.7.0 (`go.mod` of the `release-1.32` branch and the Gateway API
  task on istio.io, read 2026-12-22). A cluster that already has the standard channel installed cannot be switched in place: the
  bundle's `safe-upgrades` admission policy refuses experimental CRDs on top of standard ones. Here the cluster is rebuilt each session.
- **Argo CD itself, or anything Git deploys:** change the Helm repository, not Terraform. The Argo CD release of Terraform is bootstrap-only
  (`ignore_changes` on its values and version), so `argocd_chart_version` is only read on a new cluster; keep it equal to the version in
  `gitops/layers/platform/application-argocd.yaml`. Where the root Application points (`gitops_repo_url`, `gitops_revision`, `gitops_path`) is Terraform's.
- **Providers:** Dependabot proposes updates to the lock files; the exact versions are in each stack's `versions.tf`.

## Destroy

Actions -> **Destroy** (reason, type `destroy platform-demo`), read the list on the run page, approve.
The workflow empties the cluster first (`scripts/destroy-prepare.sh`), destroys, and lists what is left on the run page. Emptying removes
what uses a controller before the controller, so that each one cleans up after itself:

1. The root Application, the layers, the ApplicationSets and the self-managing `argocd` Application are removed **without** what they
   deployed. From here nothing puts anything back.
2. Argo CD deletes the other Applications with all they deployed, group by group: the shop; Kafka and the database jobs; gateways,
   sign-in, portal and observability; Karpenter's node pools. Before the third group, what the observability backends still hold in
   memory is written to S3: Mimir and Loki by their flush call (four lines `flushed` in the log), Tempo by waiting 75 seconds for it.
3. Karpenter's nodes (see below).
4. Policies and External Secrets' objects; the operators; Kyverno and its webhooks; the mesh and the rest.
5. Every remaining PersistentVolumeClaim is deleted, after whatever still uses it, and the script waits for the EBS CSI driver to delete
   the volumes behind them (the `gp3` class reclaims with `Delete`); Services of type LoadBalancer, if any, are deleted.

Every step has a time limit and falls back to removing finalizers, so the destroy cannot hang on Argo CD. A warning
"Application ... did not finish deleting" in the log names what had to be forced; a half-built or broken cluster is destroyed too. Then
Terraform uninstalls the Argo CD releases and destroys everything else, the RDS instances and caches included. If the list reports EC2
instances launched by Karpenter, terminate them with the command it prints; for EBS volumes of the EBS CSI driver run
`scripts/delete-leftover-volumes.sh`. The EKS secrets key stays "scheduled for deletion" for 7 days; that is normal and free.
`stacks/bootstrap` and `stacks/foundation` are never destroyed with the platform.

### Karpenter's nodes in a destroy

Instances that Karpenter launches are not in the Terraform state, so Terraform would neither stop them nor be able to delete the VPC and
the node role under them. `scripts/destroy-prepare.sh` removes them after the shop and the observability stacks, while Karpenter is still
running:

1. All NodePools are deleted (normally by deleting the Application `karpenter-nodes`). Karpenter drains and terminates its nodes; then the
   NodeClaims and EC2NodeClasses go (Karpenter removes the instance profile it created).
2. The script polls EC2 (instances tagged `karpenter.sh/nodepool` and `kubernetes.io/cluster/<name>=owned`, not yet terminated) until none
   is left, for up to 5 minutes (`KARPENTER_WAIT_SECONDS`, default 300). After that it removes the NodeClaim finalizers and terminates the
   instances directly with `aws ec2 terminate-instances`, and prints a warning: a pod disruption budget or a stuck drain must not keep an
   instance billing.
3. Instance profiles still holding the node role `<name>-karpenter-node` are removed (IAM cannot delete a role that is in one).

`scripts/destroy-verify.sh` lists any Karpenter instance still running or stopping after the destroy, with the command to terminate it, and
the launch templates Karpenter made (they cost nothing; Karpenter removes them with its EC2NodeClass).

## Costs while it runs

Three NAT gateways, the EKS control plane, the ALB and seven `m`-class Spot instances (3 + 2 `xlarge`, 2 `2xlarge`) plus EBS volumes: about $0.35-0.40 per hour with the old two instances, more now (re-check with the AWS calculator, INFRA-PLAN P0-05), plus roughly $0.07 per Multi-AZ database (`db.t4g.small`, two instances and gp3 storage; Backstage's and prod's), less for dev's and stage's single-AZ `db.t4g.micro`, and the three environments' serverless caches (price not verified). Commenting out an entry of `data_environments` switches that environment's database and cache off. Destroy it
when it is not in use; a rebuild takes about 20 minutes. Always on: the state bucket and keys (cents), the hosted zone ($0.50 a month).
