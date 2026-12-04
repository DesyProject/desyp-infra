# Event Platform 부하테스트 결과

## 검증 구성

- 요청 경로: 외부 EC2 k6 3대 → ALB → EKS Event API → MemoryDB Redis Stream → Relay → SQS → Writer → DynamoDB
- 부하 생성기: `c7i.xlarge` 3대
- 애플리케이션 사전 확장: Event API 5개, Relay 10개, Writer 10개
- Karpenter NodePool CPU 상한: 32 vCPU
- 최종 테스트 목표: 5,000 RPS, 60초
- 성능 기준: HTTP 실패율 1% 미만, Dropped 0건, p95 500ms 미만, p99 1,000ms 미만

## 측정 결과

| 시나리오 | 실제 RPS | 요청 | 실패 | Dropped | 평균 | p95 | p99 | 최대 | DynamoDB 반영 | 판정 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|:---:|
| 사전 확장만 적용 | 2,999.64 | 180,003 | 0 | 0 | 136.64ms | 1,226.65ms | 2,213.49ms | 3,353.17ms | 180,003/180,003 | 지연 기준 실패 |
| 300 RPS 30초 워밍업 후 | 2,999.61 | 180,002 | 0 | 0 | 6.40ms | 8.82ms | 21.33ms | 225.73ms | 180,002/180,002 | **PASS** |
| 동일 워밍업 후 5,000 RPS | 4,999.37 | 300,004 | 0 | 0 | 6.50ms | 9.28ms | 20.59ms | 130.41ms | 300,004/300,004 | **PASS** |

백분위 지연시간은 전체 합산 값이 아니라 세 Worker의 값 중 가장 높은 값이다.

## 문제와 개선

1. Event API가 MemoryDB 클러스터 엔드포인트를 단일 Redis 설정인 `SPRING_DATA_REDIS_HOST`로 사용해 일부 Pod에서 HTTP 500이 발생했다.
2. Spring Boot 설정을 `SPRING_DATA_REDIS_CLUSTER_NODES`로 변경해 모든 Pod가 Redis Cluster 토폴로지와 primary를 올바르게 탐색하도록 수정했다.
3. 사전 확장만 적용한 테스트에서는 시작 직후 약 10초간 JVM JIT 및 Redis 연결 초기화 지연이 발생했다.
4. 본 테스트 전에 300 RPS를 30초간 전송해 애플리케이션과 Redis 연결을 워밍업했다.
5. 같은 용량에서 p95가 1,226.65ms에서 8.82ms로, p99가 2,213.49ms에서 21.33ms로 개선됐다.

## 결론

- 워밍업 이후 5,000 RPS를 요청 실패와 누락 없이 처리했다.
- API가 수락한 180,002건이 DynamoDB에 모두 반영돼 비동기 파이프라인의 데이터 정합성을 확인했다.
- 실제 행사 운영 절차는 `사전 확장 → Pod 및 ALB 대상 준비 → 전용 이벤트 ID로 워밍업 → 본 이벤트 → backlog 소진 확인 → 기본 규모 복귀`로 구성한다.
