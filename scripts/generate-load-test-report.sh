#!/usr/bin/env bash

set -euo pipefail

APP_ROOT="${APP_ROOT:-$HOME/event-project}"
RESULT_DIR="${RESULT_DIR:-$APP_ROOT/load-test/results}"
OUTPUT_FILE="${1:-$RESULT_DIR/event-load-test-report.md}"

command -v jq >/dev/null 2>&1 || {
  echo "필수 명령을 찾을 수 없습니다: jq" >&2
  exit 1
}

mapfile -t result_files < <(
  find "$RESULT_DIR" \
    -maxdepth 1 \
    -type f \
    -name 'alb-*rps-*s-distributed-*.json' \
    -print |
  sort
)

(( ${#result_files[@]} > 0 )) || {
  echo "집계 결과 JSON이 없습니다: $RESULT_DIR" >&2
  exit 1
}

mkdir -p "$(dirname "$OUTPUT_FILE")"

{
  echo "# Event Platform ALB 부하테스트 결과"
  echo
  echo "| 목표 RPS | 시간 | Worker | 실제 RPS | 요청 | 실패율 | Dropped | 평균 | p95 | p99 | 최대 | 판정 |"
  echo "|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|:---:|"

  for result_file in "${result_files[@]}"; do
    file_name="$(basename "$result_file")"

    if [[ ! "$file_name" =~ ^alb-([0-9]+)rps-([0-9]+)s-distributed- ]]; then
      continue
    fi

    target_rps="${BASH_REMATCH[1]}"
    duration_seconds="${BASH_REMATCH[2]}"

    jq -r \
      --arg target_rps "$target_rps" \
      --arg duration_seconds "$duration_seconds" \
      '[
        $target_rps,
        ($duration_seconds + "s"),
        (.workers | tostring),
        (.request_rate | tostring),
        (.requests | tostring),
        ((.failure_rate * 100) | tostring),
        (.dropped | tostring),
        (.weighted_avg_ms | tostring),
        (.worst_worker_p95_ms | tostring),
        (.worst_worker_p99_ms | tostring),
        (.max_ms | tostring),
        (
          if .failure_rate < 0.01
             and .dropped == 0
             and .created_fails == 0
             and .worst_worker_p95_ms < 500
             and .worst_worker_p99_ms < 1000
          then "PASS"
          else "FAIL"
          end
        )
      ] | @tsv' \
      "$result_file" |
    awk -F '\t' '{
      printf "| %s | %s | %s | %.2f | %s | %.2f%% | %s | %.2fms | %.2fms | %.2fms | %.2fms | %s |\n", \
        $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12
    }'
  done

  echo
  echo "판정 기준: HTTP 실패율 < 1%, Dropped = 0, 생성 실패 = 0, p95 < 500ms, p99 < 1,000ms."
  echo
  echo "p95와 p99는 전체 합산 백분위가 아니라 Worker별 값 중 가장 높은 값입니다."
} > "$OUTPUT_FILE"

echo "결과 보고서: $OUTPUT_FILE"
