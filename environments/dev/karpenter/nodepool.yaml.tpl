apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata:
  name: event
spec:
  role: desyp-dev-eks-node-role
  amiSelectorTerms:
    - alias: al2023@__AMI_ALIAS_VERSION__
  subnetSelectorTerms:
    - tags:
        karpenter.sh/discovery: desyp-dev-eks
  securityGroupSelectorTerms:
    - tags:
        karpenter.sh/discovery: desyp-dev-eks
  tags:
    Name: desyp-dev-karpenter-event
    Project: DesyP
    Environment: dev
    ManagedBy: Karpenter
  blockDeviceMappings:
    - deviceName: /dev/xvda
      ebs:
        volumeSize: 30Gi
        volumeType: gp3
        encrypted: true
        deleteOnTermination: true
---
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: event-on-demand
spec:
  weight: 10
  template:
    metadata:
      labels:
        desyp.io/nodepool: event
    spec:
      nodeClassRef:
        group: karpenter.k8s.aws
        kind: EC2NodeClass
        name: event
      requirements:
        - key: kubernetes.io/arch
          operator: In
          values:
            - amd64
        - key: kubernetes.io/os
          operator: In
          values:
            - linux
        - key: karpenter.sh/capacity-type
          operator: In
          values:
            - on-demand
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values:
            - c
            - m
            - r
        - key: karpenter.k8s.aws/instance-generation
          operator: Gt
          values:
            - "4"
        - key: karpenter.k8s.aws/instance-size
          operator: In
          values:
            - large
            - xlarge
      expireAfter: 720h
      terminationGracePeriod: 60s
  limits:
    cpu: "32"
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 1m
