#![deny(unsafe_code)]
#[allow(unsafe_code)]
mod deadline_io;
#[cfg(all(feature = "tls", snakepit_qualification))]
#[allow(unsafe_code)]
mod qualification;
#[allow(unsafe_code)]
mod streams;
#[cfg(feature = "tls")]
#[allow(unsafe_code)]
mod tls;
use deadline_io::{read_exact, write_all, DeadlineIo};
use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::Sha256;
use snakepit_wire::{context, encode, Handler, Result};
pub use snakepit_wire::{
    CleanupReason, CleanupResult, GuestDescriptor, HandlerError, HandlerResult, ServeTermination,
    SessionContext, TerminationReason,
};
use std::{
    collections::BTreeMap,
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TlsRole {
    Dial,
    Accept,
}
#[derive(Clone)]
pub struct TlsConfig {
    pub role: TlsRole,
    pub address: String,
    pub port: u16,
    pub peer_name: String,
    pub certificates_der: Vec<Vec<u8>>,
    pub private_key_der: Vec<u8>,
    pub trust_roots_der: Vec<Vec<u8>>,
    /// Trusted identity profile's exact controller certificate for accept, in
    /// addition to WebPKI client-chain authentication. The profile binds its name.
    pub expected_peer_leaf_sha256: Option<[u8; 32]>,
}
#[derive(Clone)]
pub enum Route {
    Managed,
    Local,
    #[cfg(feature = "tls")]
    Tls(TlsConfig),
}
#[derive(Clone)]
pub struct TransportConfig {
    pub route: Route,
    pub principal_policies: BTreeMap<String, Value>,
    pub readiness_ms: u64,
    pub cleanup_ms: u64,
    pub qualified_linked_custody: bool,
    pub bootstrap: bool,
    pub expected_client_id: Option<String>,
    pub launch_secret: Option<[u8; 32]>,
    pub local_bootstrap: Option<[u8; 80]>,
}
impl TransportConfig {
    pub fn managed(policy_ref: String, principal: Value) -> Result<Self> {
        if policy_ref.is_empty() || policy_ref.len() > 256 || !context::principal(&principal) {
            return Err("principal policy");
        }
        Ok(Self {
            route: Route::Managed,
            principal_policies: BTreeMap::from([(policy_ref, principal)]),
            readiness_ms: 10000,
            cleanup_ms: 8000,
            qualified_linked_custody: false,
            bootstrap: false,
            expected_client_id: None,
            launch_secret: None,
            local_bootstrap: None,
        })
    }
    fn validate(&self) -> Result<()> {
        if self.readiness_ms == 0
            || self.readiness_ms > 10000
            || self.cleanup_ms == 0
            || self.cleanup_ms > 8000
            || (self.qualified_linked_custody && !matches!(&self.route, Route::Managed))
            || self.principal_policies.is_empty()
            || self.principal_policies.len() > 64
            || self.expected_client_id.is_some() != self.launch_secret.is_some()
            || self
                .principal_policies
                .iter()
                .any(|(k, v)| k.is_empty() || k.len() > 256 || !context::principal(v))
        {
            return Err("transport");
        }
        Ok(())
    }
}
static PROCESS_PID: AtomicU32 = AtomicU32::new(0);
static CONSUMED: AtomicBool = AtomicBool::new(false);
static CLEANUP: Mutex<Option<CleanupResult>> = Mutex::new(None);
fn fields(v: &Value, names: &str) -> bool {
    v.as_object().is_some_and(|m| {
        m.len() == names.split_whitespace().count()
            && names.split_whitespace().all(|k| m.contains_key(k))
    })
}
fn nonce(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == 32
            && s.bytes().any(|b| b != b'0')
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}
fn bounded_id(v: &Value) -> bool {
    v.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 256)
}
fn id() -> Result<String> {
    let mut bytes = [0; 16];
    getrandom::fill(&mut bytes).map_err(|_| "random")?;
    if bytes == [0; 16] {
        return Err("random");
    }
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}
fn response(packet: &Value, body: Value, status: &str) -> Value {
    json!({"protocol":4,"kind":"reply","method":packet["method"],"call_id":packet["call_id"],"delivery_seq":packet["delivery_seq"],"status":status,"body":body})
}
fn read_frame(
    io: &mut dyn DeadlineIo,
    end: Instant,
    cap: usize,
    selected: Option<&Value>,
    linked: bool,
) -> Result<(Value, Vec<u8>)> {
    let mut prefix = [0; 4];
    read_exact(io, &mut prefix, end).map_err(|_| "transport read")?;
    let n = u32::from_be_bytes(prefix) as usize;
    if !(5..=cap).contains(&n) {
        return Err("frame limit");
    }
    let mut buffer = vec![0; n + 4];
    buffer[..4].copy_from_slice(&prefix);
    read_exact(io, &mut buffer[4..], end).map_err(|_| "transport read")?;
    let (value, raw) = snakepit_wire::decode_limited(&buffer, linked, None, selected)?;
    if value["kind"] != "request" {
        return Err("request");
    }
    let has_raw = !raw.is_empty();
    Ok((value, if has_raw { buffer } else { Vec::new() }))
}
fn send(
    io: &mut dyn DeadlineIo,
    p: &Value,
    body: Value,
    status: &str,
    raw: &[u8],
    end: Instant,
) -> Result<()> {
    let bytes = encode(&response(p, body, status), raw)?;
    write_all(io, &bytes, end).map_err(|_| "transport write")
}
fn proof(secret: &[u8; 32], domain: &[u8], parts: &[&[u8]]) -> Result<String> {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret).map_err(|_| "secret")?;
    mac.update(domain);
    mac.update(&[0]);
    for part in parts {
        mac.update(&(part.len() as u32).to_be_bytes());
        mac.update(part);
    }
    Ok(mac
        .finalize()
        .into_bytes()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
fn proof_valid(secret: &[u8; 32], domain: &[u8], parts: &[&[u8]], supplied: &Value) -> bool {
    let Some(s) = supplied.as_str().filter(|s| {
        s.len() == 64
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }) else {
        return false;
    };
    let mut expected = Hmac::<Sha256>::new_from_slice(secret).expect("fixed key");
    expected.update(domain);
    expected.update(&[0]);
    for part in parts {
        expected.update(&(part.len() as u32).to_be_bytes());
        expected.update(part);
    }
    let mut bytes = [0; 32];
    for (i, pair) in s.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let Ok(v) = u8::from_str_radix(std::str::from_utf8(pair).unwrap_or(""), 16) else {
            return false;
        };
        bytes[i] = v;
    }
    expected.verify_slice(&bytes).is_ok()
}
struct Grant {
    selected: Value,
    until: Instant,
    hard: Instant,
    last: Option<(u64, String, Value)>,
}
impl Grant {
    fn new(request: &Value, origin: Instant, configured: u64, now: Instant) -> Result<Self> {
        if !fields(request, "mode grant_ms ttl_ms hard_ms cleanup_reserve_ms")
            || !matches!(
                request["mode"].as_str(),
                Some("linked" | "fixed" | "managed_lease")
            )
            || ["grant_ms", "hard_ms", "cleanup_reserve_ms"]
                .iter()
                .any(|k| {
                    !request[*k]
                        .as_u64()
                        .is_some_and(|n| (1..=context::MAX_MS).contains(&n))
                })
        {
            return Err("grant");
        }
        let grant = request["grant_ms"].as_u64().ok_or("grant")?;
        let reserve = request["cleanup_reserve_ms"].as_u64().ok_or("grant")?;
        if reserve >= grant {
            return Err("grant");
        }
        if request["mode"] == "managed_lease" {
            if !request["ttl_ms"]
                .as_u64()
                .is_some_and(|n| (3000..=300000).contains(&n) && n == grant)
            {
                return Err("ttl");
            }
        } else if !request["ttl_ms"].is_null() {
            return Err("ttl");
        }
        let mut selected = request.clone();
        let hard_ms = configured.min(request["hard_ms"].as_u64().ok_or("grant")?);
        selected["hard_ms"] = hard_ms.into();
        let hard = origin + Duration::from_millis(hard_ms);
        let until = hard.min(now + Duration::from_millis(grant));
        let state = Self {
            selected,
            until,
            hard,
            last: None,
        };
        state.check(now, 0)?;
        Ok(state)
    }
    fn check(&self, now: Instant, budget: u64) -> Result<()> {
        if now >= self.until.min(self.hard) {
            return Err("grant_expired");
        }
        let reserve = self.selected["cleanup_reserve_ms"]
            .as_u64()
            .ok_or("grant")?;
        if now + Duration::from_millis(budget.saturating_add(reserve)) >= self.until.min(self.hard)
        {
            return Err("grant_too_short");
        }
        Ok(())
    }
    fn remaining(&self, now: Instant) -> Result<Value> {
        self.check(now, 0)?;
        Ok(
            json!({"grant_remaining_ms":self.until.duration_since(now).as_millis()as u64,"hard_remaining_ms":self.hard.duration_since(now).as_millis()as u64}),
        )
    }
    fn renew(&mut self, seq: u64, call: &str, now: Instant) -> Result<Value> {
        self.check(now, 0)?;
        if self.selected["mode"] != "managed_lease" {
            return Err("renewal_not_allowed");
        }
        if let Some((old, previous, receipt)) = &self.last {
            if seq == *old && previous == call {
                return Ok(receipt.clone());
            }
            if old.checked_add(1) != Some(seq) {
                return Err("renewal_sequence_invalid");
            }
        } else if seq != 1 {
            return Err("renewal_sequence_invalid");
        }
        self.until = self
            .hard
            .min(now + Duration::from_millis(self.selected["ttl_ms"].as_u64().ok_or("ttl")?));
        let receipt = self.remaining(now)?;
        self.last = Some((seq, call.into(), receipt.clone()));
        Ok(receipt)
    }
}
struct Owned<H: Handler> {
    handler: Option<H>,
    factory_entered: bool,
    provisional: bool,
    cleanup: Option<CleanupResult>,
    abort_failure: Option<CleanupResult>,
}
impl<H: Handler> Owned<H> {
    fn new() -> Self {
        Self {
            handler: None,
            factory_entered: false,
            provisional: false,
            cleanup: None,
            abort_failure: None,
        }
    }
    fn abort(&mut self) -> CleanupResult {
        if !self.provisional {
            return CleanupResult::Complete;
        }
        self.provisional = false;
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.handler.as_mut().expect("constructed").abort()
        }))
        .unwrap_or(CleanupResult::Unresolved(CleanupReason::AbortFailed));
        if matches!(result, CleanupResult::Unresolved(_)) {
            self.abort_failure = Some(result);
        }
        result
    }
    fn close(&mut self) -> CleanupResult {
        if let Some(result) = self.cleanup {
            return result;
        }
        self.abort();
        let result = if let Some(handler) = self.handler.as_mut() {
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| handler.close()))
                .unwrap_or(CleanupResult::Unresolved(CleanupReason::FinalizerFailed))
        } else if self.factory_entered {
            CleanupResult::Unresolved(CleanupReason::CleanupUnknown)
        } else {
            CleanupResult::Complete
        };
        let result = self.abort_failure.unwrap_or(result);
        self.cleanup = Some(result);
        result
    }
}
fn error(code: &str) -> Value {
    json!({"code":code,"message":code,"details":{"type":"map","value":[]}})
}
fn foreign_error(code: &str, mut message: String) -> Value {
    let mut end = message.len().min(4096);
    while !message.is_char_boundary(end) {
        end -= 1;
    }
    message.truncate(end);
    json!({"code":code,"message":message,"details":{"type":"map","value":[]}})
}
fn valid_request(r: &Value) -> Result<()> {
    if !fields(r, "request_id attempt_id budget_ms scope trace operation")
        || !bounded_id(&r["request_id"])
        || !bounded_id(&r["attempt_id"])
        || !context::scope(&r["scope"])
        || !r["budget_ms"]
            .as_u64()
            .is_some_and(|n| (1..=context::MAX_MS).contains(&n))
        || !fields(&r["operation"], "namespace name ref payload")
        || !bounded_id(&r["operation"]["namespace"])
        || !bounded_id(&r["operation"]["name"])
    {
        return Err("request");
    }
    let reference = &r["operation"]["ref"];
    if !reference.is_null()
        && (!fields(reference, "operation_id interface_hash")
            || !bounded_id(&reference["operation_id"])
            || !context::digest(&reference["interface_hash"]))
    {
        return Err("operation ref");
    }
    let t = &r["trace"];
    if !fields(
        t,
        "trace_id span_id parent_span_id trace_flags tracestate metadata",
    ) || !nonce(&t["trace_id"])
        || t["trace_flags"] != "00"
        || !t["tracestate"].is_null()
    {
        return Err("trace");
    }
    for key in ["span_id", "parent_span_id"] {
        if key == "parent_span_id" && t[key].is_null() {
            continue;
        }
        if !t[key].as_str().is_some_and(|s| {
            s.len() == 16
                && s.bytes().any(|b| b != b'0')
                && s.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        }) {
            return Err("trace");
        }
    }
    if t["metadata"]["type"] != "map"
        || !t["metadata"]["value"]
            .as_array()
            .is_some_and(|v| v.len() <= 64)
    {
        return Err("trace");
    }
    let mut bytes = 0usize;
    let mut seen = std::collections::BTreeSet::new();
    for pair in t["metadata"]["value"].as_array().ok_or("trace")? {
        let pair = pair.as_array().filter(|p| p.len() == 2).ok_or("trace")?;
        let key = pair[0].as_str().ok_or("trace")?;
        let value = &pair[1];
        if !seen.insert(key) || !fields(value, "type value") {
            return Err("trace");
        }
        let size = match value["type"].as_str() {
            Some("string") => value["value"].as_str().ok_or("trace")?.len(),
            Some("boolean") if value["value"].is_boolean() => 1,
            Some("integer") => {
                let decimal = value["value"].as_str().ok_or("trace")?;
                let n = decimal.parse::<i64>().map_err(|_| "trace")?;
                if n.to_string() != decimal {
                    return Err("trace");
                }
                8
            }
            _ => return Err("trace"),
        };
        bytes = bytes.checked_add(key.len() + size).ok_or("trace")?;
        if bytes > 4096 {
            return Err("trace");
        }
    }
    snakepit_wire::arguments(&r["operation"])
}
struct Hello {
    context: SessionContext,
    grant: Grant,
    transcript: Vec<u8>,
    proof: bool,
}
struct Handshake<'a> {
    descriptor: &'a GuestDescriptor,
    transport: &'a TransportConfig,
    client: Option<&'a str>,
    secret: Option<&'a [u8; 32]>,
    origin: Instant,
    incarnation: &'a str,
    end: Instant,
}
fn hello(p: &Value, start: &Handshake<'_>, now: Instant) -> Result<Hello> {
    let Handshake {
        descriptor: d,
        transport: c,
        client,
        secret,
        origin,
        incarnation,
        ..
    } = *start;
    let h = &p["body"];
    let descriptor = d.as_value();
    if p["method"]!="hello"||p["delivery_seq"]!="0"||!fields(h,"client_id worker_id authority_id authority_epoch access_profile session_principal release_id deployment_sha256 codec_version required_capabilities limits custody_ref session_grant launch_proof")
        ||!nonce(&h["client_id"])||!nonce(&h["authority_epoch"])||!bounded_id(&h["worker_id"])||!bounded_id(&h["authority_id"])
        ||h["release_id"]!=descriptor["release_id"]||h["deployment_sha256"]!=descriptor["deployment_sha256"]||h["codec_version"].as_u64()!=Some(3)
        ||!descriptor["allowed_access_profiles"].as_array().ok_or("profiles")?.contains(&h["access_profile"])
        ||!context::principal(&h["session_principal"])||!context::custody(&h["custody_ref"]){return Err("hello");}
    if h["session_grant"]["mode"] == "linked" && !c.qualified_linked_custody {
        return Err("linked custody");
    }
    if !matches!(&c.route, Route::Managed) && h["session_grant"]["mode"] != "fixed" {
        return Err("grant route");
    }
    let policy = descriptor["session_principal_policy_ref"]
        .as_str()
        .ok_or("policy")?;
    if c.principal_policies.get(policy) != Some(&h["session_principal"]) {
        return Err("principal");
    }
    let required = h["required_capabilities"]
        .as_array()
        .ok_or("capabilities")?;
    if required.len() > 3
        || !required.contains(&json!("copied"))
        || !required.contains(&json!("serial"))
        || !required.windows(2).all(|w| w[0].as_str() < w[1].as_str())
        || required.iter().any(|v| {
            !matches!(v.as_str(), Some("copied" | "serial" | "scoped_buffer"))
                || d.capabilities()[v.as_str().unwrap_or("")] != true
        })
    {
        return Err("capabilities");
    }
    let resources = required.contains(&json!("scoped_buffer"));
    if !context::limits(&h["limits"], resources) {
        return Err("limits");
    }
    let mut selected = d.supported_limits().clone();
    for (k, _) in context::LIMITS {
        selected[k] = selected[k]
            .as_u64()
            .ok_or("limits")?
            .min(h["limits"][k].as_u64().ok_or("limits")?)
            .into();
    }
    if !resources {
        for k in ["payload_handles", "live_handles", "scopes"] {
            selected[k] = 0.into();
        }
    }
    if client.is_some_and(|id| h["client_id"] != id || h["custody_ref"].is_null()) {
        return Err("client");
    }
    #[cfg(feature = "tls")]
    let tls = matches!(&c.route, Route::Tls(_));
    #[cfg(not(feature = "tls"))]
    let tls = false;
    if tls
        && secret.is_none()
        && (!h["custody_ref"].is_null() || h["session_grant"]["mode"] != "fixed")
    {
        return Err("external");
    }
    let mut unsigned = p.clone();
    unsigned["body"]["launch_proof"] = Value::Null;
    let transcript = encode(&unsigned, &[])?[4..].to_vec();
    let use_proof = tls && secret.is_some();
    if use_proof {
        if !proof_valid(
            secret.ok_or("proof")?,
            b"snakepit-guest/4 hello",
            &[&transcript],
            &h["launch_proof"],
        ) {
            return Err("launch proof");
        }
    } else if !h["launch_proof"].is_null() {
        return Err("launch proof");
    }
    let grant = Grant::new(&h["session_grant"], origin, d.configured_hard_ms(), now)?;
    let fence = json!({"worker_id":h["worker_id"],"authority_id":h["authority_id"],"authority_epoch":h["authority_epoch"],"domain_epoch":incarnation,"session_id":id()?,"incarnation_id":incarnation,"custody_ref":h["custody_ref"]});
    let context = SessionContext::new(
        json!({"fence":fence,"release_id":h["release_id"],"deployment_sha256":h["deployment_sha256"],"codec_version":3,"guest_protocol":4,"access_profile":h["access_profile"],"session_principal":h["session_principal"],"capabilities":{"copied":true,"serial":true,"scoped_buffer":resources},"limits":selected}),
    )?;
    Ok(Hello {
        context,
        grant,
        transcript,
        proof: use_proof,
    })
}
fn ready(
    io: &mut dyn DeadlineIo,
    p: &Value,
    h: &Hello,
    secret: Option<&[u8; 32]>,
    end: Instant,
    now: Instant,
) -> Result<()> {
    let c = h.context.as_value();
    let mut body = json!({"client_id":p["body"]["client_id"],"fence":c["fence"],"release_id":c["release_id"],"deployment_sha256":c["deployment_sha256"],"codec_version":3,"access_profile":c["access_profile"],"session_principal":c["session_principal"],"capabilities":c["capabilities"],"limits":c["limits"],"session_grant":h.grant.selected,"launch_proof":null});
    for (k, v) in h.grant.remaining(now)?.as_object().ok_or("remaining")? {
        body[k] = v.clone();
    }
    if h.proof {
        let reply = encode(&response(p, body.clone(), "ok"), &[])?;
        body["launch_proof"] = proof(
            secret.ok_or("proof")?,
            b"snakepit-guest/4 ready",
            &[&h.transcript, &reply[4..]],
        )?
        .into();
    }
    send(
        io,
        p,
        body,
        "ok",
        &[],
        end.min(h.grant.until).min(h.grant.hard),
    )
}
fn run<H: Handler, F: FnOnce(SessionContext) -> HandlerResult<H>>(
    start: Handshake<'_>,
    io: &mut dyn DeadlineIo,
    factory: &mut Option<F>,
    owner: &mut Owned<H>,
    mut select: impl FnMut(),
    now: impl Fn() -> Instant,
) -> Result<Instant> {
    let Handshake {
        transport: c,
        secret,
        end,
        ..
    } = start;
    let (p, raw) = read_frame(io, end, 32768, None, c.qualified_linked_custody)?;
    if !raw.is_empty() {
        return Err("hello bytes");
    }
    let mut h = hello(&p, &start, now())?;
    select();
    h.grant.check(now(), 0)?;
    owner.factory_entered = true;
    let f = factory.take().ok_or("factory reused")?;
    owner.handler = Some(
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(h.context.clone())))
            .map_err(|_| "factory panic")?
            .map_err(|_| "factory failed")?,
    );
    ready(io, &p, &h, secret, end, now())?;
    let mut expected = 1u64;
    let mut last_attempt: Option<String> = None;
    loop {
        let (packet, raw) = read_frame(
            io,
            h.grant.until.min(h.grant.hard),
            h.context.limits()["frame_bytes"].as_u64().ok_or("limits")? as usize,
            Some(h.context.limits()),
            c.qualified_linked_custody,
        )?;
        if packet == p && expected == 1 {
            ready(io, &p, &h, secret, end, now())?;
            continue;
        }
        if packet["method"] == "hello"
            || packet["delivery_seq"]
                .as_str()
                .and_then(|s| s.parse::<u64>().ok())
                != Some(expected)
            || packet["body"]["fence"] != *h.context.fence()
        {
            return Err("delivery fence");
        }
        let exhausted = expected == u64::MAX;
        expected = expected.saturating_add(1);
        let body = &packet["body"];
        if packet["method"] == "close" {
            if !fields(body, "fence") {
                return Err("close");
            }
            let close_end = now() + Duration::from_millis(c.cleanup_ms);
            let result = owner.close();
            send(
                io,
                &packet,
                json!({"fence":h.context.fence(),"cleanup":result.to_wire()}),
                "ok",
                &[],
                close_end,
            )?;
            return Ok(close_end);
        }
        h.grant.check(now(), 0)?;
        if packet["method"] == "renew" {
            if !fields(body, "fence renewal_seq") {
                return Err("renew");
            }
            let seq = body["renewal_seq"].as_str().ok_or("renew seq")?;
            let n = seq.parse::<u64>().map_err(|_| "renew seq")?;
            if n == 0 || n.to_string() != seq {
                return Err("renew seq");
            }
            match h
                .grant
                .renew(n, packet["call_id"].as_str().ok_or("call")?, now())
            {
                Ok(mut receipt) => {
                    receipt["fence"] = h.context.fence().clone();
                    receipt["renewal_seq"] = seq.into();
                    receipt["lease_ms"] = h.grant.selected["ttl_ms"].clone();
                    send(io, &packet, receipt, "ok", &[], h.grant.until)?;
                }
                Err(code) => send(
                    io,
                    &packet,
                    json!({"fence":h.context.fence(),"dispatch":"not_dispatched","error":error(code)}),
                    "error",
                    &[],
                    h.grant.until,
                )?,
            }
        } else {
            if packet["method"] != "invoke" || !fields(body, "fence request") {
                return Err("invoke");
            }
            let request = &body["request"];
            valid_request(request)?;
            snakepit_wire::arguments_limited(&request["operation"], h.context.limits())?;
            let attempt = request["attempt_id"].as_str().ok_or("attempt")?;
            if last_attempt.as_deref() == Some(attempt) {
                send(
                    io,
                    &packet,
                    json!({"fence":h.context.fence(),"dispatch":"not_dispatched","error":error("attempt_identity_reused")}),
                    "error",
                    &[],
                    h.grant.until,
                )?;
                if exhausted {
                    return Err("sequence exhausted");
                }
                continue;
            }
            last_attempt = Some(attempt.to_owned());
            if h.context.access_profile() == "constrained_service"
                && (!request["scope"].is_null()
                    || !request["operation"]["namespace"]
                        .as_str()
                        .is_some_and(|n| n.starts_with("app.")))
            {
                send(
                    io,
                    &packet,
                    json!({"fence":h.context.fence(),"dispatch":"not_dispatched","error":error("admission_denied")}),
                    "error",
                    &[],
                    h.grant.until,
                )?;
                if exhausted {
                    return Err("sequence exhausted");
                }
                continue;
            }
            let budget = request["budget_ms"].as_u64().ok_or("budget")?;
            let admitted_at = now();
            h.grant.check(admitted_at, budget)?;
            let attempt_end = (admitted_at + Duration::from_millis(budget))
                .min(h.grant.until)
                .min(h.grant.hard);
            owner.provisional = true;
            let invoked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                owner
                    .handler
                    .as_mut()
                    .expect("constructed")
                    .invoke(request, &raw, budget)
            }))
            .map_err(|_| "handler panic")?;
            let (value, tail, failure) = match invoked {
                Ok((v, b)) => {
                    snakepit_wire::semantic_limited(
                        &v,
                        h.context.capabilities()["scoped_buffer"] == true,
                        h.context.limits(),
                    )?;
                    (v, b, Value::Null)
                }
                Err(HandlerError::Foreign(message)) => {
                    owner.abort();
                    (
                        json!({"type":"null"}),
                        vec![],
                        foreign_error("foreign_error", message),
                    )
                }
                Err(HandlerError::InvalidResult(message)) => {
                    owner.abort();
                    (
                        json!({"type":"null"}),
                        vec![],
                        foreign_error("invalid_foreign_result", message),
                    )
                }
                Err(HandlerError::Protocol(code)) => return Err(code),
                Err(HandlerError::Refused(value)) => {
                    owner.provisional = false;
                    snakepit_wire::error(&value)?;
                    send(
                        io,
                        &packet,
                        json!({"fence":h.context.fence(),"dispatch":"not_dispatched","error":value}),
                        "error",
                        &[],
                        attempt_end,
                    )?;
                    if exhausted {
                        return Err("sequence exhausted");
                    }
                    continue;
                }
            };
            let outcome = json!({"request_id":request["request_id"],"attempt_id":request["attempt_id"],"trace":request["trace"],"status":"completed","value":value,"error":failure,"worker":null,"result_validity":"unchecked","resource_safety":"unassessed"});
            let bytes = snakepit_wire::encode_limited(
                &response(
                    &packet,
                    json!({"fence":h.context.fence(),"outcome":outcome}),
                    "ok",
                ),
                &tail,
                Some(h.context.limits()),
            )?;
            h.grant.check(now(), 0)?;
            deadline_io::remaining(attempt_end).map_err(|_| "deadline")?;
            if owner.provisional {
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    owner.handler.as_mut().expect("constructed").commit()
                }))
                .map_err(|_| "commit panic")?;
                owner.provisional = false;
            }
            write_all(io, &bytes, attempt_end).map_err(|_| "transport write")?;
            if owner.abort_failure.is_some() {
                return Err("cleanup unresolved");
            }
        }
        if exhausted {
            return Err("sequence exhausted");
        }
    }
}

/// Consume this trusted process's one serving permit before any I/O or factory.
pub fn serve<H: Handler, F: FnOnce(SessionContext) -> HandlerResult<H>>(
    descriptor: GuestDescriptor,
    transport: TransportConfig,
    factory: F,
) -> ServeTermination {
    let pid = std::process::id();
    let recorded = PROCESS_PID.load(Ordering::Acquire);
    if recorded != 0 && recorded != pid {
        return ServeTermination {
            reason: TerminationReason::InitializationFailed,
            cleanup: CleanupResult::Unresolved(CleanupReason::CleanupUnknown),
        };
    }
    if recorded == 0 {
        let _ = PROCESS_PID.compare_exchange(0, pid, Ordering::AcqRel, Ordering::Acquire);
    }
    if PROCESS_PID.load(Ordering::Acquire) != pid {
        return ServeTermination {
            reason: TerminationReason::InitializationFailed,
            cleanup: CleanupResult::Unresolved(CleanupReason::CleanupUnknown),
        };
    }
    if CONSUMED.swap(true, Ordering::AcqRel) {
        return ServeTermination {
            reason: TerminationReason::InitializationFailed,
            cleanup: CLEANUP
                .lock()
                .ok()
                .and_then(|c| *c)
                .unwrap_or(CleanupResult::Unresolved(CleanupReason::CleanupUnknown)),
        };
    }
    let origin = Instant::now();
    let mut owner = Owned::new();
    let mut factory = Some(factory);
    let mut io = None;
    let result = (|| -> Result<Instant> {
        transport.validate()?;
        let incarnation = id()?;
        let end = origin
            + Duration::from_millis(transport.readiness_ms.min(descriptor.configured_hard_ms()));
        let handshake = Handshake {
            descriptor: &descriptor,
            transport: &transport,
            client: None,
            secret: None,
            origin,
            incarnation: &incarnation,
            end,
        };
        #[cfg(feature = "tls")]
        if let Route::Tls(tls) = &transport.route {
            if tls.role == TlsRole::Accept {
                let mut listener = tls::Listener::new(tls, end).map_err(|_| "listener")?;
                for _ in 0..4 {
                    let mut candidate = match listener.candidate(end) {
                        Ok(candidate) => Box::new(candidate) as Box<dyn DeadlineIo>,
                        Err(_) => continue,
                    };
                    let result = run(
                        Handshake { ..handshake },
                        candidate.as_mut(),
                        &mut factory,
                        &mut owner,
                        || listener.selected(),
                        Instant::now,
                    );
                    if owner.factory_entered || result.is_ok() {
                        io = Some(candidate);
                        return result;
                    }
                    let _ = candidate.retire(end);
                }
                return Err("candidate limit");
            }
        }
        let mut opened = streams::open(&transport, end).map_err(|_| "transport setup")?;
        let result = run(
            Handshake {
                client: opened.client.as_deref(),
                secret: opened.secret.as_ref(),
                ..handshake
            },
            opened.io.as_mut(),
            &mut factory,
            &mut owner,
            || {},
            Instant::now,
        );
        io = Some(opened.io);
        result
    })();
    let reason = match result {
        Ok(_) => TerminationReason::Closed,
        Err("grant_expired" | "grant_too_short" | "deadline") => TerminationReason::GrantExpired,
        Err(_) if !owner.factory_entered => TerminationReason::InitializationFailed,
        Err("transport read" | "transport write") => TerminationReason::TransportLost,
        Err(_) => TerminationReason::ProtocolFailed,
    };
    let cleanup_end = result
        .unwrap_or_else(|_| Instant::now() + Duration::from_millis(transport.cleanup_ms.min(8000)));
    let cleanup = owner.close();
    if let Some(mut io) = io {
        let _ = io.retire(cleanup_end);
    }
    if let Ok(mut cached) = CLEANUP.lock() {
        *cached = Some(cleanup);
    }
    ServeTermination { reason, cleanup }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
#[allow(unsafe_code)]
mod guard_tests;
