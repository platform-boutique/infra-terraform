#!/usr/bin/env bash
# Refreshes the vendored Gateway API CRDs (modules/cilium/charts/gateway-api-crds) to a release of the experimental channel
# (HTTPRoute retry needs it) and prints what to put in stacks/platform/platform.auto.tfvars.
# Usage: scripts/update-gateway-api-crds.sh v1.7.0
set -euo pipefail

version="${1:?usage: $0 <gateway-api version, for example v1.7.0>}"
chart="$(dirname "$0")/../modules/cilium/charts/gateway-api-crds"
file="$chart/templates/experimental-install.yaml"

mkdir -p "$(dirname "$file")"
curl -fsSL -o "$file" "https://github.com/kubernetes-sigs/gateway-api/releases/download/${version}/experimental-install.yaml"
sed -i -E "s/^version: .*/version: ${version#v}/; s/^appVersion: .*/appVersion: ${version}/" "$chart/Chart.yaml"
echo "Review the diff, then set in stacks/platform/platform.auto.tfvars:"
echo "  gateway_api_version     = \"${version}\""
echo "  gateway_crds_sha256 = \"$(sha256sum "$file" | cut -d' ' -f1)\""
