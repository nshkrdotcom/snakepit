"""Validated immutable SDK2 facts and explicit cleanup dispositions."""
from dataclasses import dataclass
from types import MappingProxyType
from collections.abc import Mapping
import hashlib
import struct
from . import require, text, identity, error, canonical_map_payload

CODEC_VERSION = 3
GUEST_PROTOCOL = 4
MAX_MS = 86_400_000
LIMITS = MappingProxyType(dict(
    frame_bytes=8_388_608, wire_nodes=131_072, wire_depth=112,
    metadata_field_bytes=1_048_576, metadata_total_bytes=2_097_152,
    value_nodes=10_000, value_bytes=1_048_576, value_depth=32,
    argument_slots=64, payload_handles=64, live_handles=32,
    scopes=1, release_batch_handles=32))
CEILINGS = MappingProxyType(dict(LIMITS, live_handles=1024, scopes=4096))
PROFILES = frozenset(("contract_bound", "constrained_service", "trusted_dynamic"))
CLEANUP_REASONS = frozenset(("finalizer_failed", "abort_failed", "handler_invalid",
                             "handler_panic", "cleanup_unknown"))
TERMINATION_REASONS = frozenset(("closed", "grant_expired", "transport_lost",
                                 "protocol_failed", "initialization_failed"))


def freeze(value):
    if isinstance(value, Mapping):
        return MappingProxyType({k: freeze(v) for k, v in value.items()})
    if isinstance(value, (list, tuple)):
        return tuple(freeze(v) for v in value)
    return value


def thaw(value):
    if isinstance(value, Mapping):
        return {k: thaw(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [thaw(v) for v in value]
    return value


def digest(value):
    return type(value) is str and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def principal(value):
    require(isinstance(value, Mapping) and set(value) == {"kind", "subject", "tenant", "delegation_id"})
    require(value["kind"] in ("local_host", "authenticated") and text(value["subject"], 256, 1))
    require(all(value[k] is None or text(value[k], 256, 1) for k in ("tenant", "delegation_id")))


def custody(value):
    require(value is None or (isinstance(value, Mapping)
            and set(value) == {"provider", "identity_sha256"}
            and text(value["provider"], 256, 1) and digest(value["identity_sha256"])))


def custody_commitment(record, provider):
    """Project a provider-validated record. The host retains its original bytes."""
    require(type(record) is dict and text(provider, 256, 1) and record.get("provider") == provider)
    payload = canonical_map_payload(record)
    require(0 < len(payload) <= 4096)
    value = hashlib.sha256(b"snakepit-custody/1\0" + struct.pack(">I", len(payload)) + payload).hexdigest()
    return {"provider": provider, "identity_sha256": value}, payload


def scope(value):
    if value is None:
        return
    from . import identity, text, portable
    require(type(value) is dict and set(value) == {
        "authority_id", "authority_epoch", "domain_id", "domain_epoch", "id", "owner_id", "generation", "pool"})
    require(all(text(value[k], 256, 1) for k in ("authority_id", "domain_id", "owner_id")))
    require(all(identity(value[k]) for k in ("authority_epoch", "domain_epoch", "id")))
    require(type(value["generation"]) is int and 0 <= value["generation"] < 2**32)
    if value["pool"] is not None:
        require(type(value["pool"]) is dict and value["pool"].get("type") == "map")
        portable(value["pool"], handles=False,
                 limits=dict(value_bytes=4096, value_nodes=64, value_depth=4, payload_handles=0))


def capabilities(value):
    require(isinstance(value, Mapping) and set(value) == {"copied", "serial", "scoped_buffer"})
    require(value["copied"] is True and value["serial"] is True and type(value["scoped_buffer"]) is bool)


def limits(value, resources):
    require(isinstance(value, Mapping) and set(value) == set(LIMITS))
    for k, maximum in CEILINGS.items():
        minimum = 0 if k in ("live_handles", "scopes", "payload_handles") else 1
        require(type(value[k]) is int and minimum <= value[k] <= maximum)
    if not resources:
        require(all(value[k] == 0 for k in ("live_handles", "scopes", "payload_handles")))
    else:
        require(all(value[k] > 0 for k in ("live_handles", "scopes", "payload_handles")))


def fence(value):
    require(isinstance(value, Mapping) and set(value) == {
        "worker_id", "authority_id", "authority_epoch", "domain_epoch", "session_id",
        "incarnation_id", "custody_ref"})
    require(all(text(value[k], 256, 1) for k in ("worker_id", "authority_id")))
    require(all(identity(value[k]) for k in ("authority_epoch", "domain_epoch", "session_id", "incarnation_id")))
    require(value["domain_epoch"] == value["incarnation_id"])
    custody(value["custody_ref"])


@dataclass(frozen=True)
class Complete:
    def to_wire(self):
        return {"state": "complete"}


@dataclass(frozen=True)
class Unresolved:
    reason_code: str
    def __post_init__(self):
        require(self.reason_code in CLEANUP_REASONS)
    def to_wire(self):
        return {"state": "unresolved", "reason_code": self.reason_code}


CleanupResult = Complete | Unresolved


def cleanup_result(value):
    return value if type(value) in (Complete, Unresolved) else Unresolved("handler_invalid")


@dataclass(frozen=True)
class ServeTermination:
    reason: str
    cleanup: CleanupResult
    def __post_init__(self):
        require(self.reason in TERMINATION_REASONS and type(self.cleanup) in (Complete, Unresolved))


class Refused(Exception):
    """A generated/installed preflight positively observed no foreign effect."""
    def __init__(self, value):
        error(value)
        self.error = freeze(value)
        super().__init__("pre-effect refusal")


@dataclass(frozen=True)
class GuestDescriptor:
    release_id: str
    deployment_sha256: str
    codec_version: int
    guest_protocol: int
    allowed_access_profiles: tuple
    capabilities: Mapping
    supported_limits: Mapping
    configured_hard_ms: int
    session_principal_policy_ref: str

    def __post_init__(self):
        require(digest(self.release_id) and digest(self.deployment_sha256))
        require(type(self.codec_version) is int and self.codec_version == CODEC_VERSION)
        require(type(self.guest_protocol) is int and self.guest_protocol == GUEST_PROTOCOL)
        profiles = self.allowed_access_profiles
        require(isinstance(profiles, (list, tuple)) and 1 <= len(profiles) <= 3)
        require(list(profiles) == sorted(set(profiles)) and set(profiles) <= PROFILES)
        capabilities(self.capabilities)
        limits(self.supported_limits, self.capabilities["scoped_buffer"])
        require(type(self.configured_hard_ms) is int and 0 < self.configured_hard_ms <= MAX_MS)
        require(text(self.session_principal_policy_ref, 256, 1))
        object.__setattr__(self, "allowed_access_profiles", tuple(profiles))
        object.__setattr__(self, "capabilities", freeze(self.capabilities))
        object.__setattr__(self, "supported_limits", freeze(self.supported_limits))


@dataclass(frozen=True)
class SessionContext:
    fence: Mapping
    release_id: str
    deployment_sha256: str
    codec_version: int
    guest_protocol: int
    access_profile: str
    session_principal: Mapping
    capabilities: Mapping
    limits: Mapping

    def __post_init__(self):
        fence(self.fence)
        require(digest(self.release_id) and digest(self.deployment_sha256))
        require(type(self.codec_version) is int and self.codec_version == CODEC_VERSION)
        require(type(self.guest_protocol) is int and self.guest_protocol == GUEST_PROTOCOL)
        require(self.access_profile in PROFILES)
        principal(self.session_principal)
        capabilities(self.capabilities)
        limits(self.limits, self.capabilities["scoped_buffer"])
        for name in ("fence", "session_principal", "capabilities", "limits"):
            object.__setattr__(self, name, freeze(getattr(self, name)))
