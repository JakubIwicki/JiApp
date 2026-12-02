#!/bin/bash
# JiApp startup — pulls deploy tag from S3, starts Docker Compose.
# Runs on every EC2 boot via systemd (jiapp.service).
set -euo pipefail

# Signal the health watchdog to stand down while we (re)start the stack.
touch /tmp/jiapp_deploying
trap 'rm -f /tmp/jiapp_deploying; [[ -n "${DNS_PID:-}" ]] && kill "$DNS_PID" 2>/dev/null || true' EXIT

# Retry AWS credential check — IMDS can lag behind boot on t4g/ARM
ACCOUNT_ID=""
for i in $(seq 1 12); do
    if ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null); then
        break
    fi
    echo "[$(date)] Waiting for AWS credentials... attempt $i/12"
    sleep 5
done
if [ -z "$ACCOUNT_ID" ]; then
    echo "[$(date)] ERROR: AWS credentials unavailable after 12 attempts" >&2
    exit 1
fi
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || echo "")
REGION=$(curl -s -H "X-aws-ec2-metadata-token: ${TOKEN}" http://169.254.169.254/latest/meta-data/placement/region 2>/dev/null || echo "eu-central-1")
BUCKET="jiapp-deploy-config-${ACCOUNT_ID}"

echo "[$(date)] JiApp startup — phase 0: fetch deploy config"

# Ensure /opt/jiapp/data and logs exist
mkdir -p /opt/jiapp/{data,logs}
cd /opt/jiapp

# Source secrets first (JWT_KEY, CERT_PASSWORD, etc.) — may contain stale IMAGE_TAG
set -a; source /opt/jiapp/.env; set +a

# Refresh the DuckDNS A record for this boot's auto-assigned public IP.
# Fail-open: a DNS hiccup must never block the stack from starting.
update_public_dns() {
    if [[ -z "${PUBLIC_HOSTNAME:-}" ]] || [[ -z "${DUCKDNS_TOKEN:-}" ]]; then
        echo "[$(date)] DDNS: PUBLIC_HOSTNAME/DUCKDNS_TOKEN not set — skipping public DNS update"
        return 0
    fi

    if [[ "$PUBLIC_HOSTNAME" != *.duckdns.org ]]; then
        echo "[$(date)] ERROR: DDNS: PUBLIC_HOSTNAME '$PUBLIC_HOSTNAME' is not a *.duckdns.org name — skipping" >&2
        return 0
    fi

    local subdomain="${PUBLIC_HOSTNAME%.duckdns.org}"
    local imds_token public_ip
    imds_token=$(curl -s --connect-timeout 2 --max-time 5 --fail -X PUT "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || echo "")
    public_ip=$(curl -s --connect-timeout 2 --max-time 5 --fail -H "X-aws-ec2-metadata-token: ${imds_token}" \
        "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null || echo "")
    if [ -z "$public_ip" ]; then
        echo "[$(date)] ERROR: DDNS: could not read public IPv4 from instance metadata" >&2
        return 0
    fi

    local attempt response
    for attempt in $(seq 1 5); do
        response=$(printf 'url = "https://www.duckdns.org/update?domains=%s&token=%s&ip=%s"\n' "$subdomain" "$DUCKDNS_TOKEN" "$public_ip" \
            | curl -s --max-time 10 --config - 2>/dev/null || echo "")
        if [[ "$response" = "OK" ]]; then
            echo "[$(date)] DDNS: ${PUBLIC_HOSTNAME} -> ${public_ip}"
            return 0
        fi
        echo "[$(date)] DDNS: update failed (attempt ${attempt}/5)"
        if [[ "$attempt" -lt 5 ]]; then
            sleep 5
        fi
    done

    echo "[$(date)] ERROR: DDNS: update for ${PUBLIC_HOSTNAME} failed after 5 attempts" >&2
    return 0
}

# Pull latest deploy tag from S3 (takes priority over any stale IMAGE_TAG in .env)
IMAGE_TAG=$(aws s3 cp "s3://${BUCKET}/current-tag.txt" - 2>/dev/null || echo "latest")
echo "[$(date)] Deploying IMAGE_TAG=${IMAGE_TAG}"

# Login to ECR (retry — credentials can expire mid-script or transient network issues)
for i in $(seq 1 6); do
    if aws ecr get-login-password --region "${REGION}" 2>/dev/null \
        | docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com" 2>/dev/null; then
        break
    fi
    echo "[$(date)] ECR login failed — retry $i/6"
    sleep 5
done

# Export for docker compose interpolation
export IMAGE_TAG
export ECR_BASE="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/jiapp"

# Refresh DNS in parallel with the image pull.
update_public_dns &
DNS_PID=$!

# Pull images
echo "[$(date)] Pulling images..."
docker compose -f docker-compose.yml -f docker-compose.prod.yml pull 2>&1 | tail -5

# Start services
echo "[$(date)] Starting services..."
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d

# Wait for Gateway health check (max 60s)
echo "[$(date)] Waiting for Gateway health check..."
for i in $(seq 1 30); do
    if curl -sk https://localhost:6700/health 2>/dev/null | grep -qi 'healthy'; then
        echo "[$(date)] Gateway healthy after ${i}s"
        break
    fi
    sleep 2
done

# Wait for the DDNS job, but never defer startup by more than 30s.
for _ in $(seq 1 30); do
    if ! kill -0 "$DNS_PID" 2>/dev/null; then
        break
    fi
    sleep 1
done
if kill -0 "$DNS_PID" 2>/dev/null; then
    echo "[$(date)] DDNS: update still running after 30s — continuing" >&2
    kill "$DNS_PID" 2>/dev/null || true
fi
wait "$DNS_PID" || true
echo "[$(date)] Startup complete — IMAGE_TAG=${IMAGE_TAG}"
