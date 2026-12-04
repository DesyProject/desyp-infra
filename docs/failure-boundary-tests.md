# Processing boundary failure tests

Extract the bundle into the infrastructure repository root.

```bash
AWS_PROFILE=event-dev ./scripts/test-relay-after-sqs.sh
AWS_PROFILE=event-dev ./scripts/test-writer-after-dynamodb.sh
```

The scripts temporarily pause the matching KEDA `ScaledObject`, replace the
normal worker with a fault-enabled test deployment, verify recovery, and restore
the original deployment in an exit trap.
