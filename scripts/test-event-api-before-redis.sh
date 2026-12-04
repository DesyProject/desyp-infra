#!/usr/bin/env bash

set -euo pipefail

NAMESPACE="${NAMESPACE:-event}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
BASE_DEPLOYMENT="${BASE_DEPLOYMENT:-event-api}"
FAULT_DEPLOYMENT="${FAULT_DEPLOYMENT:-event-api-fault}"
PROBE_POD="${PROBE_POD:-before-redis-probe}"
TRIGGER_PREFIX="${TRIGGER_PREFIX:-}"
EVENT_ID="${EVENT_ID:-event-001}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EVENT_DATA_DIR="${EVENT_DATA_DIR:-$PROJECT_ROOT/environments/dev/event-data}"

for command in aws jq kubectl terraform awk sed; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령을 찾을 수 없습니다: $command" >&2
    exit 1
  }
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

cleanup() {
  kubectl delete pod "$PROBE_POD" \
    --namespace "$NAMESPACE" \
    --ignore-not-found \
    --wait=true \
    --timeout=2m >/dev/null 2>&1 || true

  kubectl delete deployment "$FAULT_DEPLOYMENT" \
    --namespace "$NAMESPACE" \
    --ignore-not-found \
    --wait=true \
    --timeout=2m >/dev/null 2>&1 || true
}

trap cleanup EXIT

table_name="$(
  terraform -chdir="$EVENT_DATA_DIR" \
    output -raw dynamodb_table_name
)"

queue_url="$(
  terraform -chdir="$EVENT_DATA_DIR" \
    output -raw sqs_queue_url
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
    for (i = 1; i <= NF; i++) total += $i
  } END {
    print total + 0
  }'
}

cleanup

dynamo_before="$(get_dynamo_count)"
request_id="$(cat /proc/sys/kernel/random/uuid)"
trigger_prefix="${TRIGGER_PREFIX:-${request_id%%-*}}"
instagram_id="fault.before.$(date +%s)"

kubectl get deployment "$BASE_DEPLOYMENT" \
  --namespace "$NAMESPACE" \
  --output json |
jq --arg name "$FAULT_DEPLOYMENT" --arg prefix "$trigger_prefix" '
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
      | select(.name == "event-api")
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
      | select(.name == "event-api")
      | .env
    ) |= (
      map(
        select(
          .name != "FAULT_INJECTION_ENABLED"
          and .name != "FAULT_INJECTION_TRIGGER_PREFIX"
          and .name != "FAULT_INJECTION_PHASE"
          and .name != "FAULT_INJECTION_MARKER_FILE"
        )
      )
      + [
          {
            "name": "FAULT_INJECTION_ENABLED",
            "value": "true"
          },
          {
            "name": "FAULT_INJECTION_TRIGGER_PREFIX",
            "value": $prefix
          },
          {
            "name": "FAULT_INJECTION_PHASE",
            "value": "before-redis"
          },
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

fault_ip="$(
  kubectl get pods \
    --namespace "$NAMESPACE" \
    --selector "app.kubernetes.io/name=$FAULT_DEPLOYMENT" \
    --field-selector status.phase=Running \
    --output jsonpath='{.items[0].status.podIP}'
)"

[[ -n "$fault_ip" ]] || {
  echo "장애 주입 Pod IP를 찾을 수 없습니다." >&2
  exit 1
}

echo "requestId: $request_id"
echo "장애 주입 Pod: $fault_ip"
echo "DynamoDB 시작: $dynamo_before"

set +e

probe_output="$(
  kubectl run "$PROBE_POD" \
    --namespace "$NAMESPACE" \
    --image=curlimages/curl:8.12.1 \
    --restart=Never \
    --env="FAULT_IP=$fault_ip" \
    --env="REQUEST_ID=$request_id" \
    --env="INSTAGRAM_ID=$instagram_id" \
    --env="EVENT_ID=$EVENT_ID" \
    --rm \
    --attach \
    --quiet \
    --command -- \
    sh -c '
      payload="{\"requestId\":\"$REQUEST_ID\",\"instagramId\":\"$INSTAGRAM_ID\",\"ageConfirmed\":true,\"agreeInstagramCollection\":true}"

      first_code="$(
        curl -sS \
          --max-time 10 \
          --output /tmp/first-body \
          --write-out "%{http_code}" \
          -H "Content-Type: application/json" \
          --data "$payload" \
          "http://$FAULT_IP:8080/api/event/entries" \
          || true
      )"

      echo "FIRST_HTTP_STATUS=$first_code"
      test -s /tmp/first-body && cat /tmp/first-body || true

      if [ "$first_code" = "200" ] || [ "$first_code" = "201" ]; then
        echo "첫 요청이 응답을 받아 장애 주입에 실패했습니다." >&2
        exit 1
      fi

      attempt=1

      while [ "$attempt" -le 30 ]; do
        retry_code="$(
          curl -sS \
            --max-time 5 \
            --output /tmp/retry-body \
            --write-out "%{http_code}" \
            -H "Content-Type: application/json" \
            --data "$payload" \
            "http://event-api.event.svc.cluster.local/api/event/entries" \
            || true
        )"

        if [ "$retry_code" = "200" ] || [ "$retry_code" = "201" ]; then
          echo "RETRY_ATTEMPT=$attempt"
          echo "RETRY_HTTP_STATUS=$retry_code"
          printf "RETRY_BODY="
          cat /tmp/retry-body
          echo

          test "$retry_code" = "201" || {
            echo "Redis 저장 전 실패 요청이 신규 생성되지 않았습니다." >&2
            exit 1
          }

          grep -q "\"created\":true" /tmp/retry-body || {
            echo "재시도가 새 순번을 생성하지 못했습니다." >&2
            exit 1
          }

          exit 0
        fi

        attempt=$((attempt + 1))
        sleep 1
      done

      echo "재시도 제한 내에 성공하지 못했습니다." >&2
      exit 1
    '
)"

probe_status=$?
set -e

echo "$probe_output"

(( probe_status == 0 )) || exit "$probe_status"

deadline=$((SECONDS + 180))
restart_count=0
marker_value=""

while (( SECONDS < deadline )); do
  fault_pod="$(
    kubectl get pods \
      --namespace "$NAMESPACE" \
      --selector "app.kubernetes.io/name=$FAULT_DEPLOYMENT" \
      --output jsonpath='{.items[0].metadata.name}' \
      2>/dev/null || true
  )"

  if [[ -n "$fault_pod" ]]; then
    restart_count="$(
      kubectl get pod "$fault_pod" \
        --namespace "$NAMESPACE" \
        --output json |
      jq '[.status.containerStatuses[]?.restartCount // 0] | add // 0'
    )"

    marker_value="$(
      kubectl exec "$fault_pod" \
        --namespace "$NAMESPACE" \
        -- cat /var/run/fault-injection/triggered \
        2>/dev/null || true
    )"
  fi

  echo "Event API 재시작=$restart_count 장애지점=$marker_value"

  if (( restart_count >= 1 )) \
      && [[ "$marker_value" == "before-redis:$request_id" ]]; then
    break
  fi

  sleep 2
done

(( restart_count >= 1 )) || {
  echo "Event API 장애가 주입되지 않았습니다." >&2
  exit 1
}

[[ "$marker_value" == "before-redis:$request_id" ]] || {
  echo "Redis 저장 전 장애 지점을 확인하지 못했습니다." >&2
  exit 1
}

deadline=$((SECONDS + 300))
dynamo_after="$dynamo_before"

while (( SECONDS < deadline )); do
  attributes="$(
    AWS_PAGER="" aws sqs get-queue-attributes \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --queue-url "$queue_url" \
      --attribute-names \
        ApproximateNumberOfMessages \
        ApproximateNumberOfMessagesNotVisible \
      --output json
  )"

  visible="$(
    jq -r '.Attributes.ApproximateNumberOfMessages // "0"' \
      <<<"$attributes"
  )"

  invisible="$(
    jq -r '.Attributes.ApproximateNumberOfMessagesNotVisible // "0"' \
      <<<"$attributes"
  )"

  dynamo_after="$(get_dynamo_count)"

  echo "SQS=$visible/$invisible DynamoDB=$dynamo_after/$((dynamo_before + 1))"

  if (( visible == 0 && invisible == 0 \
        && dynamo_after == dynamo_before + 1 )); then
    break
  fi

  sleep 5
done

dynamo_delta=$((dynamo_after - dynamo_before))

echo "DynamoDB 종료: $dynamo_after"
echo "DynamoDB 증가량: $dynamo_delta"

(( dynamo_delta == 1 )) || {
  echo "DynamoDB 증가량이 1이 아닙니다." >&2
  exit 1
}

echo "Event API Redis 저장 전 복구 테스트 통과"
