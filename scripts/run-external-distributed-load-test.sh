#!/usr/bin/env bash

set -euo pipefail

TOTAL_RPS="${1:-3000}"
DURATION_SECONDS="${2:-60}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_ROOT="${APP_ROOT:-$HOME/event-project}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
TERRAFORM_DIR="$PROJECT_ROOT/environments/dev/external-load-test"
SCRIPT_FILE="$APP_ROOT/load-test/event-entry.js"
RESULT_DIR="$APP_ROOT/load-test/results"
START_DELAY_SECONDS="${START_DELAY_SECONDS:-60}"
PRE_ALLOCATED_VUS="${PRE_ALLOCATED_VUS:-4000}"
MAX_VUS="${MAX_VUS:-4000}"
EVENT_ID="${EVENT_ID:-event-001}"

for command in aws terraform kubectl jq base64 date; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령을 찾을 수 없습니다: $command" >&2
    exit 1
  }
done

[[ "$TOTAL_RPS" =~ ^[1-9][0-9]*$ ]] || exit 1
[[ "$DURATION_SECONDS" =~ ^[1-9][0-9]*$ ]] || exit 1
[[ -f "$SCRIPT_FILE" ]] || {
  echo "k6 스크립트가 없습니다: $SCRIPT_FILE" >&2
  exit 1
}

instance_ids_json="$(terraform -chdir="$TERRAFORM_DIR" output -json instance_ids)"
workers="$(jq 'length' <<< "$instance_ids_json")"

(( workers > 0 )) || {
  echo "외부 k6 인스턴스가 없습니다." >&2
  exit 1
}

(( TOTAL_RPS >= workers )) || {
  echo "TOTAL_RPS는 Worker 수 $workers 이상이어야 합니다." >&2
  exit 1
}

mapfile -t instance_ids < <(jq -r '.[]' <<< "$instance_ids_json")

base_worker_rps=$((TOTAL_RPS / workers))
remainder_rps=$((TOTAL_RPS % workers))
worker_rps_values=()
rps_case='case "$instance_id" in'

for index in "${!instance_ids[@]}"; do
  assigned_rps="$base_worker_rps"

  if (( index < remainder_rps )); then
    assigned_rps=$((assigned_rps + 1))
  fi

  worker_rps_values+=("$assigned_rps")
  rps_case+=" ${instance_ids[$index]}) worker_rps=$assigned_rps ;;"
done

rps_case+=' *) echo "알 수 없는 Worker: $instance_id" >&2; exit 1 ;; esac'

alb_address="$(
  kubectl get ingress event-api-public \
    --namespace event \
    --output jsonpath='{.status.loadBalancer.ingress[0].hostname}'
)"

[[ -n "$alb_address" ]] || {
  echo "ALB 주소가 없습니다." >&2
  exit 1
}

mkdir -p "$RESULT_DIR"

start_at=$(( $(date +%s) + START_DELAY_SECONDS ))
timestamp="$(date -u +%Y%m%d%H%M%S)"
script_base64="$(base64 -w 0 "$SCRIPT_FILE")"
aggregate_file="$RESULT_DIR/alb-${TOTAL_RPS}rps-${DURATION_SECONDS}s-distributed-${timestamp}.json"
parameter_file="$(mktemp)"

cleanup() {
  rm -f "$parameter_file"
}
trap cleanup EXIT

jq -n \
  --arg script "$script_base64" \
  --arg base_url "http://$alb_address" \
  --arg event_id "$EVENT_ID" \
  --arg rps_case "$rps_case" \
  --arg duration "${DURATION_SECONDS}s" \
  --arg start_at "$start_at" \
  --arg pre_vus "$PRE_ALLOCATED_VUS" \
  --arg max_vus "$MAX_VUS" \
  '{
    commands: [
      "set -uo pipefail",
      "install -d -m 0777 /opt/desyp-load-test/results",
      "rm -f /opt/desyp-load-test/results/summary.json",
      ("printf %s " + ($script | @sh) + " | base64 -d > /opt/desyp-load-test/event-entry.js"),
      ("now=$(date +%s); if [ $now -lt " + $start_at + " ]; then sleep $((" + $start_at + " - now)); fi"),
      "token=$(curl -fsS -X PUT -H X-aws-ec2-metadata-token-ttl-seconds:60 http://169.254.169.254/latest/api/token)",
      "instance_id=$(curl -fsS -H X-aws-ec2-metadata-token:$token http://169.254.169.254/latest/meta-data/instance-id)",
      $rps_case,
      ("run_id=$(hostname | tr A-Z_ a-z-); docker run --rm --network host -v /opt/desyp-load-test:/work -e BASE_URL=" + ($base_url | @sh) + " -e EVENT_ID=" + ($event_id | @sh) + " -e RUN_ID=$run_id -e RPS=$worker_rps -e DURATION=" + $duration + " -e PRE_ALLOCATED_VUS=" + $pre_vus + " -e MAX_VUS=" + $max_vus + " grafana/k6:latest run --quiet --summary-export=/work/results/summary.json /work/event-entry.js; status=$?; echo __K6_SUMMARY_JSON_BEGIN__; cat /opt/desyp-load-test/results/summary.json; echo; echo __K6_SUMMARY_JSON_END__; exit $status")
    ]
  }' > "$parameter_file"

command_id="$(
  aws ssm send-command \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --instance-ids "${instance_ids[@]}" \
    --document-name AWS-RunShellScript \
    --comment "desyp external ${TOTAL_RPS}rps test" \
    --parameters "file://$parameter_file" \
    --timeout-seconds "$((DURATION_SECONDS + START_DELAY_SECONDS + 600))" \
    --query 'Command.CommandId' \
    --output text
)"

echo "Command ID: $command_id"
echo "ALB: http://$alb_address"
echo "Event ID: $EVENT_ID"
echo "Worker: $workers"

for index in "${!instance_ids[@]}"; do
  echo "  ${instance_ids[$index]}: ${worker_rps_values[$index]} RPS"
done

echo "총 RPS: $TOTAL_RPS"
echo "동시 시작 시각: $start_at"

deadline=$((SECONDS + DURATION_SECONDS + START_DELAY_SECONDS + 900))

while (( SECONDS < deadline )); do
  invocations="$(
    aws ssm list-command-invocations \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --command-id "$command_id" \
      --output json
  )"

  pending="$(
    jq '[.CommandInvocations[] | select(.Status == "Pending" or .Status == "InProgress" or .Status == "Delayed")] | length' \
      <<< "$invocations"
  )"

  jq -r '.CommandInvocations[] | "\(.InstanceId)\t\(.Status)"' <<< "$invocations"
  (( pending == 0 )) && break
  sleep 10
done

summary_files=()
overall_status=0

for instance_id in "${instance_ids[@]}"; do
  output_file="$RESULT_DIR/alb-${TOTAL_RPS}rps-${DURATION_SECONDS}s-${instance_id}-${timestamp}.log"
  summary_file="$RESULT_DIR/alb-${TOTAL_RPS}rps-${DURATION_SECONDS}s-${instance_id}-${timestamp}.json"

  invocation="$(
    aws ssm get-command-invocation \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --command-id "$command_id" \
      --instance-id "$instance_id" \
      --output json
  )"

  invocation_status="$(jq -r '.Status' <<< "$invocation")"
  [[ "$invocation_status" == "Success" ]] || overall_status=1

  jq -r '.StandardOutputContent' <<< "$invocation" > "$output_file"
  jq -r '.StandardErrorContent' <<< "$invocation" >> "$output_file"

  awk '
    /^__K6_SUMMARY_JSON_BEGIN__$/ { capture = 1; next }
    /^__K6_SUMMARY_JSON_END__$/ { capture = 0; next }
    capture { print }
  ' "$output_file" > "$summary_file"

  if [[ ! -s "$summary_file" ]] || ! jq empty "$summary_file" >/dev/null 2>&1; then
    echo "$instance_id 결과 추출 실패: $output_file" >&2
    tail -n 50 "$output_file" >&2
    overall_status=1
    continue
  fi

  summary_files+=("$summary_file")
done

(( ${#summary_files[@]} == workers )) || exit 1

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
      failure_rate: (if $requests > 0 then $http_failures / $requests else 0 end),
      dropped: $dropped,
      created_passes: $created_passes,
      created_fails: $created_fails,
      weighted_avg_ms: (if $requests > 0 then ($averages | map(.count * .average) | add) / $requests else 0 end),
      worst_worker_p95_ms: ($documents | map(metric(.; "http_req_duration"; "p(95)")) | max),
      worst_worker_p99_ms: ($documents | map(metric(.; "http_req_duration"; "p(99)")) | max),
      max_ms: ($documents | map(metric(.; "http_req_duration"; "max")) | max)
    }
' "${summary_files[@]}" > "$aggregate_file"

jq . "$aggregate_file"
echo "집계 JSON: $aggregate_file"

exit "$overall_status"
