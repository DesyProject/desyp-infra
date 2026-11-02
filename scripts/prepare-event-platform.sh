#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAMESPACE="${NAMESPACE:-event}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EVENT_API_REPLICAS="${EVENT_API_REPLICAS:-5}"
RELAY_REPLICAS="${RELAY_REPLICAS:-10}"
WRITER_REPLICAS="${WRITER_REPLICAS:-10}"
WARMUP_RPS="${WARMUP_RPS:-300}"
WARMUP_DURATION_SECONDS="${WARMUP_DURATION_SECONDS:-30}"
WARMUP_EVENT_ID="${WARMUP_EVENT_ID:-event-warmup}"
WARMUP_PRE_ALLOCATED_VUS="${WARMUP_PRE_ALLOCATED_VUS:-300}"
WARMUP_MAX_VUS="${WARMUP_MAX_VUS:-600}"
ALB_REGISTRATION_WAIT_SECONDS="${ALB_REGISTRATION_WAIT_SECONDS:-30}"
READY_TIMEOUT_SECONDS="${READY_TIMEOUT_SECONDS:-900}"
DRAIN_TIMEOUT_SECONDS="${DRAIN_TIMEOUT_SECONDS:-900}"
EVENT_DATA_DIR="$PROJECT_ROOT/environments/dev/event-data"
LOAD_TEST_SCRIPT="$PROJECT_ROOT/scripts/run-external-distributed-load-test.sh"

for command in aws terraform kubectl jq date; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령을 찾을 수 없습니다: $command" >&2
    exit 1
  }
done

for value in \
  "$EVENT_API_REPLICAS" \
  "$RELAY_REPLICAS" \
  "$WRITER_REPLICAS" \
  "$WARMUP_RPS" \
  "$WARMUP_DURATION_SECONDS"
do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || {
    echo "양의 정수가 필요합니다: $value" >&2
    exit 1
  }
done

[[ -x "$LOAD_TEST_SCRIPT" ]] || {
  echo "실행 가능한 외부 부하테스트 스크립트가 없습니다: $LOAD_TEST_SCRIPT" >&2
  exit 1
}

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

wait_for_ready_replicas() {
  local deployment="$1"
  local target="$2"
  local deadline=$((SECONDS + READY_TIMEOUT_SECONDS))

  while (( SECONDS < deadline )); do
    local desired
    local ready

    desired="$(
      kubectl get deployment "$deployment" \
        --namespace "$NAMESPACE" \
        --output jsonpath='{.spec.replicas}'
    )"
    ready="$(
      kubectl get deployment "$deployment" \
        --namespace "$NAMESPACE" \
        --output jsonpath='{.status.readyReplicas}'
    )"
    ready="${ready:-0}"

    printf '%s 준비: %s/%s, 목표=%s\n' \
      "$deployment" \
      "$ready" \
      "$desired" \
      "$target"

    if (( desired >= target && ready >= target )); then
      return 0
    fi

    sleep 5
  done

  echo "$deployment 가 ${READY_TIMEOUT_SECONDS}초 안에 준비되지 않았습니다." >&2
  return 1
}

echo "Event Platform 사전 확장을 시작합니다."

kubectl scale deployment event-api \
  --namespace "$NAMESPACE" \
  --replicas "$EVENT_API_REPLICAS"

kubectl patch scaledobject relay \
  --namespace "$NAMESPACE" \
  --type merge \
  --patch "{\"spec\":{\"minReplicaCount\":$RELAY_REPLICAS}}"

kubectl patch scaledobject writer \
  --namespace "$NAMESPACE" \
  --type merge \
  --patch "{\"spec\":{\"minReplicaCount\":$WRITER_REPLICAS}}"

wait_for_ready_replicas event-api "$EVENT_API_REPLICAS"
wait_for_ready_replicas relay "$RELAY_REPLICAS"
wait_for_ready_replicas writer "$WRITER_REPLICAS"

echo "ALB 대상 등록을 ${ALB_REGISTRATION_WAIT_SECONDS}초 기다립니다."
sleep "$ALB_REGISTRATION_WAIT_SECONDS"

echo "${WARMUP_RPS} RPS로 ${WARMUP_DURATION_SECONDS}초 동안 워밍업합니다."

EVENT_ID="$WARMUP_EVENT_ID" \
PRE_ALLOCATED_VUS="$WARMUP_PRE_ALLOCATED_VUS" \
MAX_VUS="$WARMUP_MAX_VUS" \
  "$LOAD_TEST_SCRIPT" \
    "$WARMUP_RPS" \
    "$WARMUP_DURATION_SECONDS"

queue_url="$(terraform -chdir="$EVENT_DATA_DIR" output -raw sqs_queue_url)"
drain_deadline=$((SECONDS + DRAIN_TIMEOUT_SECONDS))
empty_observations=0

while (( SECONDS < drain_deadline )); do
  attributes="$(
    AWS_PAGER="" aws sqs get-queue-attributes \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --queue-url "$queue_url" \
      --attribute-names \
        ApproximateNumberOfMessages \
        ApproximateNumberOfMessagesNotVisible
  )"

  visible="$(jq -r '.Attributes.ApproximateNumberOfMessages // "0"' <<< "$attributes")"
  invisible="$(jq -r '.Attributes.ApproximateNumberOfMessagesNotVisible // "0"' <<< "$attributes")"

  printf '워밍업 SQS=%s/%s\n' "$visible" "$invisible"

  if (( visible == 0 && invisible == 0 )); then
    empty_observations=$((empty_observations + 1))
  else
    empty_observations=0
  fi

  if (( empty_observations >= 3 )); then
    kubectl get deployment event-api relay writer \
      --namespace "$NAMESPACE"
    echo "Event Platform 준비 완료"
    exit 0
  fi

  sleep 5
done

echo "워밍업 메시지가 ${DRAIN_TIMEOUT_SECONDS}초 안에 소진되지 않았습니다." >&2
exit 1
