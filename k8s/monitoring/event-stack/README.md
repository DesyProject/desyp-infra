# DesyP 이벤트 서비스 대시보드

Grafana → Dashboards → **DesyP 이벤트 서비스** (uid `desyp-event-service`, 기본 10초 새로고침, 최근 30분)

| 영역 | 데이터 | 패널 |
|---|---|---|
| 응모 API (event-api) | Prometheus (`/actuator/prometheus`, 이 폴더의 ServiceMonitor) | 처리량, 성공 비율, 5xx 비율, p50/p95/p99, 결과별(created·replayed·rate_limited·closed·invalid·error), 상태 코드별, Redis 스크립트 시간, Pod별 처리량, JVM 힙 |
| 파이프라인 | CloudWatch + kube-state-metrics | SQS 대기·DLQ·가장 오래된 메시지·송신/삭제, DynamoDB WCU·스로틀·시스템 오류, MemoryDB 엔진 CPU, relay·writer 실행 수와 KEDA 목표 |
| 입구 | CloudWatch | ALB 요청·대상 5xx·ALB 5xx·응답 시간 p95, CloudFront 요청·5xx 비율, WAF 차단 |
| 자원 | Prometheus | event Pod CPU·메모리·재시작, 노드 풀별 노드 수, 노드 CPU, Pending Pod |

- CloudWatch 지표는 AWS 쪽 수집 지연으로 보통 **1~3분 늦게** 나타난다. 실시간 판단은 응모 API·자원 영역(15~30초)을 우선 본다.
- relay·writer는 HTTP 지표를 노출하지 않으므로 처리량은 SQS 송신(relay)·삭제(writer)로 본다.
- ALB·CloudFront·WAF는 리소스 ID가 재구축 때마다 바뀌므로 이름 대신 와일드카드로 조회한다(같은 계정의 다른 ALB가 있으면 함께 보임).

## 패널별 목적과 임계값 근거

색(초록·주황·빨강)이나 점선 기준선이 있는 패널만 적었다. 근거 종류는 다음 네 가지이고, 패널 설명(ⓘ)에도 같은 내용이 있다.

- **팀 기준**: `docs/event-load-test-results.md`의 부하 테스트 합격 기준 — HTTP 실패율 1% 미만, Dropped 0건, p95 500ms 미만, p99 1,000ms 미만
- **실측**: 같은 문서의 워밍업 후 5,000 RPS 결과 — 실패 0건, p95 9.28ms, p99 20.59ms. 주황(조기 경고)은 실측 대비 크게 벗어난 지점으로 잡았다
- **설정값**: 인프라 설정에서 나온 값 — SQS visibility timeout 60초(`environments/dev/event-data/main.tf`), event-api 운영 Pod 3개(`environments/dev/event.env.example`의 `EVENT_API_REPLICAS`)
- **관례**: 팀 기준이 없어 일반 운영 관례를 쓴 값. 근거가 가장 약하므로 부하 테스트 실측으로 보정한다

| 패널 | 무엇을 보려고 | 주황 | 빨강 | 근거 |
|---|---|---|---|---|
| 응모 API 5xx 비율 | 응모가 실패하고 있나 | 0.1% | 1% | 빨강 = 팀 기준. 주황 = 실측 0%라 0.1%도 평소와 다름 |
| 응모 API p95 | 사용자가 느리다고 느끼나 | 100ms | 500ms | 빨강 = 팀 기준. 주황 = 실측 p95(9.28ms)의 약 10배 |
| 응모 API 응답 시간 (그래프) | p95·p99 추세 | 점선 500ms | 점선 1s | 각각 팀 기준 p95·p99 |
| event-api 준비 Pod | 계획한 만큼 떠 있나 | 3개 미만 | 2개 미만 | 설정값(운영 3개). 1개만 남으면 그 Pod가 죽는 순간 응모 중단 |
| DLQ 메시지 | 응모가 유실되고 있나 | — | 1건 | 팀 기준 Dropped 0건 |
| DynamoDB 쓰기 스로틀 / 시스템 오류 | 저장이 실패하나 | — | 1건 | 팀 기준 Dropped 0건. 발생하지 않으면 CloudWatch가 값을 보내지 않아 0으로 표시 |
| SQS 가장 오래된 메시지 (숫자·그래프) | writer가 밀리나 | 30초 | 60초 | 설정값 visibility timeout 60초. 넘으면 처리 중인 메시지가 다시 보여 중복 처리될 수 있음 |
| event Pod 재시작 (숫자·그래프) | OOM·probe 실패가 있나 | — | 1회 | 이벤트 10분 동안 재시작은 0이어야 정상 |
| 2분 넘게 Pending인 Pod | 노드 용량이 모자라나 | — | 1개 | Karpenter가 노드를 붙이는 데 걸리는 시간을 넘김(NodePool CPU 상한 등) |
| MemoryDB 엔진 CPU (그래프) | Redis가 한계인가 | 점선 70% | 점선 90% | **관례**. 팀 기준 없음 |

기준이 없는 패널(처리량, 성공 비율, 상태 코드, Redis 스크립트 시간, JVM 힙, SQS 대기 수, DynamoDB WCU, ALB·CloudFront·WAF, CPU·메모리, 노드 수)은 정해진 정상 범위가 없어 색을 넣지 않았다. 장애가 났을 때 원인을 좁히는 참고용이다.

- 운영값(event-api Pod 수, visibility timeout)이나 팀 기준이 바뀌면 `gen_dashboard.py`의 `ERR_5XX`·`P95`·`steps(...)` 값과 이 표를 같이 고친다.
- 이 기준은 장애 자동 판정(`prometheusrule-incidents.yaml`)에도 같은 숫자로 쓴다. 바꿀 때 둘 다 고친다.

## 장애 자동 판정

`prometheusrule-incidents.yaml`이 위 표와 같은 숫자로 장애를 판정해 Slack `#장애알림`과 Claude 자동 분석으로 보낸다(경보 목록·흐름은 `../incident-bridge/README.md`). CloudWatch 신호(DLQ·DynamoDB·SQS 메시지 나이)는 Prometheus에 없어 자동 판정하지 않고 이 대시보드의 "유실·적체 신호" 줄로 본다. 훈련용 규칙은 `drill/`에 있으며 kustomization에 넣지 않는다.

## 구성

- `prometheusrule-incidents.yaml`: 장애 판정 규칙(증상 기반) → Alertmanager → incident-bridge
- `servicemonitor-event-api.yaml`: `event` namespace의 event-api Service(`http` 포트) 수집. 외부 경로는 `/api`만 라우팅하므로 `/actuator`는 외부에 노출되지 않음
- `dashboards/desyp-event-service.json`: `gen_dashboard.py`로 생성. ConfigMap(`grafana_dashboard=1`)으로 등록되어 Grafana Pod가 재시작돼도 유지
- CloudWatch 데이터 소스와 읽기 전용 IAM(Pod Identity)은 `environments/dev/platform/grafana-cloudwatch.tf`, `monitoring-values.yaml`

## 적용·수정

```powershell
terraform "-chdir=environments/dev/platform" apply      # CloudWatch 데이터 소스·권한 (최초 1회)
kubectl apply -k k8s\monitoring\event-stack             # ServiceMonitor + 대시보드
```

대시보드 수정: Grafana 화면에서 고친 내용은 재시작 시 사라지므로 `gen_dashboard.py`를 고치고 JSON을 다시 생성한 뒤 `kubectl apply -k`.
