#!/usr/bin/env bash

set -euo pipefail

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
KARPENTER_VERSION="${KARPENTER_VERSION:-1.15.1}"
KARPENTER_NAMESPACE="${KARPENTER_NAMESPACE:-kube-system}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VALUES_FILE="$PROJECT_ROOT/environments/dev/karpenter/helm-values.yaml"

current_context="$(kubectl config current-context)"

if [[ "$current_context" != "$EXPECTED_CONTEXT" ]]; then
  echo "현재 context가 $current_context 입니다. $EXPECTED_CONTEXT 에서만 실행할 수 있습니다." >&2
  exit 1
fi

if [[ ! -f "$VALUES_FILE" ]]; then
  echo "Helm values 파일이 없습니다: $VALUES_FILE" >&2
  exit 1
fi

helm registry logout public.ecr.aws >/dev/null 2>&1 || true

helm upgrade --install \
  karpenter-crd \
  oci://public.ecr.aws/karpenter/karpenter-crd \
  --version "$KARPENTER_VERSION" \
  --namespace "$KARPENTER_NAMESPACE" \
  --create-namespace \
  --wait \
  --timeout 10m

helm upgrade --install \
  karpenter \
  oci://public.ecr.aws/karpenter/karpenter \
  --version "$KARPENTER_VERSION" \
  --namespace "$KARPENTER_NAMESPACE" \
  --values "$VALUES_FILE" \
  --wait \
  --timeout 10m

kubectl rollout status \
  deployment/karpenter \
  --namespace "$KARPENTER_NAMESPACE" \
  --timeout 5m

kubectl get deployment,pod \
  --namespace "$KARPENTER_NAMESPACE" \
  --selector app.kubernetes.io/name=karpenter \
  --output wide

kubectl get crd \
  nodepools.karpenter.sh \
  nodeclaims.karpenter.sh \
  ec2nodeclasses.karpenter.k8s.aws

echo "Karpenter $KARPENTER_VERSION 설치 완료"
