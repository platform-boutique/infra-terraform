#!/usr/bin/env bash
# Runs before the platform is destroyed (by the Destroy apply workflow, with the apply role). Terraform cannot see what runs INSIDE the
# cluster: Argo CD's applications, PersistentVolumeClaims and Services of type LoadBalancer create EBS volumes and load balancers that
# would be left behind and block the VPC. Remove them first. Needs WORKING_DIRECTORY and AWS_REGION (the workflow sets both).
#
# What lives in the cluster, and who removes it:
#   - the instances Karpenter launched (they are not in the Terraform state and keep billing): this script, FIRST, before anything
#     else removes Karpenter itself,
#   - everything Git deployed (Kyverno, External Secrets, the shop, Argo CD itself ...): this script, through Argo CD,
#   - Cilium, the SPIRE server and its volume (Terraform's, but the volume is an EBS volume Terraform does not know): this script
#     deletes the claim, the EBS CSI driver deletes the volume,
#   - Argo CD's and the root Application's Helm releases, the namespaces, the StorageClass: Terraform, after this script,
#   - the RDS instance (and everything else AWS): Terraform, as ordinary resources. Nothing here touches them.
#
# Never hangs: every kubectl call has a timeout, and what is still stuck afterwards (Argo CD finalizers, custom resources whose
# controller is already gone) has its finalizers removed. Whatever cannot be removed is reported by destroy-verify.sh.
set -uo pipefail

cluster="$(terraform -chdir="$WORKING_DIRECTORY" output -raw cluster_name 2>/dev/null || true)"
if [ -z "$cluster" ] || ! aws eks describe-cluster --name "$cluster" > /dev/null 2>&1; then
  echo "No cluster to empty."
  exit 0
fi

aws eks update-kubeconfig --name "$cluster" --region "$AWS_REGION"

# Every call gives up after 30 seconds if the API server does not answer (a long wait is spelled out with --timeout).
kc() { kubectl --request-timeout=30s "$@"; }
step() { echo "::group::$*"; }
endstep() { echo "::endgroup::"; }

# Removes the finalizers of an object (kind, name, optional namespace): the last resort for what would otherwise block forever.
strip_finalizers() {
  local kind="$1" name="$2" ns="${3:-}"
  if [ -n "$ns" ]; then
    kc -n "$ns" patch "$kind" "$name" --type merge -p '{"metadata":{"finalizers":null}}' > /dev/null 2>&1 || true
  else
    kc patch "$kind" "$name" --type merge -p '{"metadata":{"finalizers":null}}' > /dev/null 2>&1 || true
  fi
}

# Best effort from here: whatever cannot be removed is reported by destroy-verify.sh.

# --- 0. Karpenter's nodes ---------------------------------------------------------------------------------------------------------
# Instances that Karpenter launched are not Terraform resources. Once Argo CD prunes the Karpenter chart (step 1) nothing is left to
# terminate them, and they would keep billing and block the VPC and the node role. So they go first, while Karpenter still runs:
#  a. Stop Argo CD from putting things back: both controllers are scaled to zero and automated sync is switched off on every
#     Application (the ApplicationSet controller stays down; the Application controller comes back at the end of this step because
#     step 1 needs it to prune).
#  b. Delete the NodePools: Karpenter drains and terminates its nodes. Then the NodeClaims and EC2NodeClasses (which removes the
#     instance profile Karpenter made).
#  c. Wait until no instance carries Karpenter's tag any more (the AWS answer is the truth, not the cluster's). After the time limit
#     the instances are terminated directly (a pod disruption budget or a stuck drain must not keep them alive).
#  d. Remove instance profiles still attached to Karpenter's node role: IAM refuses to delete a role that is in one.
karpenter_wait_seconds="${KARPENTER_WAIT_SECONDS:-600}"
node_role="${cluster}-karpenter-node"

# Instance ids of everything Karpenter launched for this cluster that still exists (a terminated instance no longer bills).
karpenter_instances() {
  aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=tag-key,Values=karpenter.sh/nodepool" "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2> /dev/null | tr '\t' ' '
}

step "Karpenter: delete the NodePools and wait for their instances"
argocd_scaled=""
if kc get ns argocd > /dev/null 2>&1; then
  # Remember how many replicas the Application controller had, then stop both controllers.
  app_controller_replicas="$(kc -n argocd get sts argocd-application-controller -o jsonpath='{.spec.replicas}' 2> /dev/null || true)"
  kc -n argocd scale sts/argocd-application-controller --replicas=0 > /dev/null 2>&1 || true
  kc -n argocd scale deploy/argocd-applicationset-controller --replicas=0 > /dev/null 2>&1 || true
  kc -n argocd wait --for=delete pod -l app.kubernetes.io/name=argocd-application-controller --timeout=2m > /dev/null 2>&1 || true
  kc -n argocd wait --for=delete pod -l app.kubernetes.io/name=argocd-applicationset-controller --timeout=2m > /dev/null 2>&1 || true
  argocd_scaled="${app_controller_replicas:-1}"
  # Without the controllers nothing reconciles, so removing automated sync is permanent for the rest of this run.
  for app in $(kc -n argocd get applications.argoproj.io -o name 2> /dev/null); do
    kc -n argocd patch "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' > /dev/null 2>&1 || true
  done
fi

if kc get crd nodepools.karpenter.sh > /dev/null 2>&1; then
  kc delete nodepools.karpenter.sh --all --ignore-not-found --wait=false || true
fi

# Wait for the instances; the loop also gives Karpenter the time to drain.
deadline=$((SECONDS + karpenter_wait_seconds))
instances="$(karpenter_instances)"
while [ -n "${instances// /}" ] && [ "$SECONDS" -lt "$deadline" ]; do
  echo "Waiting for Karpenter's instances to terminate: $instances"
  sleep 15
  instances="$(karpenter_instances)"
done

if [ -n "${instances// /}" ]; then
  echo "::warning::Karpenter's instances are still there after ${karpenter_wait_seconds}s ($instances): terminating them directly."
  for claim in $(kc get nodeclaims.karpenter.sh -o name 2> /dev/null); do
    kc patch "$claim" --type merge -p '{"metadata":{"finalizers":null}}' > /dev/null 2>&1 || true
  done
  # shellcheck disable=SC2086 # instance ids are separated by single spaces on purpose
  aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids $instances > /dev/null || true
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --region "$AWS_REGION" --instance-ids $instances || true
fi

if kc get crd ec2nodeclasses.karpenter.k8s.aws > /dev/null 2>&1; then
  kc delete nodeclaims.karpenter.sh --all --ignore-not-found --wait=false || true
  kc delete ec2nodeclasses.karpenter.k8s.aws --all --ignore-not-found --wait=false || true
  # Karpenter removes the instance profile when the EC2NodeClass goes; give it a moment, then strip what it could not.
  kc wait --for=delete ec2nodeclasses.karpenter.k8s.aws --all --timeout=2m > /dev/null 2>&1 || true
  for nc in $(kc get ec2nodeclasses.karpenter.k8s.aws -o name 2> /dev/null); do
    kc patch "$nc" --type merge -p '{"metadata":{"finalizers":null}}' > /dev/null 2>&1 || true
  done
fi

# Instance profiles that still hold the node role (the role is a Terraform resource; IAM refuses to delete it while it is in one).
for profile in $(aws iam list-instance-profiles-for-role --role-name "$node_role" --query 'InstanceProfiles[].InstanceProfileName' --output text 2> /dev/null); do
  echo "Removing instance profile $profile from $node_role."
  aws iam remove-role-from-instance-profile --instance-profile-name "$profile" --role-name "$node_role" > /dev/null 2>&1 || true
  aws iam delete-instance-profile --instance-profile-name "$profile" > /dev/null 2>&1 || true
done

# Step 1 needs the Application controller to prune what Git deployed; the ApplicationSet controller is not needed again.
if [ -n "$argocd_scaled" ]; then
  kc -n argocd scale sts/argocd-application-controller --replicas="$argocd_scaled" > /dev/null 2>&1 || true
fi
endstep

# --- 1. Argo CD ---------------------------------------------------------------------------------------------------------------------
# The Applications carry the resources-finalizer: deleting one makes Argo CD prune everything it deployed (PVCs, Services ...) first.
# Order matters:
#  a. The root Application and the `argocd` Application (Argo CD managing its own installation) lose their finalizers BEFORE they are
#     deleted. Otherwise deleting them would prune Argo CD itself, including the controller that has to process the other
#     finalizers, and the rest would hang. The root Application is deleted first so that nothing re-creates ApplicationSets or
#     Applications (it has selfHeal on).
#  b. ApplicationSets next (they would re-create Applications), which deletes the Applications they generated.
#  c. Then all remaining Applications, waiting for their finalizers (the pruning), with a time limit.
#  d. Anything still there gets its finalizer stripped, and is deleted.
if kc get ns argocd > /dev/null 2>&1 && kc get crd applications.argoproj.io > /dev/null 2>&1; then
  step "Argo CD: root Application, ApplicationSets, Applications"
  for app in platform-root argocd; do
    strip_finalizers applications.argoproj.io "$app" argocd
  done
  kc -n argocd delete applications.argoproj.io platform-root --ignore-not-found --wait=false || true
  kc -n argocd delete applicationsets.argoproj.io --all --wait=true --timeout=2m || true
  # Applications generated by the ApplicationSets are being garbage-collected now; delete whatever is left (with `argocd`, whose
  # finalizer is already gone, so Argo CD itself stays up until Terraform removes its release).
  kc -n argocd delete applications.argoproj.io --all --wait=true --timeout=10m || true

  # d. Stuck Applications: Argo CD cannot process its finalizers (the controller is down, or a resource refuses to go).
  for app in $(kc -n argocd get applications.argoproj.io -o name 2> /dev/null); do
    echo "Application ${app#*/} did not finish deleting: removing its finalizer."
    kc -n argocd patch "$app" --type merge -p '{"metadata":{"finalizers":null}}' > /dev/null 2>&1 || true
  done
  endstep
fi

# --- 2. Webhooks and custom resources of components that are gone ------------------------------------------------------------------
# Kyverno's webhooks stop the API server from admitting anything while their pods are gone (failurePolicy Fail): remove them.
# External Secrets' custom resources (ExternalSecrets, SecretStores ...) have a finalizer that only the operator removes.
step "Webhooks and custom resources left by removed components"
for kind in validatingwebhookconfigurations mutatingwebhookconfigurations; do
  kc delete "$kind" -l webhook.kyverno.io/managed-by=kyverno --ignore-not-found || true
  kc delete "$kind" -l app.kubernetes.io/instance=kyverno --ignore-not-found || true
done
for crd in $(kc get crd -o name 2> /dev/null | sed 's#.*/##' | grep -E '\.external-secrets\.io$' || true); do
  # "-" stands for "no namespace" (read would otherwise swallow an empty first field).
  kc get "$crd" -A -o json 2> /dev/null \
    | jq -r '.items[]? | select(.metadata.deletionTimestamp != null) | "\(.metadata.namespace // "-") \(.metadata.name)"' \
    | while read -r ns name; do
      if [ "$ns" = "-" ]; then strip_finalizers "$crd" "$name"; else strip_finalizers "$crd" "$name" "$ns"; fi
    done
done
endstep

# --- 3. SPIRE ---------------------------------------------------------------------------------------------------------------------
# The SPIRE server's data lives on a gp3 volume that the StatefulSet's claim holds. The StatefulSet belongs to the Cilium Helm release
# (Terraform), which removes it later, but a claim that a running pod uses cannot be deleted: stop the server first.
if kc -n cilium-spire get sts spire-server > /dev/null 2>&1; then
  step "SPIRE server: stop it so its volume can be released"
  kc -n cilium-spire scale sts/spire-server --replicas=0 || true
  kc -n cilium-spire wait --for=delete pod -l app=spire-server --timeout=2m || true
  endstep
fi

# --- 4. Volumes -------------------------------------------------------------------------------------------------------------------
# Every PersistentVolumeClaim (Postgres, Loki, Mimir, Grafana, SPIRE ...) is an EBS volume that Terraform does not know. The StorageClass
# reclaim policy is Delete, so deleting the claim makes the EBS CSI driver (still running: it is an add-on destroyed later) delete the
# volume. Wait for the volumes (PersistentVolumes) to disappear, which means the driver has deleted them in AWS.
step "PersistentVolumeClaims and the EBS volumes behind them"
kc delete pvc --all --all-namespaces --wait=true --timeout=5m || true
kc wait --for=delete pv --all --timeout=5m 2> /dev/null || true
left="$(kc get pv --no-headers 2> /dev/null | wc -l)"
if [ "$left" -gt 0 ]; then
  echo "::warning::$left PersistentVolume(s) still exist; their EBS volumes may be left in the account (scripts/destroy-verify.sh lists them, scripts/delete-leftover-volumes.sh deletes them)."
  kc get pv || true
fi
endstep

# --- 5. Load balancers ------------------------------------------------------------------------------------------------------------
# A Service of type LoadBalancer would make EKS create a Classic Load Balancer that Terraform does not know and that blocks the VPC.
# None should exist (Kyverno denies them), but a destroy must not depend on that.
step "Services of type LoadBalancer"
kc get svc --all-namespaces --field-selector spec.type=LoadBalancer -o json \
  | jq -r '.items[] | "\(.metadata.namespace) \(.metadata.name)"' \
  | while read -r ns name; do kc -n "$ns" delete svc "$name" --timeout=2m || true; done
endstep
exit 0
