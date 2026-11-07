#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_ROOT/scripts/lib/bootstrap-common.sh"

APP_ROOT="${APP_ROOT:-$HOME/event-project}"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-132568187261}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
GENERATED_VALUES="${GENERATED_VALUES:-/tmp/desyp-event-stack-values.yaml}"

for command in aws docker terraform helm kubectl jq git awk sed; do
  require_command "$command"
done

for file in \
  "$PROJECT_ROOT/scripts/bootstrap-alb-controller.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-metrics-server.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-event-platform.sh" \
  "$PROJECT_ROOT/scripts/bootstrap-edge.sh"
do
  [[ -f "$file" ]] || die "필수 파일이 없습니다: $file"
done

[[ -d "$APP_ROOT/.git" ]] || die "애플리케이션 Git 저장소가 없습니다: $APP_ROOT"

if [[ -z "${IMAGE_TAG:-}" ]]; then
  if [[ -n "$(git -C "$APP_ROOT" status --porcelain)" ]]; then
    die "애플리케이션 저장소에 미커밋 변경이 있습니다. 커밋하거나 IMAGE_TAG를 직접 지정하세요."
  fi

  IMAGE_TAG="$(git -C "$APP_ROOT" rev-parse --short=12 HEAD)"
fi

[[ "$IMAGE_TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "사용할 수 없는 이미지 태그입니다: $IMAGE_TAG"

for service in event-api relay writer; do
  [[ -f "$APP_ROOT/services/$service/Dockerfile" ]] || \
    die "Dockerfile이 없습니다: $APP_ROOT/services/$service/Dockerfile"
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
  image="$registry/$repository:$IMAGE_TAG"
  describe_output=""

  set +e
  describe_output="$(
    aws ecr describe-images \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --repository-name "$repository" \
      --image-ids "imageTag=$IMAGE_TAG" \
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
    "$APP_ROOT/services/$service"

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
  image:
    repository: $registry/desyp-dev-event-api
    tag: $IMAGE_TAG

relay:
  image:
    repository: $registry/desyp-dev-relay
    tag: $IMAGE_TAG

writer:
  replicas: 1
  image:
    repository: $registry/desyp-dev-writer
    tag: $IMAGE_TAG
YAML

cat "$GENERATED_VALUES"

log "Event Platform 배포"

VALUES_FILE="$GENERATED_VALUES" \
EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
bash "$PROJECT_ROOT/scripts/bootstrap-event-platform.sh"

log "CloudFront 외부 요청 경로 구성"

EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
bash "$PROJECT_ROOT/scripts/bootstrap-edge.sh"

log "최종 검증"

kubectl get nodes -o wide
kubectl get deployment,pod,service,ingress -n event -o wide
kubectl get deployment \
  aws-load-balancer-controller \
  metrics-server \
  -n kube-system
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl get ec2nodeclass/event nodepool/event-on-demand -o wide

echo "이미지 태그: $IMAGE_TAG"
echo "전체 인프라와 Event Platform 구성이 완료됐습니다."
