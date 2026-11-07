apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: event-api-edge
  namespace: event
  labels:
    app.kubernetes.io/name: event-api-edge
    app.kubernetes.io/part-of: event-stack
  annotations:
    alb.ingress.kubernetes.io/load-balancer-name: desyp-dev-event-edge
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80}]'
    alb.ingress.kubernetes.io/security-groups: "__ALB_SECURITY_GROUP_ID__"
    alb.ingress.kubernetes.io/manage-backend-security-group-rules: "false"
    alb.ingress.kubernetes.io/conditions.event-api: >-
      [{"field":"http-header","httpHeaderConfig":{"httpHeaderName":"X-Desyp-Origin-Verify","values":["__ORIGIN_VERIFY_VALUE__"]}}]
    alb.ingress.kubernetes.io/healthcheck-path: /actuator/health/readiness
    alb.ingress.kubernetes.io/healthcheck-port: traffic-port
    alb.ingress.kubernetes.io/healthcheck-protocol: HTTP
    alb.ingress.kubernetes.io/success-codes: "200"
    alb.ingress.kubernetes.io/target-group-attributes: load_balancing.algorithm.type=least_outstanding_requests,stickiness.enabled=false,deregistration_delay.timeout_seconds=30
    alb.ingress.kubernetes.io/load-balancer-attributes: deletion_protection.enabled=false,idle_timeout.timeout_seconds=60
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: event-api
                port:
                  number: 80
