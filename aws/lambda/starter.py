"""JiApp EC2 Starter Lambda — wakes up the EC2 instance on demand."""
import json
import os
import time

import boto3
from botocore.exceptions import ClientError

ec2 = boto3.client("ec2")

_RESPONSE_RESERVE_MS = 1500
_MAX_POLL_SECONDS = 8.0


def _json_response(status_code, body):
    return {
        "statusCode": status_code,
        "headers": {
            "Content-Type": "application/json",
            "Access-Control-Allow-Origin": "*",
        },
        "body": json.dumps(body),
    }


def _resolve_instance():
    """Return (instance_id, state, public_ip) for the JiApp server, or (None, None, None)."""
    env_id = os.environ.get("EC2_INSTANCE_ID")

    # 1) Try the explicit env-var id first, then fall through to tag discovery.
    if env_id:
        try:
            resp = ec2.describe_instances(InstanceIds=[env_id])
            inst = resp["Reservations"][0]["Instances"][0]
            return inst["InstanceId"], inst["State"]["Name"], inst.get("PublicIpAddress")
        except ClientError:
            pass  # stale / invalid id — try tag discovery below

    # 2) Tag-based discovery.
    resp = ec2.describe_instances(
        Filters=[
            {"Name": "tag:Name", "Values": ["JiApp"]},
            {
                "Name": "instance-state-name",
                "Values": ["pending", "running", "stopping", "stopped"],
            },
        ]
    )
    for reservation in resp.get("Reservations", []):
        for inst in reservation.get("Instances", []):
            return inst["InstanceId"], inst["State"]["Name"], inst.get("PublicIpAddress")

    return None, None, None


def _wait_for_public_ip(instance_id, context):
    """Poll briefly for the instance's auto-assigned public IPv4; None if unavailable."""
    budget = min(
        _MAX_POLL_SECONDS,
        max(0.0, (context.get_remaining_time_in_millis() - _RESPONSE_RESERVE_MS) / 1000.0),
    )
    deadline = time.monotonic() + budget
    while time.monotonic() < deadline:
        if context.get_remaining_time_in_millis() < _RESPONSE_RESERVE_MS:
            return None
        try:
            resp = ec2.describe_instances(InstanceIds=[instance_id])
            inst = resp["Reservations"][0]["Instances"][0]
            public_ip = inst.get("PublicIpAddress")
            if public_ip:
                return public_ip
        except Exception as exc:
            print(f"Failed to read public IP: {exc}")
            return None

        if context.get_remaining_time_in_millis() < _RESPONSE_RESERVE_MS:
            return None
        time.sleep(1)

    return None


def handler(event, context):
    try:
        instance_id, state, public_ip = _resolve_instance()
    except ClientError as exc:
        print(f"Failed to query server state: {exc}")
        return _json_response(503, {"state": "error", "message": "Could not query server state"})

    if instance_id is None:
        return _json_response(503, {"state": "error", "message": "Server instance not found"})

    if state == "running":
        return _json_response(
            200,
            {"state": "running", "message": "Server already running", "publicIpAddress": public_ip},
        )

    if state == "pending":
        return _json_response(
            200,
            {"state": "pending", "message": "Server is starting", "publicIpAddress": public_ip},
        )

    try:
        ec2.start_instances(InstanceIds=[instance_id])
    except ClientError as exc:
        print(f"Failed to start server: {exc}")
        return _json_response(503, {"state": "error", "message": "Failed to start server"})

    public_ip = _wait_for_public_ip(instance_id, context)
    return _json_response(
        200,
        {
            "state": "pending",
            "estimatedWait": 60,
            "message": "Server is starting",
            "publicIpAddress": public_ip,
        },
    )
