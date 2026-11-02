# Runtime 인프라 재구축 순서

## 유지하는 자원

- Terraform 원격 상태 S3 버킷과 lock 파일
- `storage-test`의 S3 데이터
- ECR 저장소와 기존 이미지

## 제거 순서

테스트용 ALB와 외부 k6 EC2를 먼저 제거한다.

```bash
./scripts/destroy-external-load-test.sh
```

Kubernetes 워크로드와 Helm release를 제거한다.

```bash
helm uninstall event-stack -n event --ignore-not-found

kubectl delete nodepool event-on-demand --ignore-not-found

while kubectl get nodeclaims --output name | grep -q .; do
  kubectl get nodeclaims
  sleep 10
done

kubectl delete ec2nodeclass event --ignore-not-found

helm uninstall keda -n keda --ignore-not-found
helm uninstall metrics-server -n kube-system --ignore-not-found
helm uninstall aws-load-balancer-controller -n kube-system --ignore-not-found
helm uninstall karpenter -n kube-system --ignore-not-found
helm uninstall secrets-provider-aws -n kube-system --ignore-not-found
helm uninstall csi-secrets-store -n kube-system --ignore-not-found
```

Terraform root는 의존성의 역순으로 제거한다.

```bash
terraform -chdir=environments/dev/alb-controller destroy
terraform -chdir=environments/dev/keda destroy
terraform -chdir=environments/dev/karpenter destroy
terraform -chdir=environments/dev/event-data destroy
terraform -chdir=environments/dev/cluster destroy
terraform -chdir=environments/dev/network destroy
```

`environments/dev/ecr`과 `environments/dev/storage-test`는 제거하지 않는다.

## 기본 재구축

```bash
export AWS_PROFILE=event-dev
./scripts/bootstrap-all.sh
```

`bootstrap-all.sh`은 다음 순서를 자동 수행한다.

1. Network, Storage, Event Data, ECR 적용
2. 애플리케이션 이미지 Build·Push
3. EKS, Karpenter, KEDA Terraform 적용
4. AWS Load Balancer Controller 설치
5. Metrics Server 설치
6. CSI Driver, Karpenter, KEDA, Event Stack 설치

## 외부 부하테스트 환경

외부 k6 EC2와 인터넷용 ALB는 기본 재구축에 포함하지 않는다.

```bash
./scripts/bootstrap-external-load-test.sh
```

행사 또는 용량 테스트 직전에는 다음 명령으로 사전 확장과 워밍업을 수행한다.

```bash
./scripts/prepare-event-platform.sh
```
