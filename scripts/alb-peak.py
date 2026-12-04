#!/usr/bin/env python3
"""이벤트 ALB 접근 로그로 1초 단위 요청 피크 계산.

  aws s3 sync s3://desyp-dev-alb-logs-<계정>/event-edge/ alb-logs/ --region ap-northeast-2
  python scripts/alb-peak.py alb-logs                       # 전체
  python scripts/alb-peak.py alb-logs --path /api/event/entries --from 2026-11-29T14:00 --to 2026-11-29T14:15

- 시각은 request_creation_time(ALB가 요청을 받은 시각) 기준, KST로 표시
- ALB는 5분마다 로그 파일을 올림(마지막 5분은 늦게 들어옴)
- CloudFront·WAF에서 막힌 요청은 ALB까지 오지 않으므로 포함되지 않음
"""
import argparse
import collections
import gzip
import os
import shlex
import sys
from datetime import datetime, timedelta, timezone

KST = timezone(timedelta(hours=9))


def parse_kst(s):
    return datetime.fromisoformat(s).replace(tzinfo=KST) if s else None


def iter_lines(root):
    for dp, _, files in os.walk(root):
        for f in sorted(files):
            p = os.path.join(dp, f)
            if f.endswith(".log.gz"):
                with gzip.open(p, "rt", encoding="utf-8", errors="replace") as fh:
                    yield from fh
            elif f.endswith(".log"):
                with open(p, encoding="utf-8", errors="replace") as fh:
                    yield from fh


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("logdir")
    ap.add_argument("--path", default="/api/", help="이 문자열로 시작하는 경로만 (기본 /api/)")
    ap.add_argument("--from", dest="since", help="KST, 예: 2026-11-29T14:00")
    ap.add_argument("--to", dest="until", help="KST, 예: 2026-11-29T14:15")
    ap.add_argument("--top", type=int, default=10)
    a = ap.parse_args()
    since, until = parse_kst(a.since), parse_kst(a.until)

    per_sec = collections.Counter()
    per_sec_status = collections.defaultdict(collections.Counter)
    per_min = collections.Counter()
    status = collections.Counter()
    total = bad = 0
    first = last = None
    for line in iter_lines(a.logdir):
        try:
            f = shlex.split(line)
            req = f[12].split(" ")
            path = req[1].split("://", 1)[-1]
            path = "/" + path.split("/", 1)[1] if "://" in req[1] else req[1]
            created = datetime.fromisoformat(f[21].replace("Z", "+00:00")).astimezone(KST)
        except Exception:  # noqa: BLE001
            bad += 1
            continue
        if not path.startswith(a.path):
            continue
        if (since and created < since) or (until and created >= until):
            continue
        total += 1
        sec = created.replace(microsecond=0)
        code = f[8]
        per_sec[sec] += 1
        per_sec_status[sec][code] += 1
        per_min[sec.replace(second=0)] += 1
        status[code] += 1
        first = min(first, created) if first else created
        last = max(last, created) if last else created

    if not total:
        print("해당 조건의 요청이 없습니다.", f"(읽지 못한 줄 {bad})" if bad else "")
        return 1
    print(f"요청 {total}건 ({a.path}*), {first:%m-%d %H:%M:%S} ~ {last:%H:%M:%S} KST, 읽지 못한 줄 {bad}")
    print("ALB 응답 코드:", ", ".join(f"{k}={v}" for k, v in sorted(status.items())))
    print(f"\n1초 최대 TOP {a.top}")
    for sec, n in per_sec.most_common(a.top):
        st = ", ".join(f"{k}={v}" for k, v in sorted(per_sec_status[sec].items()))
        print(f"  {sec:%H:%M:%S}  {n:>6}건/초  ({st})")
    print("\n분당 요청 (분 평균 초당)")
    for m in sorted(per_min):
        print(f"  {m:%H:%M}  {per_min[m]:>7}건  ({per_min[m] / 60:.1f}/초)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
