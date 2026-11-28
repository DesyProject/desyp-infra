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

## 구성

- `servicemonitor-event-api.yaml`: `event` namespace의 event-api Service(`http` 포트) 수집. 외부 경로는 `/api`만 라우팅하므로 `/actuator`는 외부에 노출되지 않음
- `dashboards/desyp-event-service.json`: `gen_dashboard.py`로 생성. ConfigMap(`grafana_dashboard=1`)으로 등록되어 Grafana Pod가 재시작돼도 유지
- CloudWatch 데이터 소스와 읽기 전용 IAM(Pod Identity)은 `environments/dev/platform/grafana-cloudwatch.tf`, `monitoring-values.yaml`

## 적용·수정

```powershell
terraform "-chdir=environments/dev/platform" apply      # CloudWatch 데이터 소스·권한 (최초 1회)
kubectl apply -k k8s\monitoring\event-stack             # ServiceMonitor + 대시보드
```

대시보드 수정: Grafana 화면에서 고친 내용은 재시작 시 사라지므로 `gen_dashboard.py`를 고치고 JSON을 다시 생성한 뒤 `kubectl apply -k`.
