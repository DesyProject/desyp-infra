#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_ROOT/scripts/lib/bootstrap-common.sh"

EVENT_CONFIG_FILE="${EVENT_CONFIG_FILE:-$PROJECT_ROOT/environments/dev/event.env}"

if [[ -f "$EVENT_CONFIG_FILE" ]]; then
  set -a
  source "$EVENT_CONFIG_FILE"
  set +a
fi

WORKER_ROOT="${WORKER_ROOT:-${APP_ROOT:-$HOME/event-project}}"
EVENT_API_ROOT="${EVENT_API_ROOT:-$HOME/desyp-entry}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-132568187261}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
GENERATED_VALUES="${GENERATED_VALUES:-/tmp/desyp-event-stack-values.yaml}"
EVENT_ID="${EVENT_ID:-event-001}"
EVENT_START_AT="${EVENT_START_AT:-}"
EVENT_END_AT="${EVENT_END_AT:-}"
EVENT_WINNING_NUMBERS="${EVENT_WINNING_NUMBERS:-}"
EVENT_ALLOWED_ORIGINS="${EVENT_ALLOWED_ORIGINS:-https://www.desyp.site,https://desyp.site}"
ENABLE_CUSTOM_DOMAIN="${ENABLE_CUSTOM_DOMAIN:-false}"
CUSTOM_DOMAIN_NAME="${CUSTOM_DOMAIN_NAME:-event-api.desyp.site}"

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

for command in aws docker terraform helm kubectl jq git awk sed; do
  require_command "$command"
done

for file in \
  "$PROJECT_ROOT/scripts/bootstrap-alb-controller.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-metrics-server.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-event-platform.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-dns.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-edge.sh"
do
  [[ -f "$file" ]] || die "필수 파일이 없습니다: $file"
done

[[ -d "$WORKER_ROOT/.git" ]] || die "Relay·Writer Git 저장소가 없습니다: $WORKER_ROOT"
[[ -d "$EVENT_API_ROOT/.git" ]] || die "Event API Git 저장소가 없습니다: $EVENT_API_ROOT"

for variable in EVENT_START_AT EVENT_END_AT EVENT_WINNING_NUMBERS EVENT_ALLOWED_ORIGINS; do
  [[ -n "${!variable}" ]] || die "필수 환경 변수가 없습니다: $variable"
done

validate_winning_numbers "$EVENT_WINNING_NUMBERS" || \
  die "EVENT_WINNING_NUMBERS는 1을 포함한 서로 다른 양의 정수 18개여야 합니다."

[[ "$ENABLE_CUSTOM_DOMAIN" =~ ^(true|false)$ ]] || \
  die "ENABLE_CUSTOM_DOMAIN은 true 또는 false여야 합니다."

if [[ "$ENABLE_CUSTOM_DOMAIN" == "true" ]]; then
  [[ -n "$CUSTOM_DOMAIN_NAME" ]] || die "CUSTOM_DOMAIN_NAME이 필요합니다."
fi

resolve_image_tag() {
  local repository="$1"
  local requested_tag="$2"

  if [[ -n "$requested_tag" ]]; then
    printf '%s\n' "$requested_tag"
    return
  fi

  if [[ -n "$(git -C "$repository" status --porcelain)" ]]; then
    die "Git 저장소에 미커밋 변경이 있습니다: $repository"
  fi

  git -C "$repository" rev-parse --short=12 HEAD
}

shared_image_tag="${IMAGE_TAG:-}"
EVENT_API_IMAGE_TAG="$(resolve_image_tag "$EVENT_API_ROOT" "${EVENT_API_IMAGE_TAG:-$shared_image_tag}")"
WORKER_IMAGE_TAG="$(resolve_image_tag "$WORKER_ROOT" "${WORKER_IMAGE_TAG:-$shared_image_tag}")"

for image_tag in "$EVENT_API_IMAGE_TAG" "$WORKER_IMAGE_TAG"; do
  [[ "$image_tag" =~ ^[A-Za-z0-9._-]+$ ]] || \
    die "사용할 수 없는 이미지 태그입니다: $image_tag"
done

[[ -f "$EVENT_API_ROOT/Dockerfile" ]] || \
  die "Dockerfile이 없습니다: $EVENT_API_ROOT/Dockerfile"

for service in relay writer; do
  [[ -f "$WORKER_ROOT/services/$service/Dockerfile" ]] || \
    die "Dockerfile이 없습니다: $WORKER_ROOT/services/$service/Dockerfile"
done

if ! aws sts get-caller-identity \
  --profile "$AWS_PROFILE" \
  --query Account \
  --output text >/tmp/desyp-bootstrap-account.txt 2>/dev/null; then
  die "AWS 인증이 만료됐습니다. aws sso login --profile $AWS_PROFILE 을 실행하세요."
fi

actual_account_id="$(< /tmp/desyp-bootstrap-account.txt)"
rm -f /tmp/desyp-bootstrap-account.txt

[[ "$actual_account_id" == "$EXPECTED_ACCOUNT_ID" ]] || \
  die "AWS 계정이 다릅니다: $actual_account_id"

docker version >/dev/null

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

if [[ "$ENABLE_CUSTOM_DOMAIN" == "true" ]]; then
  log "Custom domain 인증서 구성"

  CUSTOM_DOMAIN_NAME="$CUSTOM_DOMAIN_NAME" \
  AUTO_APPROVE="${AUTO_APPROVE:-false}" \
  bash "$PROJECT_ROOT/scripts/bootstrap-dns.sh"
fi

terraform_apply_root \
  network \
  "$PROJECT_ROOT/environments/dev/network"

terraform_apply_root \
  storage-test \
  "$PROJECT_ROOT/environments/dev/storage-test"

terraform_apply_root \
  event-data \
  "$PROJECT_ROOT/environments/dev/event-data"

terraform_apply_root \
  ecr \
  "$PROJECT_ROOT/environments/dev/ecr"

log "ECR 이미지 Build·Push"

registry="$EXPECTED_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
docker_config_dir="$(mktemp -d)"

cleanup() {
  rm -rf "$docker_config_dir"
}

trap cleanup EXIT
export DOCKER_CONFIG="$docker_config_dir"

aws ecr get-login-password \
  --profile "$AWS_PROFILE" \
  --region "$AWS_REGION" |
  docker login \
    --username AWS \
    --password-stdin "$registry"

for service in event-api relay writer; do
  repository="desyp-dev-$service"

  if [[ "$service" == "event-api" ]]; then
    image_tag="$EVENT_API_IMAGE_TAG"
    build_context="$EVENT_API_ROOT"
  else
    image_tag="$WORKER_IMAGE_TAG"
    build_context="$WORKER_ROOT/services/$service"
  fi

  image="$registry/$repository:$image_tag"
  describe_output=""

  set +e
  describe_output="$(
    aws ecr describe-images \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --repository-name "$repository" \
      --image-ids "imageTag=$image_tag" \
      --output json 2>&1
  )"
  describe_exit=$?
  set -e

  if (( describe_exit == 0 )); then
    echo "$image 이미 존재하므로 생략합니다."
    continue
  fi

  if [[ "$describe_output" != *"ImageNotFoundException"* ]]; then
    die "$repository 이미지 조회 실패: $describe_output"
  fi

  docker build \
    --platform linux/amd64 \
    --tag "$image" \
    "$build_context"

  docker push "$image"
done

terraform_apply_root \
  cluster \
  "$PROJECT_ROOT/environments/dev/cluster"

terraform_apply_root \
  karpenter \
  "$PROJECT_ROOT/environments/dev/karpenter"

terraform_apply_root \
  keda \
  "$PROJECT_ROOT/environments/dev/keda"

log "EKS kubeconfig 갱신"

aws eks update-kubeconfig \
  --profile "$AWS_PROFILE" \
  --region "$AWS_REGION" \
  --name desyp-dev-eks \
  --alias "$EXPECTED_CONTEXT"

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "Kubernetes context가 올바르지 않습니다."

node_deadline=$((SECONDS + 600))

while (( SECONDS < node_deadline )); do
  if kubectl get nodes --no-headers 2>/dev/null | grep -q .; then
    break
  fi

  sleep 5
done

kubectl get nodes --no-headers 2>/dev/null | grep -q . || \
  die "제한 시간 안에 EKS 노드가 등록되지 않았습니다."

kubectl wait \
  --for=condition=Ready \
  node \
  --all \
  --timeout=10m

log "AWS Load Balancer Controller 설치"

EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
bash "$PROJECT_ROOT/scripts/bootstrap-alb-controller.sh"

log "Metrics Server 설치"

EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
bash "$PROJECT_ROOT/scripts/bootstrap-metrics-server.sh"

log "동적 Helm Values 생성"

EVENT_DATA_DIR="$PROJECT_ROOT/environments/dev/event-data"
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

cat > "$GENERATED_VALUES" <<YAML
aws:
  region: $AWS_REGION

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
    repository: $registry/desyp-dev-event-api
    tag: $EVENT_API_IMAGE_TAG

relay:
  image:
    repository: $registry/desyp-dev-relay
    tag: $WORKER_IMAGE_TAG

writer:
  replicas: 1
  image:
    repository: $registry/desyp-dev-writer
    tag: $WORKER_IMAGE_TAG
YAML

cat "$GENERATED_VALUES"

log "Event Platform 배포"

VALUES_FILE="$GENERATED_VALUES" \
EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
bash "$PROJECT_ROOT/scripts/bootstrap-event-platform.sh"

log "CloudFront 외부 요청 경로 구성"

EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
ENABLE_CUSTOM_DOMAIN="$ENABLE_CUSTOM_DOMAIN" \
CUSTOM_DOMAIN_NAME="$CUSTOM_DOMAIN_NAME" \
AUTO_APPROVE="${AUTO_APPROVE:-false}" \
bash "$PROJECT_ROOT/scripts/bootstrap-edge.sh"

log "모니터링·장애 자동분석 설치"

# 사전 조건: Secrets Manager desyp/dev/incident-bridge (Slack 봇 토큰, Claude 예약 작업 Fire URL·토큰)
terraform_apply_root \
  platform \
  "$PROJECT_ROOT/environments/dev/platform"

kubectl apply --filename "$PROJECT_ROOT/k8s/desyp-test/"
kubectl apply --kustomize "$PROJECT_ROOT/k8s/monitoring/incident-bridge"
kubectl apply --kustomize "$PROJECT_ROOT/k8s/monitoring/event-stack"
kubectl rollout status deployment/incident-bridge \
  --namespace monitoring \
  --timeout=180s

log "이벤트 ALB 접근 로그 켜기"

# 버킷은 platform Terraform(alb-access-logs.tf)이 만들므로 platform 다음에 켬.
# edge 단계(bootstrap-edge.sh)가 ingress를 다시 적용하면 로그 설정이 빠지므로 이 단계를 다시 실행할 것.
alb_log_bucket="$(terraform -chdir="$PROJECT_ROOT/environments/dev/platform" output -raw alb_log_bucket)"
if kubectl get ingress event-api-edge --namespace event >/dev/null 2>&1; then
  kubectl annotate ingress event-api-edge \
    --namespace event \
    --overwrite \
    "alb.ingress.kubernetes.io/load-balancer-attributes=deletion_protection.enabled=false,idle_timeout.timeout_seconds=60,access_logs.s3.enabled=true,access_logs.s3.bucket=${alb_log_bucket},access_logs.s3.prefix=event-edge"
fi

log "최종 검증"

kubectl get nodes -o wide
kubectl get deployment,pod,service,ingress -n event -o wide
kubectl get deployment \
  aws-load-balancer-controller \
  metrics-server \
  -n kube-system
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl get ec2nodeclass/event nodepool/event-on-demand -o wide

echo "Event API 이미지 태그: $EVENT_API_IMAGE_TAG"
echo "Relay·Writer 이미지 태그: $WORKER_IMAGE_TAG"
echo "전체 인프라와 Event Platform 구성이 완료됐습니다."
