#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_ROOT/scripts/lib/bootstrap-common.sh"

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
NAMESPACE="${METRICS_SERVER_NAMESPACE:-kube-system}"
RELEASE_NAME="${METRICS_SERVER_RELEASE_NAME:-metrics-server}"
CHART_VERSION="${METRICS_SERVER_CHART_VERSION:-3.14.0}"

for command in helm kubectl; do
  require_command "$command"
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다."

helm repo add metrics-server \
  https://kubernetes-sigs.github.io/metrics-server/ \
  --force-update
helm repo update metrics-server

helm upgrade --install "$RELEASE_NAME" \
  metrics-server/metrics-server \
  --namespace "$NAMESPACE" \
  --version "$CHART_VERSION" \
  --atomic \
  --wait \
  --timeout 10m

kubectl rollout status \
  deployment/metrics-server \
  --namespace "$NAMESPACE" \
  --timeout 5m

kubectl wait \
  --for=condition=Available \
  apiservice/v1beta1.metrics.k8s.io \
  --timeout 5m

kubectl get deployment,pods \
  --namespace "$NAMESPACE" \
  --selector app.kubernetes.io/name=metrics-server \
  --output wide

kubectl get apiservice v1beta1.metrics.k8s.io
