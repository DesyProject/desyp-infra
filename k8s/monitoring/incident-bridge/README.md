# incident-bridge (DesyP 장애 알림 · 증거 수집 · Claude 자동분석 호출)

합성 테스트 장애(`DesypSyntheticHigh5xxRate`)가 발생하면 Slack `#장애알림`에 알리고, Prometheus·Loki·Tempo에서 증거를 모은 뒤, Claude Code 예약 작업(API 트리거)을 **사건당 1회** 호출합니다.
Claude 세션이 같은 Slack 스레드에 분석 결과를 올리고, 정상 복구 시 이 수집기가 복구 알림과 단계별 시간표를 같은 스레드에 게시합니다.

```text
Prometheus(rule: sum by namespace,service) → Alertmanager(route synthetic="true")
  → incident-bridge (monitoring ns, Python 표준 라이브러리, AI 호출 없음)
      ① Prometheus /api/v1/alerts로 실제 firing 재확인 (아니면 무시)
      ② Slack chat.postMessage 최초 알림 (metadata에 incident_id 저장)
      ③ 증거 수집: Prometheus 메트릭 · Loki 오류 로그 · Tempo 오류 trace
      ④ Claude 예약 작업 /fire 1회 (text = 증거 JSON, 비밀값·개인정보 가림)
      ⑤ 스레드에 증거 요약
  → Claude 세션(구독 사용량): 스레드에 "[Claude 자동분석] incident_id" 답글 (Slack 커넥터, 본인 계정 이름)
  → resolved: 스레드에 복구 + 단계별 시각·소요 시간표
```

## 실제 서비스 장애 자동 분석 (0.2.0)

원인을 미리 나열하지 않고 **증상**으로 판정한다. 판정 규칙은 `k8s/monitoring/event-stack/prometheusrule-incidents.yaml`, 숫자 근거는 `event-stack/README.md` "패널별 목적과 임계값 근거"(대시보드와 같은 숫자).

| 경보 | 판정 | 대상(desyp_target) |
|---|---|---|
| `DesypEventApiHigh5xxRate` | /api 5xx > 1%, 1분 지속 (2분 요청 20건 이상) | event/event-api |
| `DesypEventApiHighLatencyP95` / `P99` | 응모 API p95 > 500ms / p99 > 1s, 1분 지속 | event/event-api |
| `DesypEventApiDown` | event-api 지표 수집 끊김(전체 down 또는 대상 사라짐), 1분 지속 | event/event-api |
| `DesypEventDeploymentReplicasUnavailable` | 준비 Pod < 목표 수, 2분 지속 | event/<deployment> |
| `DesypEventPodRestarted` | 최근 5분 안에 재시작 | event/<서비스> 또는 event/namespace |
| `DesypEventPodPendingTooLong` | Pending 2분 지속 | event/<서비스> 또는 event/namespace |

- Alertmanager는 `desyp_incident="true"` 경보를 `desyp_target`별로 묶어 이 수집기로 보낸다.
- 수집기는 같은 대상의 경보를 **30분(`GROUP_WINDOW_MINUTES`) 안이면 한 사건**으로 묶는다. 두 번째 경보부터는 스레드에 `➕ 추가 경보`만 남기고 Claude를 다시 부르지 않는다. 묶인 경보가 모두 해제되면 복구·시간표를 게시한다.
- 수집 범위는 `targets.json`의 대상별 설정: HTTP 지표(event-api만), 대상별 추가 PromQL, Deployment 준비/목표, 함께 울리는 경보, event 로그(Spring 텍스트·JSON 모두 처리, 시각·숫자를 지워 같은 오류끼리 묶음).
- event 서비스는 트레이스를 보내지 않는다(trace 없음으로 표시). SQS·DLQ·DynamoDB·MemoryDB·ALB는 CloudWatch에만 있어 수집기가 조회하지 않는다 → 대시보드에서 확인(분석 글에도 그렇게 안내).
- **원인 확정 자료(0.3.0)**: 경보 순간 event namespace의 Kubernetes Events(경보 10분 전부터, EKS는 60분만 보관), Pod 상태(마지막 종료 reason·exit code·probe 설정), 재시작한 컨테이너의 직전 로그 마지막 40줄을 Kubernetes API로 읽는다(`rbac-event.yaml`: event namespace의 events·pods·pods/log **읽기만**). 이 자료로 규칙 판정(`diagnosis`)을 먼저 만들어 Claude에 넘긴다: liveness/startup 실패·OOMKilled·외부 종료(SIGTERM, probe·OOM·배포 기록 없음)·앱 오류 종료·이미지 실패·CrashLoopBackOff·FailedScheduling(CPU·메모리 부족, 선택 조건 불일치)·Evicted·Redis 타임아웃/연결 실패·SQS/DynamoDB 예외·앱 로그 없는 5xx(ALB 쪽 의심).
- 재시작·대기 중인 컨테이너는 마지막 종료 사유·종료 코드(의미 설명 포함)·종료 시각·메모리 사용량/limit을 함께 수집한다(0.2.1). 로그·5xx로 첫 오류를 못 찾으면 마지막 종료 시각을 첫 이상 시각으로 쓴다.
- event 로그는 Alloy가 **오류·경고·예외 줄만** Loki로 보낸다(초당 200줄 상한). 이벤트 트래픽의 정상 요청 로그로 Loki가 넘치지 않게 하기 위함.

### 훈련 (실서비스에 장애를 내지 않고 끝까지 확인)

```powershell
kubectl apply -f k8s\monitoring\event-stack\drill\prometheusrule-drill.yaml
# 약 1분 뒤 #장애알림에 [훈련] 스레드 → 증거 요약(실제 event 서비스 메트릭·로그) → [Claude 자동분석] 답글 확인
kubectl delete -f k8s\monitoring\event-stack\drill\prometheusrule-drill.yaml
# 삭제 후 해제·시간표 게시 확인
```

## 구성 파일

| 파일 | 내용 |
|---|---|
| `bridge.py` | 수집기 본체 (ConfigMap으로 마운트) |
| `targets.json` | 알림 라벨(desyp_target 또는 namespace/service) → 대상별 PromQL·LogQL·TraceQL·참고 문구 |
| `kustomization.yaml` | ConfigMap 생성, Python 이미지 digest 고정, 설정값 |
| `deployment.yaml` · `service.yaml` · `serviceaccount.yaml` | 실행 리소스 (K8s/AWS API 권한 없음) |
| `claude-task-prompt.md` | Claude 예약 작업에 저장된 프롬프트 사본 |

Secret `incident-bridge-secrets`(monitoring ns)는 Git에 넣지 않습니다. 원본은 AWS Secrets Manager `desyp/dev/incident-bridge`(JSON, 아래 3개 키)에 있고, `platform` apply 때 Terraform(`incident-bridge-secret.tf`)이 읽어서 만듭니다.

| 키 | 값 |
|---|---|
| `SLACK_BOT_TOKEN` | Slack 앱 Bot User OAuth Token (`xoxb-…`, scope: `chat:write`, `channels:history`) |
| `CLAUDE_ROUTINE_FIRE_URL` | 예약 작업 API 트리거의 Fire URL |
| `CLAUDE_ROUTINE_TOKEN` | 예약 작업 API 토큰 (`sk-ant-oat01-…`) |

## 중복·재시도·실패 처리

- **incident_id** = `inc-<startsAt UTC>-<fingerprint 앞 6자리>`. Alertmanager 재전송·repeat, 중복 resolved는 같은 사건으로 묶여 무시됩니다.
- **Pod 재시작:** Slack 최초 알림의 metadata로 스레드와 Claude 호출 여부를 복구합니다. 재시작해도 같은 사건을 다시 호출하지 않습니다.
- **Claude `/fire`:** 429(Retry-After ≤ 120초), 500, 503만 최대 3회 재시도합니다. 타임아웃처럼 결과가 모호한 실패는 중복 세션 위험 때문에 재시도하지 않습니다. 시간당 호출 상한은 `MAX_CLAUDE_FIRES_PER_HOUR`(기본 6)입니다. Claude 쪽도 스레드에 같은 incident_id 답글이 있으면 게시하지 않습니다.
- **Slack:** 429는 Retry-After만큼 대기, 5xx·네트워크 오류는 지수 백오프로 3회 재시도합니다. `not_in_channel`, `missing_scope` 등은 재시도하지 않고 로그에 남깁니다.
- **순환 방지:** 수집기는 Alertmanager 웹훅만 트리거로 받습니다. Slack 읽기는 Claude 답글 시각 확인용이라 분석을 다시 트리거하지 않습니다. 수집기 로그(monitoring ns)는 Alloy 수집 대상이 아닙니다.
- **위조 방지:** 웹훅에 인증이 없는 대신, Prometheus에서 같은 알림이 실제 firing인지 확인되지 않으면 Slack·Claude를 호출하지 않습니다(`REQUIRE_PROMETHEUS_VERIFY=true`).

## 시각 기록 (UTC 저장, Slack 표시는 KST 병기)

| 단계 | 출처 | 구분 |
|---|---|---|
| 첫 오류 발생 | Loki 첫 오류 로그 타임스탬프 → 실패 시 Prometheus 5xx 증가 첫 구간 | 실측 / 추정(15초 해상도) |
| Prometheus pending | `/api/v1/alerts`의 `activeAt` | 실측(평가 주기 30초 단위) |
| Prometheus firing | Alertmanager `startsAt` | Prometheus가 보낸 값. `firing − pending ≈ for(1m) + 평가 주기` 검증값을 함께 표시 |
| Alertmanager 이벤트 수신 · 수집 시작/완료 · Claude 호출/접수 | 수집기 시계 | 실측 |
| Slack 최초 알림 · 분석 결과 · 복구 게시 | Slack 메시지 ts | 실측 |
| Claude 세션 시작 · 분석 완료 | Claude 세션의 `date -u` (답글 마지막 줄) | 세션 보고값(시계 오차 가능) |
| 정상 복구 감지 | resolved의 `endsAt` | Prometheus 해제 시각 |

Claude 호출 시간에는 네트워크, 세션 시작 대기, 추론이 모두 포함됩니다. 제공자 내부 시간은 따로 측정하지 않습니다.

## 켜기 (클러스터가 떠 있는 상태)

작업 폴더 `DesyP\infra`, PowerShell. AWS 계정 `132568187261` 자격 증명이 설정돼 있어야 합니다.

1. 계정·접속 확인: `aws sts get-caller-identity`, `kubectl get nodes`
   - timeout이면 현재 공인 IP가 EKS 허용 목록에 없는 것. 팀 브랜치 `cluster/terraform.tfvars`의 `admin_cidrs`에 추가 후 cluster apply(plan이 1 change인지 확인)
2. 모니터링·비밀값: `terraform "-chdir=environments/dev/platform" apply`
   - Prometheus·Grafana·Alertmanager·Loki·Tempo·Alloy, `desyp-test` namespace, `monitoring/incident-bridge-secrets`(Secrets Manager `desyp/dev/incident-bridge`에서 읽음)
3. 합성 테스트 앱·알림 규칙: `kubectl apply -f k8s\desyp-test\`
4. 수집기: `kubectl apply -k k8s\monitoring\incident-bridge` → `kubectl -n monitoring logs deploy/incident-bridge --tail=3`에서 `missing_config: []`, `claude_configured: true` 확인
5. 테스트: `test-app/README.md` 7장 절차(정상 60초 → `/error` 60초 → 정상 90초 ×2). Slack `#장애알림` 한 스레드에 알림 → 증거 → Claude 분석 → 복구 → 시간표가 쌓이면 정상

## 끄기 (우리 것만, 클러스터는 유지)

1. `kubectl delete -k k8s\monitoring\incident-bridge`
2. `terraform "-chdir=environments/dev/platform" destroy`
   - Helm 릴리스 4개, `desyp-test` namespace(테스트 앱 포함), `incident-bridge-secrets` 삭제
   - `monitoring` namespace 자체는 Helm 특성상 남음(비어 있으면 `kubectl delete ns monitoring`)

남는 것(의도적으로 보존): Secrets Manager `desyp/dev/incident-bridge`(월 약 0.4달러), Loki·Tempo S3 버킷(storage-test), Claude 예약 작업(호출될 때만 구독 사용량 차감).

## 클러스터째 내릴 때 (팀 정리 스크립트와 함께)

- **platform destroy를 먼저** 한 뒤 팀원의 `scripts/destroy-all-safe.sh`로 클러스터·네트워크를 정리한다.
  (순서를 어기면 다음 platform apply 때 state와 실제가 어긋나 refresh·재생성이 필요할 수 있음)
- 다시 올릴 때: 팀 재구축(network·cluster 등) → 위 "켜기" 2~4단계. 토큰은 Secrets Manager에서 자동으로 들어가므로 다시 입력할 필요 없음.

## 토큰 교체·장애 대응

| 증상(수집기 로그) | 조치 |
|---|---|
| `slack_*_failed ... missing_scope (needed=…, provided=…)` | Slack 앱 OAuth 권한 추가 후 **Reinstall** (토큰 값은 보통 그대로) |
| `slack_*_failed invalid_auth` / 토큰 변경 | Secrets Manager 값 갱신 → platform apply → `kubectl -n monitoring rollout restart deploy/incident-bridge` |
| `claude_fire_failed http_401` | 예약 작업 화면에서 토큰 재발급(이전 토큰 무효) → 위와 같이 Secrets Manager 갱신 |
| `claude_fire_failed http_429` | 시간당 호출 상한(작업당 30회, 계정당 100회) 초과. 수집기 자체 상한 `MAX_CLAUDE_FIRES_PER_HOUR`(기본 6) |
| `unverified_alert_dropped` | Prometheus에서 firing이 확인되지 않은 웹훅(위조·지연). 반복되면 Prometheus 접속 확인 |

Secrets Manager 값 하나만 바꾸기 (예: Slack 토큰):
```powershell
$v = aws secretsmanager get-secret-value --region ap-northeast-2 --secret-id desyp/dev/incident-bridge --query SecretString --output text | ConvertFrom-Json
$s = Read-Host "새 값" -AsSecureString
$v.SLACK_BOT_TOKEN = [Net.NetworkCredential]::new('', $s).Password
$tmp = New-TemporaryFile
[IO.File]::WriteAllText($tmp.FullName, ($v | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
aws secretsmanager put-secret-value --region ap-northeast-2 --secret-id desyp/dev/incident-bridge --secret-string "file://$($tmp.FullName)" --query VersionId --output text
Remove-Item $tmp.FullName; Remove-Variable v, s
```

## 검증 결과 (2026-11-25, 무인 실행 확인)

합성 HTTP 500 → 복구 실측 `inc-20261125-104233-875a18` (bridge 0.1.1, Prometheus v3.15.0). Slack 한 스레드에 알림·증거·Claude 분석·복구·시간표 게시 확인.

| 구간 | 소요 |
|---|---|
| 감지 지연 (첫 오류 → firing) | 87.2초 (→pending 27.2초, pending→firing 60.0초) |
| 이벤트 전달·대기 (firing → 수집기 수신) | 5.0초 (`group_wait: 5s`) |
| Slack 최초 알림 (수신 → 게시) | 0.6초 |
| 자료 수집 | 0.4초 |
| Claude 호출 → 분석 게시 | 52.7초 (API 접수 1.4 / 세션 시작 대기 10.3 / 세션 내 분석 21.1 / 게시 19.9) |
| 전체 (첫 오류 → 분석 결과) | 146.0초 |
| 복구 게시 (Prometheus 해제 → Slack) | 5.2초 |

- firing − pending = 60.0초 → `startsAt`은 firing 전환 시각(FiredAt), pending 시작은 `/api/v1/alerts`의 `activeAt`
- 이전 실행(19:18, 0.1.0): Slack 권한 미반영으로 봇 게시 실패 → Claude는 채널에 단독 게시. 0.1.1에서 복구 게시 재시도·채널 기록 탐색 추가
- 중복 수신·Pod 재시작·Claude 503 재시도·401 비재시도·Slack 권한 오류 재시도는 mock e2e로 검증(실환경에서는 중복 수신이 발생하지 않음)
