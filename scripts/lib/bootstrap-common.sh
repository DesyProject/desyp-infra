#!/usr/bin/env bash

log() {
  printf '\n=== %s ===\n' "$1"
}

die() {
  echo "$1" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "필수 명령을 찾을 수 없습니다: $1"
}

confirm_apply() {
  local root_name="$1"
  local answer

  if [[ "${AUTO_APPROVE:-false}" == "true" ]]; then
    return 0
  fi

  read -r -p "$root_name Terraform Plan을 적용하려면 yes를 입력하세요: " answer
  [[ "$answer" == "yes" ]] || die "$root_name 적용을 중단했습니다."
}

terraform_apply_root() {
  local root_name="$1"
  local root_dir="$2"
  local plan_file="/tmp/desyp-${root_name}-bootstrap.tfplan"
  local plan_exit
  local destructive_count

  [[ -d "$root_dir" ]] || die "Terraform 루트가 없습니다: $root_dir"

  log "Terraform: $root_name"

  terraform -chdir="$root_dir" init -reconfigure

  set +e
  terraform -chdir="$root_dir" plan \
    -detailed-exitcode \
    -out="$plan_file"
  plan_exit=$?
  set -e

  case "$plan_exit" in
    0)
      echo "$root_name: 변경 없음"
      rm -f "$plan_file"
      return 0
      ;;
    1)
      rm -f "$plan_file"
      die "$root_name Terraform Plan에 실패했습니다."
      ;;
    2)
      ;;
    *)
      rm -f "$plan_file"
      die "$root_name Terraform Plan이 예상하지 못한 코드로 종료됐습니다: $plan_exit"
      ;;
  esac

  terraform -chdir="$root_dir" show -json "$plan_file" |
    jq -r '
      .resource_changes[]
      | select(.change.actions != ["no-op"])
      | "\(.change.actions | join(","))\t\(.address)"
    ' |
    sort

  destructive_count="$(
    terraform -chdir="$root_dir" show -json "$plan_file" |
      jq '[
        .resource_changes[]
        | select(.change.actions | index("delete"))
      ] | length'
  )"

  if (( destructive_count > 0 )) \
    && [[ "${ALLOW_DESTRUCTIVE:-false}" != "true" ]]; then
    rm -f "$plan_file"
    die "$root_name Plan에 삭제 또는 교체가 포함되어 중단했습니다."
  fi

  confirm_apply "$root_name"
  terraform -chdir="$root_dir" apply "$plan_file"
  rm -f "$plan_file"
}
