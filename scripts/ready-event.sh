#!/usr/bin/env bash

set -Eeuo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EVENT_CONFIG_FILE="${EVENT_CONFIG_FILE:-$PROJECT_ROOT/environments/dev/event.env}"

die() {
  echo "$1" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "필수 명령이 없습니다: $1"
}

[[ -f "$EVENT_CONFIG_FILE" ]] || \
  die "설정 파일이 없습니다. cp environments/dev/event.env.example environments/dev/event.env 후 값을 수정하세요."

set -a
source "$EVENT_CONFIG_FILE"
set +a

AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-132568187261}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
CLUSTER_NAME="${CLUSTER_NAME:-desyp-dev-eks}"
EVENT_API_URL="${EVENT_API_URL:-https://event-api.desyp.site}"
EVENT_MODE="${EVENT_MODE:-}"
AUTO_APPROVE="${AUTO_APPROVE:-false}"

for command in aws terraform helm kubectl curl jq date awk tr tail mktemp; do
  require_command "$command"
done

for variable in \
  EVENT_MODE \
  EVENT_ID \
  EVENT_START_AT \
  EVENT_END_AT \
  EVENT_ALLOWED_ORIGINS \
  EVENT_WINNING_NUMBERS \
  EVENT_API_IMAGE_TAG \
  WORKER_IMAGE_TAG
do
  [[ -n "${!variable:-}" ]] || die "필수 설정값이 비어 있습니다: $variable"
done

case "$EVENT_MODE" in
  rehearsal|live)
    ;;
  *)
    die "EVENT_MODE는 rehearsal 또는 live여야 합니다."
    ;;
esac

if ! start_epoch="$(date --date="$EVENT_START_AT" +%s 2>/dev/null)"; then
  die "EVENT_START_AT 형식이 잘못됐습니다: $EVENT_START_AT"
fi

if ! end_epoch="$(date --date="$EVENT_END_AT" +%s 2>/dev/null)"; then
  die "EVENT_END_AT 형식이 잘못됐습니다: $EVENT_END_AT"
fi

(( end_epoch > start_epoch )) || die "EVENT_END_AT은 EVENT_START_AT보다 뒤여야 합니다."

if [[ "$EVENT_MODE" == "live" && "$EVENT_ALLOWED_ORIGINS" == *"localhost"* ]]; then
  die "live 모드에서는 localhost Origin을 허용할 수 없습니다."
fi

if [[ "$EVENT_MODE" == "live" && "$EVENT_ALLOWED_ORIGINS" == *"127.0.0.1"* ]]; then
  die "live 모드에서는 127.0.0.1 Origin을 허용할 수 없습니다."
fi

if [[ "$EVENT_MODE" == "live" && "$AUTO_APPROVE" != "true" ]]; then
  read -r -p "실제 이벤트 $EVENT_ID 배포를 승인하려면 event ID를 입력하세요: " confirmation
  [[ "$confirmation" == "$EVENT_ID" ]] || die "실제 이벤트 배포를 중단했습니다."
fi

actual_account_id="$(
  aws sts get-caller-identity \
    --profile "$AWS_PROFILE" \
    --query Account \
    --output text
)"

[[ "$actual_account_id" == "$EXPECTED_ACCOUNT_ID" ]] || \
  die "AWS 계정이 다릅니다: $actual_account_id"

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

aws eks update-kubeconfig \
  --profile "$AWS_PROFILE" \
  --region "$AWS_REGION" \
  --name "$CLUSTER_NAME" \
  --alias "$EXPECTED_CONTEXT"

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "Kubernetes context가 $EXPECTED_CONTEXT가 아닙니다."

kubectl get namespace event >/dev/null 2>&1 || \
  die "Event 인프라가 없습니다. 먼저 scripts/bootstrap-all.sh를 실행하세요."

echo "Event 설정을 배포합니다."
echo "mode=$EVENT_MODE"
echo "eventId=$EVENT_ID"
echo "startAt=$EVENT_START_AT"
echo "endAt=$EVENT_END_AT"
echo "allowedOrigins=$EVENT_ALLOWED_ORIGINS"
echo "eventApiImage=$EVENT_API_IMAGE_TAG"
echo "workerImage=$WORKER_IMAGE_TAG"

bash "$PROJECT_ROOT/scripts/bootstrap-event-platform.sh"
bash "$PROJECT_ROOT/scripts/prepare-event-platform.sh"

status_json="$(
  curl \
    --fail \
    --silent \
    --show-error \
    --max-time 15 \
    "$EVENT_API_URL/api/event/status"
)"

jq . <<< "$status_json"

jq -e \
  --arg start "$EVENT_START_AT" \
  --arg end "$EVENT_END_AT" \
  '.startAt == $start and .endAt == $end' \
  <<< "$status_json" >/dev/null || \
  die "외부 status의 이벤트 시간이 배포 설정과 다릅니다."

header_file="$(mktemp)"

cleanup() {
  rm -f "$header_file"
}

trap cleanup EXIT

IFS=',' read -r -a allowed_origins <<< "$EVENT_ALLOWED_ORIGINS"

for origin in "${allowed_origins[@]}"; do
  origin="${origin#"${origin%%[![:space:]]*}"}"
  origin="${origin%"${origin##*[![:space:]]}"}"

  http_status="$(
    curl \
      --silent \
      --show-error \
      --output /dev/null \
      --dump-header "$header_file" \
      --write-out '%{http_code}' \
      --max-time 15 \
      --request OPTIONS \
      --header "Origin: $origin" \
      --header 'Access-Control-Request-Method: POST' \
      --header 'Access-Control-Request-Headers: content-type' \
      "$EVENT_API_URL/api/event/entries"
  )"

  (( http_status >= 200 && http_status < 300 )) || \
    die "CORS preflight 실패: origin=$origin HTTP=$http_status"

  allowed_origin="$(
    awk 'BEGIN { IGNORECASE=1 } /^access-control-allow-origin:/ { print $2 }' "$header_file" |
      tr -d '\r' |
      tail -n 1
  )"

  [[ "$allowed_origin" == "$origin" ]] || \
    die "CORS Origin 불일치: request=$origin response=$allowed_origin"

  echo "CORS 확인 완료: $origin"
done

kubectl get deployment event-api relay writer \
  --namespace event \
  --output wide

echo "쓰기 요청 없이 $EVENT_MODE 이벤트 준비와 외부 검증을 완료했습니다."
