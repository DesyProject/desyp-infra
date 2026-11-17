#!/usr/bin/env bash

set -euo pipefail

NAMESPACE="${NAMESPACE:-event}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
BASE_DEPLOYMENT="${BASE_DEPLOYMENT:-relay}"
FAULT_DEPLOYMENT="${FAULT_DEPLOYMENT:-relay-fault}"
FAULT_POLICY="${FAULT_POLICY:-relay-fault}"
SCALED_OBJECT="${SCALED_OBJECT:-relay}"
TRIGGER_PREFIX="${TRIGGER_PREFIX:-}"
EVENT_ID="${EVENT_ID:-event-001}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INFRA_ROOT="${INFRA_ROOT:-$PROJECT_ROOT}"
EVENT_DATA_DIR="${EVENT_DATA_DIR:-$INFRA_ROOT/environments/dev/event-data}"
EDGE_DIR="${EDGE_DIR:-$INFRA_ROOT/environments/dev/edge}"

for command in aws curl jq kubectl terraform awk; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령을 찾을 수 없습니다: $command" >&2
    exit 1
  }
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

original_replicas="$(
  kubectl get deployment "$BASE_DEPLOYMENT" \
    --namespace "$NAMESPACE" \
    --output jsonpath='{.spec.replicas}'
)"

cleanup() {
  kubectl delete deployment "$FAULT_DEPLOYMENT" \
    --namespace "$NAMESPACE" \
    --ignore-not-found \
    --wait=true \
    --timeout=2m >/dev/null 2>&1 || true

  kubectl delete networkpolicy "$FAULT_POLICY" \
    --namespace "$NAMESPACE" \
    --ignore-not-found >/dev/null 2>&1 || true

  kubectl annotate scaledobject "$SCALED_OBJECT" \
    --namespace "$NAMESPACE" \
    autoscaling.keda.sh/paused- \
    autoscaling.keda.sh/paused-replicas- \
    >/dev/null 2>&1 || true

  kubectl scale deployment "$BASE_DEPLOYMENT" \
    --namespace "$NAMESPACE" \
    --replicas="${original_replicas:-1}" >/dev/null 2>&1 || true
}

trap cleanup EXIT

table_name="$(
  terraform -chdir="$EVENT_DATA_DIR" output -raw dynamodb_table_name
)"

queue_url="$(
  terraform -chdir="$EVENT_DATA_DIR" output -raw sqs_queue_url
)"

cloudfront_domain="$(
  terraform -chdir="$EDGE_DIR" output -raw cloudfront_domain_name
)"

get_dynamo_count() {
  AWS_PAGER="" aws dynamodb scan \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --table-name "$table_name" \
    --select COUNT \
    --consistent-read \
    --query Count \
    --output text |
  awk '{
    for (field = 1; field <= NF; field++) total += $field
  } END {
    print total + 0
  }'
}

get_queue_counts() {
  AWS_PAGER="" aws sqs get-queue-attributes \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --queue-url "$queue_url" \
    --attribute-names \
      ApproximateNumberOfMessages \
      ApproximateNumberOfMessagesNotVisible \
    --output json |
  jq -r '[
    .Attributes.ApproximateNumberOfMessages // "0",
    .Attributes.ApproximateNumberOfMessagesNotVisible // "0"
  ] | join(" ")'
}

read -r visible invisible <<<"$(get_queue_counts)"
(( visible == 0 && invisible == 0 )) || {
  echo "테스트 전 SQS가 비어 있지 않습니다: $visible/$invisible" >&2
  exit 1
}

cleanup

dynamo_before="$(get_dynamo_count)"
request_id="$(cat /proc/sys/kernel/random/uuid)"
trigger_prefix="${TRIGGER_PREFIX:-${request_id%%-*}}"
instagram_id="relay.before.$(date +%s)"

kubectl annotate scaledobject "$SCALED_OBJECT" \
  --namespace "$NAMESPACE" \
  autoscaling.keda.sh/paused="true" \
  autoscaling.keda.sh/paused-replicas="0" \
  --overwrite >/dev/null

deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  replicas="$(
    kubectl get deployment "$BASE_DEPLOYMENT" \
      --namespace "$NAMESPACE" \
      --output jsonpath='{.spec.replicas}'
  )"
  [[ "$replicas" == "0" ]] && break
  sleep 2
done

[[ "${replicas:-}" == "0" ]] || {
  echo "기본 Relay를 0개로 축소하지 못했습니다." >&2
  exit 1
}

deadline=$((SECONDS + 180))
base_pod_count=1

while (( SECONDS < deadline )); do
  base_pod_count="$(
    kubectl get pods \
      --namespace "$NAMESPACE" \
      --selector "app.kubernetes.io/name=$BASE_DEPLOYMENT" \
      --output json |
    jq '.items | length'
  )"

  (( base_pod_count == 0 )) && break
  echo "기본 Relay Pod 종료 대기: $base_pod_count"
  sleep 2
done

(( base_pod_count == 0 )) || {
  echo "기본 Relay Pod가 종료되지 않았습니다." >&2
  exit 1
}

kubectl get networkpolicy "$BASE_DEPLOYMENT" \
  --namespace "$NAMESPACE" \
  --output json |
jq --arg name "$FAULT_POLICY" --arg app "$FAULT_DEPLOYMENT" '
  del(
    .metadata.annotations,
    .metadata.creationTimestamp,
    .metadata.generation,
    .metadata.managedFields,
    .metadata.resourceVersion,
    .metadata.uid,
    .status
  )
  | .metadata.name = $name
  | .metadata.labels["app.kubernetes.io/name"] = $app
  | .spec.podSelector.matchLabels["app.kubernetes.io/name"] = $app
' |
kubectl apply --filename - >/dev/null

kubectl get deployment "$BASE_DEPLOYMENT" \
  --namespace "$NAMESPACE" \
  --output json |
jq \
  --arg name "$FAULT_DEPLOYMENT" \
  --arg prefix "$trigger_prefix" '
  del(
    .metadata.annotations,
    .metadata.creationTimestamp,
    .metadata.generation,
    .metadata.managedFields,
    .metadata.resourceVersion,
    .metadata.uid,
    .status
  )
  | .metadata.name = $name
  | .metadata.labels["app.kubernetes.io/name"] = $name
  | .spec.replicas = 1
  | .spec.selector.matchLabels["app.kubernetes.io/name"] = $name
  | .spec.template.metadata.labels["app.kubernetes.io/name"] = $name
  | (
      .spec.template.spec.topologySpreadConstraints[]?
      | .labelSelector.matchLabels["app.kubernetes.io/name"]
    ) = $name
  | .spec.template.spec.volumes = (
      (.spec.template.spec.volumes // [])
      | map(select(.name != "fault-marker"))
      + [{"name": "fault-marker", "emptyDir": {}}]
    )
  | (
      .spec.template.spec.containers[]
      | select(.name == "relay")
      | .volumeMounts
    ) |= (
      (. // [])
      | map(select(.name != "fault-marker"))
      + [{
          "name": "fault-marker",
          "mountPath": "/var/run/fault-injection"
        }]
    )
  | (
      .spec.template.spec.containers[]
      | select(.name == "relay")
      | .env
    ) |= (
      map(select(
        .name != "FAULT_INJECTION_ENABLED"
        and .name != "FAULT_INJECTION_TRIGGER_PREFIX"
        and .name != "FAULT_INJECTION_PHASE"
        and .name != "FAULT_INJECTION_MARKER_FILE"
      ))
      + [
          {"name": "FAULT_INJECTION_ENABLED", "value": "true"},
          {"name": "FAULT_INJECTION_TRIGGER_PREFIX", "value": $prefix},
          {"name": "FAULT_INJECTION_PHASE", "value": "before-sqs"},
          {
            "name": "FAULT_INJECTION_MARKER_FILE",
            "value": "/var/run/fault-injection/triggered"
          }
        ]
    )
' |
kubectl apply --filename - >/dev/null

kubectl rollout status deployment/"$FAULT_DEPLOYMENT" \
  --namespace "$NAMESPACE" \
  --timeout 5m

echo "requestId: $request_id"
echo "DynamoDB 시작: $dynamo_before"

http_code="$(
  curl -sS \
    --max-time 30 \
    --output /tmp/relay-boundary-response.json \
    --write-out '%{http_code}' \
    -H 'Content-Type: application/json' \
    --data "{\"requestId\":\"$request_id\",\"instagramId\":\"$instagram_id\",\"ageConfirmed\":true,\"agreeInstagramCollection\":true}" \
    "https://$cloudfront_domain/api/event/entries"
)"

cat /tmp/relay-boundary-response.json
echo
echo "HTTP_STATUS=$http_code"

[[ "$http_code" == "201" ]] || {
  echo "Event API 요청이 성공하지 않았습니다." >&2
  exit 1
}

deadline=$((SECONDS + 300))
restart_count=0
marker_value=""
dynamo_after="$dynamo_before"

while (( SECONDS < deadline )); do
  restart_count="$(
    kubectl get pods \
      --namespace "$NAMESPACE" \
      --selector "app.kubernetes.io/name=$FAULT_DEPLOYMENT" \
      --output json |
    jq '[
      .items[].status.containerStatuses[]?.restartCount // 0
    ] | add // 0'
  )"

  fault_pod="$(
    kubectl get pods \
      --namespace "$NAMESPACE" \
      --selector "app.kubernetes.io/name=$FAULT_DEPLOYMENT" \
      --output jsonpath='{.items[0].metadata.name}' \
      2>/dev/null || true
  )"

  if [[ -n "$fault_pod" ]]; then
    marker_value="$(
      kubectl exec "$fault_pod" \
        --namespace "$NAMESPACE" \
        -- cat /var/run/fault-injection/triggered \
        2>/dev/null || true
    )"
  fi

  read -r visible invisible <<<"$(get_queue_counts)"
  dynamo_after="$(get_dynamo_count)"

  echo "Relay 재시작=$restart_count 장애지점=$marker_value SQS=$visible/$invisible DynamoDB=$dynamo_after"

  if (( restart_count >= 1 \
        && visible == 0 \
        && invisible == 0 \
        && dynamo_after == dynamo_before + 1 )) \
      && [[ "$marker_value" == "before-sqs:$request_id" ]]; then
    break
  fi

  sleep 5
done

(( restart_count >= 1 )) || {
  echo "Relay 장애가 주입되지 않았습니다." >&2
  exit 1
}

[[ "$marker_value" == "before-sqs:$request_id" ]] || {
  echo "Relay가 SQS 전송 전에 종료됐다는 증거를 확인하지 못했습니다." >&2
  exit 1
}

(( dynamo_after == dynamo_before + 1 )) || {
  echo "DynamoDB 증가량이 1이 아닙니다." >&2
  exit 1
}

echo "Relay Stream 읽기 후 SQS 전송 전 복구 테스트 통과"
