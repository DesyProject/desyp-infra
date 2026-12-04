#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AUTO_APPROVE="${AUTO_APPROVE:-false}"
CUSTOM_DOMAIN_NAME="${CUSTOM_DOMAIN_NAME:-}"
ENABLE_CUSTOM_DOMAIN="${ENABLE_CUSTOM_DOMAIN:-false}"
DNS_DIR="$PROJECT_ROOT/environments/dev/dns"
EDGE_DIR="$PROJECT_ROOT/environments/dev/edge"
RENDERED_INGRESS="${RENDERED_INGRESS:-/tmp/desyp-event-edge-ingress.yaml}"

for command in aws terraform kubectl jq sed; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령이 없습니다: $command" >&2
    exit 1
  }
done

[[ "$(kubectl config current-context)" == "$EXPECTED_CONTEXT" ]] || {
  echo "Kubernetes context가 $EXPECTED_CONTEXT가 아닙니다." >&2
  exit 1
}

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

if [[ "$ENABLE_CUSTOM_DOMAIN" == "true" ]]; then
  terraform -chdir="$DNS_DIR" init -reconfigure -input=false

  configured_domain="$(
    terraform -chdir="$DNS_DIR" output -raw custom_domain_name 2>/dev/null || true
  )"

  [[ -n "$configured_domain" ]] || {
    echo "DNS Terraform state가 없습니다. scripts/bootstrap-dns.sh를 먼저 실행하세요." >&2
    exit 1
  }

  if [[ -n "$CUSTOM_DOMAIN_NAME" && "$CUSTOM_DOMAIN_NAME" != "$configured_domain" ]]; then
    echo "요청한 도메인과 DNS state의 도메인이 다릅니다: $CUSTOM_DOMAIN_NAME != $configured_domain" >&2
    exit 1
  fi

  CUSTOM_DOMAIN_NAME="$configured_domain"

  certificate_arn="$(
    terraform -chdir="$DNS_DIR" output -raw certificate_arn 2>/dev/null || true
  )"

  [[ -n "$certificate_arn" ]] || {
    echo "ACM 인증서가 없습니다. scripts/bootstrap-dns.sh를 먼저 실행하세요." >&2
    exit 1
  }

  certificate_status="$(
    aws acm describe-certificate \
      --profile "$AWS_PROFILE" \
      --region us-east-1 \
      --certificate-arn "$certificate_arn" \
      --query 'Certificate.Status' \
      --output text
  )"

  if [[ "$certificate_status" != "ISSUED" ]]; then
    echo "ACM 인증서 상태: $certificate_status" >&2
    echo "가비아에 다음 CNAME을 등록한 뒤 인증서가 ISSUED가 되면 다시 실행하세요." >&2
    terraform -chdir="$DNS_DIR" output -json certificate_validation_records |
      jq -r \
        --arg suffix ".desyp.site." '
          .[]
          | "타입=\(.type)\n호스트=\(.name | rtrimstr($suffix))\n전체 이름=\(.name)\n값=\(.value)\n"
        ' >&2
    exit 1
  fi
fi

terraform -chdir="$EDGE_DIR" init -reconfigure -input=false
terraform -chdir="$EDGE_DIR" validate

apply_args=(-input=false)

if [[ "$AUTO_APPROVE" == "true" ]]; then
  apply_args+=(-auto-approve)
fi

current_alb_dns="$(
  kubectl get ingress event-api-edge \
    --namespace event \
    --output jsonpath='{.status.loadBalancer.ingress[0].hostname}' \
    2>/dev/null || true
)"

terraform -chdir="$EDGE_DIR" apply \
  "${apply_args[@]}" \
  -var="alb_dns_name=$current_alb_dns" \
  -var="custom_domain_name=$CUSTOM_DOMAIN_NAME" \
  -var="enable_custom_domain=$ENABLE_CUSTOM_DOMAIN"

alb_security_group_id="$(
  terraform -chdir="$EDGE_DIR" output -raw alb_security_group_id
)"
origin_verify_value="$(
  terraform -chdir="$EDGE_DIR" output -raw origin_verify_header_value
)"

sed \
  -e "s/__ALB_SECURITY_GROUP_ID__/$alb_security_group_id/g" \
  -e "s/__ORIGIN_VERIFY_VALUE__/$origin_verify_value/g" \
  "$EDGE_DIR/ingress.yaml.tpl" \
  > "$RENDERED_INGRESS"

kubectl apply -f "$RENDERED_INGRESS"

deadline=$((SECONDS + 900))
alb_dns=""

while (( SECONDS < deadline )); do
  alb_dns="$(
    kubectl get ingress event-api-edge \
      --namespace event \
      --output jsonpath='{.status.loadBalancer.ingress[0].hostname}' \
      2>/dev/null || true
  )"

  [[ -n "$alb_dns" ]] && break
  sleep 10
done

[[ -n "$alb_dns" ]] || {
  echo "제한 시간 안에 ALB가 준비되지 않았습니다." >&2
  exit 1
}

if [[ "$alb_dns" != "$current_alb_dns" ]]; then
  terraform -chdir="$EDGE_DIR" apply \
    "${apply_args[@]}" \
    -var="alb_dns_name=$alb_dns" \
    -var="custom_domain_name=$CUSTOM_DOMAIN_NAME" \
    -var="enable_custom_domain=$ENABLE_CUSTOM_DOMAIN"
fi

cloudfront_domain="$(
  terraform -chdir="$EDGE_DIR" output -raw cloudfront_domain_name
)"

echo "ALB: http://$alb_dns"
echo "CloudFront: https://$cloudfront_domain"

if [[ "$ENABLE_CUSTOM_DOMAIN" == "true" ]]; then
  echo "Custom domain: https://$CUSTOM_DOMAIN_NAME"
  echo "가비아 CNAME: event-api -> $cloudfront_domain"
elif [[ -n "$CUSTOM_DOMAIN_NAME" ]]; then
  echo "Custom domain은 아직 CloudFront에 연결하지 않았습니다."
  echo "ACM 검증 CNAME 등록 후 ENABLE_CUSTOM_DOMAIN=true로 다시 실행하세요."
fi
