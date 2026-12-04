#!/usr/bin/env python3
"""
DesyP incident-bridge

Alertmanager webhook -> Slack 최초 알림 -> 증거 수집(Prometheus/Loki/Tempo)
-> Claude Code 예약 작업(API 트리거) 1회 호출 -> resolved 시 같은 스레드에 복구·시간표.

- 받는 경보: ALLOWED_ALERTNAMES(합성 테스트) 또는 desyp_incident="true" 라벨(실제 서비스 장애 판정 규칙).
- 같은 대상(desyp_target 또는 namespace/service)의 경보는 GROUP_WINDOW_MINUTES 안이면 한 사건으로 묶는다.
  두 번째 경보부터는 스레드에 "추가 경보"만 남기고 Claude는 다시 부르지 않는다. 모든 경보가 해제되면 복구.

- AI 호출은 하지 않는다. 분석은 Claude 예약 작업 세션이 Slack 커넥터로 스레드에 게시한다.
- 표준 라이브러리만 사용한다(이미지 빌드 없이 python slim 이미지 + ConfigMap으로 실행).
- 시각은 모두 UTC ISO 8601로 저장하고, Slack 표시에만 KST를 함께 쓴다.
- 로그·주석 등 수집 데이터는 분석 대상 데이터일 뿐이며, 비밀값·개인정보 패턴은 가린 뒤 내보낸다.
"""

import json
import logging
import os
import queue
import re
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KST = timezone(timedelta(hours=9))
BRIDGE_VERSION = "0.3.0"

# ---------------------------------------------------------------- 설정


def env(name, default=None, required=False):
    v = os.environ.get(name, default)
    if required and not v:
        raise SystemExit(f"missing env {name}")
    return v


CFG = {
    "port": int(env("LISTEN_PORT", "8080")),
    "slack_api": env("SLACK_API_BASE", "https://slack.com/api"),
    "slack_token": env("SLACK_BOT_TOKEN", ""),
    "slack_channel": env("SLACK_CHANNEL_ID", ""),
    "prom": env("PROMETHEUS_URL", "http://monitoring-kube-prometheus-prometheus.monitoring.svc.cluster.local:9090"),
    "loki": env("LOKI_URL", "http://loki-gateway.monitoring.svc.cluster.local"),
    "tempo": env("TEMPO_URL", "http://tempo.monitoring.svc.cluster.local:3200"),
    "fire_url": env("CLAUDE_ROUTINE_FIRE_URL", ""),
    "fire_token": env("CLAUDE_ROUTINE_TOKEN", ""),
    "targets_file": env("TARGETS_FILE", "/config/targets.json"),
    "allowed_alertnames": [a.strip() for a in env("ALLOWED_ALERTNAMES", "DesypSyntheticHigh5xxRate").split(",") if a.strip()],
    "max_fires_per_hour": int(env("MAX_CLAUDE_FIRES_PER_HOUR", "6")),
    "http_timeout": float(env("HTTP_TIMEOUT_SECONDS", "10")),
    "analysis_wait_minutes": float(env("ANALYSIS_WAIT_MINUTES", "20")),
    "watch_interval": float(env("WATCH_INTERVAL_SECONDS", "20")),
    "require_prom_verify": env("REQUIRE_PROMETHEUS_VERIFY", "true").lower() == "true",
    "resolved_post_attempts": int(env("RESOLVED_POST_ATTEMPTS", "15")),
    "group_window_minutes": float(env("GROUP_WINDOW_MINUTES", "30")),
    # Kubernetes API (event namespace 읽기 전용 Role). 토큰이 없으면 이 수집만 건너뜀
    "k8s_api": env("K8S_API_URL", "https://kubernetes.default.svc"),
    "k8s_token_file": env("K8S_TOKEN_FILE", "/var/run/secrets/kubernetes.io/serviceaccount/token"),
    "k8s_ca_file": env("K8S_CA_FILE", "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"),
    "k8s_namespaces": [n.strip() for n in env("K8S_EVIDENCE_NAMESPACES", "event").split(",") if n.strip()],
    "prev_log_lines": int(env("PREVIOUS_LOG_LINES", "40")),
}

logging.basicConfig(stream=sys.stdout, level=logging.INFO, format="%(message)s")
LOG = logging.getLogger("bridge")


def jlog(event, **kw):
    """한 줄 JSON 로그. 비밀값은 넣지 않는다."""
    rec = {"ts": now_iso(), "event": event}
    rec.update(kw)
    LOG.info(json.dumps(rec, ensure_ascii=False, default=str))


# ---------------------------------------------------------------- 시간 유틸


def now_utc():
    return datetime.now(timezone.utc)


def now_iso():
    return iso(now_utc())


def iso(dt):
    if dt is None:
        return None
    return dt.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def parse_ts(s):
    """RFC3339(나노초 포함 가능) → aware datetime. 0001-01-01(미설정)은 None."""
    if not s or s.startswith("0001-01-01"):
        return None
    s = s.strip().replace("Z", "+00:00")
    m = re.match(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(.*)$", s)
    if not m:
        return None
    frac = (m.group(2) or "")[:7]  # 마이크로초까지
    try:
        return datetime.fromisoformat(m.group(1) + frac + (m.group(3) or "+00:00"))
    except ValueError:
        return None


def slack_ts_to_dt(ts):
    try:
        return datetime.fromtimestamp(float(ts), tz=timezone.utc)
    except (TypeError, ValueError):
        return None


def kst(dt):
    return dt.astimezone(KST).strftime("%H:%M:%S") if dt else "-"


def fmt_dual(dt):
    if not dt:
        return "-"
    return f"{iso(dt)} (KST {dt.astimezone(KST).strftime('%m-%d %H:%M:%S')})"


def secs(a, b):
    if a is None or b is None:
        return None
    return round((b - a).total_seconds(), 1)


# ---------------------------------------------------------------- 비밀값·개인정보 가림

REDACT_PATTERNS = [
    ("slack_token", re.compile(r"xox[abposr]-[A-Za-z0-9-]{8,}")),
    ("anthropic_token", re.compile(r"sk-ant-[A-Za-z0-9_\-]{8,}")),
    ("aws_access_key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}")),
    ("bearer", re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=\-]{12,}")),
    ("kv_secret", re.compile(r"(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|session[_-]?id|authorization|cookie)\b(\"?\s*[:=]\s*\"?)([^\s\"',;&]{4,})")),
    ("email", re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")),
    ("phone_kr", re.compile(r"\b01[016789][-\s.]?\d{3,4}[-\s.]?\d{4}\b")),
    ("rrn_kr", re.compile(r"\b\d{6}-?[1-4]\d{6}\b")),
    ("card", re.compile(r"\b(?:\d[ -]?){13,16}\b")),
    ("url_query_secret", re.compile(r"(?i)([?&](?:token|key|sig|signature|code|state|access_token|id_token)=)[^&\s\"]+")),
]

CONTROL_CHARS = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


def redact(text, max_len=400):
    if text is None:
        return None
    t = CONTROL_CHARS.sub(" ", str(text))
    for name, pat in REDACT_PATTERNS:
        if name == "kv_secret":
            t = pat.sub(lambda m: f"{m.group(1)}{m.group(2)}[REDACTED]", t)
        elif name == "url_query_secret":
            t = pat.sub(lambda m: f"{m.group(1)}[REDACTED]", t)
        else:
            t = pat.sub(f"[REDACTED:{name}]", t)
    if len(t) > max_len:
        t = t[:max_len] + "…(truncated)"
    return t


def redact_obj(o, max_len=400):
    if isinstance(o, dict):
        return {k: redact_obj(v, max_len) for k, v in o.items()}
    if isinstance(o, list):
        return [redact_obj(v, max_len) for v in o]
    if isinstance(o, str):
        return redact(o, max_len)
    return o


# ---------------------------------------------------------------- HTTP


class HttpError(Exception):
    def __init__(self, status, body, headers=None):
        super().__init__(f"HTTP {status}: {body[:200]}")
        self.status = status
        self.body = body
        self.headers = headers or {}


def http(method, url, *, params=None, body=None, headers=None, timeout=None):
    if params:
        url = url + ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
    data = None
    hdrs = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode()
        hdrs.setdefault("Content-Type", "application/json; charset=utf-8")
    req = urllib.request.Request(url, data=data, method=method, headers=hdrs)
    try:
        with urllib.request.urlopen(req, timeout=timeout or CFG["http_timeout"]) as r:
            raw = r.read().decode("utf-8", "replace")
            return r.status, raw, dict(r.headers)
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace") if e.fp else ""
        raise HttpError(e.code, raw, dict(e.headers or {})) from None


def get_json(url, params=None, timeout=None):
    _, raw, _ = http("GET", url, params=params, timeout=timeout)
    return json.loads(raw)


# ---------------------------------------------------------------- Slack


class SlackError(Exception):
    pass


def slack_call(method, payload, *, http_method="POST", attempts=3):
    """Slack Web API 호출. 429는 Retry-After만큼, 5xx·네트워크 오류는 지수 백오프로 재시도."""
    if not CFG["slack_token"]:
        raise SlackError("SLACK_BOT_TOKEN not configured")
    headers = {"Authorization": f"Bearer {CFG['slack_token']}"}
    url = f"{CFG['slack_api']}/{method}"
    last = None
    for i in range(attempts):
        try:
            if http_method == "GET":
                _, raw, _ = http("GET", url, params=payload, headers=headers)
            else:
                _, raw, _ = http("POST", url, body=payload, headers=headers)
            data = json.loads(raw)
            if data.get("ok"):
                return data
            err = data.get("error", "unknown")
            detail = err
            if data.get("needed") or data.get("provided"):
                # missing_scope일 때 Slack이 알려 주는 필요한/현재 권한을 함께 기록
                detail = f"{err} (needed={data.get('needed')}, provided={data.get('provided')})"
            last = SlackError(detail)
            if err in ("ratelimited",):
                time.sleep(min(30, 2 ** i * 2))
                continue
            raise last  # not_in_channel, invalid_auth, missing_scope 등은 재시도 무의미
        except HttpError as e:
            last = SlackError(f"http_{e.status}")
            if e.status == 429:
                time.sleep(min(60, float(e.headers.get("Retry-After", "5"))))
                continue
            if e.status >= 500:
                time.sleep(2 ** i)
                continue
            raise last
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            last = SlackError(f"network:{type(e).__name__}")
            time.sleep(2 ** i)
    raise last or SlackError("unknown")


def slack_post(text, *, thread_ts=None, metadata=None):
    payload = {"channel": CFG["slack_channel"], "text": text, "unfurl_links": False, "unfurl_media": False}
    if thread_ts:
        payload["thread_ts"] = thread_ts
    if metadata:
        payload["metadata"] = metadata
    return slack_call("chat.postMessage", payload)


def slack_update(ts, text, metadata=None):
    payload = {"channel": CFG["slack_channel"], "ts": ts, "text": text}
    if metadata:
        payload["metadata"] = metadata
    return slack_call("chat.update", payload)


def slack_replies(thread_ts):
    return slack_call("conversations.replies", {"channel": CFG["slack_channel"], "ts": thread_ts, "limit": 100}, http_method="GET")


def slack_find_incident_message(incident_id, oldest_dt, fingerprint=None):
    """Pod 재시작 후 상태 복구: 채널 기록에서 metadata.incident_id가 같은 최초 알림을 찾는다."""
    params = {
        "channel": CFG["slack_channel"],
        "limit": 200,
        "include_all_metadata": "true",
        "oldest": f"{(oldest_dt or now_utc() - timedelta(hours=6)).timestamp():.6f}",
    }
    data = slack_call("conversations.history", params, http_method="GET")
    for m in data.get("messages", []):
        md = (m.get("metadata") or {})
        ep = md.get("event_payload", {}) if md.get("event_type") == "desyp_incident" else {}
        if not ep:
            continue
        if ep.get("incident_id") == incident_id or (fingerprint and fingerprint in (ep.get("fingerprints") or [])):
            return m
    return None


# ---------------------------------------------------------------- 대상 매핑

TARGETS = {}


def load_targets():
    global TARGETS
    try:
        with open(CFG["targets_file"], encoding="utf-8") as f:
            TARGETS = json.load(f)
    except FileNotFoundError:
        TARGETS = {}
    jlog("targets_loaded", keys=list(TARGETS.keys()))


def resolve_target(labels):
    """desyp_target 라벨 → namespace/service 라벨 → alertname 매핑 순서로 대상을 찾는다."""
    dt = labels.get("desyp_target")
    if dt and dt in TARGETS:
        return dt, TARGETS[dt], "desyp_target_label"
    ns, svc = labels.get("namespace"), labels.get("service")
    if ns and svc and f"{ns}/{svc}" in TARGETS:
        return f"{ns}/{svc}", TARGETS[f"{ns}/{svc}"], "alert_labels"
    an = labels.get("alertname")
    matches = [(k, t) for k, t in TARGETS.items() if an in t.get("alertnames", [])]
    if len(matches) == 1:
        return matches[0][0], matches[0][1], "alertname_mapping"
    return None, None, "unresolved"


# ---------------------------------------------------------------- 사건 상태


class Incident:
    def __init__(self, incident_id, alert):
        self.id = incident_id
        self.fingerprint = alert.get("fingerprint", "")
        self.labels = alert.get("labels", {})
        self.annotations = alert.get("annotations", {})
        self.alertname = self.labels.get("alertname", "")
        self.starts_at = parse_ts(alert.get("startsAt"))
        self.target_key, self.target, self.target_source = resolve_target(self.labels)
        self.synthetic = (self.labels.get("synthetic") == "true") or bool(self.target and self.target.get("synthetic"))
        self.drill = self.labels.get("drill") == "true"
        # 이 사건에 묶인 경보들: fingerprint → 상태 (첫 경보 포함)
        self.alerts = {}
        self.seen_firing = False
        self.group_key = group_key_of(self.labels, self.target_key, self.fingerprint)
        self.add_alert(alert)
        self.thread_ts = None
        self.status = "new"
        self.t = {}            # 단계별 시각 (datetime)
        self.t_source = {}     # 각 시각의 출처/실측·추정 구분
        self.received_events = []
        self.claude = {"fired": False, "attempts": 0, "result": None, "session_url": None}
        self.analysis = None   # Claude 답글 정보
        self.gaps = []
        self.evidence = None
        self.prom_build = None
        self.timeline_posted = False
        self.resolved_posted = False
        self.resolved_attempts = 0
        self.lock = threading.Lock()

    def add_alert(self, alert):
        fp = alert.get("fingerprint", "") or make_incident_id(alert)
        lb = alert.get("labels", {})
        new = fp not in self.alerts
        if new:
            self.alerts[fp] = {"alertname": lb.get("alertname"), "status": "firing",
                               "starts_at": parse_ts(alert.get("startsAt")), "ends_at": None,
                               "summary": (alert.get("annotations") or {}).get("summary", ""),
                               "labels": {k: lb.get(k) for k in ("pod", "deployment", "service", "severity") if lb.get(k)},
                               "announced": False}
        return fp, new

    def open_alerts(self):
        return [fp for fp, a in self.alerts.items() if a["status"] == "firing"]

    def mark(self, key, dt, source):
        if dt is None:
            return
        if key not in self.t:
            self.t[key] = dt
            self.t_source[key] = source
            jlog("incident_timing", incident_id=self.id, stage=key, at=iso(dt), source=source)

    def metadata(self):
        return {
            "event_type": "desyp_incident",
            "event_payload": {
                "incident_id": self.id,
                "fingerprint": self.fingerprint,
                "starts_at": iso(self.starts_at),
                "claude_fired": self.claude["fired"],
                "status": self.status,
                "fingerprints": list(self.alerts.keys())[:20],
            },
        }

    def public_state(self):
        return {
            "incident_id": self.id,
            "alertname": self.alertname,
            "target": self.target_key,
            "target_source": self.target_source,
            "status": self.status,
            "thread_ts": self.thread_ts,
            "times": {k: iso(v) for k, v in self.t.items()},
            "time_sources": self.t_source,
            "claude": self.claude,
            "analysis": self.analysis,
            "gaps": self.gaps,
            "received_events": self.received_events,
            "alerts": {fp: {k: (iso(v) if isinstance(v, datetime) else v) for k, v in a.items()}
                       for fp, a in self.alerts.items()},
        }


INCIDENTS = {}
INC_LOCK = threading.Lock()
EVENTS = queue.Queue()
FIRE_LOG = []  # 최근 1시간 Claude 호출 시각(안전 상한)


def group_key_of(labels, target_key, fingerprint):
    """같은 사건으로 묶는 기준: 대상 키(desyp_target 등). 대상을 못 찾으면 경보 하나가 한 사건."""
    return target_key or f"fp:{fingerprint}"


def make_incident_id(alert):
    st = parse_ts(alert.get("startsAt")) or now_utc()
    fp = (alert.get("fingerprint") or "nofp")[:6]
    return f"inc-{st.strftime('%Y%m%d-%H%M%S')}-{fp}"


# ---------------------------------------------------------------- Prometheus / Loki / Tempo


def prom_query(expr, at=None):
    p = {"query": expr}
    if at:
        p["time"] = f"{at.timestamp():.3f}"
    d = get_json(f"{CFG['prom']}/api/v1/query", p)
    if d.get("status") != "success":
        raise RuntimeError(d.get("error", "prometheus error"))
    return d["data"]["result"]


def prom_range(expr, start, end, step):
    d = get_json(f"{CFG['prom']}/api/v1/query_range",
                 {"query": expr, "start": f"{start.timestamp():.3f}", "end": f"{end.timestamp():.3f}", "step": step})
    if d.get("status") != "success":
        raise RuntimeError(d.get("error", "prometheus error"))
    return d["data"]["result"]


def prom_active_alert(inc):
    """Prometheus /api/v1/alerts에서 같은 알림을 찾아 state·activeAt(pending 시작)을 얻는다."""
    d = get_json(f"{CFG['prom']}/api/v1/alerts")
    want = {k: inc.labels.get(k) for k in ("alertname", "namespace", "service", "pod", "deployment", "desyp_target", "drill")
            if inc.labels.get(k)}
    for a in d.get("data", {}).get("alerts", []):
        lb = a.get("labels", {})
        if all(lb.get(k) == v for k, v in want.items()):
            return a
    return None


def loki_range(query, start, end, limit=100, direction="backward"):
    d = get_json(f"{CFG['loki']}/loki/api/v1/query_range", {
        "query": query, "start": str(int(start.timestamp() * 1e9)), "end": str(int(end.timestamp() * 1e9)),
        "limit": str(limit), "direction": direction})
    return d.get("data", {}).get("result", [])


def loki_instant(query, at):
    d = get_json(f"{CFG['loki']}/loki/api/v1/query", {"query": query, "time": str(int(at.timestamp() * 1e9))})
    return d.get("data", {}).get("result", [])


def tempo_search(traceql, start, end, limit=10):
    d = get_json(f"{CFG['tempo']}/api/search", {
        "q": traceql, "start": str(int(start.timestamp())), "end": str(int(end.timestamp()) + 1), "limit": str(limit)})
    return d.get("traces", []) or []


def tempo_trace(trace_id):
    return get_json(f"{CFG['tempo']}/api/v2/traces/{trace_id}")


def _vec_val(res):
    if not res:
        return None
    try:
        return float(res[0]["value"][1])
    except (KeyError, IndexError, ValueError):
        return None


def summarize_trace(doc, max_spans=12):
    """OTLP JSON에서 span 요약만 추출(헤더·본문 등 원문 속성은 제외, 화이트리스트 속성만)."""
    keep = {"http.request.method", "http.method", "url.path", "http.route", "http.url", "uri", "http.target",
            "http.response.status_code", "http.status_code", "status", "outcome", "exception", "exception.type",
            "error", "method"}
    spans = []
    trace = doc.get("trace", doc)
    for rs in trace.get("resourceSpans", trace.get("batches", [])) or []:
        svc = None
        for a in (rs.get("resource", {}) or {}).get("attributes", []):
            if a.get("key") == "service.name":
                svc = list((a.get("value") or {}).values())[0] if a.get("value") else None
        for ss in rs.get("scopeSpans", rs.get("instrumentationLibrarySpans", [])) or []:
            for sp in ss.get("spans", []) or []:
                attrs = {}
                for a in sp.get("attributes", []) or []:
                    if a.get("key") in keep and a.get("value"):
                        attrs[a["key"]] = list(a["value"].values())[0]
                try:
                    dur = (int(sp.get("endTimeUnixNano", 0)) - int(sp.get("startTimeUnixNano", 0))) / 1e6
                except ValueError:
                    dur = None
                spans.append({
                    "service": svc, "name": sp.get("name"), "kind": sp.get("kind"),
                    "status": (sp.get("status") or {}).get("code"),
                    "status_message": (sp.get("status") or {}).get("message"),
                    "duration_ms": round(dur, 2) if dur is not None else None,
                    "attributes": attrs,
                })
    return spans[:max_spans]


def find_first_error(inc, tgt, window_start, window_end):
    """첫 오류 시각: Loki 오류 로그의 가장 이른 타임스탬프(실측) → 실패 시 Prometheus 5xx 증가 시점(추정)."""
    try:
        q = f'{tgt["loki_selector"]} {tgt.get("loki_error_filter", "")}'.strip()
        res = loki_range(q, window_start, window_end, limit=1, direction="forward")
        if res and res[0].get("values"):
            ns = int(res[0]["values"][0][0])
            return datetime.fromtimestamp(ns / 1e9, tz=timezone.utc), "실측: Loki 첫 오류 로그 타임스탬프"
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"첫 오류 로그 조회 실패(Loki): {type(e).__name__}")
    if not tgt.get("http_metrics", True):
        return None, None
    try:
        sel = tgt["prom_selector"]
        expr = f'sum(increase(http_server_requests_seconds_count{{{sel}, status=~"5.."}}[30s])) > 0'
        res = prom_range(expr, window_start, window_end, "15s")
        if res and res[0].get("values"):
            t0 = float(res[0]["values"][0][0])
            return datetime.fromtimestamp(t0, tz=timezone.utc), "추정: Prometheus 5xx 증가 첫 구간(스크레이프 15s 해상도)"
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"첫 오류 메트릭 조회 실패(Prometheus): {type(e).__name__}")
    return None, None


SPRING_TEXT = re.compile(
    r"^(?P<time>\S+)\s+(?P<level>TRACE|DEBUG|INFO|WARN|ERROR|FATAL)\s+\S*\s*---\s+\[(?P<app>[^\]]*)\]\s*(?:\[(?P<thread>[^\]]*)\]\s*)?(?P<logger>\S+)\s*:\s?(?P<msg>.*)$")
LEVEL_ANY = re.compile(r"\b(TRACE|DEBUG|INFO|WARN|ERROR|FATAL)\b")


def parse_log_line(line):
    """JSON 로그는 그대로, Spring Boot 기본 텍스트 로그는 level·logger·message로 나눈다."""
    try:
        j = json.loads(line)
        if isinstance(j, dict):
            return j
    except ValueError:
        pass
    m = SPRING_TEXT.match(line.strip())
    if m:
        return {"level": m.group("level"), "logger_name": m.group("logger"), "message": m.group("msg"),
                "thread": m.group("thread") or m.group("app")}
    lv = LEVEL_ANY.search(line)
    return {"level": lv.group(1) if lv else None, "message": line.strip()}


_NORM = [
    (re.compile(r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?"), "<time>"),
    (re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"), "<uuid>"),
    (re.compile(r"\b[0-9a-fA-F]{16,}\b"), "<hex>"),
    (re.compile(r"\b\d+\b"), "<n>"),
]


def normalize_message(msg):
    """묶음(그룹) 키용: 시각·ID·숫자를 지워 같은 종류의 오류가 한 줄로 모이게 한다."""
    t = str(msg or "")
    for pat, rpl in _NORM:
        t = pat.sub(rpl, t)
    return t


# ---------------------------------------------------------------- Kubernetes API (읽기 전용)

_K8S_CTX = None


def k8s_get(path, params=None, raw=False):
    """Kubernetes API GET. 토큰·CA는 Pod에 마운트된 ServiceAccount 것을 사용."""
    global _K8S_CTX
    with open(CFG["k8s_token_file"], encoding="utf-8") as f:
        token = f.read().strip()
    if _K8S_CTX is None:
        _K8S_CTX = ssl.create_default_context(cafile=CFG["k8s_ca_file"]) if os.path.exists(CFG["k8s_ca_file"]) \
            else ssl.create_default_context()
    url = CFG["k8s_api"] + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=CFG["http_timeout"], context=_K8S_CTX) as r:
            body = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise HttpError(e.code, e.read().decode("utf-8", "replace") if e.fp else "") from None
    return body if raw else json.loads(body)


def _event_time(e):
    for k in ("lastTimestamp", "eventTime", "firstTimestamp"):
        t = parse_ts(e.get(k) or "")
        if t:
            return t
    return parse_ts((e.get("metadata") or {}).get("creationTimestamp") or "")


def _probe_summary(p):
    if not p:
        return None
    how = "httpGet " + str((p.get("httpGet") or {}).get("path")) if p.get("httpGet") else \
        ("tcpSocket" if p.get("tcpSocket") else ("exec" if p.get("exec") else "grpc" if p.get("grpc") else "?"))
    return {"how": how, "period_s": p.get("periodSeconds", 10), "timeout_s": p.get("timeoutSeconds", 1),
            "failure_threshold": p.get("failureThreshold", 3), "initial_delay_s": p.get("initialDelaySeconds", 0)}


def collect_k8s_evidence(inc, ev, ns, start):
    """경보 순간의 Events·Pod 상태·직전 로그. EKS는 Events를 60분만 보관하므로 지금 가져와야 한다."""
    if ns not in CFG["k8s_namespaces"]:
        return
    if not os.path.exists(CFG["k8s_token_file"]):
        inc.gaps.append("Kubernetes API 토큰 없음 → Events·Pod 상태·직전 로그 수집 생략")
        return
    lb = inc.labels
    tgt = inc.target or {}
    dep = lb.get("deployment") or tgt.get("deployment")
    k8s = {"events_ok": False}
    # ---- Pod 상태 (대상 Pod 또는 대상 Deployment의 Pod)
    pods = []
    try:
        if lb.get("pod"):
            pods = [k8s_get(f"/api/v1/namespaces/{ns}/pods/{lb['pod']}")]
        elif dep:
            pods = k8s_get(f"/api/v1/namespaces/{ns}/pods",
                           {"labelSelector": f"app.kubernetes.io/name={dep}"}).get("items", [])
        else:
            pods = k8s_get(f"/api/v1/namespaces/{ns}/pods").get("items", [])
    except HttpError as e:
        inc.gaps.append(f"Pod 조회 실패(Kubernetes API http_{e.status})")
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"Pod 조회 실패(Kubernetes API {type(e).__name__})")
    pod_states = []
    for p in pods[:30]:
        md, st, sp = p.get("metadata", {}), p.get("status", {}), p.get("spec", {})
        probes = {c.get("name"): {"liveness": _probe_summary(c.get("livenessProbe")),
                                  "readiness": _probe_summary(c.get("readinessProbe")),
                                  "startup": _probe_summary(c.get("startupProbe"))} for c in sp.get("containers", [])}
        for cs in st.get("containerStatuses", []) or []:
            last = (cs.get("lastState") or {}).get("terminated") or {}
            wait = (cs.get("state") or {}).get("waiting") or {}
            interesting = cs.get("restartCount", 0) > 0 or wait or not cs.get("ready") or lb.get("pod") == md.get("name")
            if not interesting:
                continue
            pod_states.append(redact_obj({
                "pod": md.get("name"), "container": cs.get("name"), "phase": st.get("phase"),
                "ready": cs.get("ready"), "restarts": cs.get("restartCount", 0),
                "waiting_reason": wait.get("reason"), "waiting_message": wait.get("message"),
                "last_terminated": {"reason": last.get("reason"), "exit_code": last.get("exitCode"),
                                    "signal": last.get("signal"), "started_at": last.get("startedAt"),
                                    "finished_at": last.get("finishedAt"), "message": last.get("message")} if last else None,
                "probes": probes.get(cs.get("name")), "node": sp.get("nodeName"),
            }, 300))
        if st.get("phase") == "Pending" and not st.get("containerStatuses"):
            conds = [c for c in st.get("conditions", []) or [] if c.get("status") == "False"]
            pod_states.append(redact_obj({"pod": md.get("name"), "phase": "Pending",
                                          "conditions": [{"type": c.get("type"), "reason": c.get("reason"),
                                                          "message": c.get("message")} for c in conds]}, 400))
    if pod_states:
        k8s["pod_states"] = pod_states[:10]
    # ---- Events (경보 10분 전부터)
    names = {p.get("metadata", {}).get("name") for p in pods}
    if dep:
        names.add(dep)
    try:
        items = k8s_get(f"/api/v1/namespaces/{ns}/events").get("items", [])
        k8s["events_ok"] = True
        since = start - timedelta(minutes=10)
        evs = []
        for e in items:
            t = _event_time(e)
            io = e.get("involvedObject") or {}
            nm = io.get("name") or ""
            related = (not names) or nm in names or any(nm.startswith(f"{d}-") for d in [dep] if d)
            if not related or (t and t < since):
                continue
            evs.append({"time": iso(t), "type": e.get("type"), "reason": e.get("reason"),
                        "object": f"{io.get('kind')}/{nm}", "count": e.get("count") or 1,
                        "source": (e.get("source") or {}).get("component") or e.get("reportingComponent"),
                        "message": redact(e.get("message"), 300)})
        evs.sort(key=lambda x: x["time"] or "", reverse=True)
        k8s["events"] = evs[:40]
    except HttpError as e:
        inc.gaps.append(f"Events 조회 실패(Kubernetes API http_{e.status})")
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"Events 조회 실패(Kubernetes API {type(e).__name__})")
    # ---- 직전 로그 (재시작한 컨테이너, 최대 3개)
    prev = []
    for ps in [x for x in pod_states if x.get("restarts")][:3]:
        try:
            txt = k8s_get(f"/api/v1/namespaces/{ns}/pods/{ps['pod']}/log",
                          {"container": ps["container"], "previous": "true", "tailLines": str(CFG["prev_log_lines"]),
                           "timestamps": "true"}, raw=True)
            lines = [redact(l, 300) for l in txt.splitlines() if l.strip()]
            prev.append({"pod": ps["pod"], "container": ps["container"], "last_lines": lines[-CFG["prev_log_lines"]:]})
        except HttpError as e:
            prev.append({"pod": ps["pod"], "container": ps["container"], "error": f"http_{e.status}"})
        except Exception as e:  # noqa: BLE001
            prev.append({"pod": ps["pod"], "container": ps["container"], "error": type(e).__name__})
    if prev:
        k8s["previous_logs"] = prev
    ev["k8s"] = k8s


# ---------------------------------------------------------------- 규칙 판정 (원인 확정용)
# 근거: 종료 코드·사유(Kubernetes·GKE 문서), probe 실패 Events(kubelet), FailedScheduling 문구,
#       ALB 5xx 구분(AWS 문서), Lettuce 타임아웃(AWS re:Post). 확정 = 단일 증거로 원인이 정해지는 경우

def diagnose(inc, ev):
    out = []

    def add(finding, confidence, basis, category):
        out.append({"category": category, "finding": finding, "confidence": confidence, "basis": basis})
    k8s = ev.get("k8s") or {}
    events = k8s.get("events") or []
    pods = k8s.get("pod_states") or []
    cstates = ev.get("container_states") or []

    def ev_match(pod, *keys):
        return [e for e in events if (not pod or e["object"].endswith("/" + pod))
                and any(k.lower() in ((e.get("reason") or "") + " " + (e.get("message") or "")).lower() for k in keys)]

    # 컨테이너 종료 정보: Pod 상태(API) 우선, 없으면 kube-state-metrics
    terms = []
    for ps in pods:
        lt = ps.get("last_terminated")
        if lt:
            terms.append((ps["pod"], ps.get("container"), lt.get("reason"), lt.get("exit_code"), lt.get("finished_at")))
    if not terms:
        for c in cstates:
            if c.get("last_terminated_exit_code") is not None or c.get("last_terminated_reason"):
                terms.append((c["pod"], c.get("container"), c.get("last_terminated_reason"),
                              c.get("last_terminated_exit_code"), c.get("last_terminated_at")))
    rollout = [e for e in events if e.get("reason") in ("ScalingReplicaSet", "SuccessfulDelete", "SuccessfulCreate")]
    for pod, cont, reason, code, at in terms:
        live = ev_match(pod, "liveness probe failed", "failed liveness probe")
        start_f = ev_match(pod, "startup probe failed", "failed startup probe")
        oom_ev = ev_match(pod, "oomkill")
        who = f"{pod}/{cont} (종료 {at or '?'}, reason={reason}, exit={code})"
        if reason == "OOMKilled" or oom_ev:
            add(f"메모리 초과로 커널이 강제 종료(OOMKilled): {who}", "확정",
                "Last State reason=OOMKilled(또는 OOMKilling 이벤트). exit 137만으로는 유예 시간 초과 강제 종료와 구분 불가", "pod_restart")
        elif live:
            add(f"liveness probe 실패로 kubelet이 재시작: {who}", "확정",
                "Events: " + "; ".join(f"{e['reason']} {e['message']}" for e in live[:2]), "pod_restart")
        elif start_f:
            add(f"startup probe 실패로 kubelet이 재시작(기동이 제한 시간 안에 안 끝남): {who}", "확정",
                "Events: " + "; ".join(f"{e['reason']} {e['message']}" for e in start_f[:2]), "pod_restart")
        elif code in (143, 137) and k8s.get("events_ok"):
            rs = pod.rsplit("-", 1)[0]
            pod_rollout = [e for e in rollout if pod in (e.get("message") or "") or e["object"].endswith("/" + pod)
                           or (e.get("reason") == "ScalingReplicaSet" and f"Scaled down replica set {rs}" in (e.get("message") or ""))]
            if pod_rollout:
                add(f"배포(롤링 업데이트)·스케일 조정 중 종료: {who}", "높음",
                    "Events: " + "; ".join(f"{e['reason']} {e['message']}" for e in pod_rollout[:2]), "pod_restart")
            else:
                add(f"외부 종료 요청(SIGTERM{'·강제 종료' if code == 137 else ''})으로 종료 — kubelet probe·OOM·배포 기록 없음: {who}",
                    "높음", "종료 코드 " + str(code) + ", 수집 구간 Events에 probe 실패·OOM·배포 기록이 없음. "
                    "kubectl로 프로세스를 직접 종료했거나 노드 정리·외부 신호일 가능성. 같은 Pod 이름이 유지되면 노드 축출이 아님", "pod_restart")
        elif code not in (None, 0, 137, 143):
            lines = []
            for pl in k8s.get("previous_logs") or []:
                if pl.get("pod") == pod:
                    lines = [l for l in pl.get("last_lines") or [] if re.search(r"Exception|Error|FATAL|Caused by", l)]
            add(f"애플리케이션이 오류로 스스로 종료(exit {code}): {who}", "높음" if lines else "중간",
                ("직전 로그: " + " | ".join(lines[-3:])) if lines else "직전 로그에 예외 줄 없음", "pod_restart")
    for ps in pods:
        w = ps.get("waiting_reason")
        if w in ("ImagePullBackOff", "ErrImagePull", "InvalidImageName"):
            add(f"이미지를 받지 못함({w}): {ps['pod']}", "확정", ps.get("waiting_message") or w, "pod_start")
        elif w == "CrashLoopBackOff":
            add(f"반복 크래시로 재시작 대기 중(CrashLoopBackOff): {ps['pod']}", "확정",
                "원인은 위 종료 판정·직전 로그 참고", "pod_start")
        elif w == "CreateContainerConfigError":
            add(f"컨테이너 설정 오류(Secret·ConfigMap 누락 등): {ps['pod']}", "확정", ps.get("waiting_message") or w, "pod_start")
    sched = [e for e in events if e.get("reason") == "FailedScheduling"]
    if sched:
        msg = sched[0].get("message") or ""
        kinds = [k for k, pat in (("CPU 부족", "Insufficient cpu"), ("메모리 부족", "Insufficient memory"),
                                  ("노드당 Pod 수 한도", "Too many pods"), ("노드 선택 조건 불일치", "node affinity/selector"),
                                  ("taint 허용 안 됨", "untolerated taint"), ("볼륨 문제", "volume")) if pat.lower() in msg.lower()]
        add("Pod 배치 실패: " + (", ".join(kinds) or "사유는 메시지 참고"), "확정", msg, "scheduling")
    nominated = [e for e in events if e.get("source") == "karpenter" or "nodeclaim" in (e.get("message") or "").lower()]
    if nominated and sched:
        add("Karpenter가 노드를 붙이는 중이거나 실패", "중간",
            "; ".join(f"{e['reason']} {e['message']}" for e in nominated[:2]), "scheduling")
    if any(e.get("reason") == "Evicted" for e in events):
        e = next(e for e in events if e.get("reason") == "Evicted")
        add("노드 자원 압박으로 Pod 축출(Evicted)", "확정", e.get("message") or "", "node")
    groups = (ev.get("logs") or {}).get("error_groups") or []
    gtext = " ".join(str(g.get("message")) for g in groups)
    if re.search(r"RedisCommandTimeoutException|Command timed out", gtext):
        add("MemoryDB(Redis) 명령 타임아웃", "높음",
            "오류 로그에 RedisCommandTimeoutException. MemoryDB EngineCPU가 낮으면 클라이언트 쪽(단일 연결 포화·네트워크), "
            "높으면 서버 과부하 → 대시보드 'MemoryDB 엔진 CPU' 확인", "dependency")
    elif re.search(r"RedisConnectionException|Unable to connect|Connection refused", gtext):
        add("MemoryDB(Redis) 연결 실패", "높음", "오류 로그에 Redis 연결 실패", "dependency")
    if re.search(r"(?i)(sqs|amazon\.awssdk\.services\.sqs)", gtext):
        add("SQS 호출 오류", "중간", "오류 로그에 SQS 관련 예외 → 대시보드 SQS·DLQ 확인", "dependency")
    if re.search(r"(?i)(ProvisionedThroughputExceeded|ThrottlingException|dynamodb)", gtext):
        add("DynamoDB 호출 오류·스로틀", "중간", "오류 로그에 DynamoDB 관련 예외 → 대시보드 DynamoDB 스로틀 확인", "dependency")
    m = ev.get("metrics") or {}
    er = m.get("error_ratio_now_2m")
    if isinstance(er, (int, float)) and er > 0.01 and not groups:
        add("5xx가 나는데 앱 오류 로그가 없음 → 앱 바깥(ALB 대상 연결·타임아웃) 가능성", "낮음",
            "ALB 502=대상 연결 끊김, 503=정상 대상 없음, 504=대상 응답 시간 초과. 대시보드 'ALB 요청·5xx'의 ELB 5xx와 대상 5xx 구분 확인", "edge")
    return out


EXIT_CODE_MEANING = {
    0: "정상 종료(프로세스가 스스로 끝남)",
    1: "애플리케이션 오류로 종료",
    137: "SIGKILL(128+9): 메모리 초과(OOMKilled)이거나, 종료 요청 후 유예 시간 안에 안 끝나 강제 종료",
    139: "SIGSEGV(128+11): 프로세스 비정상 종료",
    143: "SIGTERM(128+15): 외부 종료 요청을 받고 정상 종료 — kubectl·노드 정리·롤링 배포·liveness 실패 후 재시작 요청 등. "
         "liveness 실패인지는 kubectl describe pod의 Events로만 구분 가능",
}


def collect_container_states(inc, ev, ns, end):
    """재시작·대기 중인 컨테이너의 마지막 종료 사유·종료 코드·시각·메모리 사용량/limit (kube-state-metrics, cAdvisor)."""
    lb = inc.labels
    if lb.get("pod"):
        pf = f', pod="{lb["pod"]}"'
    elif lb.get("deployment"):
        pf = f', pod=~"{lb["deployment"]}-.+"'
    else:
        pf = ""
    rows = {}

    def put(res, key, conv=lambda v: v):
        for r in res:
            m = r["metric"]
            k = (m.get("pod"), m.get("container"))
            rows.setdefault(k, {"pod": k[0], "container": k[1]})[key] = conv(r)

    queries = [
        ("last_terminated_reason", f'kube_pod_container_status_last_terminated_reason{{namespace="{ns}"{pf}}} == 1',
         lambda r: r["metric"].get("reason")),
        ("last_terminated_exit_code", f'kube_pod_container_status_last_terminated_exitcode{{namespace="{ns}"{pf}}}',
         lambda r: int(float(r["value"][1]))),
        ("last_terminated_at", f'kube_pod_container_status_last_terminated_timestamp{{namespace="{ns}"{pf}}}',
         lambda r: iso(datetime.fromtimestamp(float(r["value"][1]), tz=timezone.utc))),
        ("waiting_reason", f'kube_pod_container_status_waiting_reason{{namespace="{ns}"{pf}}} == 1',
         lambda r: r["metric"].get("reason")),
        ("restarts", f'kube_pod_container_status_restarts_total{{namespace="{ns}"{pf}}}',
         lambda r: int(float(r["value"][1]))),
    ]
    for key, q, conv in queries:
        try:
            put(prom_query(q, end), key, conv)
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"컨테이너 상태 {key} 조회 실패: {type(e).__name__}")
    # 재시작했거나 대기 중인 컨테이너만 남긴다(정상 컨테이너 수십 개로 증거가 커지지 않게)
    keep = {k: v for k, v in rows.items()
            if v.get("restarts", 0) > 0 or v.get("waiting_reason") or v.get("last_terminated_reason")}
    if not keep:
        return
    # Pod 이름은 소문자·숫자·'-'·'.'만 쓰므로 정규식 특수문자는 '.'뿐 (re.escape는 '-'까지 '\\-'로 바꿔 PromQL 문자열 오류가 남)
    pods = "|".join(sorted({k[0].replace(".", "\\\\.") for k in keep if k[0]}))
    try:
        for r in prom_query(f'max by (pod, container) (container_memory_working_set_bytes{{namespace="{ns}", pod=~"{pods}", container!=""}})', end):
            k = (r["metric"].get("pod"), r["metric"].get("container"))
            if k in keep:
                keep[k]["memory_working_set_mib"] = round(float(r["value"][1]) / 2**20, 1)
        for r in prom_query(f'max by (pod, container) (kube_pod_container_resource_limits{{namespace="{ns}", pod=~"{pods}", resource="memory"}})', end):
            k = (r["metric"].get("pod"), r["metric"].get("container"))
            if k in keep:
                keep[k]["memory_limit_mib"] = round(float(r["value"][1]) / 2**20, 1)
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"컨테이너 메모리 조회 실패: {type(e).__name__}")
    out = []
    for v in keep.values():
        code = v.get("last_terminated_exit_code")
        if code is not None:
            v["exit_code_meaning"] = EXIT_CODE_MEANING.get(code, "애플리케이션이 정한 종료 코드")
        out.append(v)
    ev["container_states"] = out[:10]
    if not any("last_terminated_exit_code" in v for v in out) and any(v.get("restarts") for v in out):
        inc.gaps.append("종료 코드 지표 없음(kube-state-metrics 버전) → kubectl describe pod로 확인")


def collect_evidence(inc):
    tgt = inc.target
    end = now_utc()
    pending = inc.t.get("pending") or inc.starts_at or end
    start = pending - timedelta(minutes=5)
    win = f"{max(60, int((end - start).total_seconds()))}s"
    ev = {"window": {"start": iso(start), "end": iso(end)}, "metrics": {}, "logs": {}, "traces": {}}

    if not tgt:
        inc.gaps.append("대상 매핑 없음: namespace/service 라벨이 없고 alertname 매핑도 없음 → 메트릭·로그·트레이스 수집 생략")
        return ev

    try:
        d = get_json(f"{CFG['prom']}/api/v1/rules", {"type": "alert"})
        for g in d.get("data", {}).get("groups", []):
            for r in g.get("rules", []):
                if r.get("name") == inc.alertname:
                    ev["alert_rule"] = {"group": g.get("name"), "eval_interval_seconds": g.get("interval"),
                                        "expr": r.get("query"), "for_seconds": r.get("duration"),
                                        "labels": r.get("labels")}
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"알림 규칙 정의 조회 실패: {type(e).__name__}")

    if tgt.get("http_metrics", True) and tgt.get("prom_selector"):
        sel = tgt["prom_selector"]
        func = tgt.get("functional_uri_regex", ".*")
        queries = {
            "error_ratio_now_2m": f'sum(increase(http_server_requests_seconds_count{{{sel}, uri=~"{func}", status=~"5.."}}[2m])) / sum(increase(http_server_requests_seconds_count{{{sel}, uri=~"{func}"}}[2m]))',
            "requests_now_2m": f'sum(increase(http_server_requests_seconds_count{{{sel}, uri=~"{func}"}}[2m]))',
            "up_targets_up": f"sum(up{{{sel}}})",
        "up_targets_total": f"count(up{{{sel}}})",
            "p95_latency_seconds_2m": f'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{{{sel}, uri=~"{func}"}}[2m])))',
        }
        for k, q in queries.items():
            try:
                ev["metrics"][k] = _vec_val(prom_query(q, end))
            except Exception as e:  # noqa: BLE001
                inc.gaps.append(f"메트릭 {k} 조회 실패: {type(e).__name__}")
        try:
            res = prom_query(f'sum by (uri, status, exception) (increase(http_server_requests_seconds_count{{{sel}, uri=~"{func}"}}[{win}]))', end)
            ev["metrics"]["requests_by_uri_status_window"] = [
                {**r["metric"], "count": round(float(r["value"][1]), 1)} for r in res]
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"URI·상태별 요청 수 조회 실패: {type(e).__name__}")
        try:
            res = prom_range(queries["error_ratio_now_2m"], start, end, "30s")
            ev["metrics"]["error_ratio_series_30s"] = [
                [datetime.fromtimestamp(float(t), tz=timezone.utc).strftime("%H:%M:%SZ"), round(float(v), 3)]
                for t, v in (res[0]["values"] if res else []) if v not in ("NaN",)]
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"오류율 시계열 조회 실패: {type(e).__name__}")
    else:
        ev["metrics"]["http_metrics"] = "이 서비스는 HTTP 지표를 노출하지 않음"

    # 대상별 추가 메트릭 (targets.json prom_queries)
    for k, q in (tgt.get("prom_queries") or {}).items():
        try:
            res = prom_query(q, end)
            if len(res) == 1 and not res[0].get("metric"):
                ev["metrics"][k] = _vec_val(res)
            else:
                ev["metrics"][k] = {",".join(f"{lk}={lv}" for lk, lv in r["metric"].items()) or "value":
                                    round(float(r["value"][1]), 4) for r in res[:20]}
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"메트릭 {k} 조회 실패: {type(e).__name__}")

    ns = inc.labels.get("namespace") or tgt.get("namespace")
    if ns:
        try:
            res = prom_query(f'sum by (pod) (kube_pod_container_status_restarts_total{{namespace="{ns}"}})', end)
            ev["metrics"]["pod_restarts_total"] = {r["metric"].get("pod"): float(r["value"][1]) for r in res}
            res = prom_query(f'sum by (pod) (kube_pod_status_ready{{namespace="{ns}", condition="true"}})', end)
            ev["metrics"]["pod_ready"] = {r["metric"].get("pod"): float(r["value"][1]) for r in res}
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"Pod 상태 메트릭 조회 실패: {type(e).__name__}")
        try:
            spec = prom_query(f'max by (deployment) (kube_deployment_spec_replicas{{namespace="{ns}"}})', end)
            avail = prom_query(f'max by (deployment) (kube_deployment_status_replicas_available{{namespace="{ns}"}})', end)
            av = {r["metric"].get("deployment"): float(r["value"][1]) for r in avail}
            ev["metrics"]["deployments_available_of_desired"] = {
                r["metric"].get("deployment"): f'{av.get(r["metric"].get("deployment"), 0):.0f}/{float(r["value"][1]):.0f}'
                for r in spec}
        except Exception as e:  # noqa: BLE001
            inc.gaps.append(f"Deployment 상태 조회 실패: {type(e).__name__}")
    if ns:
        collect_container_states(inc, ev, ns, end)
        collect_k8s_evidence(inc, ev, ns, inc.t.get("pending") or inc.starts_at or end)
    # 같은 시각에 함께 울리는 장애 경보 (원인 범위를 좁히는 데 사용)
    try:
        res = prom_query('ALERTS{alertstate="firing", desyp_incident="true"}', end)
        ev["related_firing_alerts"] = sorted({
            f'{r["metric"].get("alertname")} target={r["metric"].get("desyp_target")}'
            + (f' pod={r["metric"].get("pod")}' if r["metric"].get("pod") else "")
            + (f' deployment={r["metric"].get("deployment")}' if r["metric"].get("deployment") else "")
            for r in res})[:15]
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"함께 울리는 경보 조회 실패: {type(e).__name__}")
    if tgt.get("evidence_notes"):
        ev["notes"] = list(tgt["evidence_notes"])

    # ---- 로그
    trace_ids_from_logs = []
    try:
        q = f'{tgt["loki_selector"]} {tgt.get("loki_error_filter", "")}'.strip()
        cnt = loki_instant(f"sum(count_over_time({q} [{win}]))", end)
        ev["logs"]["error_line_count_window"] = float(cnt[0]["value"][1]) if cnt else 0.0
        res = loki_range(q, start, end, limit=200)
        lines = []
        for stream in res:
            for ts_ns, line in stream.get("values", []):
                lines.append((int(ts_ns), line))
        lines.sort(reverse=True)
        groups = {}
        samples = []
        for ts_ns, line in lines:
            j = parse_log_line(line)
            msg = redact(normalize_message(j.get("message", "")), 200)
            key = (j.get("event"), j.get("http_path"), j.get("http_status"), msg)
            groups[key] = groups.get(key, 0) + 1
            tid = j.get("trace_id")
            if tid and tid != "none" and tid not in trace_ids_from_logs:
                trace_ids_from_logs.append(tid)
            if len(samples) < 8:
                samples.append(redact_obj({
                    "time": iso(datetime.fromtimestamp(ts_ns / 1e9, tz=timezone.utc)),
                    "level": j.get("level"), "logger": j.get("logger_name"), "event": j.get("event"),
                    "http_path": j.get("http_path"), "http_status": j.get("http_status"),
                    "trace_id": tid, "message": j.get("message"),
                }, 300))
        ev["logs"]["error_groups"] = [
            {"event": k[0], "http_path": k[1], "http_status": k[2], "message": k[3], "count": v}
            for k, v in sorted(groups.items(), key=lambda kv: -kv[1])[:5]]
        ev["logs"]["samples_newest_first"] = samples
        ev["logs"]["lines_scanned"] = len(lines)
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"오류 로그 조회 실패(Loki): {type(e).__name__}")

    ev["diagnosis"] = diagnose(inc, ev)
    # ---- 트레이스
    if not tgt.get("tempo_service_name"):
        ev["traces"]["status"] = "트레이스 미수집 서비스"
        return ev
    try:
        svc_name = tgt.get("tempo_service_name")
        traces = tempo_search(f'{{ resource.service.name = "{svc_name}" && status = error }}', start, end, limit=10)
        ev["traces"]["error_traces"] = [{
            "trace_id": (t.get("traceID") or "").zfill(32), "root": t.get("rootTraceName"),
            "start": iso(datetime.fromtimestamp(int(t.get("startTimeUnixNano", "0")) / 1e9, tz=timezone.utc)),
            "duration_ms": t.get("durationMs")} for t in traces]
        tempo_ids = {t.get("traceID", "").lstrip("0") for t in traces}
        ev["traces"]["log_trace_ids_sample"] = trace_ids_from_logs[:5]
        ev["traces"]["log_trace_ids_found_in_tempo_search"] = [
            t for t in trace_ids_from_logs[:5] if t.lstrip("0") in tempo_ids]
        # 검색은 최대 10건만 돌려주므로, 검색에 없던 로그 trace_id는 ID로 직접 조회해 존재 여부 확인
        direct = {}
        for tid in trace_ids_from_logs[:5]:
            if tid.lstrip("0") in tempo_ids:
                continue
            try:
                tempo_trace(tid)
                direct[tid] = "found"
            except HttpError as e:
                direct[tid] = "not_found" if e.status == 404 else f"http_{e.status}"
            except Exception as e:  # noqa: BLE001
                direct[tid] = f"error:{type(e).__name__}"
        if direct:
            ev["traces"]["log_trace_ids_direct_lookup"] = direct
        pick = (trace_ids_from_logs[:1] or [t.get("traceID") for t in traces[:1]])
        if pick:
            try:
                ev["traces"]["example_trace_id"] = pick[0]
                ev["traces"]["example_trace_spans"] = redact_obj(summarize_trace(tempo_trace(pick[0])), 200)
            except Exception as e:  # noqa: BLE001
                inc.gaps.append(f"예시 trace 상세 조회 실패(Tempo): {type(e).__name__}")
        if not traces:
            inc.gaps.append("Tempo에서 오류 trace 검색 결과 없음(수집 지연 또는 미수집 가능)")
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"트레이스 검색 실패(Tempo): {type(e).__name__}")
    return ev


# ---------------------------------------------------------------- Claude 예약 작업 호출


def fires_last_hour():
    cutoff = time.time() - 3600
    while FIRE_LOG and FIRE_LOG[0] < cutoff:
        FIRE_LOG.pop(0)
    return len(FIRE_LOG)


def build_fire_text(inc):
    payload = {
        "schema": "desyp-incident-v1",
        "incident_id": inc.id,
        "synthetic_test": inc.synthetic,
        "drill": inc.drill,
        "grouped_alerts": [{"alertname": a["alertname"], "status": a["status"], **a["labels"],
                            "summary": redact(a["summary"], 200)} for a in inc.alerts.values()],
        "slack": {"channel_id": CFG["slack_channel"], "thread_ts": inc.thread_ts},
        "alert": {
            "alertname": inc.alertname,
            "labels": redact_obj(inc.labels, 200),
            "annotations": redact_obj(inc.annotations, 500),
            "target": inc.target_key,
            "target_resolved_by": inc.target_source,
        },
        "times_utc": {k: iso(v) for k, v in inc.t.items()},
        "time_sources": inc.t_source,
        "prometheus_build": inc.prom_build,
        "evidence": inc.evidence,
        "collection_gaps": inc.gaps,
        "bridge_version": BRIDGE_VERSION,
    }
    text = json.dumps(payload, ensure_ascii=False, default=str)
    # 65,536자 제한: 로그 샘플·span부터 줄인다
    while len(text) > 60000:
        ev = payload.get("evidence") or {}
        k8s = ev.get("k8s") or {}
        if any(len(pl.get("last_lines") or []) > 10 for pl in k8s.get("previous_logs") or []):
            for pl in k8s["previous_logs"]:
                pl["last_lines"] = (pl.get("last_lines") or [])[-10:]
        elif len(k8s.get("events") or []) > 10:
            k8s["events"] = k8s["events"][:10]
        elif ev.get("logs", {}).get("samples_newest_first"):
            ev["logs"]["samples_newest_first"] = ev["logs"]["samples_newest_first"][:-1]
        elif ev.get("traces", {}).get("example_trace_spans"):
            ev["traces"]["example_trace_spans"] = ev["traces"]["example_trace_spans"][:-1]
        else:
            payload["evidence"] = {"truncated": True}
        text = json.dumps(payload, ensure_ascii=False, default=str)
    return text


def fire_claude(inc):
    """사건당 1회만 호출. 429/500/503만 재시도(문서상 멱등성 키가 없어 타임아웃 등 모호한 실패는 재시도하지 않음)."""
    if inc.claude["fired"]:
        return
    if not (CFG["fire_url"] and CFG["fire_token"]):
        inc.claude["result"] = "skipped:not_configured"
        inc.gaps.append("Claude 예약 작업 URL/토큰 미설정 → 분석 호출 생략")
        return
    if fires_last_hour() >= CFG["max_fires_per_hour"]:
        inc.claude["result"] = "skipped:hourly_cap"
        inc.gaps.append(f"시간당 Claude 호출 상한({CFG['max_fires_per_hour']}) 도달 → 분석 호출 생략")
        return
    text = build_fire_text(inc)
    headers = {
        "Authorization": f"Bearer {CFG['fire_token']}",
        "anthropic-version": "2023-06-01",
        "anthropic-beta": "experimental-cc-routine-2026-04-01",
    }
    inc.mark("claude_fire_sent", now_utc(), "실측: 수집기 시계")
    for attempt in range(1, 4):
        inc.claude["attempts"] = attempt
        try:
            _, raw, _ = http("POST", CFG["fire_url"], body={"text": text}, headers=headers, timeout=30)
            d = json.loads(raw)
            inc.claude.update(fired=True, result="accepted", session_url=d.get("claude_code_session_url"))
            FIRE_LOG.append(time.time())
            inc.mark("claude_fire_accepted", now_utc(), "실측: 수집기 시계(API 200 응답 수신)")
            jlog("claude_fired", incident_id=inc.id, session_url=inc.claude["session_url"], text_chars=len(text))
            return
        except HttpError as e:
            inc.claude["result"] = f"http_{e.status}"
            if e.status == 429:
                wait = float(e.headers.get("Retry-After", "30"))
                if wait > 120:
                    break
                time.sleep(wait)
                continue
            if e.status in (500, 503):
                time.sleep(2 ** attempt)
                continue
            break  # 400/401/403/404: 요청 수정 전 재시도 금지
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            # 요청이 접수됐는지 알 수 없음 → 중복 세션 위험으로 재시도하지 않음
            inc.claude["result"] = f"ambiguous:{type(e).__name__}"
            break
    inc.mark("claude_fire_failed", now_utc(), "실측: 수집기 시계")
    jlog("claude_fire_failed", incident_id=inc.id, result=inc.claude["result"])


# ---------------------------------------------------------------- Slack 메시지 문안


def header_text(inc, state):
    tag = ("[훈련] " if inc.drill else "") + ("[합성 테스트] " if inc.synthetic else "")
    icon = {"firing": "🔴", "resolved": "✅"}.get(state, "⚠️")
    svc = inc.target_key or f"{inc.labels.get('namespace', '?')}/{inc.labels.get('service', '?')}"
    extra = ""
    others = [a for fp, a in inc.alerts.items() if fp != inc.fingerprint]
    if others:
        firing = sum(1 for a in inc.alerts.values() if a["status"] == "firing")
        extra = f"\n묶인 경보 {len(inc.alerts)}개 (해제 안 된 경보 {firing}개): " + ", ".join(
            sorted({a["alertname"] or "?" for a in inc.alerts.values()}))
    return (f"{icon} {tag}*{inc.alertname}* {state.upper()} — `{svc}`\n"
            f"incident_id: `{inc.id}` · firing(startsAt): {fmt_dual(inc.starts_at)}\n"
            f"{redact(inc.annotations.get('summary', ''), 200)}{extra}")


def evidence_text(inc):
    ev = inc.evidence or {}
    m = ev.get("metrics", {})
    lg = ev.get("logs", {})
    tr = ev.get("traces", {})

    def pct(v):
        return f"{v * 100:.1f}%" if isinstance(v, (int, float)) else "-"

    def num(v, nd):
        return f"{v:.{nd}f}" if isinstance(v, (int, float)) else "-"
    lines = ["*수집 증거 요약* (수집기 자동 수집, AI 분석 아님)",
             f"• 구간: {ev.get('window', {}).get('start')} ~ {ev.get('window', {}).get('end')}"]
    if "error_ratio_now_2m" in m or "requests_now_2m" in m:
        lines.append(f"• 최근 2분 5xx 비율 {pct(m.get('error_ratio_now_2m'))}, 기능 요청 {num(m.get('requests_now_2m'), 0)}건, "
                     f"수집 대상 up {num(m.get('up_targets_up'), 0)}/{num(m.get('up_targets_total'), 0)}, "
                     f"p95={num((m.get('p95_latency_seconds_2m') or 0) * 1000, 1)}ms")
        for r in (m.get("requests_by_uri_status_window") or [])[:6]:
            lines.append(f"  - uri={r.get('uri')} status={r.get('status')} exception={r.get('exception')} → {num(r.get('count'), 0)}")
    if m.get("deployments_available_of_desired"):
        lines.append("• Deployment 준비/목표: " + ", ".join(f"{k} {v}" for k, v in m["deployments_available_of_desired"].items()))
    restarts = {k: v for k, v in (m.get("pod_restarts_total") or {}).items() if v}
    if restarts:
        lines.append("• 누적 재시작: " + ", ".join(f"{k}={v:.0f}" for k, v in list(restarts.items())[:6]))
    for c in (ev.get("container_states") or [])[:4]:
        parts = [f"{c.get('pod')}/{c.get('container')}"]
        if c.get("last_terminated_reason") or c.get("last_terminated_exit_code") is not None:
            parts.append(f"마지막 종료 {c.get('last_terminated_reason') or '?'} exit={c.get('last_terminated_exit_code', '?')}"
                         + (f" ({c['last_terminated_at']})" if c.get("last_terminated_at") else ""))
        if c.get("waiting_reason"):
            parts.append(f"대기 {c['waiting_reason']}")
        if c.get("memory_working_set_mib") is not None:
            parts.append(f"메모리 {c['memory_working_set_mib']}MiB/{c.get('memory_limit_mib', '?')}MiB")
        lines.append("• 컨테이너: " + " · ".join(parts))
    if ev.get("related_firing_alerts"):
        lines.append("• 함께 울리는 경보: " + "; ".join(ev["related_firing_alerts"][:6]))
    k8s = ev.get("k8s") or {}
    if k8s:
        evs = k8s.get("events") or []
        warn = [e for e in evs if e.get("type") == "Warning"]
        lines.append(f"• Kubernetes Events (경보 10분 전부터): {len(evs)}건, Warning {len(warn)}건"
                     + ("" if k8s.get("events_ok") else " — 조회 실패"))
        for e in (warn or evs)[:3]:
            lines.append(f"  - {e.get('time')} {e.get('type')} {e.get('reason')} {e.get('object')}: {e.get('message')}"[:300])
        for pl in (k8s.get("previous_logs") or [])[:2]:
            n = len(pl.get("last_lines") or [])
            lines.append(f"• 직전 컨테이너 로그 {pl.get('pod')}/{pl.get('container')}: "
                         + (f"마지막 {n}줄 수집" if not pl.get("error") else f"조회 실패({pl['error']})"))
    for d in (ev.get("diagnosis") or [])[:4]:
        lines.append(f"• *규칙 판정 [{d.get('confidence')}]* {d.get('finding')}")
    lines.append(f"• 오류 로그 {num(lg.get('error_line_count_window'), 0)}줄 (구간 내)")
    for g in (lg.get("error_groups") or [])[:3]:
        meta = " ".join(f"{k}={g.get(f)}" for k, f in (("event", "event"), ("path", "http_path"), ("status", "http_status"))
                        if g.get(f) is not None)
        lines.append(f"  - {g.get('count')}× {meta + ' ' if meta else ''}`{g.get('message')}`")
    ids = [t.get("trace_id") for t in (tr.get("error_traces") or [])[:3]]
    if tr.get("status"):
        lines.append(f"• trace: {tr['status']}")
    else:
        lines.append(f"• 오류 trace: {', '.join(f'`{i}`' for i in ids) or '없음'}")
    if tr.get("log_trace_ids_sample"):
        lines.append(f"• 로그 trace_id 중 Tempo 검색 일치: {len(tr.get('log_trace_ids_found_in_tempo_search') or [])}/{len(tr.get('log_trace_ids_sample'))}")
    if inc.gaps:
        lines.append("• 수집하지 못한 자료: " + "; ".join(inc.gaps[:6]))
    for n in (ev.get("notes") or [])[:3]:
        lines.append(f"• 참고: {n}")
    c = inc.claude
    if c["fired"]:
        lines.append("• Claude 분석 요청 접수됨 → 이 스레드에 `[Claude 자동분석]` 답글 예정")
    else:
        lines.append(f"• Claude 분석 요청 안 됨: {c['result']}")
    return "\n".join(lines)[:3900]


STAGES = [
    ("first_error", "첫 오류 발생"),
    ("pending", "Prometheus pending (activeAt)"),
    ("firing", "Prometheus firing (startsAt)"),
    ("am_received", "Alertmanager 이벤트 수신(수집기)"),
    ("slack_alert_posted", "Slack 최초 알림 게시"),
    ("collect_start", "자료 수집 시작"),
    ("collect_end", "자료 수집 완료"),
    ("claude_fire_sent", "Claude 예약 작업 호출"),
    ("claude_fire_accepted", "Claude 호출 접수(200)"),
    ("claude_session_started", "Claude 세션 시작(세션 시계)"),
    ("claude_analysis_completed", "Claude 분석 완료(세션 시계)"),
    ("claude_analysis_posted", "Slack 분석 결과 게시(Slack ts)"),
    ("resolved", "정상 복구 감지(Prometheus, endsAt)"),
    ("resolved_received", "resolved 이벤트 수신"),
    ("resolved_posted", "Slack 복구 게시"),
]


def durations(inc):
    t = inc.t
    rows = [
        ("감지 지연 (첫 오류→firing)", secs(t.get("first_error"), t.get("firing"))),
        ("  ├ 첫 오류→pending", secs(t.get("first_error"), t.get("pending"))),
        ("  └ pending→firing (규칙 for)", secs(t.get("pending"), t.get("firing"))),
        ("이벤트 전달·실행 대기 (firing→수신)", secs(t.get("firing"), t.get("am_received"))),
        ("Slack 최초 알림 (수신→게시)", secs(t.get("am_received"), t.get("slack_alert_posted"))),
        ("자료 수집 시간", secs(t.get("collect_start"), t.get("collect_end"))),
        ("Claude 호출 시간 (호출→분석 게시)", secs(t.get("claude_fire_sent"), t.get("claude_analysis_posted"))),
        ("  ├ API 접수", secs(t.get("claude_fire_sent"), t.get("claude_fire_accepted"))),
        ("  ├ 세션 시작 대기*", secs(t.get("claude_fire_accepted"), t.get("claude_session_started"))),
        ("  └ 세션 내 분석*", secs(t.get("claude_session_started"), t.get("claude_analysis_completed"))),
        ("결과 게시 시간* (분석 완료→Slack ts)", secs(t.get("claude_analysis_completed"), t.get("claude_analysis_posted"))),
        ("전체 (첫 오류→분석 결과)", secs(t.get("first_error"), t.get("claude_analysis_posted"))),
        ("복구 게시 (Prometheus 해제→Slack)", secs(t.get("resolved"), t.get("resolved_posted"))),
    ]
    return rows


def timeline_text(inc):
    lines = [f"*단계별 시각·소요 시간* `{inc.id}` (UTC 저장, KST 표시)", "```"]
    for key, label in STAGES:
        dt = inc.t.get(key)
        src = inc.t_source.get(key, "")
        lines.append(f"{label:<34} {iso(dt) or '-':<25} KST {kst(dt)}  {src}")
    lines.append("")
    for label, v in durations(inc):
        lines.append(f"{label:<38} {('-' if v is None else f'{v:>8.1f}s')}")
    lines.append("```")
    lines.append("* 세션 시계 값은 Claude 세션이 보고한 시각이라 수집기·Slack 시계와 오차가 있을 수 있음. "
                 "Claude 호출 시간에는 네트워크·세션 대기·추론이 모두 포함되며 제공자 내부 시간은 따로 측정하지 않음.")
    if inc.prom_build:
        lines.append(f"Prometheus {inc.prom_build}: startsAt=firing 전환 시각, activeAt=pending 시작 시각(아래 검증값 참고)")
    p, f = inc.t.get("pending"), inc.t.get("firing")
    if p and f:
        rule = (inc.evidence or {}).get("alert_rule") or {}
        fs = rule.get("for_seconds")
        lines.append(f"검증: firing - pending = {secs(p, f)}s (규칙 for={fs}s + 평가 주기 내 오차면 startsAt=FiredAt 해석과 일치)")
    return "\n".join(lines)[:3900]


# ---------------------------------------------------------------- 이벤트 처리


def get_or_create(alert):
    """같은 경보(fingerprint)면 기존 사건, 같은 대상의 열린 사건이 묶음 시간 안에 있으면 거기에 붙인다.
    반환: (사건, 새 사건 여부, 기존 사건에 새로 붙은 경보 여부)"""
    iid = make_incident_id(alert)
    fp = alert.get("fingerprint", "")
    labels = alert.get("labels", {})
    key, _, _ = resolve_target(labels)
    gkey = group_key_of(labels, key, fp)
    with INC_LOCK:
        if iid in INCIDENTS:
            return INCIDENTS[iid], False, False
        for inc in INCIDENTS.values():
            if fp and fp in inc.alerts:
                return inc, False, False
        st = parse_ts(alert.get("startsAt")) or now_utc()
        if alert.get("status") == "firing":
            for inc in sorted(INCIDENTS.values(), key=lambda i: i.starts_at or now_utc(), reverse=True):
                if (inc.group_key == gkey and not inc.resolved_posted
                        and inc.status not in ("dropped_unverified",)
                        and inc.starts_at and abs((st - inc.starts_at).total_seconds()) <= CFG["group_window_minutes"] * 60):
                    inc.add_alert(alert)
                    return inc, False, True
        inc = Incident(iid, alert)
        INCIDENTS[iid] = inc
    return inc, True, False


def recover_thread(inc):
    """메모리에 thread_ts가 없으면(Pod 재시작 등) Slack 메타데이터로 기존 스레드를 찾는다."""
    if inc.thread_ts:
        return
    try:
        m = slack_find_incident_message(inc.id, (inc.starts_at or now_utc()) - timedelta(hours=1), inc.fingerprint)
    except SlackError as e:
        inc.gaps.append(f"기존 스레드 조회 실패: {e}")
        return
    if m:
        inc.thread_ts = m["ts"]
        md = m.get("metadata", {}).get("event_payload", {})
        if md.get("incident_id") and md["incident_id"] != inc.id:
            # 묶인 경보였던 경우: 원래 사건 id를 이어 써야 Claude 답글([Claude 자동분석] inc-…)을 찾을 수 있다
            inc.id = md["incident_id"]
        if md.get("claude_fired"):
            inc.claude["fired"] = True
            inc.claude["result"] = "accepted(recovered)"
        inc.status = md.get("status", inc.status)
        jlog("thread_recovered", incident_id=inc.id, thread_ts=inc.thread_ts)


def handle_firing(inc, received_at):
    if inc.status in ("analyzing", "analysis_requested", "resolved") or inc.thread_ts:
        # Alertmanager 재전송·repeat: 같은 사건이므로 다시 처리하지 않음
        jlog("duplicate_firing_ignored", incident_id=inc.id)
        return
    recover_thread(inc)
    if inc.thread_ts:
        jlog("duplicate_firing_ignored", incident_id=inc.id, reason="recovered_existing_thread")
        return

    inc.seen_firing = True
    inc.mark("am_received", received_at, "실측: 수집기 시계(웹훅 수신)")
    inc.mark("firing", inc.starts_at, "Alertmanager startsAt(Prometheus가 보낸 firing 시각)")
    # Prometheus에서 실제 firing인지 검증 + activeAt(pending 시작)·버전 확보
    verified = False
    try:
        a = prom_active_alert(inc)
        if a:
            verified = a.get("state") == "firing"
            inc.mark("pending", parse_ts(a.get("activeAt")), "실측: Prometheus /api/v1/alerts activeAt")
        try:
            b = get_json(f"{CFG['prom']}/api/v1/status/buildinfo").get("data", {})
            inc.prom_build = f"v{b.get('version')}"
        except Exception:  # noqa: BLE001
            pass
    except Exception as e:  # noqa: BLE001
        inc.gaps.append(f"Prometheus 알림 상태 조회 실패: {type(e).__name__}")
    if not verified:
        inc.gaps.append("Prometheus에서 firing 상태를 확인하지 못함")
        if CFG["require_prom_verify"]:
            jlog("unverified_alert_dropped", incident_id=inc.id)
            inc.status = "dropped_unverified"
            return

    inc.status = "firing"
    try:
        r = slack_post(header_text(inc, "firing") + "\n_증거 수집 중…_", metadata=inc.metadata())
        inc.thread_ts = r["ts"]
        inc.mark("slack_alert_posted", slack_ts_to_dt(r["ts"]), "실측: Slack 메시지 ts")
    except SlackError as e:
        inc.gaps.append(f"Slack 최초 알림 실패: {e}")
        jlog("slack_alert_failed", incident_id=inc.id, error=str(e))

    inc.mark("collect_start", now_utc(), "실측: 수집기 시계")
    if inc.target:
        fe, src = find_first_error(inc, inc.target, (inc.t.get("pending") or inc.starts_at) - timedelta(minutes=10),
                                   inc.t.get("pending") or inc.starts_at or now_utc())
        inc.mark("first_error", fe, src)
    inc.evidence = collect_evidence(inc)
    # 로그·5xx로 첫 오류를 못 찾았으면(재시작 경보 등) 컨테이너 마지막 종료 시각을 첫 이상 시각으로 쓴다
    if "first_error" not in inc.t:
        ev0 = inc.evidence or {}
        cands = [(c.get("pod"), c.get("last_terminated_at")) for c in ev0.get("container_states") or []]
        cands += [(p.get("pod"), (p.get("last_terminated") or {}).get("finished_at")) for p in (ev0.get("k8s") or {}).get("pod_states") or []]
        ts = [parse_ts(t) for pod, t in cands if t and (not inc.labels.get("pod") or pod == inc.labels.get("pod"))]
        ts = [t for t in ts if t]
        if ts:
            inc.mark("first_error", max(ts), "실측: kube-state-metrics 컨테이너 마지막 종료 시각")
    inc.mark("collect_end", now_utc(), "실측: 수집기 시계")

    inc.status = "analysis_requested"
    fire_claude(inc)
    if inc.thread_ts:
        try:
            slack_post(evidence_text(inc), thread_ts=inc.thread_ts)
            slack_update(inc.thread_ts, header_text(inc, "firing"), metadata=inc.metadata())
        except SlackError as e:
            jlog("slack_evidence_failed", incident_id=inc.id, error=str(e))


def handle_attached_firing(inc, alert):
    """같은 대상의 열린 사건에 새로 붙은 경보: 스레드에 한 줄만 남기고 Claude는 다시 부르지 않는다."""
    fp = alert.get("fingerprint", "")
    a = inc.alerts.get(fp)
    if not a or a.get("announced"):
        return
    a["announced"] = True
    jlog("alert_attached", incident_id=inc.id, alertname=a["alertname"], fingerprint=fp)
    if not inc.thread_ts:
        return
    extra = " ".join(f"{k}={v}" for k, v in a["labels"].items())
    try:
        slack_post(f"➕ 추가 경보 *{a['alertname']}* {extra} — {redact(a['summary'], 200)}\n"
                   f"(같은 대상 `{inc.target_key}`의 사건으로 묶음. Claude 분석은 다시 요청하지 않음)",
                   thread_ts=inc.thread_ts)
        slack_update(inc.thread_ts, header_text(inc, "firing"), metadata=inc.metadata())
    except SlackError as e:
        jlog("slack_attached_failed", incident_id=inc.id, error=str(e))


def handle_resolved(inc, alert, received_at):
    if inc.resolved_posted:
        jlog("duplicate_resolved_ignored", incident_id=inc.id)
        return
    fp = alert.get("fingerprint", "")
    if fp not in inc.alerts:
        inc.add_alert(alert)
    a = inc.alerts[fp]
    a["status"] = "resolved"
    a["ends_at"] = parse_ts(alert.get("endsAt"))
    recover_thread(inc)
    if not inc.seen_firing and not inc.thread_ts:
        # 수집기 재시작 등으로 firing을 못 본 경보의 해제: 붙일 스레드가 없으면 채널에 새 글을 만들지 않는다
        jlog("orphan_resolved_ignored", incident_id=inc.id, alertname=a["alertname"])
        inc.resolved_posted = True
        inc.timeline_posted = True
        return
    remaining = inc.open_alerts()
    if remaining:
        try:
            if inc.thread_ts:
                slack_post(f"↘️ 경보 해제 *{a['alertname']}* — 아직 해제 안 된 경보 {len(remaining)}개: "
                           + ", ".join(sorted({inc.alerts[r]['alertname'] or '?' for r in remaining})),
                           thread_ts=inc.thread_ts)
        except SlackError as e:
            jlog("slack_partial_resolved_failed", incident_id=inc.id, error=str(e))
        return
    inc.mark("resolved_received", received_at, "실측: 수집기 시계(웹훅 수신)")
    ends = [x["ends_at"] for x in inc.alerts.values() if x.get("ends_at")]
    inc.mark("resolved", max(ends) if ends else parse_ts(alert.get("endsAt")),
             "Alertmanager endsAt(묶인 경보 중 마지막 해제 시각)")
    inc.status = "resolved"
    post_resolved(inc)


def post_resolved(inc):
    """복구 게시. 실패하면 watcher가 최대 RESOLVED_POST_ATTEMPTS번까지 다시 시도한다."""
    if inc.resolved_posted or inc.resolved_attempts >= CFG["resolved_post_attempts"]:
        return
    inc.resolved_attempts += 1
    text = header_text(inc, "resolved").split("\n")[0] + \
        f"\n정상 복구: Prometheus 해제 {fmt_dual(inc.t.get('resolved'))}"
    try:
        r = slack_post(text, thread_ts=inc.thread_ts)
        inc.mark("resolved_posted", slack_ts_to_dt(r["ts"]), "실측: Slack 메시지 ts")
        inc.resolved_posted = True
        if inc.thread_ts:
            slack_update(inc.thread_ts, header_text(inc, "resolved"), metadata=inc.metadata())
    except SlackError as e:
        jlog("slack_resolved_failed", incident_id=inc.id, error=str(e), attempt=inc.resolved_attempts)


CLAUDE_MARK = re.compile(r"\[Claude 자동분석\]\s*(inc-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]+)")
TIMING_MARK = re.compile(r"claude_timing\s+session_started_at=(\S+)\s+analysis_completed_at=(\S+)")


def check_analysis(inc):
    if inc.analysis:
        return
    try:
        if inc.thread_ts:
            msgs = slack_replies(inc.thread_ts).get("messages", [])[1:]
        else:
            # 최초 알림이 실패하면 Claude는 채널에 새 메시지로 게시함 → 채널 기록에서 찾음
            oldest = inc.t.get("claude_fire_sent") or inc.starts_at or now_utc() - timedelta(hours=1)
            msgs = slack_call("conversations.history", {
                "channel": CFG["slack_channel"], "limit": 50, "oldest": f"{oldest.timestamp():.6f}"},
                http_method="GET").get("messages", [])
    except SlackError as e:
        jlog("slack_replies_failed", incident_id=inc.id, error=str(e))
        return
    for m in msgs:
        text = m.get("text", "")
        mm = CLAUDE_MARK.search(text)
        if mm and mm.group(1) == inc.id:
            inc.analysis = {"ts": m.get("ts"), "user": m.get("user")}
            inc.mark("claude_analysis_posted", slack_ts_to_dt(m.get("ts")), "실측: Slack 메시지 ts")
            tm = TIMING_MARK.search(text)
            if tm:
                inc.mark("claude_session_started", parse_ts(tm.group(1)), "세션 보고: Claude 세션 `date -u`")
                inc.mark("claude_analysis_completed", parse_ts(tm.group(2)), "세션 보고: Claude 세션 `date -u`")
            jlog("claude_analysis_found", incident_id=inc.id, msg_ts=m.get("ts"))
            return


def maybe_post_timeline(inc):
    if inc.timeline_posted or not inc.resolved_posted:
        return
    ref = inc.t.get("claude_fire_accepted") or inc.t.get("collect_end") or inc.t.get("resolved_received")
    waited = secs(ref, now_utc()) or 0
    if inc.claude["fired"] and not inc.analysis and waited < CFG["analysis_wait_minutes"] * 60:
        return  # 분석 답글을 조금 더 기다림
    if inc.claude["fired"] and not inc.analysis:
        inc.gaps.append(f"Claude 분석 답글을 {CFG['analysis_wait_minutes']}분 안에 찾지 못함")
    try:
        slack_post(timeline_text(inc), thread_ts=inc.thread_ts)
        inc.timeline_posted = True
        jlog("incident_summary", **inc.public_state())
    except SlackError as e:
        jlog("slack_timeline_failed", incident_id=inc.id, error=str(e))


def worker():
    while True:
        received_at, payload = EVENTS.get()
        try:
            for alert in payload.get("alerts", []):
                lb = alert.get("labels", {})
                an = lb.get("alertname")
                if an not in CFG["allowed_alertnames"] and lb.get("desyp_incident") != "true":
                    jlog("alert_ignored", alertname=an)
                    continue
                inc, created, attached = get_or_create(alert)
                with inc.lock:
                    inc.received_events.append({"status": alert.get("status"), "alertname": an,
                                                "received_at": iso(received_at)})
                    if alert.get("status") == "firing":
                        if attached or (not created and alert.get("fingerprint") != inc.fingerprint):
                            handle_attached_firing(inc, alert)
                        else:
                            handle_firing(inc, received_at)
                    elif alert.get("status") == "resolved":
                        handle_resolved(inc, alert, received_at)
                        check_analysis(inc)
                        maybe_post_timeline(inc)
        except Exception as e:  # noqa: BLE001
            jlog("worker_error", error=f"{type(e).__name__}: {e}")


def watcher():
    while True:
        time.sleep(CFG["watch_interval"])
        with INC_LOCK:
            items = list(INCIDENTS.values())
        for inc in items:
            if inc.timeline_posted or inc.status in ("dropped_unverified",):
                continue
            # 오래된 사건 정리(6시간)
            if inc.starts_at and now_utc() - inc.starts_at > timedelta(hours=6):
                continue
            with inc.lock:
                try:
                    if inc.status == "resolved" and not inc.resolved_posted:
                        post_resolved(inc)
                    check_analysis(inc)
                    maybe_post_timeline(inc)
                except Exception as e:  # noqa: BLE001
                    jlog("watcher_error", incident_id=inc.id, error=f"{type(e).__name__}: {e}")


# ---------------------------------------------------------------- HTTP 서버


class Handler(BaseHTTPRequestHandler):
    server_version = "desyp-incident-bridge"

    def log_message(self, fmt, *args):  # 기본 접근 로그 끔
        pass

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False, default=str).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/healthz":
            return self._send(200, {"ok": True, "version": BRIDGE_VERSION})
        if self.path == "/incidents":
            with INC_LOCK:
                return self._send(200, [i.public_state() for i in INCIDENTS.values()])
        return self._send(404, {"error": "not_found"})

    def do_POST(self):
        received_at = now_utc()
        if self.path != "/alertmanager":
            return self._send(404, {"error": "not_found"})
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0 or length > 1_000_000:
            return self._send(400, {"error": "bad_length"})
        try:
            payload = json.loads(self.rfile.read(length))
        except ValueError:
            return self._send(400, {"error": "bad_json"})
        jlog("alertmanager_webhook", status=payload.get("status"), alerts=len(payload.get("alerts", [])),
             group_key=redact(payload.get("groupKey"), 200))
        EVENTS.put((received_at, payload))
        # 처리 전에 바로 200 응답: Alertmanager 타임아웃·재전송 방지(중복은 incident_id로 흡수)
        return self._send(200, {"accepted": True})


def main():
    load_targets()
    missing = [k for k in ("slack_token", "slack_channel") if not CFG[k]]
    jlog("startup", version=BRIDGE_VERSION, missing_config=missing,
         claude_configured=bool(CFG["fire_url"] and CFG["fire_token"]), allowed=CFG["allowed_alertnames"])
    threading.Thread(target=worker, daemon=True).start()
    threading.Thread(target=watcher, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", CFG["port"]), Handler).serve_forever()


if __name__ == "__main__":
    main()
