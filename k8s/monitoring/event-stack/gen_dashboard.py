#!/usr/bin/env python3
"""DesyP 이벤트 서비스 대시보드(JSON) 생성기.

  python3 gen_dashboard.py > dashboards/desyp-event-service.json

데이터 소스 uid: prometheus(kube-prometheus-stack 기본), cloudwatch(platform/monitoring-values.yaml).
CloudWatch 지표는 보통 1~3분 늦게 들어온다(제공자 수집 지연).

임계값 근거 표기 (README "패널별 목적과 임계값 근거"와 같은 내용)
  [팀 기준] docs/event-load-test-results.md 성능 기준: HTTP 실패율 1% 미만, Dropped 0건, p95 500ms 미만, p99 1,000ms 미만
  [설정값]  environments/dev/event-data/main.tf (SQS visibility_timeout 60초), environments/dev/event.env.example (EVENT_API_REPLICAS=3)
  [관례]    팀 기준이 없어 일반 운영 관례를 쓴 값 (MemoryDB 엔진 CPU 70%/90%)
  [실측]    같은 문서의 워밍업 후 5,000 RPS 결과 (p95 9.28ms, 실패 0)
"""
import json

NS = "event"
API_URI = '/api/event/entries'
QUEUE = "desyp-dev-event-entries"
DLQ = "desyp-dev-event-entries-dlq"
TABLE = "desyp-dev-event-entries"
MEMORYDB = "desyp-dev-event"

PROM = {"type": "prometheus", "uid": "prometheus"}
CW = {"type": "cloudwatch", "uid": "cloudwatch"}

_panels = []
_id = [0]
_y = [0]


def nid():
    _id[0] += 1
    return _id[0]


def row(title):
    _panels.append({"type": "row", "id": nid(), "title": title, "collapsed": False,
                    "gridPos": {"h": 1, "w": 24, "x": 0, "y": _y[0]}, "panels": []})
    _y[0] += 1


class Line:
    """한 줄에 패널을 왼쪽부터 채운다."""

    def __init__(self, h):
        self.h, self.x = h, 0

    def add(self, panel, w):
        panel["gridPos"] = {"h": self.h, "w": w, "x": self.x, "y": _y[0]}
        self.x += w
        _panels.append(panel)

    def end(self):
        _y[0] += self.h


def prom(expr, legend="", instant=False):
    t = {"datasource": PROM, "expr": expr, "legendFormat": legend, "range": not instant, "instant": instant}
    if "[10s]" in expr:
        t["interval"] = "1s"  # 1초 수집 지표는 1초 간격으로 그려야 순간 피크가 빠지지 않음
    return t


def cw(namespace, metric, dims, stat="Sum", region="default", exact=True, label=""):
    return {"datasource": CW, "queryMode": "Metrics", "metricQueryType": 0, "metricEditorMode": 0,
            "namespace": namespace, "metricName": metric, "dimensions": dims, "statistic": stat,
            "period": "60", "region": region, "matchExact": exact, "label": label, "id": "", "expression": ""}


def with_refids(targets):
    for i, t in enumerate(targets):
        t["refId"] = chr(ord("A") + i)
    return targets


def stat(title, targets, unit="short", desc="", thresholds=None, decimals=None, no_value=None):
    p = {"type": "stat", "id": nid(), "title": title, "description": desc,
         "datasource": targets[0]["datasource"], "targets": with_refids(targets),
         "fieldConfig": {"defaults": {"unit": unit, "color": {"mode": "thresholds"},
                                      "thresholds": {"mode": "absolute", "steps": thresholds or [
                                          {"color": "green", "value": None}]}},
                         "overrides": []},
         "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                     "colorMode": "value", "graphMode": "area", "textMode": "auto", "justifyMode": "auto"}}
    if decimals is not None:
        p["fieldConfig"]["defaults"]["decimals"] = decimals
    if no_value is not None:
        p["fieldConfig"]["defaults"]["noValue"] = no_value
    return p


def ts(title, targets, unit="short", desc="", stack=False, min0=True, lines=None):
    """lines: [(값, 색), ...] 기준선. 시리즈 색과 별개로 점선으로 그린다."""
    custom = {"drawStyle": "line", "lineWidth": 1, "fillOpacity": 10, "showPoints": "never",
              "spanNulls": True, "stacking": {"mode": "normal" if stack else "none", "group": "A"}}
    d = {"unit": unit, "custom": custom, "color": {"mode": "palette-classic"}}
    if min0:
        d["min"] = 0
    if lines:
        custom["thresholdsStyle"] = {"mode": "dashed"}
        d["thresholds"] = {"mode": "absolute", "steps": [{"color": "transparent", "value": None}] +
                           [{"color": c, "value": v} for v, c in lines]}
    return {"type": "timeseries", "id": nid(), "title": title, "description": desc,
            "datasource": targets[0]["datasource"], "targets": with_refids(targets),
            "fieldConfig": {"defaults": d, "overrides": []},
            "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


def steps(*pairs):
    """steps((None, "green"), (0.01, "red")) → Grafana 임계값 단계"""
    return [{"color": c, "value": v} for v, c in pairs]


# 응모 API 5xx: 빨강 1% = [팀 기준] HTTP 실패율 1% 미만. 주황 0.1% = [실측] 실패 0건이라 0.1%도 이미 평소와 다름
ERR_5XX = steps((None, "green"), (0.001, "orange"), (0.01, "red"))
# p95: 빨강 500ms = [팀 기준]. 주황 100ms = [실측] p95 9.28ms의 약 10배
P95 = steps((None, "green"), (0.1, "orange"), (0.5, "red"))
# 0이어야 정상인 유실 신호: 1건부터 빨강 = [팀 기준] Dropped 0건
ZERO = steps((None, "green"), (1, "red"))

# ------------------------------------------------------------------ 1. 응모 API
row("응모 API (event-api) — 앱 지표")
L = Line(5)
L.add(stat("응모 초당 요청 (지금 / 1초 최대)", [
    prom(f'sum(irate(desyp_entry_requests_total{{namespace="{NS}"}}[10s]))', "지금"),
    prom(f'max_over_time(sum(irate(desyp_entry_requests_total{{namespace="{NS}"}}[10s]))[$__range:1s])', "1초 최대", instant=True),
], "reqps",
    "결과와 무관한 전체 응모 요청 수. event-api 지표를 1초마다 수집하므로 1초 단위 값. "
    "1초 최대 = 지금 화면 시간 범위(오른쪽 위) 안에서 요청이 가장 많았던 1초. "
    "Pod마다 수집 시점이 조금씩 달라 ±1초 오차가 있음. 정확한 값은 이벤트 뒤 ALB 접근 로그(scripts/alb-peak.py)로 확인"), 4)
L.add(stat("응모 성공(created) 비율", [prom(
    f'sum(rate(desyp_entry_requests_total{{namespace="{NS}",outcome="created"}}[1m])) / sum(rate(desyp_entry_requests_total{{namespace="{NS}"}}[1m]))')],
    "percentunit", "rate_limited·closed·replayed는 실패가 아니라 정책 결과", decimals=1), 4)
L.add(stat("응모 API 5xx 비율", [prom(
    f'(sum(rate(http_server_requests_seconds_count{{namespace="{NS}",uri="{API_URI}",status=~"5.."}}[1m])) or vector(0)) / sum(rate(http_server_requests_seconds_count{{namespace="{NS}",uri="{API_URI}"}}[1m]))')],
    "percentunit", "주황 0.1% · 빨강 1%. 근거: 팀 부하 테스트 기준 HTTP 실패율 1% 미만, 실측 0%. 5xx가 없으면 0%, 응모 요청 자체가 없으면 No data",
    thresholds=ERR_5XX, decimals=2), 4)
L.add(stat("응모 API p95", [prom(
    f'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))')],
    "s", "주황 100ms · 빨강 500ms. 근거: 팀 기준 p95 500ms 미만, 실측 p95 9.28ms(5,000 RPS)", thresholds=P95,
    decimals=3), 4)
L.add(stat("마지막 접수 번호", [prom(f'max(desyp_entry_last_receipt{{namespace="{NS}"}})')], "none",
           "지금까지 발급한 마지막 접수 번호"), 4)
L.add(stat("event-api 준비 Pod", [prom(
    f'max(kube_deployment_status_replicas_available{{namespace="{NS}",deployment="event-api"}})', instant=True)], "none",
    "빨강 2개 미만(1개가 죽으면 응모 중단) · 주황 3개 미만 · 초록 3개 이상. 근거: event.env EVENT_API_REPLICAS=3(본 이벤트 운영값). 운영값을 바꾸면 이 기준도 바꿀 것",
    thresholds=steps((None, "red"), (2, "orange"), (3, "green"))), 4)
L.end()

L = Line(8)
L.add(ts("응모 결과별 초당 요청 (1초 단위)", [prom(f'sum by (outcome) (irate(desyp_entry_requests_total{{namespace="{NS}"}}[10s]))',
                                   "{{outcome}}")], "reqps",
         "created(접수) / replayed(재요청) / rate_limited / closed(기간 외) / invalid / error", stack=True), 8)
L.add(ts("응모 API 응답 시간", [
    prom(f'histogram_quantile(0.50, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p50"),
    prom(f'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p95"),
    prom(f'histogram_quantile(0.99, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p99"),
], "s", "주황 점선 500ms = p95 기준, 빨간 점선 1s = p99 기준 (팀 부하 테스트 기준)",
    lines=[(0.5, "orange"), (1, "red")]), 8)
L.add(ts("HTTP 상태 코드별 (/api)", [prom(
    f'sum by (status) (irate(http_server_requests_seconds_count{{namespace="{NS}",uri=~"/api/.*"}}[10s]))', "{{status}}")],
    "reqps", stack=True), 8)
L.end()

L = Line(7)
L.add(ts("Redis(MemoryDB) 응모 스크립트 시간", [
    prom(f'histogram_quantile(0.95, sum by (le) (rate(desyp_entry_redis_script_seconds_bucket{{namespace="{NS}"}}[1m])))', "p95"),
    prom(f'histogram_quantile(0.99, sum by (le) (rate(desyp_entry_redis_script_seconds_bucket{{namespace="{NS}"}}[1m])))', "p99"),
], "s"), 8)
L.add(ts("event-api Pod별 처리량", [prom(
    f'sum by (pod) (irate(http_server_requests_seconds_count{{namespace="{NS}",uri=~"/api/.*"}}[10s]))', "{{pod}}")],
    "reqps", "Pod 간 부하 분산 확인"), 8)
L.add(ts("JVM 힙 사용량", [
    prom(f'sum by (pod) (jvm_memory_used_bytes{{namespace="{NS}",area="heap"}})', "heap {{pod}}"),
], "bytes"), 8)
L.end()

# ------------------------------------------------------------------ 2. 파이프라인
row("파이프라인 — relay → SQS → writer → DynamoDB (CloudWatch는 1~3분 지연)")
L = Line(5)
L.add(stat("DLQ 메시지", [cw("AWS/SQS", "ApproximateNumberOfMessagesVisible", {"QueueName": [DLQ]}, "Maximum")],
           "none", "1건부터 빨강. 근거: 팀 기준 Dropped 0건. 처리에 반복 실패한 응모가 쌓이는 곳", thresholds=ZERO), 4)
L.add(stat("DynamoDB 쓰기 스로틀", [cw("AWS/DynamoDB", "WriteThrottleEvents", {"TableName": [TABLE]}, "Sum")],
           "none", "1건부터 빨강. 근거: 팀 기준 Dropped 0건. 스로틀이 없으면 CloudWatch가 값을 보내지 않아 0으로 표시",
           thresholds=ZERO, no_value="0"), 4)
L.add(stat("DynamoDB 시스템 오류", [cw("AWS/DynamoDB", "SystemErrors", {"TableName": [TABLE], "Operation": ["*"]}, "Sum", exact=False)],
           "none", "1건부터 빨강. 근거: 팀 기준 Dropped 0건. 오류가 없으면 값이 없어 0으로 표시", thresholds=ZERO, no_value="0"), 4)
L.add(stat("SQS 가장 오래된 메시지", [cw("AWS/SQS", "ApproximateAgeOfOldestMessage", {"QueueName": [QUEUE]}, "Maximum")],
           "s", "주황 30초 · 빨강 60초. 근거: SQS visibility timeout 60초(event-data/main.tf). 넘으면 처리 중인 메시지가 다시 보여 중복 처리될 수 있음",
           thresholds=steps((None, "green"), (30, "orange"), (60, "red"))), 4)
L.add(stat("event Pod 재시작 (10분)", [prom(
    f'sum(increase(kube_pod_container_status_restarts_total{{namespace="{NS}"}}[10m])) or vector(0)', instant=True)],
    "none", "1회부터 빨강. 근거: 이벤트 10분 동안 재시작은 0이어야 정상. OOM·probe 실패를 확인할 것",
    thresholds=steps((None, "green"), (0.5, "red")), decimals=0), 4)  # increase()는 0.98처럼 소수가 나올 수 있어 0.5로 판정
L.add(stat("2분 넘게 Pending인 Pod", [prom(
    f'count((time() - kube_pod_created{{namespace="{NS}"}}) > 120 and on (namespace, pod) (kube_pod_status_phase{{namespace="{NS}",phase="Pending"}} == 1)) or vector(0)', instant=True)],
    "none", "1개부터 빨강. 근거: 2분 넘게 자리를 못 잡으면 Karpenter 노드 용량 부족(NodePool CPU 상한 등)", thresholds=ZERO, decimals=0), 4)
L.end()

L = Line(8)
L.add(ts("SQS 대기 메시지", [
    cw("AWS/SQS", "ApproximateNumberOfMessagesVisible", {"QueueName": [QUEUE]}, "Maximum", label="entries 대기"),
    cw("AWS/SQS", "ApproximateNumberOfMessagesVisible", {"QueueName": [DLQ]}, "Maximum", label="DLQ"),
], "none", "writer가 따라가지 못하면 대기 수가 쌓임. DLQ는 0이어야 정상"), 8)
L.add(ts("SQS 가장 오래된 메시지 나이", [
    cw("AWS/SQS", "ApproximateAgeOfOldestMessage", {"QueueName": [QUEUE]}, "Maximum", label="entries"),
], "s", "주황 점선 30초 · 빨간 점선 60초 (SQS visibility timeout 60초)", lines=[(30, "orange"), (60, "red")]), 8)
L.add(ts("SQS 송신·삭제(처리) 수/분", [
    cw("AWS/SQS", "NumberOfMessagesSent", {"QueueName": [QUEUE]}, "Sum", label="송신(relay)"),
    cw("AWS/SQS", "NumberOfMessagesDeleted", {"QueueName": [QUEUE]}, "Sum", label="삭제(writer 처리 완료)"),
], "none"), 8)
L.end()

L = Line(8)
L.add(ts("DynamoDB 쓰기 용량·스로틀", [
    cw("AWS/DynamoDB", "ConsumedWriteCapacityUnits", {"TableName": [TABLE]}, "Sum", label="소비 WCU/분"),
    cw("AWS/DynamoDB", "WriteThrottleEvents", {"TableName": [TABLE]}, "Sum", label="쓰기 스로틀"),
    cw("AWS/DynamoDB", "SystemErrors", {"TableName": [TABLE], "Operation": ["*"]}, "Sum", exact=False, label="시스템 오류 ${PROP('Dim.Operation')}"),
], "none", "온디맨드 테이블. 스로틀·시스템 오류는 0이어야 정상"), 8)
L.add(ts("MemoryDB 엔진 CPU·연결", [
    cw("AWS/MemoryDB", "EngineCPUUtilization", {"ClusterName": [MEMORYDB], "NodeName": ["*"]}, "Maximum", exact=False,
       label="엔진 CPU % ${PROP('Dim.NodeName')}"),
], "percent", "주황 점선 70% · 빨간 점선 90%. 근거: 팀 기준이 없어 일반 운영 관례값 사용(근거가 가장 약함, 부하 테스트 실측으로 보정 필요)",
    lines=[(70, "orange"), (90, "red")]), 8)
L.add(ts("relay·writer 실행 Pod / KEDA 목표", [
    prom(f'max by (deployment) (kube_deployment_status_replicas_available{{namespace="{NS}",deployment=~"relay|writer"}})', "{{deployment}} 실행"),
    prom(f'max by (horizontalpodautoscaler) (kube_horizontalpodautoscaler_status_desired_replicas{{namespace="{NS}"}})', "{{horizontalpodautoscaler}} 목표"),
], "none", "KEDA HPA 목표와 실제 실행 수가 오래 벌어지면 노드 부족(Karpenter) 의심"), 8)
L.end()

# ------------------------------------------------------------------ 3. 입구
row("입구 — CloudFront → WAF → ALB (CloudWatch는 1~3분 지연)")
L = Line(8)
L.add(ts("ALB 요청·5xx (분당)", [
    cw("AWS/ApplicationELB", "RequestCount", {"LoadBalancer": ["*"]}, "Sum", exact=False, label="요청 ${PROP('Dim.LoadBalancer')}"),
    cw("AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", {"LoadBalancer": ["*"]}, "Sum", exact=False, label="대상 5xx ${PROP('Dim.LoadBalancer')}"),
    cw("AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count", {"LoadBalancer": ["*"]}, "Sum", exact=False, label="ALB 5xx ${PROP('Dim.LoadBalancer')}"),
], "none", "ELB 5xx는 대상(Pod) 부족·연결 실패"), 8)
L.add(ts("ALB 대상 응답 시간 p95", [
    cw("AWS/ApplicationELB", "TargetResponseTime", {"LoadBalancer": ["*"]}, "p95", exact=False, label="${PROP('Dim.LoadBalancer')}"),
], "s"), 8)
L.add(ts("CloudFront 요청·오류율 / WAF 차단", [
    cw("AWS/CloudFront", "Requests", {"DistributionId": ["*"], "Region": ["Global"]}, "Sum", "us-east-1", exact=False, label="요청 ${PROP('Dim.DistributionId')}"),
    cw("AWS/CloudFront", "5xxErrorRate", {"DistributionId": ["*"], "Region": ["Global"]}, "Average", "us-east-1", exact=False, label="5xx % ${PROP('Dim.DistributionId')}"),
    cw("AWS/WAFV2", "BlockedRequests", {"WebACL": ["*"], "Rule": ["ALL"]}, "Sum", "us-east-1", exact=False, label="WAF 차단 ${PROP('Dim.WebACL')}"),
], "none", "CloudFront·WAF(CloudFront 범위) 지표는 us-east-1에 기록됨"), 8)
L.end()

# ------------------------------------------------------------------ 4. 자원
row("자원 — Pod·노드 (Karpenter 포함)")
L = Line(8)
L.add(ts("event Pod CPU 사용량", [prom(
    f'sum by (pod) (rate(container_cpu_usage_seconds_total{{namespace="{NS}",container!=""}}[2m]))', "{{pod}}")],
    "none", "코어 단위. event-api 요청값 1코어/Pod"), 8)
L.add(ts("event Pod 메모리(working set)", [prom(
    f'sum by (pod) (container_memory_working_set_bytes{{namespace="{NS}",container!=""}})', "{{pod}}")], "bytes"), 8)
L.add(ts("event Pod 재시작(10분 증가)", [prom(
    f'sum by (pod) (increase(kube_pod_container_status_restarts_total{{namespace="{NS}"}}[10m]))', "{{pod}}")],
    "none", "빨간 점선 1회. 0이 아니면 OOM·probe 실패 확인", lines=[(1, "red")]), 8)
L.end()

L = Line(8)
L.add(ts("노드 수 (노드 풀별)", [prom(
    'count by (nodepool) (label_replace(label_replace(max by (node, label_karpenter_sh_nodepool) (kube_node_labels), "nodepool", "$1", "label_karpenter_sh_nodepool", "(.+)"), "nodepool", "고정 노드 그룹", "label_karpenter_sh_nodepool", ""))', "{{nodepool}}")],
    "none", "고정 노드 그룹 = EKS 관리형 노드 그룹(모니터링 등), event-on-demand = Karpenter(이벤트 워크로드)"), 8)
L.add(ts("노드 CPU 사용률", [prom(
    '1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[2m]))', "{{instance}}")], "percentunit"), 8)
L.add(ts("Pending Pod", [prom(
    'sum by (namespace) (kube_pod_status_phase{phase="Pending"}) > 0', "{{namespace}}")],
    "none", "오래 남아 있으면 노드 용량 부족"), 8)
L.end()

dashboard = {
    "uid": "desyp-event-service",
    "title": "DesyP 이벤트 서비스",
    "tags": ["desyp", "event"],
    "timezone": "browser",
    "schemaVersion": 39,
    "version": 1,
    "editable": True,
    "refresh": "5s",
    "time": {"from": "now-30m", "to": "now"},
    "panels": _panels,
    "templating": {"list": []},
    "annotations": {"list": [{
        "builtIn": 1, "datasource": {"type": "grafana", "uid": "-- Grafana --"}, "enable": True, "hide": True,
        "iconColor": "rgba(0, 211, 255, 1)", "name": "Annotations & Alerts", "type": "dashboard"}]},
    "description": "응모 API(앱 지표) · 파이프라인(SQS·DynamoDB·MemoryDB) · 입구(CloudFront·WAF·ALB) · 자원(Pod·노드). infra/k8s/monitoring/event-stack/gen_dashboard.py로 생성",
}

if __name__ == "__main__":
    print(json.dumps(dashboard, ensure_ascii=False, indent=1))
