# Event Load Test Automation v2

## 포함 파일

- `scripts/run-external-distributed-load-test.sh`: 총 RPS를 외부 Worker에 균등 분배하며 나머지 RPS도 정확히 할당한다.
- `scripts/prepare-event-platform.sh`: Event API·Relay·Writer 사전 확장, ALB 등록 대기, 300 RPS 워밍업, SQS 안정화를 자동화한다.
- `scripts/generate-load-test-report.sh`: 외부 ALB 집계 JSON을 Markdown 표로 변환한다.
- `docs/event-load-test-results.md`: 3,000 RPS 검증 결과와 개선 내용을 정리한 포트폴리오용 문서다.

## 적용

저장소 루트에서 압축을 덮어쓴 뒤 실행 권한과 구문을 검증한다.

```bash
unzip -o "$HOME/event-load-test-automation-v2.zip" -d .

chmod +x \
  scripts/run-external-distributed-load-test.sh \
  scripts/prepare-event-platform.sh \
  scripts/generate-load-test-report.sh

bash -n \
  scripts/run-external-distributed-load-test.sh \
  scripts/prepare-event-platform.sh \
  scripts/generate-load-test-report.sh
```

## 행사 또는 본 테스트 준비

```bash
./scripts/prepare-event-platform.sh
```

기본값은 Event API 5개, Relay 10개, Writer 10개, `event-warmup` 대상 300 RPS 30초다.

## 5,000 RPS 테스트

```bash
./scripts/run-external-distributed-load-test.sh 5000 60
```

외부 Worker가 3대이면 자동으로 `1667/1667/1666 RPS`를 할당한다.

## 결과 보고서 생성

```bash
./scripts/generate-load-test-report.sh
```

기본 출력은 `~/event-project/load-test/results/event-load-test-report.md`다.
