# DesyP 인프라 실행

## 이벤트 설정

```bash
cd ~/event-project-teammate/desyp-infra
git switch feature/monitoring-incident-automation
git pull --ff-only

cp environments/dev/event.env.example environments/dev/event.env
nano environments/dev/event.env
```

`event.env`에서 `EVENT_ID`, `EVENT_START_AT`, `EVENT_END_AT`,
`EVENT_ALLOWED_ORIGINS`, `EVENT_WINNING_NUMBERS`, 이미지 태그를 설정합니다.

## 전체 인프라 올리기

```bash
export AWS_PROFILE=event-dev
./scripts/bootstrap-all.sh
```

## 기존 인프라에서 리허설·실제 이벤트 준비

```bash
./scripts/ready-event.sh
```

이 스크립트는 설정 반영, Event API·Relay·Writer 사전 확장, 외부 status와
각 Origin의 CORS preflight 검증까지 수행합니다. 실제 응모 POST는 보내지 않습니다.

## 전체 인프라 내리기

기본 실행은 재사용할 ECR 이미지, monitoring-test S3 버킷, ACM 인증서를 보존합니다.

```bash
export ADMIN_CIDR="$(curl --silent https://checkip.amazonaws.com)/32"
./scripts/destroy-all-safe.sh
```

ECR 이미지·monitoring-test 데이터·ACM 인증서까지 모두 삭제할 때만 다음과 같이 실행합니다.

```bash
DESTROY_PERSISTENT=true \
DESTROY_DNS=true \
./scripts/destroy-all-safe.sh
```

# External ALB load test

```bash
cd ~/event-project-teammate/desyp-infra
unzip -o ~/alb-external-test-v1.zip -d .
chmod +x scripts/*.sh

export AWS_PROFILE=event-dev

./scripts/bootstrap-alb-controller.sh
./scripts/bootstrap-external-load-test.sh
```

애플리케이션을 사전 확장한 뒤 테스트합니다.

```bash
kubectl scale deployment event-api -n event --replicas=5
kubectl patch scaledobject relay -n event --type merge \
  --patch '{"spec":{"minReplicaCount":10}}'
kubectl patch scaledobject writer -n event --type merge \
  --patch '{"spec":{"minReplicaCount":10}}'

kubectl rollout status deployment/event-api -n event --timeout=15m
kubectl rollout status deployment/relay -n event --timeout=15m
kubectl rollout status deployment/writer -n event --timeout=15m

DYNAMO_BEFORE="$(get_dynamo_count)"
./scripts/run-external-distributed-load-test.sh 3000 60
```

결과 및 최종 반영을 확인한 뒤 ALB와 부하 생성기를 제거합니다.

```bash
./scripts/destroy-external-load-test.sh
```
