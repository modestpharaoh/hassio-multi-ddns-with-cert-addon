#!/usr/bin/env python3
"""Zero-permission MQTT bridge for Multi-DDNS-with-cert Home Assistant Add-on.

Connects directly to an MQTT broker (e.g., core-mosquitto on the shared Home Assistant
Docker network) without requiring Supervisor or Home Assistant Core API permissions.

Features:
- Home Assistant Device Discovery (read-only sensors & binary sensors; auto-prunes removed providers)
- Persistent LWT availability (online / offline) and HA birth-message republish
- Zero-DB-churn diff-before-publish caching
- Strict Admin-Only command handling (no UI button entities; constant-time command_token
  validation, retained-message replay rejection, flock concurrency check, cooldown, and
  7-day rolling production issuance budget)
"""

from __future__ import annotations

import fcntl
import hmac
import json
import os
import re
import signal
import ssl
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

TOPIC_SEGMENT_RE = re.compile(r"^[A-Za-z0-9_-]+$")
PROVIDER_LABELS = {
    "duckdns": "DuckDNS",
    "dynu": "DynuDNS",
    "freemyip": "FreeMyIP",
}
DEFAULT_PROD_WEEKLY_BUDGET = 3
STAGING_COOLDOWN_SECONDS = 120
MIN_TOKEN_LENGTH = 8
MIN_PROD_COOLDOWN_SECONDS = 900
WEEK_SECONDS = 7 * 24 * 60 * 60
MAX_MQTT_PAYLOAD_BYTES = 4096
ALLOWED_CA_CERT_DIR = Path("/ssl")


def utc_iso(ts: Optional[float] = None) -> str:
    dt = datetime.fromtimestamp(ts if ts is not None else time.time(), tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def log_msg(level: str, msg: str) -> None:
    configured = os.environ.get("ADDON_LOG_LEVEL", "info").lower()
    order = {"off": 0, "fatal": 1, "error": 2, "warning": 3, "notice": 4, "info": 5, "debug": 6, "trace": 7, "all": 8}
    if order.get(level.lower(), 5) > order.get(configured, 5):
        return
    stamp = datetime.now().strftime("%y-%m-%d %H:%M:%S")
    stream = sys.stderr if level.upper() in ("ERROR", "FATAL") else sys.stdout
    print(f"[{stamp}] {level.upper()}: [mqtt] {msg}", file=stream, flush=True)


def validate_topic_segment(value: str, fallback: str, field_name: str) -> str:
    if isinstance(value, str) and TOPIC_SEGMENT_RE.match(value):
        return value
    log_msg("warning", f"Invalid {field_name} '{value}'; falling back to '{fallback}'.")
    return fallback


def load_json_file(path: Path, default: Any) -> Any:
    try:
        if path.is_file():
            with path.open("r", encoding="utf-8") as fh:
                return json.load(fh)
    except Exception as exc:  # noqa: BLE001
        log_msg("debug", f"Could not read JSON from {path}: {exc}")
    return default


def count_recent_prod_issuances(history_path: Path, now_ts: float) -> int:
    data = load_json_file(history_path, [])
    if not isinstance(data, list):
        return 0
    cutoff = now_ts - WEEK_SECONDS
    return sum(1 for item in data if isinstance(item, (int, float)) and item >= cutoff)


def build_device_discovery_payload(
    *,
    base_topic: str,
    version: str,
    providers: List[str],
) -> Dict[str, Any]:
    """Build a unified Home Assistant Device Discovery payload.

    Strictly read-only entities (sensors & binary_sensors); no button entities are exposed
    so non-admin HA users cannot trigger certificate renewal or DDNS updates from the UI.
    """
    state_topic = f"{base_topic}/state"
    cert_topic = f"{base_topic}/certificate"
    cmd_result_topic = f"{base_topic}/command/result"
    avail_topic = f"{base_topic}/status"

    cmps: Dict[str, Any] = {
        "addon_status": {
            "platform": "sensor",
            "name": "Status",
            "unique_id": f"{base_topic}_addon_status",
            "state_topic": state_topic,
            "value_template": "{{ value_json.addon_status }}",
            "icon": "mdi:dns",
        },
        "public_ipv4": {
            "platform": "sensor",
            "name": "Public IPv4",
            "unique_id": f"{base_topic}_public_ipv4",
            "state_topic": state_topic,
            "value_template": "{{ value_json.ipv4 if value_json.ipv4 else 'unavailable' }}",
            "entity_category": "diagnostic",
            "icon": "mdi:ip-network",
        },
        "public_ipv6": {
            "platform": "sensor",
            "name": "Public IPv6",
            "unique_id": f"{base_topic}_public_ipv6",
            "state_topic": state_topic,
            "value_template": "{{ value_json.ipv6 if value_json.ipv6 else 'unavailable' }}",
            "entity_category": "diagnostic",
            "icon": "mdi:ip-network-outline",
        },
        "cert_status": {
            "platform": "sensor",
            "name": "Certificate Status",
            "unique_id": f"{base_topic}_cert_status",
            "state_topic": cert_topic,
            "value_template": "{{ value_json.status }}",
            "json_attributes_topic": cert_topic,
            "json_attributes_template": (
                "{{ {'staging': value_json.staging, "
                "'domains_in_cert': value_json.domains_in_cert, "
                "'excluded_domains': value_json.excluded_domains, "
                "'last_renewal_result': value_json.last_renewal_result} | tojson }}"
            ),
            "icon": "mdi:certificate",
        },
        "cert_degraded": {
            "platform": "binary_sensor",
            "name": "Certificate Degraded",
            "unique_id": f"{base_topic}_cert_degraded",
            "state_topic": cert_topic,
            "value_template": "{{ 'ON' if (value_json.excluded_domains | length > 0) else 'OFF' }}",
            "payload_on": "ON",
            "payload_off": "OFF",
            "device_class": "problem",
            "json_attributes_topic": cert_topic,
            "json_attributes_template": "{{ {'excluded_domains': value_json.excluded_domains} | tojson }}",
        },
        "cert_days_remaining": {
            "platform": "sensor",
            "name": "Certificate Days Remaining",
            "unique_id": f"{base_topic}_cert_days_remaining",
            "state_topic": cert_topic,
            "value_template": "{{ value_json.days_remaining }}",
            "unit_of_measurement": "d",
            "state_class": "measurement",
            "icon": "mdi:calendar-clock",
        },
        "cert_expiry": {
            "platform": "sensor",
            "name": "Certificate Expiry",
            "unique_id": f"{base_topic}_cert_expiry",
            "state_topic": cert_topic,
            "value_template": "{{ value_json.expires_at }}",
            "device_class": "timestamp",
        },
        "cert_last_renewal": {
            "platform": "sensor",
            "name": "Certificate Last Renewal",
            "unique_id": f"{base_topic}_cert_last_renewal",
            "state_topic": cert_topic,
            "value_template": "{{ value_json.last_renewal_success }}",
            "device_class": "timestamp",
            "entity_category": "diagnostic",
        },
        "last_command_result": {
            "platform": "sensor",
            "name": "Last Command Result",
            "unique_id": f"{base_topic}_last_command_result",
            "state_topic": cmd_result_topic,
            "value_template": "{{ value_json.status }}",
            "json_attributes_topic": cmd_result_topic,
            "json_attributes_template": (
                "{{ {'command': value_json.command, 'reason': value_json.reason, "
                "'timestamp': value_json.timestamp} | tojson }}"
            ),
            "entity_category": "diagnostic",
            "icon": "mdi:console",
        },
    }

    for prov in sorted(set(providers)):
        label = PROVIDER_LABELS.get(prov, prov.capitalize())
        prov_topic = f"{base_topic}/provider/{prov}"
        cmps[f"{prov}_problem"] = {
            "platform": "binary_sensor",
            "name": f"{label} Update Problem",
            "unique_id": f"{base_topic}_{prov}_problem",
            "state_topic": prov_topic,
            "value_template": "{{ 'OFF' if value_json.status == 'healthy' else 'ON' }}",
            "payload_on": "ON",
            "payload_off": "OFF",
            "device_class": "problem",
            "json_attributes_topic": prov_topic,
            "json_attributes_template": (
                "{{ {'status': value_json.status, "
                "'consecutive_failures': value_json.consecutive_failures, "
                "'last_error': value_json.last_error, "
                "'domains': value_json.domains} | tojson }}"
            ),
        }
        cmps[f"{prov}_status"] = {
            "platform": "sensor",
            "name": f"{label} Status",
            "unique_id": f"{base_topic}_{prov}_status",
            "state_topic": prov_topic,
            "value_template": "{{ value_json.status }}",
            "icon": "mdi:cloud-check",
        }
        cmps[f"{prov}_failed_updates"] = {
            "platform": "sensor",
            "name": f"{label} Failed Updates",
            "unique_id": f"{base_topic}_{prov}_failed_updates",
            "state_topic": prov_topic,
            "value_template": "{{ value_json.consecutive_failures }}",
            "state_class": "measurement",
            "entity_category": "diagnostic",
            "icon": "mdi:alert-circle-outline",
        }
        cmps[f"{prov}_last_change"] = {
            "platform": "sensor",
            "name": f"{label} Last Change",
            "unique_id": f"{base_topic}_{prov}_last_change",
            "state_topic": prov_topic,
            "value_template": "{{ value_json.last_change }}",
            "device_class": "timestamp",
            "entity_category": "diagnostic",
        }

    return {
        "dev": {
            "ids": [base_topic],
            "name": "Multi-DDNS with Cert",
            "mf": "modestpharaoh",
            "mdl": "Multi-DDNS-with-cert Add-on",
            "sw": version,
        },
        "o": {
            "name": "Multi-DDNS-with-cert",
            "sw": version,
            "url": "https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon",
        },
        "avty_t": avail_topic,
        "pl_avail": "online",
        "pl_not_avail": "offline",
        "cmps": cmps,
    }


def _create_default_paho_client(client_id: str) -> Any:
    import paho.mqtt.client as mqtt  # type: ignore[import-not-found]

    if hasattr(mqtt, "CallbackAPIVersion"):
        return mqtt.Client(callback_api_version=mqtt.CallbackAPIVersion.VERSION2, client_id=client_id)
    return mqtt.Client(client_id=client_id)


class MqttBridge:
    """Manages MQTT connection, HA Discovery, diff-only publishing, and admin commands."""

    def __init__(
        self,
        *,
        options_path: Path = Path("/data/options.json"),
        state_path: Path = Path("/data/state.json"),
        history_path: Path = Path("/data/renewal_history.json"),
        fifo_path: Path = Path("/run/addon/cmd.fifo"),
        lock_path: Path = Path("/run/addon/renew.lock"),
        version: str = "4.0.0",
        client_factory: Optional[Callable[[str], Any]] = None,
        now_fn: Callable[[], float] = time.time,
    ) -> None:
        self.options_path = Path(options_path)
        self.state_path = Path(state_path)
        self.history_path = Path(history_path)
        self.fifo_path = Path(fifo_path)
        self.lock_path = Path(lock_path)
        self.version = version
        self.client_factory = client_factory or _create_default_paho_client
        self.now_fn = now_fn

        self.options = load_json_file(self.options_path, {})
        mqtt_cfg = self.options.get("mqtt") if isinstance(self.options.get("mqtt"), dict) else {}
        le_cfg = self.options.get("lets_encrypt") if isinstance(self.options.get("lets_encrypt"), dict) else {}

        self.enabled: bool = bool(mqtt_cfg.get("enabled", False))
        self.host: str = str(mqtt_cfg.get("host") or "core-mosquitto")
        self.port: int = int(mqtt_cfg.get("port") or 1883)
        self.username: str = str(mqtt_cfg.get("username") or "")
        self.password: str = str(mqtt_cfg.get("password") or "")
        self.tls: bool = bool(mqtt_cfg.get("tls", False))
        self.tls_insecure: bool = bool(mqtt_cfg.get("tls_insecure", False))
        self.ca_cert: str = str(mqtt_cfg.get("ca_cert") or "")
        self.discovery_prefix: str = validate_topic_segment(
            str(mqtt_cfg.get("discovery_prefix") or "homeassistant"),
            "homeassistant",
            "mqtt.discovery_prefix",
        )
        self.base_topic: str = validate_topic_segment(
            str(mqtt_cfg.get("base_topic") or "multi_ddns_cert"),
            "multi_ddns_cert",
            "mqtt.base_topic",
        )
        self.staging: bool = bool(le_cfg.get("staging", False))
        self.allow_force_renew: bool = bool(mqtt_cfg.get("allow_force_renew", True))
        self.command_token: str = str(mqtt_cfg.get("command_token") or "")
        raw_cooldown = int(mqtt_cfg.get("force_renew_cooldown_seconds") or 3600)
        self.force_renew_cooldown: int = max(MIN_PROD_COOLDOWN_SECONDS, raw_cooldown)
        self.prod_weekly_budget: int = DEFAULT_PROD_WEEKLY_BUDGET

        # Fail-closed Strict Admin-Only check
        self.commands_enabled: bool = False
        if self.allow_force_renew:
            if len(self.command_token) >= MIN_TOKEN_LENGTH:
                self.commands_enabled = True
            else:
                log_msg(
                    "warning",
                    "mqtt.allow_force_renew is true, but mqtt.command_token is missing or shorter "
                    f"than {MIN_TOKEN_LENGTH} chars; running in strict read-only sensor mode (fail-closed).",
                )

        self.avail_topic = f"{self.base_topic}/status"
        self.discovery_topic = f"{self.discovery_prefix}/device/{self.base_topic}/config"
        self.birth_topic = f"{self.discovery_prefix}/status"
        self.cmd_force_renew_topic = f"{self.base_topic}/command/force_renew"
        self.cmd_force_ddns_topic = f"{self.base_topic}/command/force_ddns"
        self.cmd_result_topic = f"{self.base_topic}/command/result"

        self.client: Any = None
        self.connected: bool = False
        self._pub_lock = threading.RLock()
        self._last_published: Dict[str, str] = {}
        self._last_discovery_providers: Optional[Tuple[str, ...]] = None
        self._last_force_renew_ts: float = 0.0
        self._last_state_mtime: float = 0.0
        self._wake_event = threading.Event()
        self._stop_event = threading.Event()

    def _resolve_safe_ca_cert(self) -> Optional[str]:
        if not self.ca_cert:
            return None
        try:
            candidate = Path(self.ca_cert).resolve(strict=True)
            allowed_root = ALLOWED_CA_CERT_DIR.resolve(strict=False)
            if not candidate.is_relative_to(allowed_root) or not candidate.is_file():
                log_msg("warning", f"Rejected mqtt.ca_cert '{self.ca_cert}' (must be a file inside /ssl/); using system CA bundle.")
                return None
            return str(candidate)
        except OSError:
            log_msg("warning", f"Configured mqtt.ca_cert '{self.ca_cert}' not found; using system CA bundle.")
            return None

    def _build_client(self) -> Any:
        client = self.client_factory(f"{self.base_topic}_bridge")
        if self.username:
            client.username_pw_set(self.username, self.password or None)
        client.will_set(self.avail_topic, payload="offline", qos=1, retain=True)
        if self.tls:
            ca_path = self._resolve_safe_ca_cert()
            client.tls_set(ca_certs=ca_path, cert_reqs=ssl.CERT_NONE if self.tls_insecure else ssl.CERT_REQUIRED)
            if self.tls_insecure:
                log_msg("warning", "mqtt.tls_insecure is enabled; broker certificate verification is disabled!")
                client.tls_insecure_set(True)

        client.on_connect = self._on_connect
        client.on_disconnect = self._on_disconnect
        client.on_message = self._on_message
        return client

    def _on_connect(self, client: Any, userdata: Any, flags: Any, reason_code: Any, properties: Any = None) -> None:
        rc_val = getattr(reason_code, "value", reason_code)
        if rc_val != 0:
            log_msg("warning", f"MQTT broker refused connection (rc={reason_code}).")
            self.connected = False
            return
        self.connected = True
        log_msg("info", f"Connected to MQTT broker {self.host}:{self.port} (commands_enabled={self.commands_enabled}).")
        client.publish(self.avail_topic, payload="online", qos=1, retain=True)
        client.subscribe(self.birth_topic, qos=0)
        if self.commands_enabled:
            client.subscribe(self.cmd_force_renew_topic, qos=1)
            client.subscribe(self.cmd_force_ddns_topic, qos=1)
        self.publish_state(force=True)

    def _on_disconnect(self, client: Any, userdata: Any, *args: Any) -> None:
        self.connected = False
        log_msg("warning", "Disconnected from MQTT broker; will auto-reconnect.")

    def _publish_if_changed(self, topic: str, payload_obj: Any, *, retain: bool = True, qos: int = 1, force: bool = False) -> bool:
        with self._pub_lock:
            if not self.connected or self.client is None:
                return False
            serialized = json.dumps(payload_obj, sort_keys=True, separators=(",", ":"))
            if not force and self._last_published.get(topic) == serialized:
                return False
            self.client.publish(topic, payload=serialized, qos=qos, retain=retain)
            self._last_published[topic] = serialized
            return True

    def publish_discovery(self, providers: List[str], *, force: bool = False) -> bool:
        with self._pub_lock:
            if not self.connected or self.client is None:
                return False
            prov_tuple = tuple(sorted(set(providers)))
            prev_tuple = self._last_discovery_providers
            if not force and prev_tuple == prov_tuple:
                return False

            # Clear retained state topic & cache entries for any removed provider
            if prev_tuple is not None:
                for removed_prov in set(prev_tuple) - set(prov_tuple):
                    stale_topic = f"{self.base_topic}/provider/{removed_prov}"
                    self._last_published.pop(stale_topic, None)
                    self.client.publish(stale_topic, payload="", qos=1, retain=True)

            payload = build_device_discovery_payload(
                base_topic=self.base_topic,
                version=self.version,
                providers=list(prov_tuple),
            )
            serialized = json.dumps(payload, sort_keys=True, separators=(",", ":"))
            self.client.publish(self.discovery_topic, payload=serialized, qos=1, retain=True)
            self._last_discovery_providers = prov_tuple
            log_msg("debug", f"Published HA Device Discovery for providers={list(prov_tuple)}.")
            return True

    def publish_state(self, *, force: bool = False) -> None:
        with self._pub_lock:
            if not self.connected or self.client is None:
                return
            state = load_json_file(self.state_path, None)
            if not isinstance(state, dict):
                return

            providers_dict = state.get("providers") if isinstance(state.get("providers"), dict) else {}
            self.publish_discovery(list(providers_dict.keys()), force=force)

            network = state.get("network") if isinstance(state.get("network"), dict) else {}
            core_payload = {
                "addon_status": state.get("addon_status", "idle"),
                "ipv4": network.get("ipv4", ""),
                "ipv6": network.get("ipv6", ""),
                "wan_ok": bool(network.get("wan_ok", True)),
            }
            self._publish_if_changed(f"{self.base_topic}/state", core_payload, force=force)

            for prov, pdata in providers_dict.items():
                if not isinstance(pdata, dict):
                    continue
                prov_payload = {
                    "status": pdata.get("status", "healthy"),
                    "consecutive_failures": int(pdata.get("consecutive_failures", 0)),
                    "last_change": pdata.get("last_change"),
                    "last_error": pdata.get("last_error", ""),
                    "domains": pdata.get("domains", []),
                }
                self._publish_if_changed(f"{self.base_topic}/provider/{prov}", prov_payload, force=force)

            cert = state.get("certificate") if isinstance(state.get("certificate"), dict) else {}
            cert_payload = {
                "status": cert.get("status", "missing"),
                "staging": bool(cert.get("staging", False)),
                "expires_at": cert.get("expires_at"),
                "days_remaining": cert.get("days_remaining"),
                "domains_in_cert": cert.get("domains_in_cert", []),
                "excluded_domains": cert.get("excluded_domains", []),
                "last_renewal_success": cert.get("last_renewal_success"),
                "last_renewal_result": cert.get("last_renewal_result", "none"),
            }
            self._publish_if_changed(f"{self.base_topic}/certificate", cert_payload, force=force)

            last_cmd = state.get("last_command") if isinstance(state.get("last_command"), dict) else None
            if last_cmd and last_cmd.get("command") not in (None, "none"):
                self._publish_if_changed(self.cmd_result_topic, last_cmd, retain=False, force=force)

    def _publish_command_result(self, command: str, status: str, reason: str) -> None:
        if not self.connected or self.client is None:
            return
        payload = {
            "command": command,
            "status": status,
            "reason": reason,
            "timestamp": utc_iso(self.now_fn()),
        }
        serialized = json.dumps(payload, sort_keys=True, separators=(",", ":"))
        self.client.publish(self.cmd_result_topic, payload=serialized, qos=1, retain=False)

    def _is_renewal_busy(self) -> bool:
        try:
            self.lock_path.parent.mkdir(parents=True, exist_ok=True)
            with self.lock_path.open("a+", encoding="utf-8") as fh:
                try:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
                    return False
                except BlockingIOError:
                    return True
        except Exception:  # noqa: BLE001
            return False

    def _enqueue_ipc(self, token: str) -> bool:
        if token not in ("FORCE_RENEW", "FORCE_DDNS"):
            return False
        try:
            fd = os.open(str(self.fifo_path), os.O_WRONLY | os.O_NONBLOCK)
            try:
                os.write(fd, f"{token}\n".encode("ascii"))
                return True
            finally:
                os.close(fd)
        except OSError as exc:
            log_msg("warning", f"Failed writing IPC command {token} to {self.fifo_path}: {exc}")
            return False

    def handle_command_message(self, topic: str, payload_bytes: bytes, retain: bool) -> Tuple[str, str]:
        """Process an incoming MQTT message with strict security & rate-limit guardrails.

        Returns (status, reason) for logging & deterministic unit testing.
        """
        if len(payload_bytes) > MAX_MQTT_PAYLOAD_BYTES:
            log_msg("warning", f"Dropping oversized MQTT payload ({len(payload_bytes)} bytes) on {topic}.")
            return ("rejected_oversized", "Payload exceeds size limit")

        payload = payload_bytes.decode("utf-8", errors="replace").strip()

        # Home Assistant birth message -> re-publish discovery and latest state
        if topic == self.birth_topic:
            if payload.lower() == "online":
                log_msg("info", "Home Assistant birth message received; republishing discovery and state.")
                self.publish_state(force=True)
            return ("birth", "republished")

        if topic == self.cmd_force_renew_topic:
            cmd_name, ipc_token = "force_renew", "FORCE_RENEW"
        elif topic == self.cmd_force_ddns_topic:
            cmd_name, ipc_token = "force_ddns", "FORCE_DDNS"
        else:
            return ("ignored", "unknown_topic")

        # 1. Fail-closed feature check
        if not self.commands_enabled:
            self._publish_command_result(cmd_name, "rejected_disabled", "MQTT commands disabled or command_token unset")
            return ("rejected_disabled", "MQTT commands disabled")

        # 2. Reject retained messages (prevents replay loops on reconnect)
        if retain:
            log_msg("warning", f"Ignoring retained MQTT command on {topic} (replay protection).")
            self._publish_command_result(cmd_name, "rejected_retained", "Retained command messages are not permitted")
            return ("rejected_retained", "Retained messages not permitted")

        # 3. Constant-time command_token verification
        if not hmac.compare_digest(payload, self.command_token):
            log_msg("warning", f"Rejected unauthorized MQTT command on {topic} (invalid command_token).")
            self._publish_command_result(cmd_name, "rejected_unauthorized", "Invalid command token")
            return ("rejected_unauthorized", "Invalid command token")

        # 4. Guardrails specific to force_renew
        now_ts = self.now_fn()
        if cmd_name == "force_renew":
            if self._is_renewal_busy():
                self._publish_command_result(cmd_name, "rejected_busy", "Certificate renewal already in progress")
                return ("rejected_busy", "Renewal already in progress")

            effective_cooldown = STAGING_COOLDOWN_SECONDS if self.staging else self.force_renew_cooldown
            if self._last_force_renew_ts > 0 and (now_ts - self._last_force_renew_ts) < effective_cooldown:
                rem = int(effective_cooldown - (now_ts - self._last_force_renew_ts))
                reason = f"Cooldown active ({rem}s remaining)"
                self._publish_command_result(cmd_name, "rejected_cooldown", reason)
                return ("rejected_cooldown", reason)

            if not self.staging:
                recent = count_recent_prod_issuances(self.history_path, now_ts)
                if recent >= self.prod_weekly_budget:
                    reason = f"7-day production issuance budget reached ({recent}/{self.prod_weekly_budget})"
                    self._publish_command_result(cmd_name, "rejected_rate_limit", reason)
                    return ("rejected_rate_limit", reason)

        # 5. Enqueue fixed enum token to run.sh over local FIFO
        if not self._enqueue_ipc(ipc_token):
            self._publish_command_result(cmd_name, "failed", "Unable to deliver command to add-on worker")
            return ("failed", "IPC delivery failed")

        if cmd_name == "force_renew":
            self._last_force_renew_ts = now_ts

        self._publish_command_result(cmd_name, "accepted", f"Admin command {cmd_name} accepted")
        log_msg("info", f"Accepted admin command '{cmd_name}'.")
        return ("accepted", f"Admin command {cmd_name} accepted")

    def _on_message(self, client: Any, userdata: Any, msg: Any) -> None:
        self.handle_command_message(msg.topic, msg.payload, bool(getattr(msg, "retain", False)))

    def trigger_wake(self, *_args: Any) -> None:
        self._wake_event.set()

    def request_stop(self, *_args: Any) -> None:
        self._stop_event.set()
        self._wake_event.set()

    def run_forever(self) -> int:
        if not self.enabled:
            log_msg("info", "MQTT integration is disabled; exiting bridge.")
            return 0

        signal.signal(signal.SIGUSR1, self.trigger_wake)
        signal.signal(signal.SIGTERM, self.request_stop)
        signal.signal(signal.SIGINT, self.request_stop)

        self.client = self._build_client()
        backoff = 5
        while not self._stop_event.is_set():
            try:
                log_msg("info", f"Connecting to MQTT broker {self.host}:{self.port} (tls={self.tls})...")
                self.client.connect(self.host, self.port, keepalive=60)
                self.client.loop_start()
                backoff = 5
                break
            except Exception as exc:  # noqa: BLE001
                log_msg("warning", f"Could not connect to MQTT broker ({exc}); retrying in {backoff}s...")
                self._stop_event.wait(backoff)
                backoff = min(backoff * 2, 60)

        try:
            while not self._stop_event.is_set():
                if self.connected and self.state_path.is_file():
                    try:
                        mtime = self.state_path.stat().st_mtime
                        if mtime != self._last_state_mtime:
                            self._last_state_mtime = mtime
                            self.publish_state(force=False)
                    except OSError:
                        pass
                self._wake_event.wait(timeout=30.0)
                self._wake_event.clear()
        finally:
            if self.client is not None:
                try:
                    if self.connected:
                        self.client.publish(self.avail_topic, payload="offline", qos=1, retain=True)
                    self.client.loop_stop()
                    self.client.disconnect()
                except Exception:  # noqa: BLE001
                    pass
        return 0


def main() -> int:
    bridge = MqttBridge(
        options_path=Path(os.environ.get("OPTIONS_FILE", "/data/options.json")),
        state_path=Path(os.environ.get("STATE_FILE", "/data/state.json")),
        history_path=Path(os.environ.get("RENEWAL_HISTORY_FILE", "/data/renewal_history.json")),
        fifo_path=Path(os.environ.get("CMD_FIFO", "/run/addon/cmd.fifo")),
        lock_path=Path(os.environ.get("RENEW_LOCK_FILE", "/run/addon/renew.lock")),
        version=os.environ.get("ADDON_VERSION", "4.0.0"),
    )
    return bridge.run_forever()


if __name__ == "__main__":
    sys.exit(main())
