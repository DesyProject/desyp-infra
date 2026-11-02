#!/usr/bin/env bash

set -uo pipefail

TOTAL_RPS="${1:-3000}"
DURATION_SECONDS="${2:-60}"
WORKERS="${WORKERS:-3}"
START_DELAY_SECONDS="${START_DELAY_SECONDS:-120}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_ROOT="${APP_ROOT:-$HOME/event-project}"
RESULT_DIR="$APP_ROOT/load-test/results"
SINGLE_RUNNER="$PROJECT_ROOT/scripts/run-in-cluster-load-test.sh"

for value_name in TOTAL_RPS DURATION_SECONDS WORKERS START_DELAY_SECONDS; do
  value="${!value_name}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || {
    echo "$value_name 값이 양의 정수가 아닙니다: $value" >&2
    exit 1
  }
done

(( TOTAL_RPS % WORKERS == 0 )) || {
  echo "TOTAL_RPS는 WORKERS로 나누어 떨어져야 합니다." >&2
  exit 1
}

[[ -x "$SINGLE_RUNNER" ]] || {
  echo "실행 가능한 단일 Worker 스크립트가 없습니다: $SINGLE_RUNNER" >&2
  exit 1
}

mkdir -p "$RESULT_DIR"

PER_WORKER_RPS=$((TOTAL_RPS / WORKERS))
WORKER_PRE_ALLOCATED_VUS="${WORKER_PRE_ALLOCATED_VUS:-$PER_WORKER_RPS}"
WORKER_MAX_VUS="${WORKER_MAX_VUS:-$((PER_WORKER_RPS * 2))}"
timestamp="$(date -u +%Y%m%d%H%M%S)"
start_at=$(( $(date +%s) + START_DELAY_SECONDS ))
aggregate_file="$RESULT_DIR/eks-${TOTAL_RPS}rps-${DURATION_SECONDS}s-distributed-${timestamp}.json"

declare -a pids=()
declare -a run_ids=()
declare -a runner_logs=()
declare -a summary_files=()

echo "분산 부하테스트를 준비합니다."
echo "Worker: $WORKERS"
echo "Worker당 RPS: $PER_WORKER_RPS"
echo "총 RPS: $TOTAL_RPS"
echo "동시 시작 시각(epoch): $start_at"

for index in $(seq 1 "$WORKERS"); do
  run_id="w${index}-${timestamp}"
  runner_log="$RESULT_DIR/distributed-${TOTAL_RPS}rps-${DURATION_SECONDS}s-${run_id}.runner.log"

  run_ids+=("$run_id")
  runner_logs+=("$runner_log")

  RUN_ID="$run_id" \
  START_AT_EPOCH="$start_at" \
  PRE_ALLOCATED_VUS="$WORKER_PRE_ALLOCATED_VUS" \
  MAX_VUS="$WORKER_MAX_VUS" \
  K6_CPU_REQUEST="${K6_CPU_REQUEST:-1500m}" \
  K6_CPU_LIMIT="${K6_CPU_LIMIT:-2}" \
  K6_MEMORY_REQUEST="${K6_MEMORY_REQUEST:-1Gi}" \
  K6_MEMORY_LIMIT="${K6_MEMORY_LIMIT:-2Gi}" \
  "$SINGLE_RUNNER" "$PER_WORKER_RPS" "$DURATION_SECONDS" \
    > "$runner_log" 2>&1 &

  pids+=("$!")
  echo "Worker $index 시작: PID=$! RUN_ID=$run_id"
done

overall_status=0

for index in "${!pids[@]}"; do
  if wait "${pids[$index]}"; then
    status=0
  else
    status=$?
    overall_status=1
  fi

  echo "Worker $((index + 1)) 종료: status=$status log=${runner_logs[$index]}"
done

for run_id in "${run_ids[@]}"; do
  summary_file="$(
    ls -1t \
      "$RESULT_DIR"/eks-"${PER_WORKER_RPS}"rps-"${DURATION_SECONDS}"s-"${run_id}"-*.json \
      2>/dev/null |
    head -n 1
  )"

  if [[ -z "$summary_file" ]] || ! jq empty "$summary_file" >/dev/null 2>&1; then
    echo "Worker Summary JSON을 찾지 못했습니다: $run_id" >&2
    overall_status=1
    continue
  fi

  summary_files+=("$summary_file")
done

if (( ${#summary_files[@]} != WORKERS )); then
  echo "모든 Worker 결과를 수집하지 못했습니다." >&2
  exit 1
fi

jq -s '
  def metric($document; $name; $field):
    $document.metrics[$name].values[$field]
    // $document.metrics[$name][$field]
    // 0;

  . as $documents
  | ($documents | map(metric(.; "http_reqs"; "count")) | add) as $requests
  | ($documents | map(metric(.; "http_reqs"; "rate")) | add) as $request_rate
  | ($documents | map(metric(.; "dropped_iterations"; "count")) | add) as $dropped
  | ($documents | map(metric(.; "entry_created"; "passes")) | add) as $created_passes
  | ($documents | map(metric(.; "entry_created"; "fails")) | add) as $created_fails
  | ($documents | map(metric(.; "http_req_failed"; "passes")) | add) as $http_failures
  | ($documents | map({
      count: metric(.; "http_reqs"; "count"),
      average: metric(.; "http_req_duration"; "avg")
    })) as $averages
  | {
      workers: ($documents | length),
      requests: $requests,
      request_rate: $request_rate,
      http_failures: $http_failures,
      failure_rate: (
        if $requests > 0 then $http_failures / $requests else 0 end
      ),
      dropped: $dropped,
      created_passes: $created_passes,
      created_fails: $created_fails,
      weighted_avg_ms: (
        if $requests > 0
        then ($averages | map(.count * .average) | add) / $requests
        else 0
        end
      ),
      worst_worker_p95_ms: (
        $documents
        | map(metric(.; "http_req_duration"; "p(95)"))
        | max
      ),
      worst_worker_p99_ms: (
        $documents
        | map(metric(.; "http_req_duration"; "p(99)"))
        | max
      ),
      max_ms: (
        $documents
        | map(metric(.; "http_req_duration"; "max"))
        | max
      )
    }
' "${summary_files[@]}" > "$aggregate_file"

echo
echo "분산 부하테스트 집계 결과"
jq . "$aggregate_file"
echo "집계 JSON: $aggregate_file"
echo "p95/p99는 전체 합산 백분위가 아니라 Worker 중 가장 높은 값입니다."

exit "$overall_status"
