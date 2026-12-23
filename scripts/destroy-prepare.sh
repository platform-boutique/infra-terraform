#!/usr/bin/env bash
# Runs before the platform is destroyed (by the Destroy apply workflow, with the apply role). Terraform cannot see what runs INSIDE the
# cluster: Argo CD's applications, PersistentVolumeClaims and Services of type LoadBalancer create EBS volumes and load balancers that
# would be left behind and block the VPC. Remove them first. Needs WORKING_DIRECTORY and AWS_REGION (the workflow sets both).
#
# What lives in the cluster, and who removes it:
#   - everything Git deployed (Kyverno, External Secrets, the shop ...): this script, through Argo CD, users before their controllers,
#   - the instances Karpenter launched (they are not in the Terraform state and keep billing): this script, while Karpenter still runs
#     and before anything removes Karpenter itself,
#   - Argo CD's and the root Application's Helm releases, the namespaces, the StorageClass: Terraform, after this script,
#   - the RDS instance (and everything else AWS): Terraform, as ordinary resources. Nothing here touches them.
#
# Never hangs: every kubectl call has a timeout, every wait a limit, and what is still stuck afterwards (Argo CD finalizers, custom
# resources whose controller is already gone) has its finalizers removed. Whatever cannot be removed is reported by destroy-verify.sh.
# The waits add up to less than 50 minutes even if every one of them runs out: terraform destroy (about 10) still fits into the one hour
# of the AWS session.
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

# --- 1. Argo CD: what uses a controller -------------------------------------------------------------------------------------------
# An Application carries the resources-finalizer: deleting it makes Argo CD delete everything it deployed first. Custom resources have
# finalizers of their own that only their controller removes (Strimzi's topics, Karpenter's nodes, target group bindings), so what uses
# a controller goes before the controller (sections 1 to 3). Deleting all of them at once is what left finalizers to force in session 1.
#  a. Take the containers away without touching what is in them: platform-root, the layers, the ApplicationSets and `argocd` (it must
#     stay up to do the rest). From here nothing re-creates an Application, and each one left still has its own resources.
#  b. Delete the Applications group by group and wait for each group. The AppProjects stay: Argo CD needs them to delete.
#     Argo CD does not start on a deletion while a sync of that Application runs or waits to be retried, so such a sync is ended.
#  c. Only what is still there after the time limit gets its finalizer removed, and the run says so.
group_wait_seconds="${GROUP_WAIT_SECONDS:-300}"
apps_wait_left="${APPS_WAIT_SECONDS:-900}" # for the waits of all groups together

app_names() { kc -n argocd get applications.argoproj.io -o name 2> /dev/null | sed 's#.*/##'; }

# Removes an Application and leaves what it deployed.
forget_app() {
  strip_finalizers applications.argoproj.io "$1" argocd
  kc -n argocd delete applications.argoproj.io "$1" --ignore-not-found --wait=false || true
}

# Ends the syncs of the Applications being deleted whose name matches, as `argocd app terminate-op` does. A sync that has not started
# yet has nothing to terminate: it is taken off the Application.
end_syncs() {
  local name phase
  kc -n argocd get applications.argoproj.io -o json 2> /dev/null \
    | jq -r --arg names "$1" '.items[] | select((.metadata.name | test($names)) and .metadata.deletionTimestamp != null and .operation != null)
        | "\(.metadata.name) \(.status.operationState.phase // "-")"' \
    | while read -r name phase; do
      case "$phase" in
        Terminating) ;;
        Running) kc -n argocd patch applications.argoproj.io "$name" --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}' > /dev/null 2>&1 || true ;;
        *) kc -n argocd patch applications.argoproj.io "$name" --type merge -p '{"operation":null}' > /dev/null 2>&1 || true ;;
      esac
    done
}

# remove_group <title> <extended regular expression of names>: deletes the matching Applications with all they deployed, and waits.
remove_group() {
  local title="$1" pattern="^($2)\$" names all start end app
  names="$(app_names | grep -E "$pattern" || true)"
  [ -n "$names" ] || return 0
  step "Argo CD: $title"
  # shellcheck disable=SC2086 # Application names have no spaces
  kc -n argocd delete applications.argoproj.io $names --ignore-not-found --wait=false || true
  start=$SECONDS
  end=$((start + (apps_wait_left < group_wait_seconds ? apps_wait_left : group_wait_seconds)))
  while true; do
    # An API server that does not answer is not an empty list: keep the last one.
    if all="$(app_names)"; then
      names="$(grep -E "$pattern" <<< "$all" || true)"
      [ -n "$names" ] || break
    fi
    [ "$SECONDS" -lt "$end" ] || break
    end_syncs "$pattern"
    sleep "${POLL_SECONDS:-5}"
  done
  apps_wait_left=$((apps_wait_left - (SECONDS - start)))
  for app in $names; do
    echo "::warning::Application $app did not finish deleting: removing its finalizer."
    kc -n argocd get applications.argoproj.io "$app" -o json 2> /dev/null | jq -r '.status.conditions[]? | "  \(.type): \(.message)"' || true
    forget_app "$app"
  done
  endstep
}

have_argocd=""
if kc get ns argocd > /dev/null 2>&1 && kc get crd applications.argoproj.io > /dev/null 2>&1; then
  have_argocd=1
  step "Argo CD: the root Application, the layers and the ApplicationSets (what they deployed stays)"
  if ! kc -n argocd wait --for=condition=Ready pod -l app.kubernetes.io/name=argocd-application-controller --timeout=2m > /dev/null 2>&1; then
    echo "::warning::Argo CD's application controller is not running, so it cannot delete anything: the Applications are removed without waiting."
    apps_wait_left=0
  fi
  forget_app platform-root
  for app in $(app_names | grep '^layer-' || true); do forget_app "$app"; done
  kc -n argocd delete applicationsets.argoproj.io --all --cascade=orphan --wait=true --timeout=2m || true
  forget_app argocd
  endstep

  shop="$(kc -n argocd get applications.argoproj.io -l platform.demo/kind=workload -o name 2> /dev/null | sed 's#.*/##' | paste -sd '|')"
  [ -z "$shop" ] || remove_group "the shop" "$shop"
  remove_group "Kafka and the database jobs" '.*-kafka|.*-db-bootstrap'
  remove_group "gateways, sign-in, portal, observability" 'platform-gateway|dex|backstage|.*-observability'
  remove_group "Karpenter's node pools" 'karpenter-nodes'
fi

# --- 2. Karpenter's nodes ---------------------------------------------------------------------------------------------------------
# Instances that Karpenter launched are not Terraform resources. Once Karpenter is gone (section 3) nothing is left to terminate them,
# and they would keep billing and block the VPC and the node role. So they go now, while Karpenter still runs:
#  a. Delete the NodePools: Karpenter drains and terminates its nodes. Then the NodeClaims and EC2NodeClasses (which removes the
#     instance profile Karpenter made). Deleting `karpenter-nodes` above normally did all of that already.
#  b. Wait until no instance carries Karpenter's tag any more (the AWS answer is the truth, not the cluster's). After the time limit
#     the instances are terminated directly (a pod disruption budget or a stuck drain must not keep them alive).
#  c. Remove instance profiles still attached to Karpenter's node role: IAM refuses to delete a role that is in one.
karpenter_wait_seconds="${KARPENTER_WAIT_SECONDS:-300}"
node_role="${cluster}-karpenter-node"

# Instance ids of everything Karpenter launched for this cluster that still exists (a terminated instance no longer bills).
karpenter_instances() {
  aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=tag-key,Values=karpenter.sh/nodepool" "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2> /dev/null | tr '\t' ' '
}

step "Karpenter: delete the NodePools and wait for their instances"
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
endstep

# --- 3. Argo CD: the controllers --------------------------------------------------------------------------------------------------
if [ -n "$have_argocd" ]; then
  remove_group "policies and external secrets" 'policies|external-secrets-config'
  remove_group "operators" 'strimzi-operator|aws-load-balancer-controller|karpenter|external-secrets|reloader|metrics-server'
  remove_group "Kyverno" 'kyverno'
fi

# Kyverno's webhooks stop the API server from admitting anything while their pods are gone (failurePolicy Fail). Kyverno's own delete
# hook removes them; this is for a Kyverno that could not run it.
step "Kyverno's webhooks"
for kind in validatingwebhookconfigurations mutatingwebhookconfigurations; do
  kc delete "$kind" -l webhook.kyverno.io/managed-by=kyverno --ignore-not-found || true
  kc delete "$kind" -l app.kubernetes.io/instance=kyverno --ignore-not-found || true
done
endstep

[ -z "$have_argocd" ] || remove_group "the mesh and everything else" '.*'

# --- 4. Custom resources of components that are gone ------------------------------------------------------------------------------
# External Secrets' custom resources (ExternalSecrets, SecretStores ...) have a finalizer that only the operator removes.
step "Custom resources left by removed components"
for crd in $(kc get crd -o name 2> /dev/null | sed 's#.*/##' | grep -E '\.external-secrets\.io$' || true); do
  # "-" stands for "no namespace" (read would otherwise swallow an empty first field).
  kc get "$crd" -A -o json 2> /dev/null \
    | jq -r '.items[]? | select(.metadata.deletionTimestamp != null) | "\(.metadata.namespace // "-") \(.metadata.name)"' \
    | while read -r ns name; do
      if [ "$ns" = "-" ]; then strip_finalizers "$crd" "$name"; else strip_finalizers "$crd" "$name" "$ns"; fi
    done
done
endstep

# --- 5. Volumes -------------------------------------------------------------------------------------------------------------------
# Every PersistentVolumeClaim (Postgres, Loki, Mimir, Grafana ...) is an EBS volume that Terraform does not know. The StorageClass
# reclaim policy is Delete, so deleting the claim makes the EBS CSI driver (still running: it is an add-on destroyed later) delete the
# volume. Wait for the volumes (PersistentVolumes) to disappear, which means the driver has deleted them in AWS.
step "PersistentVolumeClaims and the EBS volumes behind them"
# A group that had to be forced, or a half-built cluster, leaves workloads behind: they keep their claims in use or make new ones.
kc get deployments,statefulsets -A -o json 2> /dev/null \
  | jq -r '.items[] | select((.spec.volumeClaimTemplates | length) > 0 or any(.spec.template.spec.volumes[]?; .persistentVolumeClaim))
      | "\(.kind | ascii_downcase) \(.metadata.namespace) \(.metadata.name)"' \
  | while read -r kind ns name; do kc -n "$ns" delete "$kind" "$name" --wait=false || true; done
# Kafka's brokers have no StatefulSet: Strimzi owns them.
if kc get crd kafkas.kafka.strimzi.io > /dev/null 2>&1; then
  kc delete kafkas.kafka.strimzi.io,strimzipodsets.core.strimzi.io --all --all-namespaces --wait=false || true
fi
kc delete pvc --all --all-namespaces --wait=true --timeout=5m || true
kc wait --for=delete pv --all --timeout=5m 2> /dev/null || true
left="$(kc get pv --no-headers 2> /dev/null | wc -l)"
if [ "$left" -gt 0 ]; then
  echo "::warning::$left PersistentVolume(s) still exist; their EBS volumes may be left in the account (scripts/destroy-verify.sh lists them, scripts/delete-leftover-volumes.sh deletes them)."
  kc get pv || true
fi
endstep

# --- 6. Load balancers ------------------------------------------------------------------------------------------------------------
# A Service of type LoadBalancer would make EKS create a Classic Load Balancer that Terraform does not know and that blocks the VPC.
# None should exist (Kyverno denies them), but a destroy must not depend on that.
step "Services of type LoadBalancer"
kc get svc --all-namespaces --field-selector spec.type=LoadBalancer -o json \
  | jq -r '.items[] | "\(.metadata.namespace) \(.metadata.name)"' \
  | while read -r ns name; do kc -n "$ns" delete svc "$name" --timeout=2m || true; done
endstep
exit 0
