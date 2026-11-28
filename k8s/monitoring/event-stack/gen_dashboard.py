#!/usr/bin/env python3
"""DesyP 이벤트 서비스 대시보드(JSON) 생성기.

  python3 gen_dashboard.py > dashboards/desyp-event-service.json

데이터 소스 uid: prometheus(kube-prometheus-stack 기본), cloudwatch(platform/monitoring-values.yaml).
CloudWatch 지표는 보통 1~3분 늦게 들어온다(제공자 수집 지연).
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
    return t


def cw(namespace, metric, dims, stat="Sum", region="default", exact=True, label=""):
    return {"datasource": CW, "queryMode": "Metrics", "metricQueryType": 0, "metricEditorMode": 0,
            "namespace": namespace, "metricName": metric, "dimensions": dims, "statistic": stat,
            "period": "60", "region": region, "matchExact": exact, "label": label, "id": "", "expression": ""}


def with_refids(targets):
    for i, t in enumerate(targets):
        t["refId"] = chr(ord("A") + i)
    return targets


def stat(title, targets, unit="short", desc="", thresholds=None, decimals=None):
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
    return p


def ts(title, targets, unit="short", desc="", stack=False, min0=True):
    custom = {"drawStyle": "line", "lineWidth": 1, "fillOpacity": 10, "showPoints": "never",
              "spanNulls": True, "stacking": {"mode": "normal" if stack else "none", "group": "A"}}
    d = {"unit": unit, "custom": custom, "color": {"mode": "palette-classic"}}
    if min0:
        d["min"] = 0
    return {"type": "timeseries", "id": nid(), "title": title, "description": desc,
            "datasource": targets[0]["datasource"], "targets": with_refids(targets),
            "fieldConfig": {"defaults": d, "overrides": []},
            "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


RED = [{"color": "green", "value": None}, {"color": "orange", "value": 0.01}, {"color": "red", "value": 0.05}]

# ------------------------------------------------------------------ 1. 응모 API
row("응모 API (event-api) — 앱 지표")
L = Line(5)
L.add(stat("응모 처리량", [prom(f'sum(rate(desyp_entry_requests_total{{namespace="{NS}"}}[1m]))')], "reqps",
           "결과와 무관한 전체 응모 요청 수/초"), 4)
L.add(stat("응모 성공(created) 비율", [prom(
    f'sum(rate(desyp_entry_requests_total{{namespace="{NS}",outcome="created"}}[1m])) / sum(rate(desyp_entry_requests_total{{namespace="{NS}"}}[1m]))')],
    "percentunit", "rate_limited·closed·replayed는 실패가 아니라 정책 결과", decimals=1), 4)
L.add(stat("응모 API 5xx 비율", [prom(
    f'(sum(rate(http_server_requests_seconds_count{{namespace="{NS}",uri="{API_URI}",status=~"5.."}}[1m])) or vector(0)) / sum(rate(http_server_requests_seconds_count{{namespace="{NS}",uri="{API_URI}"}}[1m]))')],
    "percentunit", "5xx가 한 건도 없으면 0%, 응모 요청 자체가 없으면 No data", thresholds=RED, decimals=2), 4)
L.add(stat("응모 API p95", [prom(
    f'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))')],
    "s", thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 0.3}, {"color": "red", "value": 1}],
    decimals=3), 4)
L.add(stat("마지막 접수 번호", [prom(f'max(desyp_entry_last_receipt{{namespace="{NS}"}})')], "none",
           "지금까지 발급한 마지막 접수 번호"), 4)
L.add(stat("event-api 준비 Pod", [prom(
    f'max(kube_deployment_status_replicas_available{{namespace="{NS}",deployment="event-api"}})', instant=True)], "none",
    thresholds=[{"color": "red", "value": None}, {"color": "orange", "value": 1}, {"color": "green", "value": 2}]), 4)
L.end()

L = Line(8)
L.add(ts("응모 결과별 처리량", [prom(f'sum by (outcome) (rate(desyp_entry_requests_total{{namespace="{NS}"}}[1m]))',
                                   "{{outcome}}")], "reqps",
         "created(접수) / replayed(재요청) / rate_limited / closed(기간 외) / invalid / error", stack=True), 8)
L.add(ts("응모 API 응답 시간", [
    prom(f'histogram_quantile(0.50, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p50"),
    prom(f'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p95"),
    prom(f'histogram_quantile(0.99, sum by (le) (rate(http_server_requests_seconds_bucket{{namespace="{NS}",uri="{API_URI}"}}[1m])))', "p99"),
], "s"), 8)
L.add(ts("HTTP 상태 코드별 (/api)", [prom(
    f'sum by (status) (rate(http_server_requests_seconds_count{{namespace="{NS}",uri=~"/api/.*"}}[1m]))', "{{status}}")],
    "reqps", stack=True), 8)
L.end()

L = Line(7)
L.add(ts("Redis(MemoryDB) 응모 스크립트 시간", [
    prom(f'histogram_quantile(0.95, sum by (le) (rate(desyp_entry_redis_script_seconds_bucket{{namespace="{NS}"}}[1m])))', "p95"),
    prom(f'histogram_quantile(0.99, sum by (le) (rate(desyp_entry_redis_script_seconds_bucket{{namespace="{NS}"}}[1m])))', "p99"),
], "s"), 8)
L.add(ts("event-api Pod별 처리량", [prom(
    f'sum by (pod) (rate(http_server_requests_seconds_count{{namespace="{NS}",uri=~"/api/.*"}}[1m]))', "{{pod}}")],
    "reqps", "Pod 간 부하 분산 확인"), 8)
L.add(ts("JVM 힙 사용량", [
    prom(f'sum by (pod) (jvm_memory_used_bytes{{namespace="{NS}",area="heap"}})', "heap {{pod}}"),
], "bytes"), 8)
L.end()

# ------------------------------------------------------------------ 2. 파이프라인
row("파이프라인 — relay → SQS → writer → DynamoDB (CloudWatch는 1~3분 지연)")
L = Line(8)
L.add(ts("SQS 대기 메시지", [
    cw("AWS/SQS", "ApproximateNumberOfMessagesVisible", {"QueueName": [QUEUE]}, "Maximum", label="entries 대기"),
    cw("AWS/SQS", "ApproximateNumberOfMessagesVisible", {"QueueName": [DLQ]}, "Maximum", label="DLQ"),
], "none", "writer가 따라가지 못하면 대기 수가 쌓임. DLQ는 0이어야 정상"), 8)
L.add(ts("SQS 가장 오래된 메시지 나이", [
    cw("AWS/SQS", "ApproximateAgeOfOldestMessage", {"QueueName": [QUEUE]}, "Maximum", label="entries"),
], "s"), 8)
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
], "percent"), 8)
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
    "none", "0이 아니면 OOM·probe 실패 확인"), 8)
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
    "refresh": "10s",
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
