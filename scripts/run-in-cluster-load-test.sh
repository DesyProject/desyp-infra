#!/usr/bin/env bash

set -euo pipefail

RPS="${1:-300}"
DURATION_SECONDS="${2:-60}"
APP_ROOT="${APP_ROOT:-$HOME/event-project}"
NAMESPACE="${NAMESPACE:-event}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
NODEPOOL="${NODEPOOL:-event-on-demand}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:latest}"
RUN_ID="${RUN_ID:-single}"
START_AT_EPOCH="${START_AT_EPOCH:-0}"
PRE_ALLOCATED_VUS="${PRE_ALLOCATED_VUS:-$RPS}"
MAX_VUS="${MAX_VUS:-$((RPS * 2))}"
K6_CPU_REQUEST="${K6_CPU_REQUEST:-1500m}"
K6_CPU_LIMIT="${K6_CPU_LIMIT:-2}"
K6_MEMORY_REQUEST="${K6_MEMORY_REQUEST:-512Mi}"
K6_MEMORY_LIMIT="${K6_MEMORY_LIMIT:-1Gi}"
KEEP_RESOURCES="${KEEP_RESOURCES:-false}"
RETRY_ENABLED="${RETRY_ENABLED:-false}"
RETRY_WINDOW_MS="${RETRY_WINDOW_MS:-45000}"

for command in kubectl jq awk tee date; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령을 찾을 수 없습니다: $command" >&2
    exit 1
  }
done

[[ "$RPS" =~ ^[1-9][0-9]*$ ]] || {
  echo "RPS는 양의 정수여야 합니다: $RPS" >&2
  exit 1
}

[[ "$DURATION_SECONDS" =~ ^[1-9][0-9]*$ ]] || {
  echo "테스트 시간은 양의 정수여야 합니다: $DURATION_SECONDS" >&2
  exit 1
}

[[ "$RUN_ID" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || {
  echo "RUN_ID는 소문자, 숫자, 하이픈만 사용할 수 있습니다: $RUN_ID" >&2
  exit 1
}

[[ "$START_AT_EPOCH" =~ ^[0-9]+$ ]] || {
  echo "START_AT_EPOCH는 0 이상의 정수여야 합니다: $START_AT_EPOCH" >&2
  exit 1
}

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

SCRIPT_FILE="$APP_ROOT/load-test/event-entry.js"
RESULT_DIR="$APP_ROOT/load-test/results"

[[ -f "$SCRIPT_FILE" ]] || {
  echo "k6 스크립트가 없습니다: $SCRIPT_FILE" >&2
  exit 1
}

mkdir -p "$RESULT_DIR"

timestamp="$(date -u +%Y%m%d%H%M%S)"
test_name="eks-${RPS}rps-${DURATION_SECONDS}s-${RUN_ID}-${timestamp}"
job_name="k6-${RPS}rps-${DURATION_SECONDS}s-${RUN_ID}-${timestamp}"
config_map_name="${job_name}-script"
log_file="$RESULT_DIR/${test_name}.log"
summary_file="$RESULT_DIR/${test_name}.json"
active_deadline=$((DURATION_SECONDS + 600))

kubectl get service event-api \
  --namespace "$NAMESPACE" >/dev/null

kubectl create configmap "$config_map_name" \
  --namespace "$NAMESPACE" \
  --from-file=event-entry.js="$SCRIPT_FILE" \
  --dry-run=client \
  --output yaml |
  kubectl apply --filename -

kubectl apply --filename - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $job_name
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/name: k6
    app.kubernetes.io/part-of: event-load-test
spec:
  backoffLimit: 0
  activeDeadlineSeconds: $active_deadline
  template:
    metadata:
      labels:
        app.kubernetes.io/name: k6
        app.kubernetes.io/part-of: event-load-test
    spec:
      restartPolicy: Never
      nodeSelector:
        karpenter.sh/nodepool: $NODEPOOL
      containers:
        - name: k6
          image: $K6_IMAGE
          command:
            - /bin/sh
            - -c
          args:
            - |
              set +e
              if [ "$START_AT_EPOCH" -gt 0 ]; then
                now=\$(date +%s)
                if [ "\$now" -lt "$START_AT_EPOCH" ]; then
                  sleep \$((START_AT_EPOCH - now))
                fi
              fi

              k6 run --summary-export=/tmp/summary.json /scripts/event-entry.js
              status=\$?
              echo __K6_SUMMARY_JSON_BEGIN__
              cat /tmp/summary.json
              printf '\n__K6_SUMMARY_JSON_END__\n'
              exit \$status
          env:
            - name: BASE_URL
              value: http://event-api.$NAMESPACE.svc.cluster.local
            - name: RUN_ID
              value: "$RUN_ID"
            - name: START_AT_EPOCH
              value: "$START_AT_EPOCH"
            - name: EVENT_ID
              value: event-001
            - name: RPS
              value: "$RPS"
            - name: DURATION
              value: "${DURATION_SECONDS}s"
            - name: PRE_ALLOCATED_VUS
              value: "$PRE_ALLOCATED_VUS"
            - name: MAX_VUS
              value: "$MAX_VUS"
            - name: RETRY_ENABLED
              value: "$RETRY_ENABLED"
            - name: RETRY_WINDOW_MS
              value: "$RETRY_WINDOW_MS"
          resources:
            requests:
              cpu: $K6_CPU_REQUEST
              memory: $K6_MEMORY_REQUEST
            limits:
              cpu: "$K6_CPU_LIMIT"
              memory: $K6_MEMORY_LIMIT
          volumeMounts:
            - name: script
              mountPath: /scripts
              readOnly: true
      volumes:
        - name: script
          configMap:
            name: $config_map_name
YAML

echo
echo "Job: $job_name"
echo "목표: ${RPS} RPS × ${DURATION_SECONDS}초"
echo "대상: http://event-api.$NAMESPACE.svc.cluster.local"
echo "k6 Pod와 Karpenter 노드 생성을 기다립니다."

job_succeeded=0
job_failed=0
pod_name=""
pod_phase="Pending"
wait_deadline=$((SECONDS + active_deadline + 120))
next_status_at=0

while (( SECONDS < wait_deadline )); do
  job_succeeded="$(
    kubectl get job "$job_name" \
      --namespace "$NAMESPACE" \
      --output jsonpath='{.status.succeeded}' 2>/dev/null || true
  )"
  job_failed="$(
    kubectl get job "$job_name" \
      --namespace "$NAMESPACE" \
      --output jsonpath='{.status.failed}' 2>/dev/null || true
  )"

  job_succeeded="${job_succeeded:-0}"
  job_failed="${job_failed:-0}"

  pod_name="$(
    kubectl get pods \
      --namespace "$NAMESPACE" \
      --selector job-name="$job_name" \
      --output jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
  )"

  if [[ -n "$pod_name" ]]; then
    pod_phase="$(
      kubectl get pod "$pod_name" \
        --namespace "$NAMESPACE" \
        --output jsonpath='{.status.phase}' 2>/dev/null || echo Unknown
    )"
  fi

  if (( SECONDS >= next_status_at )); then
    printf 'k6 Job 대기: Pod=%s Phase=%s Succeeded=%s Failed=%s\n' \
      "${pod_name:-생성중}" \
      "$pod_phase" \
      "$job_succeeded" \
      "$job_failed"
    next_status_at=$((SECONDS + 10))
  fi

  if (( job_succeeded > 0 || job_failed > 0 )); then
    break
  fi

  sleep 2
done

: > "$log_file"

if [[ -z "$pod_name" ]]; then
  echo "k6 Pod가 생성되지 않았습니다." >&2
  logs_exit=1
else
  set +e
  kubectl logs "$pod_name" \
    --namespace "$NAMESPACE" |
    tee "$log_file"
  logs_exit=${PIPESTATUS[0]}
  set -e
fi

awk '
  /^__K6_SUMMARY_JSON_BEGIN__$/ { capture = 1; next }
  /__K6_SUMMARY_JSON_END__/ {
    sub(/__K6_SUMMARY_JSON_END__.*/, "")
    if (capture && length($0) > 0) print
    capture = 0
    next
  }
  capture { print }
' "$log_file" > "$summary_file"

if [[ ! -s "$summary_file" ]] \
  || ! jq empty "$summary_file" >/dev/null 2>&1; then
  echo "Summary JSON 추출에 실패했습니다: $summary_file" >&2
fi

echo
kubectl get job "$job_name" \
  --namespace "$NAMESPACE" \
  --output wide

kubectl get pod \
  --namespace "$NAMESPACE" \
  --selector job-name="$job_name" \
  --output wide

echo "로그: $log_file"
echo "JSON: $summary_file"

if [[ "$KEEP_RESOURCES" == "true" ]]; then
  echo "KEEP_RESOURCES=true이므로 Job과 ConfigMap을 유지합니다."
else
  kubectl delete job "$job_name" \
    --namespace "$NAMESPACE" \
    --ignore-not-found
  kubectl delete configmap "$config_map_name" \
    --namespace "$NAMESPACE" \
    --ignore-not-found
fi

if (( logs_exit != 0 || job_failed > 0 || job_succeeded == 0 )); then
  exit 1
fi
