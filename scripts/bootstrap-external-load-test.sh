#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_ROOT/scripts/lib/bootstrap-common.sh"

AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
TERRAFORM_DIR="$PROJECT_ROOT/environments/dev/external-load-test"
INGRESS_TEMPLATE="$TERRAFORM_DIR/ingress.yaml.tpl"
RENDERED_INGRESS="${RENDERED_INGRESS:-/tmp/desyp-event-api-public-ingress.yaml}"

for command in aws terraform kubectl jq sed paste; do
  require_command "$command"
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || \
  die "현재 kubectl context가 $EXPECTED_CONTEXT가 아닙니다."

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

terraform_apply_root \
  external-load-test \
  "$TERRAFORM_DIR"

instance_ids="$(terraform -chdir="$TERRAFORM_DIR" output -json instance_ids)"
inbound_cidrs="$({ terraform -chdir="$TERRAFORM_DIR" output -json public_ipv4_cidrs | jq -r '.[]'; } | paste -sd, -)"

[[ "$(jq 'length' <<< "$instance_ids")" -gt 0 ]] || \
  die "외부 k6 인스턴스가 없습니다."

sed "s|__INBOUND_CIDRS__|$inbound_cidrs|g" \
  "$INGRESS_TEMPLATE" > "$RENDERED_INGRESS"

kubectl apply --filename "$RENDERED_INGRESS"

deadline=$((SECONDS + 900))
alb_address=""

while (( SECONDS < deadline )); do
  alb_address="$(
    kubectl get ingress event-api-public \
      --namespace event \
      --output jsonpath='{.status.loadBalancer.ingress[0].hostname}' \
      2>/dev/null || true
  )"

  [[ -n "$alb_address" ]] && break
  sleep 5
done

[[ -n "$alb_address" ]] || die "15분 안에 ALB 주소가 생성되지 않았습니다."

for instance_id in $(jq -r '.[]' <<< "$instance_ids"); do
  ssm_deadline=$((SECONDS + 600))

  while (( SECONDS < ssm_deadline )); do
    status="$(
      aws ssm describe-instance-information \
        --profile "$AWS_PROFILE" \
        --region "$AWS_REGION" \
        --filters "Key=InstanceIds,Values=$instance_id" \
        --query 'InstanceInformationList[0].PingStatus' \
        --output text 2>/dev/null || true
    )"

    [[ "$status" == "Online" ]] && break
    sleep 5
  done

  [[ "$status" == "Online" ]] || die "$instance_id SSM 연결 준비에 실패했습니다."
done

mapfile -t instance_id_list < <(jq -r '.[]' <<< "$instance_ids")
readiness_parameters="$(mktemp)"

cleanup() {
  rm -f "$readiness_parameters"
}
trap cleanup EXIT

jq -n \
  --arg alb_url "http://$alb_address/actuator/health/readiness" \
  '{
    commands: [
      "for attempt in $(seq 1 120); do if command -v docker >/dev/null 2>&1 && docker image inspect grafana/k6:latest >/dev/null 2>&1 && curl -fsS --max-time 5 " + ($alb_url | @sh) + " >/dev/null; then exit 0; fi; sleep 5; done; exit 1"
    ]
  }' > "$readiness_parameters"

readiness_command_id="$(
  aws ssm send-command \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --instance-ids "${instance_id_list[@]}" \
    --document-name AWS-RunShellScript \
    --comment "wait for k6 image and event ALB" \
    --parameters "file://$readiness_parameters" \
    --timeout-seconds 700 \
    --query 'Command.CommandId' \
    --output text
)"

for instance_id in "${instance_id_list[@]}"; do
  readiness_deadline=$((SECONDS + 700))
  readiness_status="Pending"

  while (( SECONDS < readiness_deadline )); do
    readiness_status="$(
      aws ssm get-command-invocation \
        --profile "$AWS_PROFILE" \
        --region "$AWS_REGION" \
        --command-id "$readiness_command_id" \
        --instance-id "$instance_id" \
        --query Status \
        --output text 2>/dev/null || true
    )"

    [[ "$readiness_status" == "Success" ]] && break

    case "$readiness_status" in
      Failed|Cancelled|TimedOut|Cancelling)
        break
        ;;
    esac

    sleep 5
  done

  if [[ "$readiness_status" != "Success" ]]; then
    aws ssm get-command-invocation \
      --profile "$AWS_PROFILE" \
      --region "$AWS_REGION" \
      --command-id "$readiness_command_id" \
      --instance-id "$instance_id" \
      --output json || true
    die "$instance_id 에서 ALB 준비 확인에 실패했습니다."
  fi
done

echo "ALB URL: http://$alb_address"
echo "허용된 부하 생성기 CIDR: $inbound_cidrs"
echo "외부 k6 인스턴스: $(jq -r 'join(",")' <<< "$instance_ids")"
