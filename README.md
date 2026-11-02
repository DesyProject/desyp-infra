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
