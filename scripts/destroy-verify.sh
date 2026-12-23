#!/usr/bin/env bash
# Runs after the platform was destroyed (whatever its result): lists what is still in the account. Informational: it warns and writes
# to the run page, it does not fail. Everything of the platform stack carries the tag Stack=platform; the volumes the EBS CSI driver
# creates for PersistentVolumeClaims are not Terraform's and carry their own tag.
set -uo pipefail

# AWS's tag index lags behind deletions (it still lists deleted NAT gateways, endpoints and rules), so each listed resource is asked for by
# name. "Gone" needs proof: a not-found error, an empty answer or a deleted state (a KMS key pending deletion counts: it is not billed and
# stays for 7 days after every destroy). A failed check or a type not listed here counts as still there.
gone() {
  local arn="$1" id="${1##*/}" name="${1##*:}" path="${1#*:*:*:*:*:}" out
  case "$arn" in
    arn:*:ec2:*:natgateway/*) set -- ec2 describe-nat-gateways --nat-gateway-ids "$id" --query 'NatGateways[].State' ;;
    arn:*:ec2:*:vpc-endpoint/*) set -- ec2 describe-vpc-endpoints --vpc-endpoint-ids "$id" --query 'VpcEndpoints[].State' ;;
    arn:*:ec2:*:vpc/*) set -- ec2 describe-vpcs --vpc-ids "$id" --query 'Vpcs[].VpcId' ;;
    arn:*:ec2:*:subnet/*) set -- ec2 describe-subnets --subnet-ids "$id" --query 'Subnets[].SubnetId' ;;
    arn:*:ec2:*:route-table/*) set -- ec2 describe-route-tables --route-table-ids "$id" --query 'RouteTables[].RouteTableId' ;;
    arn:*:ec2:*:internet-gateway/*) set -- ec2 describe-internet-gateways --internet-gateway-ids "$id" --query 'InternetGateways[].InternetGatewayId' ;;
    arn:*:ec2:*:network-acl/*) set -- ec2 describe-network-acls --network-acl-ids "$id" --query 'NetworkAcls[].NetworkAclId' ;;
    arn:*:ec2:*:security-group/*) set -- ec2 describe-security-groups --group-ids "$id" --query 'SecurityGroups[].GroupId' ;;
    arn:*:ec2:*:security-group-rule/*) set -- ec2 describe-security-group-rules --security-group-rule-ids "$id" --query 'SecurityGroupRules[].SecurityGroupRuleId' ;;
    arn:*:ec2:*:elastic-ip/*) set -- ec2 describe-addresses --allocation-ids "$id" --query 'Addresses[].AllocationId' ;;
    arn:*:ec2:*:launch-template/*) set -- ec2 describe-launch-templates --launch-template-ids "$id" --query 'LaunchTemplates[].LaunchTemplateId' ;;
    arn:*:ec2:*:network-interface/*) set -- ec2 describe-network-interfaces --network-interface-ids "$id" --query 'NetworkInterfaces[].Status' ;;
    arn:*:ec2:*:volume/*) set -- ec2 describe-volumes --volume-ids "$id" --query 'Volumes[].State' ;;
    arn:*:ec2:*:instance/*) set -- ec2 describe-instances --instance-ids "$id" --query 'Reservations[].Instances[].State.Name' ;;
    # Node groups, add-ons and access entries go with their cluster, whose name is the second part of the ARN's path.
    arn:*:eks:*) name="${path#*/}"; set -- eks describe-cluster --name "${name%%/*}" --query 'cluster.status' ;;
    arn:*:elasticloadbalancing:*:loadbalancer/*) set -- elbv2 describe-load-balancers --load-balancer-arns "$arn" --query 'LoadBalancers[].LoadBalancerArn' ;;
    arn:*:elasticloadbalancing:*:targetgroup/*) set -- elbv2 describe-target-groups --target-group-arns "$arn" --query 'TargetGroups[].TargetGroupArn' ;;
    arn:*:elasticloadbalancing:*:listener/*) set -- elbv2 describe-listeners --listener-arns "$arn" --query 'Listeners[].ListenerArn' ;;
    arn:*:elasticloadbalancing:*:listener-rule/*) set -- elbv2 describe-rules --rule-arns "$arn" --query 'Rules[].RuleArn' ;;
    arn:*:rds:*:db:*) set -- rds describe-db-instances --db-instance-identifier "$name" --query 'DBInstances[].DBInstanceIdentifier' ;;
    arn:*:rds:*:pg:*) set -- rds describe-db-parameter-groups --db-parameter-group-name "$name" --query 'DBParameterGroups[].DBParameterGroupName' ;;
    arn:*:rds:*:subgrp:*) set -- rds describe-db-subnet-groups --db-subnet-group-name "$name" --query 'DBSubnetGroups[].DBSubnetGroupName' ;;
    arn:*:rds:*:snapshot:*) set -- rds describe-db-snapshots --db-snapshot-identifier "${arn#*:snapshot:}" --query 'DBSnapshots[].DBSnapshotIdentifier' ;;
    arn:*:elasticache:*:serverlesscache:*) set -- elasticache describe-serverless-caches --serverless-cache-name "$name" --query 'ServerlessCaches[].ServerlessCacheName' ;;
    arn:*:elasticache:*:user:*) set -- elasticache describe-users --user-id "$name" --query 'Users[].UserId' ;;
    arn:*:elasticache:*:usergroup:*) set -- elasticache describe-user-groups --user-group-id "$name" --query 'UserGroups[].UserGroupId' ;;
    arn:*:iam:*:role/*) set -- iam get-role --role-name "$id" --query 'Role.RoleName' ;;
    arn:*:iam:*:policy/*) set -- iam get-policy --policy-arn "$arn" --query 'Policy.PolicyName' ;;
    arn:*:iam:*:oidc-provider/*) set -- iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" --query 'Url' ;;
    arn:*:kms:*:key/*) set -- kms describe-key --key-id "$arn" --query 'KeyMetadata.KeyState' ;;
    # False = scheduled for deletion. Reads no secret value.
    arn:*:secretsmanager:*:secret:*) set -- secretsmanager describe-secret --secret-id "$arn" --query '!DeletedDate' ;;
    arn:*:ssm:*:parameter/*) set -- ssm describe-parameters --parameter-filters "Key=Name,Values=/${path#parameter/}" --query 'Parameters[].Name' ;;
    arn:*:logs:*:log-group:*) name="${path#log-group:}"; name="${name%:\*}"
      set -- logs describe-log-groups --log-group-name-prefix "$name" --query "logGroups[?logGroupName=='$name'].logGroupName" ;;
    arn:*:sqs:*) set -- sqs get-queue-url --queue-name "$name" --query 'QueueUrl' ;;
    arn:*:events:*:rule/*) set -- events describe-rule --name "$id" --query 'Name' ;;
    *) return 1 ;;
  esac
  if out="$(aws "$@" --output text 2>&1)"; then
    case "${out,,}" in ''|none|false|deleted|terminated|pendingdeletion) return 0 ;; esac
    return 1
  fi
  [[ "$out" =~ NotFound|NoSuchEntity|NonExistentQueue|QueueDoesNotExist ]]
}

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
left=0
{
  echo '### What is still in the account after the destroy'
  echo

  tagged="$(aws resourcegroupstaggingapi get-resources --tag-filters Key=Stack,Values=platform --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d')"
  there=()
  deleted=0
  while IFS= read -r arn; do
    [ -n "$arn" ] || continue
    if gone "$arn"; then deleted=$((deleted + 1)); else there+=("$arn"); fi
  done <<<"$tagged"
  if [ "${#there[@]}" -gt 0 ]; then
    left=1
    echo 'Resources tagged Stack=platform that still exist:'; echo '```'; printf '%s\n' "${there[@]}"; echo '```'
  else
    echo '- nothing tagged Stack=platform exists'
  fi
  [ "$deleted" -eq 0 ] || echo "- $deleted deleted resource(s) are still in AWS's tag index (KMS keys pending deletion included)"

  vols="$(aws ec2 describe-volumes --filters Name=tag:ebs.csi.aws.com/cluster,Values=true --query 'Volumes[].[VolumeId,State,Size]' --output text 2>/dev/null)"
  if [ -n "$vols" ]; then
    left=1
    echo 'EBS volumes created by the EBS CSI driver (volume, state, GiB); delete with scripts/delete-leftover-volumes.sh:'; echo '```'; echo "$vols"; echo '```'
  else
    echo '- no EBS volumes from the EBS CSI driver'
  fi

  # Instances Karpenter launched (not Terraform resources; scripts/destroy-prepare.sh terminates them first). A terminated instance may
  # still show for an hour, so only the states that bill or may still run are listed.
  karpenter="$(aws ec2 describe-instances --filters 'Name=tag-key,Values=karpenter.sh/nodepool' 'Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down' --query 'Reservations[].Instances[].[InstanceId,State.Name,InstanceType]' --output text 2>/dev/null)"
  if [ -n "$karpenter" ]; then
    left=1
    echo 'EC2 instances launched by Karpenter (instance, state, type); they bill until terminated (aws ec2 terminate-instances --instance-ids ...):'; echo '```'; echo "$karpenter"; echo '```'
  else
    echo '- no EC2 instances launched by Karpenter'
  fi

  # Not billed, so they do not count as left: Karpenter removes its launch templates with its EC2NodeClass, and AWS can re-create a log
  # group for a service that still wrote to it while it was deleted.
  templates="$(aws ec2 describe-launch-templates --filters 'Name=tag-key,Values=karpenter.sh/nodepool,karpenter.k8s.aws/cluster' --query 'LaunchTemplates[].LaunchTemplateName' --output text 2>/dev/null)"
  [ -z "$templates" ] || echo "- launch templates made by Karpenter (not billed): $templates"
  for prefix in /aws/eks/platform-demo/ /aws/rds/instance/platform-demo; do
    groups="$(aws logs describe-log-groups --log-group-name-prefix "$prefix" --query 'logGroups[].logGroupName' --output text 2>/dev/null)"
    [ -z "$groups" ] || echo "- log groups (an empty one costs nothing): $groups"
  done

  for kind in elb elbv2; do
    names="$(aws "$kind" describe-load-balancers --query 'LoadBalancerDescriptions[].LoadBalancerName || LoadBalancers[].LoadBalancerName' --output text 2>/dev/null)"
    [ "$names" = "None" ] && names=""
    if [ -n "$names" ]; then left=1; echo "- load balancers ($kind): $names"; else echo "- no load balancers ($kind)"; fi
  done
} >> "$summary"

[ "$left" -eq 0 ] || echo "::warning::Something of the platform is still in the account. See the run page."
exit 0
