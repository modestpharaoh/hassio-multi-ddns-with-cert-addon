"""Unit tests for multi-ddns-with-cert/app/mqtt_bridge.py."""

from __future__ import annotations

import fcntl
import json
import os
import sys
from pathlib import Path
from typing import Any, List, Tuple

import pytest

APP_DIR = Path(__file__).resolve().parents[1] / "multi-ddns-with-cert" / "app"
sys.path.insert(0, str(APP_DIR))

import mqtt_bridge  # noqa: E402


class FakeMqttClient:
    """In-memory mock of paho.mqtt.client.Client for deterministic tests."""

    def __init__(self, client_id: str) -> None:
        self.client_id = client_id
        self.published: List[Tuple[str, str, int, bool]] = []
        self.subscribed: List[Tuple[str, int]] = []
        self.will: Tuple[str, str, int, bool] | None = None
        self.auth: Tuple[str, str | None] | None = None
        self.on_connect: Any = None
        self.on_disconnect: Any = None
        self.on_message: Any = None

    def username_pw_set(self, username: str, password: str | None = None) -> None:
        self.auth = (username, password)

    def will_set(self, topic: str, payload: str = "", qos: int = 0, retain: bool = False) -> None:
        self.will = (topic, payload, qos, retain)

    def tls_set(self, **kwargs: Any) -> None:
        self.tls_kwargs = kwargs

    def tls_insecure_set(self, value: bool) -> None:
        self.tls_insecure = value

    def publish(self, topic: str, payload: str = "", qos: int = 0, retain: bool = False) -> None:
        self.published.append((topic, payload, qos, retain))

    def subscribe(self, topic: str, qos: int = 0) -> None:
        self.subscribed.append((topic, qos))


def _write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data), encoding="utf-8")


def _make_bridge(tmp_path: Path, mqtt_overrides: dict[str, Any] | None = None, staging: bool = False, now_val: float = 1_800_000_000.0):
    opts_path = tmp_path / "options.json"
    state_path = tmp_path / "state.json"
    hist_path = tmp_path / "renewal_history.json"
    fifo_path = tmp_path / "cmd.fifo"
    lock_path = tmp_path / "renew.lock"

    os.mkfifo(fifo_path, 0o600)
    # Keep reader open non-blocking so O_WRONLY|O_NONBLOCK succeeds in tests
    reader_fd = os.open(str(fifo_path), os.O_RDONLY | os.O_NONBLOCK)

    mqtt_cfg: dict[str, Any] = {
        "enabled": True,
        "host": "core-mosquitto",
        "port": 1883,
        "username": "multi_ddns_cert",
        "password": "broker-secret",
        "discovery_prefix": "homeassistant",
        "base_topic": "multi_ddns_cert",
        "allow_force_renew": True,
        "command_token": "super-secret-admin-token",
        "force_renew_cooldown_seconds": 3600,
    }
    if mqtt_overrides:
        mqtt_cfg.update(mqtt_overrides)

    _write_json(opts_path, {"lets_encrypt": {"staging": staging}, "mqtt": mqtt_cfg})
    _write_json(
        state_path,
        {
            "version": "4.0.0",
            "addon_status": "idle",
            "network": {"ipv4": "203.0.113.10", "ipv6": "", "wan_ok": True},
            "providers": {
                "duckdns": {
                    "status": "healthy",
                    "consecutive_failures": 0,
                    "last_change": "2026-12-05T17:00:00Z",
                    "last_error": "",
                    "domains": ["my.duckdns.org"],
                },
                "freemyip": {
                    "status": "unhealthy",
                    "consecutive_failures": 4,
                    "last_change": "2026-12-05T16:00:00Z",
                    "last_error": "HTTP timeout",
                    "domains": ["my.freemyip.com"],
                },
            },
            "certificate": {
                "status": "degraded",
                "staging": staging,
                "expires_at": "2027-03-01T00:00:00Z",
                "days_remaining": 85,
                "domains_in_cert": ["my.duckdns.org"],
                "excluded_domains": ["my.freemyip.com"],
                "last_renewal_success": "2026-12-05T16:55:00Z",
                "last_renewal_result": "degraded_success",
            },
        },
    )

    clock = {"now": now_val}
    fake_client_holder: dict[str, FakeMqttClient] = {}

    def factory(cid: str) -> FakeMqttClient:
        c = FakeMqttClient(cid)
        fake_client_holder["client"] = c
        return c

    bridge = mqtt_bridge.MqttBridge(
        options_path=opts_path,
        state_path=state_path,
        history_path=hist_path,
        fifo_path=fifo_path,
        lock_path=lock_path,
        version="4.0.0",
        client_factory=factory,
        now_fn=lambda: clock["now"],
    )
    bridge.client = bridge._build_client()
    bridge._on_connect(bridge.client, None, None, 0)
    return bridge, fake_client_holder["client"], reader_fd, clock, state_path, hist_path, lock_path


def test_discovery_payload_is_strictly_read_only_no_buttons() -> None:
    payload = mqtt_bridge.build_device_discovery_payload(
        base_topic="multi_ddns_cert",
        version="4.0.0",
        providers=["duckdns", "dynu", "freemyip"],
    )
    assert payload["avty_t"] == "multi_ddns_cert/status"
    assert payload["pl_avail"] == "online"
    assert payload["pl_not_avail"] == "offline"
    platforms = {cmp["platform"] for cmp in payload["cmps"].values()}
    assert "button" not in platforms
    assert platforms == {"sensor", "binary_sensor"}
    assert "duckdns_problem" in payload["cmps"]
    assert "duckdns_last_change" in payload["cmps"]
    assert "duckdns_last_update" not in payload["cmps"]
    assert payload["cmps"]["duckdns_last_change"]["name"] == "DuckDNS Last Change"
    assert payload["cmps"]["duckdns_last_change"]["value_template"] == "{{ value_json.last_change }}"
    assert "dynu_failed_updates" in payload["cmps"]
    assert "freemyip_status" in payload["cmps"]
    assert "cert_degraded" in payload["cmps"]
    # Ensure force_update is never enabled (prevents HA Recorder DB spam)
    for cmp in payload["cmps"].values():
        assert cmp.get("force_update", False) is False


def test_diff_before_publish_prevents_ha_recorder_spam(tmp_path: Path) -> None:
    bridge, client, reader_fd, _clock, state_path, _hist, _lock = _make_bridge(tmp_path)
    try:
        initial_count = len(client.published)
        assert initial_count >= 5

        # Calling publish_state again without changes must publish ZERO messages
        bridge.publish_state(force=False)
        assert len(client.published) == initial_count

        # Mutate only ipv4 -> only /state topic should publish
        state = json.loads(state_path.read_text(encoding="utf-8"))
        state["network"]["ipv4"] = "198.51.100.42"
        _write_json(state_path, state)

        bridge.publish_state(force=False)
        assert len(client.published) == initial_count + 1
        assert client.published[-1][0] == "multi_ddns_cert/state"
    finally:
        os.close(reader_fd)


def test_removed_provider_republishes_pruned_discovery(tmp_path: Path) -> None:
    bridge, client, reader_fd, _clock, state_path, _hist, _lock = _make_bridge(tmp_path)
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
        del state["providers"]["freemyip"]
        _write_json(state_path, state)

        client.published.clear()
        bridge.publish_state(force=False)

        disc_msgs = [p for (t, p, _q, _r) in client.published if t == "homeassistant/device/multi_ddns_cert/config"]
        assert len(disc_msgs) == 1
        disc = json.loads(disc_msgs[0])
        assert "freemyip_problem" not in disc["cmps"]
        assert "duckdns_problem" in disc["cmps"]
        # Stale retained provider topic is cleared with empty retained payload
        cleared = [(t, p, r) for (t, p, _q, r) in client.published if t == "multi_ddns_cert/provider/freemyip"]
        assert cleared == [("multi_ddns_cert/provider/freemyip", "", True)]
    finally:
        os.close(reader_fd)


def test_fail_closed_when_command_token_missing_or_short(tmp_path: Path) -> None:
    bridge, client, reader_fd, _clock, _state, _hist, _lock = _make_bridge(
        tmp_path, mqtt_overrides={"allow_force_renew": True, "command_token": "short"}
    )
    try:
        assert bridge.commands_enabled is False
        sub_topics = [t for t, _q in client.subscribed]
        assert "multi_ddns_cert/command/force_renew" not in sub_topics
        status, _ = bridge.handle_command_message("multi_ddns_cert/command/force_renew", b"short", retain=False)
        assert status == "rejected_disabled"
    finally:
        os.close(reader_fd)


def test_strict_admin_command_guardrails(tmp_path: Path) -> None:
    bridge, _client, reader_fd, clock, _state, hist_path, lock_path = _make_bridge(tmp_path)
    try:
        # 0. Oversized payload rejected before decode (memory DoS protection)
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"A" * 10_000, retain=False
        )
        assert status == "rejected_oversized"

        # 1. Retained message must be rejected (replay defense)
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"super-secret-admin-token", retain=True
        )
        assert status == "rejected_retained"

        # 2. Invalid token / injection payload must be rejected
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"$(rm -rf /)", retain=False
        )
        assert status == "rejected_unauthorized"

        # 3. Busy flock must return rejected_busy
        with lock_path.open("a+", encoding="utf-8") as lock_fh:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            status, _ = bridge.handle_command_message(
                "multi_ddns_cert/command/force_renew", b"super-secret-admin-token", retain=False
            )
            assert status == "rejected_busy"
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)

        # 4. Valid admin force_renew succeeds & writes fixed enum token to FIFO
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"super-secret-admin-token", retain=False
        )
        assert status == "accepted"
        fifo_data = os.read(reader_fd, 64).decode("ascii")
        assert fifo_data == "FORCE_RENEW\n"

        # 5. Immediate second press rejected by cooldown
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"super-secret-admin-token", retain=False
        )
        assert status == "rejected_cooldown"

        # 6. After cooldown, 7-day rolling budget (3/week) blocks 4th prod issuance
        clock["now"] += 4000
        _write_json(hist_path, [clock["now"] - 1000, clock["now"] - 2000, clock["now"] - 3000])
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_renew", b"super-secret-admin-token", retain=False
        )
        assert status == "rejected_rate_limit"

        # 7. force_ddns works independently of cert budget
        status, _ = bridge.handle_command_message(
            "multi_ddns_cert/command/force_ddns", b"super-secret-admin-token", retain=False
        )
        assert status == "accepted"
        assert os.read(reader_fd, 64).decode("ascii") == "FORCE_DDNS\n"
    finally:
        os.close(reader_fd)


def test_topic_validation_blocks_wildcards_and_traversal() -> None:
    assert mqtt_bridge.validate_topic_segment("valid_topic-1", "fallback", "base_topic") == "valid_topic-1"
    assert mqtt_bridge.validate_topic_segment("bad/#", "fallback", "base_topic") == "fallback"
    assert mqtt_bridge.validate_topic_segment("../evil", "fallback", "base_topic") == "fallback"
    assert mqtt_bridge.validate_topic_segment("a+b", "fallback", "base_topic") == "fallback"


def test_ha_birth_message_republishes_discovery_and_state(tmp_path: Path) -> None:
    bridge, client, reader_fd, _clock, _state, _hist, _lock = _make_bridge(tmp_path)
    try:
        client.published.clear()
        status, _ = bridge.handle_command_message("homeassistant/status", b"online", retain=False)
        assert status == "birth"
        topics = {t for t, _p, _q, _r in client.published}
        assert "homeassistant/device/multi_ddns_cert/config" in topics
        assert "multi_ddns_cert/state" in topics
        assert "multi_ddns_cert/certificate" in topics
    finally:
        os.close(reader_fd)
