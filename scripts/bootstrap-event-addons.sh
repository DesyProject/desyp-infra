#!/usr/bin/env bash

set -euo pipefail

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
NAMESPACE="${NAMESPACE:-kube-system}"
TIMEOUT="${TIMEOUT:-5m}"

CSI_CHART_VERSION="${CSI_CHART_VERSION:-1.6.1}"
AWS_PROVIDER_CHART_VERSION="${AWS_PROVIDER_CHART_VERSION:-3.1.4}"

for required_command in helm kubectl; do
    if ! command -v "$required_command" >/dev/null 2>&1; then
        echo "$required_command 명령을 찾을 수 없음"
        exit 1
    fi
done

current_context="$(kubectl config current-context)"

if [[ "$current_context" != "$EXPECTED_CONTEXT" ]]; then
    echo "잘못된 Kubernetes Context: $current_context"
    echo "필요한 Context: $EXPECTED_CONTEXT"
    exit 1
fi

helm repo add \
    secrets-store-csi-driver \
    https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts \
    --force-update

helm repo add \
    aws-secrets-manager \
    https://aws.github.io/secrets-store-csi-driver-provider-aws \
    --force-update

helm repo update

helm upgrade --install \
    csi-secrets-store \
    secrets-store-csi-driver/secrets-store-csi-driver \
    --version "$CSI_CHART_VERSION" \
    --namespace "$NAMESPACE" \
    --set syncSecret.enabled=false \
    --set enableSecretRotation=false \
    --set-string 'tokenRequests[0].audience=sts.amazonaws.com' \
    --set-string 'tokenRequests[1].audience=pods.eks.amazonaws.com' \
    --atomic \
    --wait \
    --timeout "$TIMEOUT"

helm upgrade --install \
    secrets-provider-aws \
    aws-secrets-manager/secrets-store-csi-driver-provider-aws \
    --version "$AWS_PROVIDER_CHART_VERSION" \
    --namespace "$NAMESPACE" \
    --set secrets-store-csi-driver.install=false \
    --atomic \
    --wait \
    --timeout "$TIMEOUT"

kubectl rollout status \
    daemonset/csi-secrets-store-secrets-store-csi-driver \
    --namespace "$NAMESPACE" \
    --timeout="$TIMEOUT"

kubectl rollout status \
    daemonset/secrets-provider-aws-secrets-store-csi-driver-provider-aws \
    --namespace "$NAMESPACE" \
    --timeout="$TIMEOUT"

kubectl get crd \
    secretproviderclasses.secrets-store.csi.x-k8s.io \
    secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io

kubectl get csidriver secrets-store.csi.k8s.io

echo "Event Add-ons 설치 완료"