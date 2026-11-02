#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_ROOT/scripts/lib/bootstrap-common.sh"

AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
CLUSTER_NAME="${CLUSTER_NAME:-desyp-dev-eks}"
CHART_VERSION="${AWS_LBC_CHART_VERSION:-3.6.2}"
TERRAFORM_DIR="$PROJECT_ROOT/environments/dev/alb-controller"
NETWORK_DIR="$PROJECT_ROOT/environments/dev/network"

for command in aws terraform helm kubectl jq; do
  require_command "$command"
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다."

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

kubectl create serviceaccount aws-load-balancer-controller \
  --namespace kube-system \
  --dry-run=client \
  --output yaml |
  kubectl apply --filename -

terraform_apply_root \
  alb-controller \
  "$TERRAFORM_DIR"

vpc_id="$(terraform -chdir="$NETWORK_DIR" output -raw vpc_id)"

helm repo add eks https://aws.github.io/eks-charts \
  --force-update
helm repo update eks

helm upgrade --install aws-load-balancer-controller \
  eks/aws-load-balancer-controller \
  --namespace kube-system \
  --version "$CHART_VERSION" \
  --set "clusterName=$CLUSTER_NAME" \
  --set "region=$AWS_REGION" \
  --set "vpcId=$vpc_id" \
  --set replicaCount=2 \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --atomic \
  --wait \
  --timeout 10m

kubectl rollout status \
  deployment/aws-load-balancer-controller \
  --namespace kube-system \
  --timeout 5m

kubectl get deployment,pods \
  --namespace kube-system \
  --selector app.kubernetes.io/name=aws-load-balancer-controller \
  --output wide
