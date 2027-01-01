//! Validated immutable SDK2 metadata. These values grant no native custody.
use crate::{fields, identity, text, Result};
use serde_json::{json, Value};

pub const MAX_MS: u64 = 86_400_000;
pub const LIMITS: [(&str, u64); 13] = [
    ("frame_bytes", 8_388_608),
    ("wire_nodes", 131_072),
    ("wire_depth", 112),
    ("metadata_field_bytes", 1_048_576),
    ("metadata_total_bytes", 2_097_152),
    ("value_nodes", 10_000),
    ("value_bytes", 1_048_576),
    ("value_depth", 32),
    ("argument_slots", 64),
    ("payload_handles", 64),
    ("live_handles", 1024),
    ("scopes", 4096),
    ("release_batch_handles", 32),
];
pub fn digest(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == 64
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}
pub fn principal(v: &Value) -> bool {
    fields(v, &["kind", "subject", "tenant", "delegation_id"])
        && matches!(v["kind"].as_str(), Some("local_host" | "authenticated"))
        && text(&v["subject"], 1, 256)
        && ["tenant", "delegation_id"]
            .iter()
            .all(|k| v[*k].is_null() || text(&v[*k], 1, 256))
}
pub fn custody(v: &Value) -> bool {
    v.is_null()
        || fields(v, &["provider", "identity_sha256"])
            && text(&v["provider"], 1, 256)
            && digest(&v["identity_sha256"])
}
pub fn fence(v: &Value) -> bool {
    fields(
        v,
        &[
            "worker_id",
            "authority_id",
            "authority_epoch",
            "domain_epoch",
            "session_id",
            "incarnation_id",
            "custody_ref",
        ],
    ) && ["worker_id", "authority_id"]
        .iter()
        .all(|k| text(&v[*k], 1, 256))
        && [
            "authority_epoch",
            "domain_epoch",
            "session_id",
            "incarnation_id",
        ]
        .iter()
        .all(|k| identity(&v[*k]))
        && v["domain_epoch"] == v["incarnation_id"]
        && custody(&v["custody_ref"])
}
pub fn scope(v: &Value) -> bool {
    v.is_null() || (fields(v,&["authority_id","authority_epoch","domain_id","domain_epoch","id","owner_id","generation","pool"])
        && ["authority_id","domain_id","owner_id"].iter().all(|k|text(&v[*k],1,256))
        && ["authority_epoch","domain_epoch","id"].iter().all(|k|identity(&v[*k]))
        && v["generation"].as_u64().is_some_and(|n|n<=u32::MAX as u64)
        && (v["pool"].is_null() || (v["pool"]["type"]=="map" && crate::semantic_limited(&v["pool"],false,
            &json!({"value_nodes":64,"value_bytes":4096,"value_depth":4,"payload_handles":0})).is_ok())))
}
pub fn capabilities(v: &Value) -> bool {
    fields(v, &["copied", "serial", "scoped_buffer"])
        && v["copied"] == true
        && v["serial"] == true
        && v["scoped_buffer"].is_boolean()
}
pub fn limits(v: &Value, resources: bool) -> bool {
    v.as_object().is_some_and(|m| m.len() == LIMITS.len())
        && LIMITS.iter().all(|(k, cap)| {
            let resource = matches!(*k, "payload_handles" | "live_handles" | "scopes");
            v[*k].as_u64().is_some_and(|n| {
                n <= *cap
                    && if resource && !resources {
                        n == 0
                    } else {
                        n > 0
                    }
            })
        })
}
fn profiles(v: &Value) -> bool {
    v.as_array().is_some_and(|a| {
        !a.is_empty()
            && a.len() <= 3
            && a.iter().all(|v| {
                matches!(
                    v.as_str(),
                    Some("contract_bound" | "constrained_service" | "trusted_dynamic")
                )
            })
            && a.windows(2).all(|w| w[0].as_str() < w[1].as_str())
    })
}

#[derive(Clone, Debug)]
pub struct GuestDescriptor {
    value: Value,
}
impl GuestDescriptor {
    pub fn new(value: Value) -> Result<Self> {
        if !fields(
            &value,
            &[
                "release_id",
                "deployment_sha256",
                "codec_version",
                "guest_protocol",
                "allowed_access_profiles",
                "capabilities",
                "supported_limits",
                "configured_hard_ms",
                "session_principal_policy_ref",
            ],
        ) || !digest(&value["release_id"])
            || !digest(&value["deployment_sha256"])
            || value["codec_version"].as_u64() != Some(3)
            || value["guest_protocol"].as_u64() != Some(4)
            || !profiles(&value["allowed_access_profiles"])
            || !capabilities(&value["capabilities"])
            || !limits(
                &value["supported_limits"],
                value["capabilities"]["scoped_buffer"] == true,
            )
            || !value["configured_hard_ms"]
                .as_u64()
                .is_some_and(|n| (1..=MAX_MS).contains(&n))
            || !text(&value["session_principal_policy_ref"], 1, 256)
        {
            return Err("descriptor");
        }
        Ok(Self { value })
    }
    pub fn as_value(&self) -> &Value {
        &self.value
    }
    pub fn release_id(&self) -> &str {
        self.value["release_id"]
            .as_str()
            .expect("validated descriptor")
    }
    pub fn deployment_sha256(&self) -> &str {
        self.value["deployment_sha256"]
            .as_str()
            .expect("validated descriptor")
    }
    pub fn configured_hard_ms(&self) -> u64 {
        self.value["configured_hard_ms"]
            .as_u64()
            .expect("validated descriptor")
    }
    pub fn capabilities(&self) -> &Value {
        &self.value["capabilities"]
    }
    pub fn supported_limits(&self) -> &Value {
        &self.value["supported_limits"]
    }
}

#[derive(Clone, Debug)]
pub struct SessionContext {
    value: Value,
}
impl SessionContext {
    pub fn new(value: Value) -> Result<Self> {
        if !fields(
            &value,
            &[
                "fence",
                "release_id",
                "deployment_sha256",
                "codec_version",
                "guest_protocol",
                "access_profile",
                "session_principal",
                "capabilities",
                "limits",
            ],
        ) || !fence(&value["fence"])
            || !digest(&value["release_id"])
            || !digest(&value["deployment_sha256"])
            || value["codec_version"].as_u64() != Some(3)
            || value["guest_protocol"].as_u64() != Some(4)
            || !matches!(
                value["access_profile"].as_str(),
                Some("contract_bound" | "constrained_service" | "trusted_dynamic")
            )
            || !principal(&value["session_principal"])
            || !capabilities(&value["capabilities"])
            || !limits(
                &value["limits"],
                value["capabilities"]["scoped_buffer"] == true,
            )
        {
            return Err("context");
        }
        Ok(Self { value })
    }
    pub fn as_value(&self) -> &Value {
        &self.value
    }
    pub fn fence(&self) -> &Value {
        &self.value["fence"]
    }
    pub fn release_id(&self) -> &str {
        self.value["release_id"]
            .as_str()
            .expect("validated context")
    }
    pub fn deployment_sha256(&self) -> &str {
        self.value["deployment_sha256"]
            .as_str()
            .expect("validated context")
    }
    pub fn access_profile(&self) -> &str {
        self.value["access_profile"]
            .as_str()
            .expect("validated context")
    }
    pub fn session_principal(&self) -> &Value {
        &self.value["session_principal"]
    }
    pub fn capabilities(&self) -> &Value {
        &self.value["capabilities"]
    }
    pub fn limits(&self) -> &Value {
        &self.value["limits"]
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CleanupReason {
    FinalizerFailed,
    AbortFailed,
    HandlerInvalid,
    HandlerPanic,
    CleanupUnknown,
}
impl CleanupReason {
    pub fn code(self) -> &'static str {
        match self {
            Self::FinalizerFailed => "finalizer_failed",
            Self::AbortFailed => "abort_failed",
            Self::HandlerInvalid => "handler_invalid",
            Self::HandlerPanic => "handler_panic",
            Self::CleanupUnknown => "cleanup_unknown",
        }
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CleanupResult {
    Complete,
    Unresolved(CleanupReason),
}
impl CleanupResult {
    pub fn to_wire(self) -> Value {
        match self {
            Self::Complete => json!({"state":"complete"}),
            Self::Unresolved(reason) => json!({"state":"unresolved", "reason_code":reason.code()}),
        }
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TerminationReason {
    Closed,
    GrantExpired,
    TransportLost,
    ProtocolFailed,
    InitializationFailed,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ServeTermination {
    pub reason: TerminationReason,
    pub cleanup: CleanupResult,
}
