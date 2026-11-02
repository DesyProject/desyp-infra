#!/usr/bin/env bash

set -euo pipefail

KEDA_VERSION="${KEDA_VERSION:-2.21.0}"

if [[ "$(kubectl config current-context)" != "desyp-dev" ]]; then
    echo "현재 kubectl context가 desyp-dev가 아닙니다."
    exit 1
fi

helm repo add kedacore https://kedacore.github.io/charts --force-update
helm repo update

helm upgrade --install \
    keda \
    kedacore/keda \
    --namespace keda \
    --create-namespace \
    --version "$KEDA_VERSION" \
    --wait \
    --timeout 10m

kubectl rollout status \
    deployment/keda-operator \
    --namespace keda \
    --timeout 5m

kubectl rollout status \
    deployment/keda-operator-metrics-apiserver \
    --namespace keda \
    --timeout 5m

kubectl rollout status \
    deployment/keda-admission-webhooks \
    --namespace keda \
    --timeout 5m

kubectl get deployments,pods --namespace keda
kubectl get crd | grep keda.sh

echo "KEDA ${KEDA_VERSION} 설치 완료"
