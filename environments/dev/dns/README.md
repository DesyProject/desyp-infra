# Event API Domain Certificate

This persistent stack requests the `us-east-1` ACM certificate used by CloudFront. Gabia remains authoritative for `desyp.site`, so the validation and service CNAME records are registered manually in Gabia.

## Apply

```bash
export AWS_PROFILE=event-dev
export AWS_REGION=ap-northeast-2
export AWS_PAGER=""

aws sts get-caller-identity

terraform -chdir=environments/dev/dns init -reconfigure
terraform -chdir=environments/dev/dns plan -out=/tmp/desyp-dns.tfplan
terraform -chdir=environments/dev/dns apply /tmp/desyp-dns.tfplan
terraform -chdir=environments/dev/dns output -json certificate_validation_records
```

Register every returned record in Gabia as a `CNAME`. Gabia automatically appends `.desyp.site`, so enter the host without that suffix if the UI shows it beside the host field.

Example:

```bash
terraform -chdir=environments/dev/dns output -json certificate_validation_records |
  jq -r '.[] | "type=\(.type) host=\(.name) value=\(.value)"'
```

Wait until the certificate is issued:

```bash
CERTIFICATE_ARN="$(
  terraform -chdir=environments/dev/dns output -raw certificate_arn
)"

aws acm describe-certificate \
  --profile event-dev \
  --region us-east-1 \
  --certificate-arn "$CERTIFICATE_ARN" \
  --query 'Certificate.Status' \
  --output text
```

The expected result is `ISSUED`.

## Connect CloudFront

After the certificate is issued, enable the custom domain on the edge stack:

```bash
CUSTOM_DOMAIN_NAME=event-api.desyp.site \
ENABLE_CUSTOM_DOMAIN=true \
  ./scripts/bootstrap-edge.sh
```

Register the printed CloudFront domain in Gabia:

| Type | Host | Value |
| --- | --- | --- |
| CNAME | `event-api` | `dxxxxxxxxxxxx.cloudfront.net.` |

Verify the public path:

```bash
curl -fsS https://event-api.desyp.site/actuator/health
```

## Previous Route 53 zone

The first version of this stack created a delegated Route 53 zone. `scripts/bootstrap-dns.sh` deletes that zone only when Terraform state owns it and it contains no records other than the default NS and SOA records. If any user record exists, the script stops before apply.
