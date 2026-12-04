#!/usr/bin/env bash

set -euo pipefail

NAMESPACE="${NAMESPACE:-event}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
EVENT_API_REPLICAS="${EVENT_API_REPLICAS:-3}"
RELAY_REPLICAS="${RELAY_REPLICAS:-2}"
WRITER_REPLICAS="${WRITER_REPLICAS:-1}"
ALB_REGISTRATION_WAIT_SECONDS="${ALB_REGISTRATION_WAIT_SECONDS:-30}"
READY_TIMEOUT_SECONDS="${READY_TIMEOUT_SECONDS:-900}"

command -v kubectl >/dev/null 2>&1 || {
  echo "필수 명령을 찾을 수 없습니다: kubectl" >&2
  exit 1
}

for value in   "$EVENT_API_REPLICAS"   "$RELAY_REPLICAS"   "$WRITER_REPLICAS"
do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || {
    echo "양의 정수가 필요합니다: $value" >&2
    exit 1
  }
done

[[ "$ALB_REGISTRATION_WAIT_SECONDS" =~ ^[0-9]+$ ]] || {
  echo "ALB_REGISTRATION_WAIT_SECONDS는 0 이상의 정수여야 합니다." >&2
  exit 1
}

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

wait_for_ready_replicas() {
  local deployment="$1"
  local target="$2"
  local deadline=$((SECONDS + READY_TIMEOUT_SECONDS))

  while (( SECONDS < deadline )); do
    local desired
    local ready

    desired="$(
      kubectl get deployment "$deployment"         --namespace "$NAMESPACE"         --output jsonpath='{.spec.replicas}'
    )"
    ready="$(
      kubectl get deployment "$deployment"         --namespace "$NAMESPACE"         --output jsonpath='{.status.readyReplicas}'
    )"
    ready="${ready:-0}"

    printf '%s 준비: %s/%s, 목표=%s\n'       "$deployment"       "$ready"       "$desired"       "$target"

    if (( desired >= target && ready >= target )); then
      return 0
    fi

    sleep 5
  done

  echo "$deployment 가 ${READY_TIMEOUT_SECONDS}초 안에 준비되지 않았습니다." >&2
  return 1
}

echo "Event Platform 사전 확장을 시작합니다."

kubectl scale deployment event-api   --namespace "$NAMESPACE"   --replicas "$EVENT_API_REPLICAS"

kubectl patch scaledobject relay   --namespace "$NAMESPACE"   --type merge   --patch "{\"spec\":{\"minReplicaCount\":$RELAY_REPLICAS}}"

kubectl patch scaledobject writer   --namespace "$NAMESPACE"   --type merge   --patch "{\"spec\":{\"minReplicaCount\":$WRITER_REPLICAS}}"

wait_for_ready_replicas event-api "$EVENT_API_REPLICAS"
wait_for_ready_replicas relay "$RELAY_REPLICAS"
wait_for_ready_replicas writer "$WRITER_REPLICAS"

echo "ALB 대상 등록을 ${ALB_REGISTRATION_WAIT_SECONDS}초 기다립니다."
sleep "$ALB_REGISTRATION_WAIT_SECONDS"

kubectl get deployment event-api relay writer   --namespace "$NAMESPACE"

echo "쓰기 워밍업 없이 Event Platform 준비를 완료했습니다."
