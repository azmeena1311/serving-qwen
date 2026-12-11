#!/usr/bin/env bash
# Delete everything Terraform created: AKS cluster, GPU nodes, registry and its images, resource group.
set -euo pipefail
TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/terraform"

TF_VARS=()
if ! grep -qs '^allowed_ip' "$TF_DIR/terraform.tfvars"; then
  TF_VARS+=(-var "allowed_ip=${ALLOWED_IP:-$(curl -fsS https://api.ipify.org)}")
fi

echo "This permanently deletes all Azure resources for this project. Terraform will ask you to type 'yes'."
terraform -chdir="$TF_DIR" destroy ${TF_VARS[@]+"${TF_VARS[@]}"}
