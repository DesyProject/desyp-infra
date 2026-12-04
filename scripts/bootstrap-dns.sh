#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-132568187261}"
CUSTOM_DOMAIN_NAME="${CUSTOM_DOMAIN_NAME:-event-api.desyp.site}"
PARENT_DOMAIN_NAME="${PARENT_DOMAIN_NAME:-desyp.site}"
AUTO_APPROVE="${AUTO_APPROVE:-false}"
DNS_DIR="$PROJECT_ROOT/environments/dev/dns"

for command in aws terraform jq grep sed head; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "필수 명령이 없습니다: $command" >&2
    exit 1
  }
done

actual_account_id="$(
  aws sts get-caller-identity \
    --profile "$AWS_PROFILE" \
    --query Account \
    --output text
)"

[[ "$actual_account_id" == "$EXPECTED_ACCOUNT_ID" ]] || {
  echo "AWS 계정이 다릅니다: $actual_account_id" >&2
  exit 1
}

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

terraform -chdir="$DNS_DIR" init -reconfigure -input=false
terraform -chdir="$DNS_DIR" validate

if terraform -chdir="$DNS_DIR" state list 2>/dev/null |
  grep -qx 'aws_route53_zone.event_api'; then
  zone_id="$(
    terraform -chdir="$DNS_DIR" state show -no-color aws_route53_zone.event_api |
      sed -n 's/^ *zone_id *= *"\([^"]*\)"$/\1/p' |
      head -n 1
  )"

  [[ -n "$zone_id" ]] || {
    echo "기존 Route 53 Hosted Zone ID를 확인하지 못했습니다." >&2
    exit 1
  }

  non_default_records="$(
    aws route53 list-resource-record-sets \
      --profile "$AWS_PROFILE" \
      --hosted-zone-id "$zone_id" \
      --output json |
      jq '[.ResourceRecordSets[] | select(.Type != "NS" and .Type != "SOA")] | length'
  )"

  [[ "$non_default_records" == "0" ]] || {
    echo "기존 Route 53 Hosted Zone에 사용자 레코드가 있어 자동 정리를 중단합니다: $zone_id" >&2
    exit 1
  }

  echo "사용하지 않는 Route 53 Hosted Zone을 이번 apply에서 정리합니다: $zone_id"
fi

apply_args=(-input=false -var="custom_domain_name=$CUSTOM_DOMAIN_NAME")

if [[ "$AUTO_APPROVE" == "true" ]]; then
  apply_args+=(-auto-approve)
fi

terraform -chdir="$DNS_DIR" apply "${apply_args[@]}"

echo "Custom domain: $(terraform -chdir="$DNS_DIR" output -raw custom_domain_name)"
echo "ACM certificate: $(terraform -chdir="$DNS_DIR" output -raw certificate_arn)"
echo "가비아 DNS에 다음 ACM 검증 CNAME을 등록하세요."
terraform -chdir="$DNS_DIR" output -json certificate_validation_records |
  jq -r \
    --arg suffix ".${PARENT_DOMAIN_NAME%.}." '
      .[]
      | "타입=\(.type)\n호스트=\(.name | rtrimstr($suffix))\n전체 이름=\(.name)\n값=\(.value)\n"
    '
echo "인증서가 ISSUED가 되면 scripts/bootstrap-edge.sh를 실행하세요."
