#!/usr/bin/env bash
# Runs after the platform was applied (by the Deploy workflow, with the apply role). Terraform is done when the root Application exists;
# this waits until everything Argo CD deploys is Healthy, so that a green Deploy means a working platform. It changes nothing in the
# cluster or in AWS. Needs WORKING_DIRECTORY and AWS_REGION (the workflow sets both).
set -uo pipefail

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
deadline=$((SECONDS + ${DEPLOY_WAIT_SECONDS:-1500}))
# The apply and this wait share the one hour of the AWS session (the shared workflow asks for no longer one), and the apply alone can take
# more than half of it. `terraform init` wrote its backend file right after the session began: stop 55 minutes after that at the latest.
init="$WORKING_DIRECTORY/.terraform/terraform.tfstate"
if [ -f "$init" ]; then
  session_end=$((SECONDS + ${SESSION_SECONDS:-3300} - ($(date +%s) - $(stat -c %Y "$init"))))
  [ "$session_end" -ge "$deadline" ] || deadline="$session_end"
fi

cluster="$(terraform -chdir="$WORKING_DIRECTORY" output -raw cluster_name 2> /dev/null || true)"
if [ -z "$cluster" ] || ! aws eks update-kubeconfig --name "$cluster" --region "$AWS_REGION" > /dev/null 2>&1; then
  echo "No cluster to check."
  exit 0
fi
kc() { kubectl --request-timeout=30s "$@"; }
if ! kc -n argocd get applications.argoproj.io platform-root > /dev/null 2>&1; then
  echo "::error::There is no root Application: the apply did not get that far."
  exit 1
fi

# One line per thing that is not there yet: name, sync, health, why. An Application is there when its last sync succeeded, it is Healthy
# and that health was computed after the sync (what does not exist yet is not counted as unhealthy). An ApplicationSet is there when it
# has generated its Applications: until then they are missing from the first list.
waiting() {
  jq -r '.items[]
    | select(.status.health.status != "Healthy" or .status.operationState.phase != "Succeeded"
             or (.status.reconciledAt // "") < (.status.operationState.finishedAt // ""))
    | "\(.metadata.name)\t\(.status.sync.status // "-")\t\(.status.health.status // "-")\t\((.status.operationState.message // "no sync yet") | gsub("\\s+"; " ") | .[0:300])"' <<< "$1"
  jq -r '.items[] | select(any(.status.conditions[]?; .type == "ResourcesUpToDate" and .status == "True") | not)
    | "\(.metadata.name)\t-\t-\t\(([.status.conditions[]? | select(.type == "ErrorOccurred" and .status == "True") | .message] | first) // "has not generated its Applications yet" | gsub("\\s+"; " ") | .[0:300])"' <<< "$2"
}

while true; do
  if apps="$(kc -n argocd get applications.argoproj.io -o json 2> /dev/null)" && sets="$(kc -n argocd get applicationsets.argoproj.io -o json 2> /dev/null)"; then
    left="$(waiting "$apps" "$sets")"
  else
    left="(the API server did not answer)"
  fi
  [ -n "$left" ] || break
  if [ "$SECONDS" -ge "$deadline" ]; then
    { echo '### Not Healthy in Argo CD'; echo; echo '```'; echo "$left"; echo '```'; } >> "$summary"
    echo "$left"
    echo "::error::These are not Healthy in Argo CD when the time ran out (see the run page). Argo CD keeps trying."
    exit 1
  fi
  echo "$(date -u +%T) waiting for $(wc -l <<< "$left"): $(cut -f1 <<< "$left" | paste -sd ' ')"
  sleep "${POLL_SECONDS:-20}"
done

drift="$(jq -r '.items[] | select(.status.sync.status != "Synced") | .metadata.name' <<< "$apps" | paste -sd ' ')"
[ -z "$drift" ] || echo "::warning::Healthy but OutOfSync: $drift"
echo "All $(jq '.items | length' <<< "$apps") Applications are Healthy." | tee -a "$summary"
