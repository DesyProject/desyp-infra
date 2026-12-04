#!/usr/bin/env bash

set -Eeuo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-132568187261}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
ADMIN_CIDR="${ADMIN_CIDR:-}"
DESTROY_PERSISTENT="${DESTROY_PERSISTENT:-false}"
DESTROY_DNS="${DESTROY_DNS:-false}"
BACKUP_DIR="/tmp/desyp-destroy-state-$(date -u +%Y%m%dT%H%M%SZ)"

trap 'echo "삭제 실패: line=$LINENO command=$BASH_COMMAND" >&2' ERR

log() {
  printf '\n=== %s ===\n' "$1"
}

die() {
  echo "$1" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "필수 명령이 없습니다: $1"
}

terraform_has_state() {
  local directory="$1"
  local state_output

  if ! state_output="$(terraform -chdir="$directory" state list)"; then
    die "Terraform state 조회에 실패했습니다: $directory"
  fi

  [[ -n "$state_output" ]]
}

terraform_destroy() {
  local name="$1"
  local directory="$2"
  shift 2

  log "Terraform 삭제: $name"

  terraform -chdir="$directory" init -reconfigure -input=false

  if ! terraform_has_state "$directory"; then
    echo "$name: 관리 리소스 없음"
    return 0
  fi

  terraform -chdir="$directory" state pull \
    > "$BACKUP_DIR/$name.tfstate"

  terraform -chdir="$directory" validate
  terraform -chdir="$directory" plan \
    -destroy \
    -input=false \
    -out="$BACKUP_DIR/$name.tfplan" \
    "$@"
  terraform -chdir="$directory" apply \
    -input=false \
    "$BACKUP_DIR/$name.tfplan"

  if terraform_has_state "$directory"; then
    die "$name Terraform state가 남아 있습니다."
  fi
}

for command in aws terraform kubectl helm jq grep date; do
  require_command "$command"
done

for flag in DESTROY_PERSISTENT DESTROY_DNS; do
  [[ "${!flag}" =~ ^(true|false)$ ]] || \
    die "$flag 는 true 또는 false여야 합니다."
done

[[ -n "$ADMIN_CIDR" ]] || \
  die "ADMIN_CIDR를 지정하세요. 예: ADMIN_CIDR=221.154.169.35/32 ./scripts/destroy-all-safe.sh"

actual_account_id="$(
  aws sts get-caller-identity \
    --profile "$AWS_PROFILE" \
    --query Account \
    --output text
)"

[[ "$actual_account_id" == "$EXPECTED_ACCOUNT_ID" ]] || \
  die "AWS 계정이 다릅니다: $actual_account_id"

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "Kubernetes context가 $EXPECTED_CONTEXT가 아닙니다."

terraform \
  -chdir="$PROJECT_ROOT/environments/dev/network" \
  init -reconfigure -input=false
terraform \
  -chdir="$PROJECT_ROOT/environments/dev/event-data" \
  init -reconfigure -input=false

terraform -chdir="$PROJECT_ROOT/environments/dev/network" output -json |
  jq -e 'has("vpc_id") and has("private_subnet_ids")' >/dev/null

terraform -chdir="$PROJECT_ROOT/environments/dev/event-data" output -json |
  jq -e '
    has("memorydb_secret_arn")
    and has("sqs_queue_arn")
    and has("dynamodb_table_arn")
  ' >/dev/null

echo "삭제 범위: Event·Edge·Monitoring·EKS·Event Data·Network"
[[ "$DESTROY_DNS" == "true" ]] && echo "추가 삭제: ACM 인증서(DNS Terraform)"
[[ "$DESTROY_PERSISTENT" == "true" ]] && echo "추가 삭제: ECR 이미지와 monitoring-test S3 데이터"

read -r -p "위 리소스를 삭제하려면 destroy를 입력하세요: " answer
[[ "$answer" == "destroy" ]] || die "삭제를 중단했습니다."

mkdir -p "$BACKUP_DIR"

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

log "외부 부하 테스트 리소스 삭제"

kubectl delete ingress event-api-public \
  --namespace event \
  --ignore-not-found

kubectl delete ingress event-api-edge \
  --namespace event \
  --ignore-not-found

# Grafana 팀 공유 ALB(있을 때만). 남아 있으면 VPC 삭제가 막힘
kubectl delete ingress grafana-share \
  --namespace monitoring \
  --ignore-not-found

alb_deadline=$((SECONDS + 600))

while (( SECONDS < alb_deadline )); do
  remaining_albs=0

  for alb_name in desyp-dev-event-api desyp-dev-event-edge desyp-dev-grafana; do
    if aws elbv2 describe-load-balancers \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --names "$alb_name" >/dev/null 2>&1; then
      remaining_albs=$((remaining_albs + 1))
    fi
  done

  if (( remaining_albs == 0 )); then
    break
  fi

  sleep 10
done

for alb_name in desyp-dev-event-api desyp-dev-event-edge desyp-dev-grafana; do
  if aws elbv2 describe-load-balancers \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --names "$alb_name" >/dev/null 2>&1; then
    die "$alb_name ALB가 제한 시간 안에 삭제되지 않았습니다."
  fi
done

terraform_destroy \
  edge \
  "$PROJECT_ROOT/environments/dev/edge"

terraform_destroy \
  external-load-test \
  "$PROJECT_ROOT/environments/dev/external-load-test"

if [[ "$DESTROY_DNS" == "true" ]]; then
  terraform_destroy \
    dns \
    "$PROJECT_ROOT/environments/dev/dns"
fi

log "Event 워크로드 삭제"

helm uninstall event-stack \
  --namespace event \
  --ignore-not-found

kubectl delete nodepool event-on-demand \
  --ignore-not-found

nodeclaim_deadline=$((SECONDS + 900))

while kubectl get nodeclaims --output name 2>/dev/null | grep -q .; do
  (( SECONDS < nodeclaim_deadline )) || \
    die "NodeClaim이 제한 시간 안에 삭제되지 않았습니다."

  kubectl get nodeclaims
  sleep 10
done

kubectl delete ec2nodeclass event \
  --ignore-not-found

log "모니터링·장애 자동분석 삭제"

# incident-bridge(kubectl 배포) → platform(Helm: kube-prometheus-stack·Loki·Tempo·Alloy,
# desyp-test namespace, incident-bridge Secret) 순서. 클러스터를 지우기 전에 platform state를 비워야
# 다음 재구축 때 state와 실제가 어긋나지 않음. Secrets Manager desyp/dev/incident-bridge는 보존.
kubectl delete \
  --kustomize "$PROJECT_ROOT/k8s/monitoring/event-stack" \
  --ignore-not-found

kubectl delete \
  --kustomize "$PROJECT_ROOT/k8s/monitoring/incident-bridge" \
  --ignore-not-found

terraform_destroy \
  platform \
  "$PROJECT_ROOT/environments/dev/platform"

kubectl delete namespace monitoring \
  --ignore-not-found

log "Kubernetes Add-on 삭제"

helm uninstall keda \
  --namespace keda \
  --ignore-not-found
helm uninstall metrics-server \
  --namespace kube-system \
  --ignore-not-found
helm uninstall aws-load-balancer-controller \
  --namespace kube-system \
  --ignore-not-found
helm uninstall karpenter \
  --namespace kube-system \
  --ignore-not-found
helm uninstall secrets-provider-aws \
  --namespace kube-system \
  --ignore-not-found
helm uninstall csi-secrets-store \
  --namespace kube-system \
  --ignore-not-found

terraform_destroy \
  alb-controller \
  "$PROJECT_ROOT/environments/dev/alb-controller"
terraform_destroy \
  keda \
  "$PROJECT_ROOT/environments/dev/keda"
terraform_destroy \
  karpenter \
  "$PROJECT_ROOT/environments/dev/karpenter"
terraform_destroy \
  cluster \
  "$PROJECT_ROOT/environments/dev/cluster" \
  -var="admin_cidrs=[\"$ADMIN_CIDR\"]"
terraform_destroy \
  event-data \
  "$PROJECT_ROOT/environments/dev/event-data"
terraform_destroy \
  network \
  "$PROJECT_ROOT/environments/dev/network"

if [[ "$DESTROY_PERSISTENT" == "true" ]]; then
  ECR_DIR="$PROJECT_ROOT/environments/dev/ecr"

  log "ECR force_delete 활성화"

  terraform -chdir="$ECR_DIR" init -reconfigure -input=false
  terraform -chdir="$ECR_DIR" apply \
    -input=false \
    -auto-approve \
    -var="force_delete=true"

  terraform_destroy \
    ecr \
    "$ECR_DIR" \
    -var="force_delete=true"

  terraform_destroy \
    storage-test \
    "$PROJECT_ROOT/environments/dev/storage-test"
fi

echo
echo "선택한 인프라 삭제 완료"
echo "Terraform state 백업: $BACKUP_DIR"

if [[ "$DESTROY_PERSISTENT" != "true" ]]; then
  echo "ECR과 storage-test는 유지했습니다."
fi

if [[ "$DESTROY_DNS" != "true" ]]; then
  echo "DNS Terraform의 ACM 인증서는 유지했습니다."
fi
