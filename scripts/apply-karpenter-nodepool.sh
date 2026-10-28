#!/usr/bin/env bash

set -euo pipefail

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.36}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE_FILE="$PROJECT_ROOT/environments/dev/karpenter/nodepool.yaml.tpl"
RENDERED_FILE="${RENDERED_FILE:-/tmp/desyp-karpenter-nodepool.yaml}"

current_context="$(kubectl config current-context)"

if [[ "$current_context" != "$EXPECTED_CONTEXT" ]]; then
  echo "현재 context가 $current_context 입니다. $EXPECTED_CONTEXT 에서만 실행할 수 있습니다." >&2
  exit 1
fi

node_role_arn="arn:aws:iam::132568187261:role/desyp-dev-eks-node-role"

aws eks describe-access-entry \
  --profile "$AWS_PROFILE" \
  --region "$AWS_REGION" \
  --cluster-name desyp-dev-eks \
  --principal-arn "$node_role_arn" \
  --query 'accessEntry.{Principal:principalArn,Type:type}' \
  --output table

ami_id="$(
  aws ssm get-parameter \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --name "/aws/service/eks/optimized-ami/$KUBERNETES_VERSION/amazon-linux-2023/x86_64/standard/recommended/image_id" \
    --query 'Parameter.Value' \
    --output text
)"

ami_name="$(
  aws ec2 describe-images \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --image-ids "$ami_id" \
    --query 'Images[0].Name' \
    --output text
)"

ami_alias_version="$(grep -oE 'v[0-9]{8}$' <<< "$ami_name")"

if [[ -z "$ami_alias_version" ]]; then
  echo "AMI alias 버전을 확인할 수 없습니다: $ami_name" >&2
  exit 1
fi

sed "s/__AMI_ALIAS_VERSION__/$ami_alias_version/g" \
  "$TEMPLATE_FILE" > "$RENDERED_FILE"

echo "AMI: $ami_id ($ami_name)"
echo "Alias: al2023@$ami_alias_version"

kubectl apply \
  --dry-run=server \
  --filename "$RENDERED_FILE"

kubectl apply \
  --filename "$RENDERED_FILE"

kubectl get ec2nodeclass/event nodepool/event-on-demand
