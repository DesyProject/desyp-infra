#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AWS_PROFILE="${AWS_PROFILE:-event-dev}"
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
TERRAFORM_DIR="$PROJECT_ROOT/environments/dev/external-load-test"

export AWS_PROFILE
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

kubectl delete ingress event-api-public \
  --namespace event \
  --ignore-not-found

deadline=$((SECONDS + 600))

while (( SECONDS < deadline )); do
  if ! aws elbv2 describe-load-balancers \
    --profile "$AWS_PROFILE" \
    --region "$AWS_REGION" \
    --names desyp-dev-event-api >/dev/null 2>&1; then
    break
  fi

  sleep 10
done

terraform -chdir="$TERRAFORM_DIR" init -reconfigure
terraform -chdir="$TERRAFORM_DIR" destroy
