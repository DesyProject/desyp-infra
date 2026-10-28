#!/usr/bin/env bash

set -euo pipefail

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
NAMESPACE="${NAMESPACE:-event}"
DEPLOYMENT="karpenter-scale-test"
PROVISION_TIMEOUT="${PROVISION_TIMEOUT:-600}"
SCALE_DOWN_TIMEOUT="${SCALE_DOWN_TIMEOUT:-600}"

current_context="$(kubectl config current-context)"

if [[ "$current_context" != "$EXPECTED_CONTEXT" ]]; then
  echo "현재 context가 $current_context 입니다. $EXPECTED_CONTEXT 에서만 실행할 수 있습니다." >&2
  exit 1
fi

cleanup() {
  kubectl delete deployment "$DEPLOYMENT" \
    --namespace "$NAMESPACE" \
    --ignore-not-found \
    --wait=false >/dev/null
}

trap cleanup EXIT

initial_nodeclaims="$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l)"

kubectl apply --filename - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $DEPLOYMENT
  namespace: $NAMESPACE
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $DEPLOYMENT
  template:
    metadata:
      labels:
        app: $DEPLOYMENT
    spec:
      nodeSelector:
        desyp.io/nodepool: event
      terminationGracePeriodSeconds: 0
      containers:
        - name: pause
          image: public.ecr.aws/eks-distro/kubernetes/pause:3.10
          resources:
            requests:
              cpu: 500m
              memory: 256Mi
            limits:
              cpu: 500m
              memory: 256Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            runAsUser: 65532
            capabilities:
              drop:
                - ALL
YAML

echo "Karpenter 노드 생성을 기다립니다."
deadline=$((SECONDS + PROVISION_TIMEOUT))

while (( SECONDS < deadline )); do
  current_nodeclaims="$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l)"

  if (( current_nodeclaims > initial_nodeclaims )); then
    break
  fi

  sleep 5
done

if (( current_nodeclaims <= initial_nodeclaims )); then
  kubectl describe pod \
    --namespace "$NAMESPACE" \
    --selector "app=$DEPLOYMENT"
  kubectl logs \
    --namespace kube-system \
    deployment/karpenter \
    --since=10m
  echo "제한 시간 안에 NodeClaim이 생성되지 않았습니다." >&2
  exit 1
fi

kubectl wait \
  --for=condition=Ready \
  nodeclaim \
  --all \
  --timeout="${PROVISION_TIMEOUT}s"

kubectl rollout status \
  deployment/"$DEPLOYMENT" \
  --namespace "$NAMESPACE" \
  --timeout="${PROVISION_TIMEOUT}s"

echo "노드 자동 생성 성공"
kubectl get nodeclaims,nodes \
  --output wide
kubectl get pod \
  --namespace "$NAMESPACE" \
  --selector "app=$DEPLOYMENT" \
  --output wide

cleanup
trap - EXIT

echo "빈 Karpenter 노드 자동 축소를 기다립니다."
deadline=$((SECONDS + SCALE_DOWN_TIMEOUT))

while (( SECONDS < deadline )); do
  current_nodeclaims="$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l)"

  if (( current_nodeclaims == initial_nodeclaims )); then
    echo "노드 자동 축소 성공"
    kubectl get nodeclaims,nodes --output wide
    exit 0
  fi

  kubectl get nodeclaims --output wide
  sleep 10
done

echo "제한 시간 안에 Karpenter 노드가 축소되지 않았습니다." >&2
kubectl get nodeclaims,nodes --output wide
exit 1
