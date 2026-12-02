"""Unit tests for the JiApp wake-Lambda starter handler.

The Lambda bundle ships boto3 with the function, but this checkout has neither
boto3 nor botocore installed, so fake modules are registered in ``sys.modules``
before ``starter`` is imported.
"""
from __future__ import annotations

import json
import os
import sys
import types
import unittest
from unittest import mock

_FAKE_MODULE_NAMES = ("boto3", "botocore", "botocore.exceptions")


class FakeClientError(Exception):
    pass


class FakeReadTimeoutError(Exception):
    """Stands in for botocore's transport-level ReadTimeoutError."""


class FakeEC2:
    def __init__(self):
        self.describe_responses = []
        self.describe_calls = []
        self.start_calls = []

    def describe_instances(self, **kwargs):
        self.describe_calls.append(kwargs)
        if not self.describe_responses:
            raise AssertionError("describe_instances called more times than scripted")
        response = self.describe_responses.pop(0)
        if isinstance(response, Exception):
            raise response
        return response

    def start_instances(self, **kwargs):
        self.start_calls.append(kwargs)
        return {}


class FakeTime:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class FakeContext:
    def __init__(self, clock, remaining_ms=10000):
        self._clock = clock
        self._started = clock.now
        self._remaining_ms = remaining_ms

    def get_remaining_time_in_millis(self):
        elapsed_ms = int((self._clock.now - self._started) * 1000)
        return self._remaining_ms - elapsed_ms


def _install_fake_aws_modules():
    boto3 = types.ModuleType("boto3")
    boto3.client = lambda _service: FakeEC2()
    botocore = types.ModuleType("botocore")
    exceptions = types.ModuleType("botocore.exceptions")
    exceptions.ClientError = FakeClientError
    sys.modules["boto3"] = boto3
    sys.modules["botocore"] = botocore
    sys.modules["botocore.exceptions"] = exceptions


_PRIOR_AWS_MODULES = {name: sys.modules.get(name) for name in _FAKE_MODULE_NAMES}
_install_fake_aws_modules()
import starter  # noqa: E402


def setUpModule():
    _install_fake_aws_modules()


def tearDownModule():
    for name, previous in _PRIOR_AWS_MODULES.items():
        if previous is None:
            sys.modules.pop(name, None)
        else:
            sys.modules[name] = previous


class StarterHandlerTests(unittest.TestCase):
    def setUp(self):
        self.fake_ec2 = FakeEC2()
        starter.ec2 = self.fake_ec2

        self.fake_time = FakeTime()
        time_patch = mock.patch.object(starter, "time", self.fake_time)
        time_patch.start()
        self.addCleanup(time_patch.stop)

        env_patch = mock.patch.dict(os.environ)
        env_patch.start()
        os.environ.pop("EC2_INSTANCE_ID", None)
        self.addCleanup(env_patch.stop)

    def test_PublicIpAppearsMidPoll_ReturnsIp(self):
        self.fake_ec2.describe_responses = [
            _instance(state="stopped"),
            _instance(state="pending"),
            _instance(state="pending"),
            _instance(state="pending", public_ip="203.0.113.7"),
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(body["state"], "pending")
        self.assertEqual(body["publicIpAddress"], "203.0.113.7")
        self.assertEqual(len(self.fake_ec2.start_calls), 1)
        self.assertEqual(len(self.fake_ec2.describe_calls), 4)

    def test_PublicIpNeverAppears_ReturnsNoneAfterEightSeconds(self):
        self.fake_ec2.describe_responses = [_instance(state="stopped")] + [
            _instance(state="pending") for _ in range(20)
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertIsNone(body["publicIpAddress"])
        poll_calls = len(self.fake_ec2.describe_calls) - 1
        self.assertEqual(poll_calls, 8)
        self.assertEqual(self.fake_time.now, 8.0)

    def test_AlreadyRunning_ReturnsIpWithoutStarting(self):
        self.fake_ec2.describe_responses = [
            _instance(state="running", public_ip="203.0.113.9")
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(body["state"], "running")
        self.assertEqual(body["publicIpAddress"], "203.0.113.9")
        self.assertEqual(self.fake_ec2.start_calls, [])

    def test_Pending_ReturnsIpWithoutStarting(self):
        self.fake_ec2.describe_responses = [_instance(state="pending")]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(body["state"], "pending")
        self.assertIsNone(body["publicIpAddress"])
        self.assertEqual(self.fake_ec2.start_calls, [])

    def test_DescribeRaisesClientError_Returns503(self):
        os.environ["EC2_INSTANCE_ID"] = "i-env"
        self.fake_ec2.describe_responses = [
            FakeClientError("stale id"),
            FakeClientError("api down"),
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 503)
        self.assertEqual(body["state"], "error")
        self.assertEqual(self.fake_ec2.start_calls, [])
        self.assertEqual(self.fake_ec2.describe_calls[0], {"InstanceIds": ["i-env"]})
        self.assertIn("Filters", self.fake_ec2.describe_calls[1])

    def test_InstanceNotFound_Returns503(self):
        self.fake_ec2.describe_responses = [_empty_reservations()]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 503)
        self.assertEqual(body["state"], "error")
        self.assertEqual(self.fake_ec2.start_calls, [])

    def test_ContextNearDeadline_ReturnsNoneAfterOnePoll(self):
        self.fake_ec2.describe_responses = [
            _instance(state="stopped"),
            _instance(state="pending"),
        ]

        response = self._invoke(FakeContext(self.fake_time, remaining_ms=2000))

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertIsNone(body["publicIpAddress"])
        self.assertEqual(len(self.fake_ec2.start_calls), 1)
        self.assertEqual(len(self.fake_ec2.describe_calls) - 1, 1)

    def test_PollRaisesClientError_ReturnsNoneWith200(self):
        self.fake_ec2.describe_responses = [
            _instance(state="stopped"),
            FakeClientError("poll failed"),
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertIsNone(body["publicIpAddress"])
        self.assertEqual(len(self.fake_ec2.start_calls), 1)

    def test_PollRaisesTransportError_ReturnsNoneWith200(self):
        self.fake_ec2.describe_responses = [
            _instance(state="stopped"),
            FakeReadTimeoutError("read timed out"),
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertIsNone(body["publicIpAddress"])
        self.assertEqual(len(self.fake_ec2.start_calls), 1)

    def test_EnvInstanceIdSet_ReturnsIpFromEnvDescribe(self):
        os.environ["EC2_INSTANCE_ID"] = "i-env"
        self.fake_ec2.describe_responses = [
            _instance(instance_id="i-env", state="running", public_ip="203.0.113.11")
        ]

        response = self._invoke()

        body = json.loads(response["body"])
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(body["publicIpAddress"], "203.0.113.11")
        self.assertEqual(self.fake_ec2.describe_calls, [{"InstanceIds": ["i-env"]}])

    def _invoke(self, context=None):
        if context is None:
            context = FakeContext(self.fake_time)
        return starter.handler({}, context)


def _instance(instance_id="i-123", state="stopped", public_ip=None):
    instance = {"InstanceId": instance_id, "State": {"Name": state}}
    if public_ip is not None:
        instance["PublicIpAddress"] = public_ip
    return {"Reservations": [{"Instances": [instance]}]}


def _empty_reservations():
    return {"Reservations": []}


if __name__ == "__main__":
    unittest.main()
