#!/usr/bin/env bash

set -euo pipefail

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
NAMESPACE="${NAMESPACE:-event}"
RELEASE_NAME="${RELEASE_NAME:-event-stack}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHART_DIR="$PROJECT_ROOT/charts/event-stack"
BASE_VALUES_FILE="$PROJECT_ROOT/environments/dev/event-stack/values.yaml"
KEDA_VALUES_FILE="$PROJECT_ROOT/environments/dev/event-stack/keda-values.yaml"
EVENT_DATA_DIR="$PROJECT_ROOT/environments/dev/event-data"
GENERATED_VALUES_FILE="${VALUES_FILE:-/tmp/desyp-event-stack-runtime-values.yaml}"
EVENT_ID="${EVENT_ID:-event-001}"
EVENT_START_AT="${EVENT_START_AT:-}"
EVENT_END_AT="${EVENT_END_AT:-}"
EVENT_WINNING_NUMBERS="${EVENT_WINNING_NUMBERS:-}"
EVENT_ALLOWED_ORIGINS="${EVENT_ALLOWED_ORIGINS:-https://www.desyp.site,https://desyp.site}"
EVENT_API_IMAGE_TAG="${EVENT_API_IMAGE_TAG:-}"
WORKER_IMAGE_TAG="${WORKER_IMAGE_TAG:-}"

validate_winning_numbers() {
  local raw="$1"
  local number
  local has_one=false
  local -a numbers
  declare -A seen=()

  IFS=',' read -r -a numbers <<< "$raw"
  (( ${#numbers[@]} == 18 )) || return 1

  for number in "${numbers[@]}"; do
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ -z "${seen[$number]:-}" ]] || return 1
    seen["$number"]=1
    [[ "$number" == "1" ]] && has_one=true
  done

  [[ "$has_one" == true ]]
}

if [[ -z "${VALUES_FILE:-}" ]]; then
  for variable in EVENT_START_AT EVENT_END_AT EVENT_WINNING_NUMBERS EVENT_ALLOWED_ORIGINS EVENT_API_IMAGE_TAG WORKER_IMAGE_TAG; do
    if [[ -z "${!variable}" ]]; then
      echo "필수 환경 변수가 없습니다: $variable" >&2
      exit 1
    fi
  done

  if ! validate_winning_numbers "$EVENT_WINNING_NUMBERS"; then
    echo "EVENT_WINNING_NUMBERS는 1을 포함한 서로 다른 양의 정수 18개여야 합니다." >&2
    exit 1
  fi

  for image_tag in "$EVENT_API_IMAGE_TAG" "$WORKER_IMAGE_TAG"; do
    if [[ ! "$image_tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "사용할 수 없는 이미지 태그입니다: $image_tag" >&2
      exit 1
    fi
  done

  memorydb_host="$(terraform -chdir="$EVENT_DATA_DIR" output -raw memorydb_endpoint)"
  memorydb_port="$(terraform -chdir="$EVENT_DATA_DIR" output -raw memorydb_port)"
  memorydb_secret_arn="$(terraform -chdir="$EVENT_DATA_DIR" output -raw memorydb_secret_arn)"
  sqs_queue_url="$(terraform -chdir="$EVENT_DATA_DIR" output -raw sqs_queue_url)"
  dynamodb_table_name="$(terraform -chdir="$EVENT_DATA_DIR" output -raw dynamodb_table_name)"
  event_id_yaml="$(jq -Rn --arg value "$EVENT_ID" '$value')"
  event_start_at_yaml="$(jq -Rn --arg value "$EVENT_START_AT" '$value')"
  event_end_at_yaml="$(jq -Rn --arg value "$EVENT_END_AT" '$value')"
  event_winning_numbers_yaml="$(jq -Rn --arg value "$EVENT_WINNING_NUMBERS" '$value')"
  event_allowed_origins_yaml="$(jq -Rn --arg value "$EVENT_ALLOWED_ORIGINS" '$value')"

  cat > "$GENERATED_VALUES_FILE" <<YAML
memorydb:
  host: $memorydb_host
  port: $memorydb_port
  secretArn: $memorydb_secret_arn

sqs:
  queueUrl: $sqs_queue_url

dynamodb:
  tableName: $dynamodb_table_name

eventApi:
  config:
    eventId: $event_id_yaml
    startAt: $event_start_at_yaml
    endAt: $event_end_at_yaml
    winningNumbers: $event_winning_numbers_yaml
    allowedOrigins: $event_allowed_origins_yaml
  image:
    tag: $EVENT_API_IMAGE_TAG

relay:
  image:
    tag: $WORKER_IMAGE_TAG

writer:
  image:
    tag: $WORKER_IMAGE_TAG
YAML
fi

current_context="$(kubectl config current-context)"

if [[ "$current_context" != "$EXPECTED_CONTEXT" ]]; then
  echo "현재 context가 $current_context 입니다. $EXPECTED_CONTEXT 에서만 실행할 수 있습니다." >&2
  exit 1
fi

required_files=(
  "$PROJECT_ROOT/scripts/bootstrap-event-addons.sh"
  "$PROJECT_ROOT/scripts/bootstrap-karpenter.sh"
  "$PROJECT_ROOT/scripts/apply-karpenter-nodepool.sh"
  "$PROJECT_ROOT/scripts/bootstrap-keda.sh"
  "$CHART_DIR/Chart.yaml"
  "$BASE_VALUES_FILE"
  "$GENERATED_VALUES_FILE"
  "$KEDA_VALUES_FILE"
)

for file in "${required_files[@]}"; do
  if [[ ! -e "$file" ]]; then
    echo "필수 파일이 없습니다: $file" >&2
    exit 1
  fi
done

echo "[1/5] Event Add-ons 설치"
bash "$PROJECT_ROOT/scripts/bootstrap-event-addons.sh"

echo "[2/5] Karpenter Controller 설치"
bash "$PROJECT_ROOT/scripts/bootstrap-karpenter.sh"

echo "[3/5] Karpenter NodePool 적용"
bash "$PROJECT_ROOT/scripts/apply-karpenter-nodepool.sh"

echo "[4/5] KEDA 설치"
bash "$PROJECT_ROOT/scripts/bootstrap-keda.sh"

echo "[5/5] Event Stack 배포"
helm upgrade --install \
  "$RELEASE_NAME" \
  "$CHART_DIR" \
  --namespace "$NAMESPACE" \
  --create-namespace \
  --values "$BASE_VALUES_FILE" \
  --values "$GENERATED_VALUES_FILE" \
  --values "$KEDA_VALUES_FILE" \
  --atomic \
  --wait \
  --timeout 15m

for deployment in event-api relay writer; do
  kubectl rollout status \
    deployment/"$deployment" \
    --namespace "$NAMESPACE" \
    --timeout 5m
done

echo
helm status "$RELEASE_NAME" \
  --namespace "$NAMESPACE"

kubectl get deployment,pod,service \
  --namespace "$NAMESPACE" \
  --output wide

kubectl get ec2nodeclass/event \
  --output wide
kubectl get nodepool/event-on-demand \
  --output wide

echo "Event Platform 설치 완료"
