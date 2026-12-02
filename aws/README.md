# JiApp AWS Tools

Operational scripts for managing the JiApp AWS deployment.

## Setup

```bash
# One-time: create all AWS infrastructure
./aws/setup.sh
```

## Daily Operations

```bash
# Check deployment status (EC2 state, containers, health, logs)
./aws/status.sh

# View logs
./aws/logs.sh app          # Gateway application logs
./aws/logs.sh build        # Docker build logs
./aws/logs.sh watchdog     # Auto-stop watchdog
./aws/logs.sh compose      # Docker Compose logs (all services)

# Deploy new code
./aws/deploy.sh            # Deploy config + pull latest images
./aws/deploy.sh --source   # Also upload source for EC2 build
```

## On the EC2 Instance

These scripts live at `/opt/jiapp/` on the EC2 instance:

| Script | Purpose |
|--------|---------|
| `startup.sh` | Pull images from ECR, start Docker Compose, wait for health |
| `backup.sh` | Compress SQLite databases and upload to S3 |
| `stop-watchdog.sh` | Check idle (yt-dlp + TCP connections), auto-stop after 20 min |
| `build-and-push.sh` | Build ARM64 Docker images from source and push to ECR |

## Architecture

```
Mobile App → API Gateway → Lambda → EC2 (start)
Mobile App → https://<public-hostname>:6700 → Gateway → services
GitHub → deploy.yml → ECR → EC2 (pull)
```

### AWS Resources (filled by setup.sh output)

| Resource | Example |
|----------|---------|
| EC2 | `i-xxxxxxxxxxxxx` (t4g.small) |
| Public IPv4 | auto-assigned, changes every boot (DuckDNS refreshes the A record) |
| Public hostname | `<sub>.duckdns.org` (stable client-facing name) |
| Wake-up URL | `https://<api-id>.execute-api.eu-central-1.amazonaws.com/start` |
| ECR | `<account>.dkr.ecr.eu-central-1.amazonaws.com/jiapp/*` |
| S3 Backups | `jiapp-backups-<account>` |
| S3 Deploy Config | `jiapp-deploy-config-<account>` |

### Certificates

The repository tracks only the CA certificate (`backend/certs/prod/jiapp-ca.crt`)
for mobile app pinning. The server certificate, private key, CSR, and PFX
(`jiapp-server.crt`, `jiapp-server.key`, `jiapp-server.csr`, `server.pfx`)
are generated at deploy time and must never be committed — they embed the
stable public hostname in the SAN (see the cutover runbook below).

## Cutover runbook (issue #967)

The box is stopped most of the month and an Elastic IP bills while it is idle.
The instance now takes an auto-assigned public IPv4 on every boot, and clients
reach it through a stable DuckDNS hostname whose A record `startup.sh` refreshes
at boot. The APK URL, the Android network-security-config entry and
`App__PublicBaseUrl` all use that hostname, which never changes.

> **This procedure is not live yet — it is code/docs only.** The steps below are
> the operator's cutover; the `release-address` in phase 5 is **irreversible**.

### Phase 1 — DuckDNS name + Lambda (no user impact)

1. Sign in at <https://www.duckdns.org>, create the subdomain `jiapp`, and copy
   the account token (one token covers every subdomain on the account).
2. Point the record at the **current** Elastic IP before anything else:
   ```bash
   export ELASTIC_IP=<current-eip>
   export DUCKDNS_TOKEN=<token>
   curl -s "https://www.duckdns.org/update?domains=jiapp&token=$DUCKDNS_TOKEN&ip=$ELASTIC_IP"
   dig jiapp.duckdns.org
   ```
   The curl must print `OK`; `dig` must answer with the EIP at TTL 60.
3. Add to `aws/.env.prod`, keeping `YT_PUBLIC_BASE_URL` on the EIP for now:
   ```bash
   PUBLIC_HOSTNAME=jiapp.duckdns.org
   DUCKDNS_TOKEN=<token>
   YT_PUBLIC_BASE_URL="https://<current-eip>:6700"
   ```
4. Update the wake Lambda (no new IAM grant: it is the same
   `ec2:DescribeInstances` it already calls):
   ```bash
   cd aws/lambda && zip -j /tmp/jiapp-starter.zip starter.py && cd ../..
   aws lambda update-function-code --region eu-central-1 --function-name jiapp-starter \
       --zip-file fileb:///tmp/jiapp-starter.zip
   ```
   `curl -X POST https://<api-id>.execute-api.eu-central-1.amazonaws.com/start`
   must return a body whose `"publicIpAddress"` equals the EIP, and the
   CloudWatch REPORT duration must stay under 10 s.

### Phase 2 — Transitional dual-SAN certificate (old APKs keep working)

Issue a certificate valid for **both** the hostname and the current Elastic IP,
so IP-based APKs keep working while they update to the hostname build. Back up
what rollback needs first, then re-issue from `backend/certs/prod/` (the CA key
and `server.pfx` are gitignored):

```bash
cd backend/certs/prod
cp -p server.pfx server.pfx.eip.bak
cp -p jiapp-server.crt jiapp-server.crt.eip.bak

export PUBLIC_HOSTNAME=jiapp.duckdns.org
export ELASTIC_IP=<current-eip>
export CERT_PASSWORD=<from aws/.env.prod>

openssl req -new -key jiapp-server.key -out jiapp-server.csr \
    -subj "/CN=${PUBLIC_HOSTNAME}"
openssl x509 -req -in jiapp-server.csr -CA jiapp-ca.crt -CAkey jiapp-ca.key \
    -CAcreateserial -out jiapp-server.crt -days 900 \
    -extfile <(printf "subjectAltName=DNS:%s,IP:%s\n" "$PUBLIC_HOSTNAME" "$ELASTIC_IP")
openssl pkcs12 -export -out server.pfx -inkey jiapp-server.key -in jiapp-server.crt \
    -certfile jiapp-ca.crt -passout env:CERT_PASSWORD

openssl verify -CAfile jiapp-ca.crt -verify_hostname "$PUBLIC_HOSTNAME" jiapp-server.crt
openssl verify -CAfile jiapp-ca.crt -verify_ip "$ELASTIC_IP" jiapp-server.crt
cd ../../..
```

Both verifies must print `OK`. The CA (`jiapp-ca.crt`) and the APK's pinned copy
(`mobile/android/app/src/main/res/raw/jiapp_prod_ca`) are unchanged — no
re-pinning needed.

Deploy and restart the service explicitly (`release.sh --no-build` uploads
`.env.prod`, `startup.sh` and `server.pfx`):

```bash
./aws/release.sh --no-build
source aws/.env
aws ssm send-command --region eu-central-1 --instance-ids "$EC2_INSTANCE_ID" \
    --document-name AWS-RunShellScript \
    --parameters 'commands=["sudo systemctl restart jiapp.service"]'
```

The release writes the account-wide DuckDNS token to `/opt/jiapp/.env` —
confirm it is `0600` on the instance (`deploy.sh` re-applies
`chmod 600 /opt/jiapp/.env` on every deploy).

`compose up -d` alone does **not** recreate an unchanged gateway container, so
the explicit restart is required. Then verify:

```bash
source aws/.env
export ELASTIC_IP=<current-eip>
CMD_ID=$(aws ssm send-command --region eu-central-1 --instance-ids "$EC2_INSTANCE_ID" \
    --document-name AWS-RunShellScript \
    --parameters 'commands=["journalctl -u jiapp.service -n 50 --no-pager | grep DDNS"]' \
    --query "Command.CommandId" --output text)
sleep 8
aws ssm get-command-invocation --region eu-central-1 --command-id "$CMD_ID" \
    --instance-id "$EC2_INSTANCE_ID" --query StandardOutputContent --output text
./aws/status.sh
openssl s_client -connect jiapp.duckdns.org:6700 \
    -CAfile backend/certs/prod/jiapp-ca.crt \
    -verify_hostname jiapp.duckdns.org </dev/null
openssl s_client -connect "$ELASTIC_IP":6700 \
    -CAfile backend/certs/prod/jiapp-ca.crt -verify_ip "$ELASTIC_IP" </dev/null
```

Both `s_client` runs must end with `Verify return code: 0 (ok)`, and an old
IP-based APK must still work.

### Phase 3 — Hostname APK + forced update

1. In `mobile/.env`, set `JIAPP_API_URL=https://jiapp.duckdns.org:6700/api/v1`
   and remove `JIAPP_PROD_IP` (it is ignored). Build the prod release —
   `build-apk.sh` bumps `versionCode` itself:
   ```bash
   ./build-apk.sh --prod --release
   ```
2. Confirm the build injected the hostname into both generated files:
   ```bash
   grep -n "jiapp.duckdns.org" mobile/android/app/src/main/res/xml/network_security_config.xml
   grep -n "jiapp.duckdns.org" mobile/src/config.generated.ts
   ```
3. Publish the APK and commit the version bump:
   ```bash
   ./publish-apk.sh
   git add mobile/android/app/build.gradle
   git commit -m "chore(mobile): bump versionCode"
   ```
4. Test the new APK end to end, including a song download.
5. Once it works, switch the backend to the hostname and arm the update gate so
   every install upgrades to the hostname build — in `aws/.env.prod`:
   ```bash
   YT_PUBLIC_BASE_URL=https://jiapp.duckdns.org:6700
   APP_UPDATE_MIN_VERSION_CODE=<new versionCode>
   APP_UPDATE_DOWNLOAD_URL=<published APK URL>
   ```
   `APP_UPDATE_MIN_VERSION_CODE` must not exceed the freshly published
   versionCode (preflight it against S3 `apk-metadata.json`, or clients gate
   themselves out), and `APP_UPDATE_DOWNLOAD_URL` is required once it is non-zero.
   Keep the download URL on a host the OLD APKs trust (the EIP) while they
   update: their network-security-config trusts the prod CA only for the
   injected IP domain, so moving it to the hostname at the same time makes the
   update download itself fail. Then `./aws/release.sh --no-build`; an old APK
   must now show the update screen.

### Phase 4 — Grace window

The operator picks 14-30 days after publishing the hostname APK. There is no
client telemetry, so the gate is calendar-based, not drain-based. The EIP stays
attached and the cost is unchanged; both the IP and the hostname stay reachable
for any straggler.

### Phase 5 — Final cert + release (step 1 is client-breaking; step 6 is irreversible)

The real point of no return is step 1, not step 6: re-issuing without the IP
SAN removes TLS from every IP-only APK, whose baked-in `https://<eip>` base URL
is also where the update gate is fetched — a straggler can no longer reach the
update screen. Step 1 is client-breaking but reversible (restore the dual-SAN
backup); step 6 is the only irreversible AWS action.

1. Re-issue with `subjectAltName=DNS:jiapp.duckdns.org` only, deploy, and
   restart `jiapp.service`:
   ```bash
   cd backend/certs/prod
   cp -p server.pfx server.pfx.dual.bak
   cp -p jiapp-server.crt jiapp-server.crt.dual.bak
   export PUBLIC_HOSTNAME=jiapp.duckdns.org
   export ELASTIC_IP=<current-eip>   # only for the -verify_ip check below
   export CERT_PASSWORD=<from aws/.env.prod>

   openssl req -new -key jiapp-server.key -out jiapp-server.csr \
       -subj "/CN=${PUBLIC_HOSTNAME}"
   openssl x509 -req -in jiapp-server.csr -CA jiapp-ca.crt -CAkey jiapp-ca.key \
       -CAcreateserial -out jiapp-server.crt -days 900 \
       -extfile <(printf "subjectAltName=DNS:%s\n" "$PUBLIC_HOSTNAME")
   openssl pkcs12 -export -out server.pfx -inkey jiapp-server.key -in jiapp-server.crt \
       -certfile jiapp-ca.crt -passout env:CERT_PASSWORD
   cd ../../..

   ./aws/release.sh --no-build
   source aws/.env
   aws ssm send-command --region eu-central-1 --instance-ids "$EC2_INSTANCE_ID" \
       --document-name AWS-RunShellScript \
       --parameters 'commands=["sudo systemctl restart jiapp.service"]'
   ```
   The hostname must verify and `-verify_ip` must now fail:
   ```bash
   openssl x509 -in backend/certs/prod/jiapp-server.crt -noout -ext subjectAltName
   openssl verify -CAfile backend/certs/prod/jiapp-ca.crt \
       -verify_hostname jiapp.duckdns.org backend/certs/prod/jiapp-server.crt
   openssl verify -CAfile backend/certs/prod/jiapp-ca.crt \
       -verify_ip "$ELASTIC_IP" backend/certs/prod/jiapp-server.crt   # must fail
   ```
2. Stop the instance and wait until it reports `stopped`:
   ```bash
   aws ec2 stop-instances --region eu-central-1 --instance-ids "$EC2_INSTANCE_ID"
   aws ec2 wait instance-stopped --region eu-central-1 --instance-ids "$EC2_INSTANCE_ID"
   ```
   The wait is required: `stop-instances` returns while the instance is still
   `stopping`, and the wake Lambda's `start_instances` raises
   `IncorrectInstanceState` → 503 during that window.
3. Disassociate the address (reversible):
   ```bash
   aws ec2 describe-addresses --region eu-central-1 \
       --query "Addresses[?PublicIp=='${ELASTIC_IP}'].AssociationId" --output text
   aws ec2 disassociate-address --region eu-central-1 \
       --association-id <association-id>
   ```
4. Wake: the Lambda returns a **new** `publicIpAddress`; `dig jiapp.duckdns.org`
   follows within ~1 min; `./aws/status.sh` is green; a cold wake on the phone
   completes under 120 s; `./aws/smoke-download-url.sh` passes.
5. Stop and wake a second time to confirm DNS follows the new IP.
6. Derive the allocation id once — `setup.sh` no longer allocates an EIP, so
   never hardcode it:
   ```bash
   ALLOC_ID=$(aws ec2 describe-addresses --region eu-central-1 \
       --public-ips "$ELASTIC_IP" --query 'Addresses[0].AllocationId' --output text)
   ```
   Release the (now idle) address — **you cannot get it back**:
   ```bash
   aws ec2 release-address --region eu-central-1 --allocation-id "$ALLOC_ID"
   ```
   Then remove `ELASTIC_IP` from `aws/.env`.
7. Bill check: `aws ec2 describe-addresses --region eu-central-1` returns `[]`,
   and Cost Explorer shows `EUC1-PublicIPv4:IdleAddress` = 0 from release day.

**Rollback (any time before Phase 5 step 6):** re-associate the EIP, restart
`jiapp.service`, restore the right server certificate, deploy, restart, and
lower `APP_UPDATE_MIN_VERSION_CODE`. Restore `.dual.bak` once a hostname APK
has been published (Phases 3-5); restore `.eip.bak` only before that, because
after Phase 5 step 1 `.eip.bak` holds the pre-cutover IP-only cert and no longer
matches the deployed clients. Step 1 is client-breaking but reversible; step 6
is the only irreversible AWS action.

```bash
ALLOC_ID=$(aws ec2 describe-addresses --region eu-central-1 \
    --public-ips "$ELASTIC_IP" --query 'Addresses[0].AllocationId' --output text)
aws ec2 associate-address --region eu-central-1 --instance-id "$EC2_INSTANCE_ID" \
    --allocation-id "$ALLOC_ID"
# Swap in the .eip.bak pair instead if no hostname APK has shipped yet.
cp -p backend/certs/prod/server.pfx.dual.bak backend/certs/prod/server.pfx
cp -p backend/certs/prod/jiapp-server.crt.dual.bak backend/certs/prod/jiapp-server.crt
./aws/release.sh --no-build
# restart jiapp.service via the SSM command from Phase 2
```

An APK publish is forward-only — rebuild with a higher versionCode rather than
trying to republish the old one.

### DuckDNS token rotation

The DuckDNS token is account-wide (it covers every subdomain on the account).
It lives in `aws/.env.prod`, is uploaded to `/opt/jiapp/.env` on the instance,
and is never logged. If it leaks: regenerate it at <https://www.duckdns.org>,
update `DUCKDNS_TOKEN` in `aws/.env.prod`, run `./aws/release.sh --no-build`,
and restart `jiapp.service` so the boot-time updater uses the new token.

### DuckDNS vs Route 53

DuckDNS is free. Route 53 would give a custom domain for ≈ $12/yr plus a $0.50/mo
hosted zone. Upgrading later means replacing the body of `update_public_dns()` in
`aws/startup.sh` with a `route53 change-resource-record-sets` call plus one IAM
grant (`route53:ChangeResourceRecordSets`) on the instance role — nothing else in
the client, the certificate or compose changes.

## GitHub CI (not yet enabled)

To enable auto-deploy on push to main:
1. Set GitHub Secrets: `AWS_DEPLOY_ROLE_ARN`, `EC2_INSTANCE_ID`
2. Add `docker buildx` for ARM64 cross-compilation in CI

See `../deployment_plan/DEPLOYMENT_PLAN.md` for full architecture documentation.
