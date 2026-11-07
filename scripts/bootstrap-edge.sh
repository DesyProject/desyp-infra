#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-desyp-dev}"
AUTO_APPROVE="${AUTO_APPROVE:-false}"
CUSTOM_DOMAIN_NAME="${CUSTOM_DOMAIN_NAME:-}"
ENABLE_CUSTOM_DOMAIN="${ENABLE_CUSTOM_DOMAIN:-false}"
EDGE_DIR="$PROJECT_ROOT/environments/dev/edge"
RENDERED_INGRESS="${RENDERED_INGRESS:-/tmp/desyp-event-edge-ingress.yaml}"

for command in aws terraform kubectl sed; do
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

terraform -chdir="$EDGE_DIR" apply \
  "${apply_args[@]}" \
  -var="alb_dns_name=$alb_dns" \
  -var="custom_domain_name=$CUSTOM_DOMAIN_NAME" \
  -var="enable_custom_domain=$ENABLE_CUSTOM_DOMAIN"

cloudfront_domain="$(
  terraform -chdir="$EDGE_DIR" output -raw cloudfront_domain_name
)"

echo "ALB: http://$alb_dns"
echo "CloudFront: https://$cloudfront_domain"

if [[ -n "$CUSTOM_DOMAIN_NAME" && "$ENABLE_CUSTOM_DOMAIN" != "true" ]]; then
  echo "부모 desyp.site Hosted Zone에 다음 NS를 등록하세요."
  terraform -chdir="$EDGE_DIR" output custom_domain_name_servers
fi
