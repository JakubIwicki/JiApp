#!/bin/bash
# JiApp Status — check EC2 state, container health, and recent logs.
# Usage: ./status.sh [ec2-instance-id]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REGION="${AWS_REGION:-eu-central-1}"
INSTANCE_ID="${1:-${EC2_INSTANCE_ID:-}}"
if [ -z "$INSTANCE_ID" ]; then echo "Usage: $0 <instance-id>  (or set EC2_INSTANCE_ID)" >&2; exit 1; fi

echo "═══════════════════════════════════════════"
echo " JiApp Status"
echo "═══════════════════════════════════════════"

# ── EC2 state ──
STATE=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$INSTANCE_ID" \
    --query "Reservations[0].Instances[0].State.Name" --output text 2>/dev/null || echo "unknown")
PUBLIC_IP=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$INSTANCE_ID" \
    --query "Reservations[0].Instances[0].PublicIpAddress" --output text 2>/dev/null || echo "none")
if [ -z "$PUBLIC_IP" ] || [ "$PUBLIC_IP" = "None" ]; then
    PUBLIC_IP="none"
fi

# Prefer the environment; otherwise read ONLY PUBLIC_HOSTNAME from .env.prod
# (source nothing — it holds secrets).
PUBLIC_HOSTNAME="${PUBLIC_HOSTNAME:-}"
if [ -z "$PUBLIC_HOSTNAME" ] && [ -f "$SCRIPT_DIR/.env.prod" ]; then
    PUBLIC_HOSTNAME=$(grep -E '^PUBLIC_HOSTNAME=' "$SCRIPT_DIR/.env.prod" | head -n1 | cut -d= -f2- || true)
fi

echo "  EC2:       $INSTANCE_ID ($STATE)"
echo "  Public IP: $PUBLIC_IP"

if [ -n "$PUBLIC_HOSTNAME" ]; then
    echo "  Hostname:  $PUBLIC_HOSTNAME"
    RESOLVED_IP=""
    if command -v getent >/dev/null 2>&1; then
        RESOLVED_IP=$(getent hosts "$PUBLIC_HOSTNAME" 2>/dev/null | awk '{print $1; exit}' || true)
    fi
    if [ -z "$RESOLVED_IP" ] && command -v dig >/dev/null 2>&1; then
        RESOLVED_IP=$(dig +short "$PUBLIC_HOSTNAME" 2>/dev/null | head -n1 || true)
    fi
    if [ -z "$RESOLVED_IP" ]; then
        echo "  DNS:       unresolved"
    elif [ "$RESOLVED_IP" = "$PUBLIC_IP" ]; then
        echo "  DNS:       $RESOLVED_IP (matches)"
    else
        echo "  DNS:       $RESOLVED_IP (STALE, expected until TTL 60s expires)"
    fi
fi

# ── SSM reachable? ──
SSM_STATUS=$(aws ssm describe-instance-information --region "$REGION" \
    --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
    --query "InstanceInformationList[0].PingStatus" --output text 2>/dev/null || echo "offline")
echo "  SSM:       $SSM_STATUS"

if [ "$SSM_STATUS" != "Online" ]; then
    echo ""
    echo "  Instance is not reachable via SSM."
    echo "  Wake it up: curl -X POST ${API_GATEWAY_URL:-https://<your-api-gateway-id>.execute-api.<region>.amazonaws.com}/start"
    exit 0
fi

# ── Container status ──
echo ""
echo "  Containers:"
CMD_ID=$(aws ssm send-command --region "$REGION" --instance-ids "$INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --parameters 'commands=["docker ps --format \"table {{.Names}}\t{{.Status}}\t{{.Ports}}\" 2>/dev/null || echo no-containers"]' \
    --query "Command.CommandId" --output text)

sleep 6
aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" \
    --instance-id "$INSTANCE_ID" --query "StandardOutputContent" --output text 2>/dev/null | \
    while IFS= read -r line; do echo "    $line"; done

# ── Health check ──
echo ""
echo "  Health check:"
if [ -n "$PUBLIC_HOSTNAME" ]; then
    HEALTH_URL="https://${PUBLIC_HOSTNAME}:6700/health"
    HEALTH=$(curl -sS --cacert "$SCRIPT_DIR/../backend/certs/prod/jiapp-ca.crt" \
        --max-time 8 "$HEALTH_URL" 2>/dev/null || echo "unreachable")
    echo "    $HEALTH_URL -> $HEALTH"
elif [ -n "$PUBLIC_IP" ] && [ "$PUBLIC_IP" != "none" ]; then
    HEALTH_URL="https://${PUBLIC_IP}:6700/health"
    HEALTH=$(curl -sk "$HEALTH_URL" 2>/dev/null || echo "unreachable")
    echo "    $HEALTH_URL -> $HEALTH"
fi

# ── Recent logs ──
echo ""
echo "  Recent activity (watchdog):"
CMD_ID=$(aws ssm send-command --region "$REGION" --instance-ids "$INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --parameters 'commands=["tail -5 /opt/jiapp/logs/watchdog.log 2>/dev/null || echo no-watchdog-log"]' \
    --query "Command.CommandId" --output text)

sleep 6
aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" \
    --instance-id "$INSTANCE_ID" --query "StandardOutputContent" --output text 2>/dev/null | \
    while IFS= read -r line; do echo "    $line"; done
