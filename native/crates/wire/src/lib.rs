#![forbid(unsafe_code)]
pub mod context;
pub use context::{
    CleanupReason, CleanupResult, GuestDescriptor, ServeTermination, SessionContext,
    TerminationReason,
};
use serde_json::{json, Map, Number, Value};

pub const CAP: usize = 8_388_608;
pub const META: usize = 1_048_576;
pub const CODEC_VERSION: u64 = 3;
pub const GUEST_PROTOCOL: u64 = 4;
const MAGIC: &[u8; 4] = b"PG3\0";
const MAX_NODES: usize = 131_072;
const MAX_TEXT_BYTES: usize = 2 * META;
const MAX_DEPTH: usize = 112;
const MAX_TYPED_DEPTH: usize = 32;
const U64_MIN: u64 = 1u64 << 63;

// Generic / envelope tags
const T_NULL: u8 = 0x00;
const T_FALSE: u8 = 0x01;
const T_TRUE: u8 = 0x02;
const T_I64: u8 = 0x03;
const T_U64: u8 = 0x04;
const T_F64: u8 = 0x05;
const T_STR: u8 = 0x06;
const T_LIST: u8 = 0x07;
const T_OBJ: u8 = 0x08;

// Compact typed guest value tags
const V_NULL: u8 = 0x10;
const V_FALSE: u8 = 0x11;
const V_TRUE: u8 = 0x12;
const V_I64: u8 = 0x13;
const V_U64: u8 = 0x14;
const V_BIGINT: u8 = 0x15;
const V_F64: u8 = 0x16;
const V_STR: u8 = 0x17;
const V_BYTES: u8 = 0x18;
const V_LIST: u8 = 0x19;
const V_MAP: u8 = 0x1A;
const V_HANDLE: u8 = 0x1B;
const V_EXT: u8 = 0x1C;
const V_SLOTS: u8 = 0x1D;

pub type Result<T> = std::result::Result<T, &'static str>;

struct Budget {
    nodes: usize,
    text_bytes: usize,
    node_limit: usize,
    text_limit: usize,
    field_limit: usize,
    depth_limit: usize,
    frame_limit: usize,
}

impl Budget {
    fn new() -> Self {
        Self {
            nodes: 0,
            text_bytes: 0,
            node_limit: MAX_NODES,
            text_limit: MAX_TEXT_BYTES,
            field_limit: META,
            depth_limit: MAX_DEPTH,
            frame_limit: CAP,
        }
    }

    fn selected(limits: Option<&Value>) -> Self {
        let mut result = Self::new();
        if let Some(v) = limits {
            for (name, target) in [
                ("wire_nodes", &mut result.node_limit),
                ("metadata_total_bytes", &mut result.text_limit),
                ("metadata_field_bytes", &mut result.field_limit),
                ("wire_depth", &mut result.depth_limit),
                ("frame_bytes", &mut result.frame_limit),
            ] {
                if let Some(n) = v[name].as_u64() {
                    *target = (*target).min(n as usize);
                }
            }
        }
        result
    }

    fn charge_nodes(&mut self, delta: usize) -> Result<()> {
        self.nodes = self.nodes.checked_add(delta).ok_or("node budget")?;
        if self.nodes > self.node_limit {
            return Err("node budget");
        }
        Ok(())
    }

    fn charge_text(&mut self, len: usize, max_len: usize) -> Result<()> {
        if len > max_len.min(self.field_limit) {
            return Err("string length");
        }
        self.text_bytes = self.text_bytes.checked_add(len).ok_or("text budget")?;
        if self.text_bytes > self.text_limit {
            return Err("text budget");
        }
        Ok(())
    }
}

fn fields(v: &Value, names: &[&str]) -> bool {
    v.as_object()
        .is_some_and(|m| m.len() == names.len() && names.iter().all(|k| m.contains_key(*k)))
}

fn text(v: &Value, min: usize, max: usize) -> bool {
    v.as_str().is_some_and(|s| (min..=max).contains(&s.len()))
}

fn identity(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == 32
            && s.bytes().any(|b| b != b'0')
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

fn decimal_str(s: &str) -> bool {
    if s.is_empty() || s.len() > 4096 {
        return false;
    }
    if s == "0" {
        return true;
    }
    let digits = s.strip_prefix('-').unwrap_or(s);
    !digits.is_empty() && !digits.starts_with('0') && digits.bytes().all(|b| b.is_ascii_digit())
}

fn decimal(v: &Value) -> bool {
    v.as_str().is_some_and(decimal_str)
}

fn valid_slot_ident(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .enumerate()
            .all(|(i, c)| c.is_ascii_alphabetic() || c == b'_' || (i > 0 && c.is_ascii_digit()))
}

fn valid_slots(v: &Value) -> bool {
    if v["type"] != "slots" || !fields(v, &["type", "value"]) {
        return false;
    }
    let Some(pairs) = v["value"].as_array().filter(|a| a.len() <= 64) else {
        return false;
    };
    let mut prev: Option<&str> = None;
    for pair in pairs {
        let Some(arr) = pair.as_array().filter(|a| a.len() == 2) else {
            return false;
        };
        let Some(name) = arr[0].as_str() else {
            return false;
        };
        if !valid_slot_ident(name) || prev.is_some_and(|p| name <= p) {
            return false;
        }
        if typed(&arr[1], true, 0).is_err() {
            return false;
        }
        prev = Some(name);
    }
    true
}

fn hex_to_16(s: &str) -> Result<[u8; 16]> {
    if s.len() != 32 {
        return Err("identity");
    }
    let mut out = [0u8; 16];
    let bytes = s.as_bytes();
    for i in 0..16 {
        let hi = hex_nibble(bytes[2 * i])?;
        let lo = hex_nibble(bytes[2 * i + 1])?;
        out[i] = (hi << 4) | lo;
    }
    if out == [0u8; 16] {
        return Err("identity");
    }
    Ok(out)
}

fn hex_nibble(b: u8) -> Result<u8> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        _ => Err("identity"),
    }
}

fn bytes16_to_hex(bytes: &[u8]) -> Result<String> {
    if bytes.len() != 16 || bytes.iter().all(|&b| b == 0) {
        return Err("identity");
    }
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = Vec::with_capacity(32);
    for &b in bytes {
        out.push(LUT[(b >> 4) as usize]);
        out.push(LUT[(b & 0x0f) as usize]);
    }
    // Safe ASCII hex
    String::from_utf8(out).map_err(|_| "identity")
}

/// Validate a semantic value at use.
pub fn arguments(op: &Value) -> Result<()> {
    let v = &op["payload"];
    if v["type"] != "slots" {
        return value(v, true);
    }
    if op["ref"].is_null() || !fields(v, &["type", "value"]) {
        return Err("slots");
    }
    let pairs = v["value"]
        .as_array()
        .filter(|a| a.len() <= 64)
        .ok_or("slots")?;
    let mut state = (0usize, 0usize, 0usize);
    let mut last = "";
    for pair in pairs {
        let fields = pair.as_array().filter(|a| a.len() == 2).ok_or("slot")?;
        let name = fields[0].as_str().ok_or("slot name")?;
        if name <= last || !valid_slot_ident(name) {
            return Err("slot name");
        }
        last = name;
        let item = &fields[1];
        typed(item, true, 0)?;
        if item["type"] == "handle" {
            if state.2 >= 64 {
                return Err("borrow");
            }
            state.2 += 1;
        } else {
            portable_budget(item, 0, &mut state, true)?;
        }
    }
    Ok(())
}

pub fn value(v: &Value, handles: bool) -> Result<()> {
    typed(v, handles, 0)?;
    portable_budget(v, 0, &mut (0, 0, 0), false)
}

fn typed(v: &Value, handles: bool, depth: usize) -> Result<()> {
    if depth > MAX_TYPED_DEPTH {
        return Err("depth");
    }
    let kind = v["type"].as_str().ok_or("value type")?;
    if kind == "null" {
        return if fields(v, &["type"]) {
            Ok(())
        } else {
            Err("value fields")
        };
    }
    if kind == "extension" {
        if !fields(v, &["type", "namespace", "name", "value"])
            || !text(&v["namespace"], 1, 256)
            || !text(&v["name"], 1, 256)
        {
            return Err("extension");
        }
        return typed(&v["value"], handles, depth + 1);
    }
    if !fields(v, &["type", "value"]) {
        return Err("value fields");
    }
    let child = &v["value"];
    let valid = match kind {
        "boolean" => child.is_boolean(),
        "integer" => decimal(child),
        "float" => child.is_f64() && child.as_f64().is_some_and(f64::is_finite),
        "string" => text(child, 0, META),
        "bytes" => {
            fields(child, &["offset", "length"])
                && child["offset"]
                    .as_u64()
                    .is_some_and(|n| n <= (CAP + 4) as u64)
                && child["length"].as_u64().is_some_and(|n| n <= META as u64)
        }
        "list" => {
            let items = child.as_array().ok_or("list")?;
            if items.len() > 10_000 {
                return Err("items");
            }
            for item in items {
                typed(item, handles, depth + 1)?;
            }
            true
        }
        "map" => {
            let items = child.as_array().ok_or("map")?;
            if items.len() > 10_000 {
                return Err("items");
            }
            let mut keys = std::collections::HashSet::with_capacity(items.len());
            for item in items {
                let pair = item.as_array().filter(|p| p.len() == 2).ok_or("pair")?;
                if !text(&pair[0], 0, META) || !keys.insert(pair[0].as_str().ok_or("key")?) {
                    return Err("map key");
                }
                typed(&pair[1], handles, depth + 1)?;
            }
            true
        }
        "handle" => {
            handles
                && fields(
                    child,
                    &[
                        "authority_id",
                        "authority_epoch",
                        "domain_id",
                        "domain_epoch",
                        "scope_id",
                        "scope_generation",
                        "owner_id",
                        "id",
                        "kind",
                    ],
                )
                && ["authority_id", "domain_id", "owner_id", "kind"]
                    .iter()
                    .all(|k| text(&child[*k], 1, 256))
                && ["authority_epoch", "domain_epoch", "scope_id", "id"]
                    .iter()
                    .all(|k| identity(&child[*k]))
                && child["scope_generation"]
                    .as_u64()
                    .is_some_and(|n| n <= u32::MAX as u64)
        }
        _ => false,
    };
    if valid {
        Ok(())
    } else {
        Err("typed value")
    }
}

fn charge(depth: usize, extra: usize, state: &mut (usize, usize, usize)) -> Result<()> {
    state.0 += 1;
    state.1 = state.1.checked_add(extra).ok_or("error bytes")?;
    if depth > MAX_TYPED_DEPTH || state.0 > 10_000 || state.1 > META {
        return Err("error budget");
    }
    Ok(())
}

fn portable_budget(
    v: &Value,
    depth: usize,
    state: &mut (usize, usize, usize),
    copied: bool,
) -> Result<()> {
    let kind = v["type"].as_str().ok_or("value type")?;
    let child = &v["value"];
    let extra = match kind {
        "boolean" => 1,
        "float" => 8,
        "integer" => {
            let digits = child.as_str().ok_or("integer")?;
            if digits.parse::<i64>().is_ok() || (copied && digits.parse::<u64>().is_ok()) {
                8
            } else {
                digits.len()
            }
        }
        "handle" if copied => {
            if state.2 >= 64 {
                return Err("borrow");
            }
            state.2 += 1;
            0
        }
        "string" => child.as_str().ok_or("string")?.len(),
        "bytes" => child["length"].as_u64().ok_or("length")? as usize,
        "extension" => {
            v["namespace"].as_str().ok_or("namespace")?.len()
                + v["name"].as_str().ok_or("name")?.len()
        }
        _ => 0,
    };
    charge(depth, extra, state)?;
    match kind {
        "extension" => portable_budget(child, depth + 1, state, copied)?,
        "list" => {
            for item in child.as_array().ok_or("list")? {
                portable_budget(item, depth + 1, state, copied)?;
            }
        }
        "handle" => {
            for (key, item) in child.as_object().ok_or("handle")? {
                charge(depth + 1, key.len(), state)?;
                let bytes = if let Some(text) = item.as_str() {
                    text.len()
                } else {
                    item.as_u64().ok_or("generation")?;
                    8
                };
                charge(depth + 1, bytes, state)?;
            }
        }
        "map" => {
            for pair in child.as_array().ok_or("map")? {
                charge(depth + 1, pair[0].as_str().ok_or("key")?.len(), state)?;
                portable_budget(&pair[1], depth + 1, state, copied)?;
            }
        }
        _ => {}
    }
    Ok(())
}

pub fn error(v: &Value) -> Result<()> {
    if !fields(v, &["code", "message", "details"])
        || !text(&v["code"], 1, 256)
        || !text(&v["message"], 0, 4096)
        || v["details"]["type"] != "map"
    {
        return Err("error");
    }
    typed(&v["details"], false, 0)?;
    semantic_limited(
        &v["details"],
        false,
        &json!({"value_nodes":256,"value_bytes":16384,"value_depth":8,"payload_handles":0}),
    )
}

/// Apply the selected semantic limits cumulatively before foreign conversion.
pub fn semantic_limited(value: &Value, handles: bool, limits: &Value) -> Result<()> {
    typed(value, handles, 0)?;
    let mut state = (0, 0, 0);
    portable_budget(value, 0, &mut state, false)?;
    if state.0 > limits["value_nodes"].as_u64().unwrap_or(10000) as usize
        || state.1 > limits["value_bytes"].as_u64().unwrap_or(META as u64) as usize
    {
        return Err("selected value budget");
    }
    fn depth(v: &Value, d: usize, cap: usize, count: &mut usize) -> Result<()> {
        if d > cap {
            return Err("selected value depth");
        }
        match v["type"].as_str().unwrap_or("") {
            "handle" => *count += 1,
            "extension" => depth(&v["value"], d + 1, cap, count)?,
            "list" => {
                for child in v["value"].as_array().ok_or("list")? {
                    depth(child, d + 1, cap, count)?;
                }
            }
            "map" => {
                for pair in v["value"].as_array().ok_or("map")? {
                    if d + 1 > cap {
                        return Err("selected value depth");
                    }
                    depth(&pair[1], d + 1, cap, count)?;
                }
            }
            _ => (),
        }
        Ok(())
    }
    let mut count = 0;
    depth(
        value,
        0,
        limits["value_depth"].as_u64().unwrap_or(32) as usize,
        &mut count,
    )?;
    if count > limits["payload_handles"].as_u64().unwrap_or(64) as usize {
        return Err("selected handle budget");
    }
    Ok(())
}
pub fn arguments_limited(operation: &Value, limits: &Value) -> Result<()> {
    arguments(operation)?;
    let payload = &operation["payload"];
    if payload["type"] != "slots" {
        return semantic_limited(payload, limits["payload_handles"] != 0, limits);
    }
    let pairs = payload["value"].as_array().ok_or("slots")?;
    if pairs.len() > limits["argument_slots"].as_u64().unwrap_or(64) as usize {
        return Err("selected slots");
    }
    let mut state = (0, 0, 0);
    for pair in pairs {
        portable_budget(&pair[1], 0, &mut state, true)?;
        semantic_limited(&pair[1], true, limits)?;
    }
    if state.0 > limits["value_nodes"].as_u64().unwrap_or(10000) as usize
        || state.1 > limits["value_bytes"].as_u64().unwrap_or(META as u64) as usize
        || state.2 > limits["payload_handles"].as_u64().unwrap_or(64) as usize
    {
        return Err("selected shared slots");
    }
    Ok(())
}

fn root(v: &Value) -> Result<()> {
    if v.get("type").is_some() {
        return typed(v, true, 0);
    }
    if v["protocol"].as_u64() != Some(GUEST_PROTOCOL)
        || !identity(&v["call_id"])
        || !matches!(
            v["method"].as_str(),
            Some("hello" | "invoke" | "renew" | "close")
        )
        || !v["delivery_seq"]
            .as_str()
            .is_some_and(|s| s.parse::<u64>().is_ok_and(|n| n.to_string() == s))
    {
        return Err("protocol");
    }
    let names: &[&str] = if v["kind"] == "request" {
        &[
            "protocol",
            "kind",
            "method",
            "call_id",
            "delivery_seq",
            "body",
        ]
    } else if v["kind"] == "reply" && matches!(v["status"].as_str(), Some("ok" | "error")) {
        &[
            "protocol",
            "kind",
            "method",
            "call_id",
            "delivery_seq",
            "status",
            "body",
        ]
    } else {
        return Err("envelope");
    };
    if !fields(v, names) || !v["body"].is_object() {
        return Err("envelope");
    }
    if v["status"] == "error" {
        let body = &v["body"];
        if !fields(body, &["fence", "dispatch", "error"])
            || !matches!(
                body["dispatch"].as_str(),
                Some("not_dispatched" | "possibly_dispatched")
            )
        {
            return Err("refusal");
        }
        error(&body["error"])?;
    }
    Ok(())
}

fn byte_range(v: &Value) -> Result<std::ops::Range<usize>> {
    let d = &v["value"];
    if v["type"] != "bytes" || !fields(v, &["type", "value"]) || !fields(d, &["offset", "length"]) {
        return Err("slice");
    }
    let start = d["offset"]
        .as_u64()
        .filter(|n| *n <= (CAP + 4) as u64)
        .ok_or("offset")? as usize;
    let len = d["length"]
        .as_u64()
        .filter(|n| *n <= META as u64)
        .ok_or("length")? as usize;
    let end = start
        .checked_add(len)
        .filter(|n| *n <= CAP + 4)
        .ok_or("tail")?;
    Ok(start..end)
}

/// Resolve one argument after the frame codec has checked bounds.
pub fn byte_slice<'a>(value: &Value, raw: &'a [u8]) -> Result<&'a [u8]> {
    raw.get(byte_range(value)?).ok_or("tail")
}

fn context(v: &Value, linked: bool, request: Option<&Value>) -> Result<()> {
    if !linked
        && v["method"] == "hello"
        && v["kind"] == "request"
        && v["body"]["session_grant"]["mode"] == "linked"
    {
        return Err("unqualified linked route");
    }
    if request.is_some_and(|req| {
        ["protocol", "method", "call_id", "delivery_seq"]
            .iter()
            .any(|k| req[*k] != v[*k])
    }) {
        return Err("correlation");
    }
    if let Some(req) = request {
        if req["method"] == "hello"
            && v["status"] == "ok"
            && ([
                "client_id",
                "release_id",
                "deployment_sha256",
                "codec_version",
                "access_profile",
                "session_principal",
            ]
            .iter()
            .any(|k| v["body"][*k] != req["body"][*k])
                || [
                    "worker_id",
                    "authority_id",
                    "authority_epoch",
                    "custody_ref",
                ]
                .iter()
                .any(|k| v["body"]["fence"][*k] != req["body"][*k]))
        {
            return Err("hello correlation");
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// PG3 Binary Encoder
// ---------------------------------------------------------------------------

struct Encoder<'a> {
    out: Vec<u8>,
    raw: &'a [u8],
    budget: Budget,
    used_ranges: Vec<(usize, usize)>,
}

impl<'a> Encoder<'a> {
    fn new(raw: &'a [u8]) -> Self {
        let mut out = Vec::with_capacity(256 + raw.len());
        out.extend_from_slice(&[0u8; 4]);
        out.extend_from_slice(MAGIC);
        Self {
            out,
            raw,
            budget: Budget::new(),
            used_ranges: Vec::new(),
        }
    }

    fn push_str_raw(&mut self, s: &str, max_len: usize) -> Result<()> {
        self.budget.charge_text(s.len(), max_len)?;
        self.out.extend_from_slice(&(s.len() as u32).to_be_bytes());
        self.out.extend_from_slice(s.as_bytes());
        self.check_cap()
    }

    fn check_cap(&self) -> Result<()> {
        if self.out.len() > self.budget.frame_limit + 4 {
            return Err("limit");
        }
        Ok(())
    }

    fn encode_generic(&mut self, v: &Value, depth: usize) -> Result<()> {
        if depth > self.budget.depth_limit {
            return Err("depth");
        }
        match v {
            Value::Null => {
                self.budget.charge_nodes(1)?;
                self.out.push(T_NULL);
            }
            Value::Bool(b) => {
                self.budget.charge_nodes(1)?;
                self.out.push(if *b { T_TRUE } else { T_FALSE });
            }
            Value::Number(n) => {
                self.budget.charge_nodes(1)?;
                if let Some(i) = n.as_i64() {
                    self.out.push(T_I64);
                    self.out.extend_from_slice(&i.to_be_bytes());
                } else if let Some(u) = n.as_u64() {
                    if u < U64_MIN {
                        self.out.push(T_I64);
                        self.out.extend_from_slice(&(u as i64).to_be_bytes());
                    } else {
                        self.out.push(T_U64);
                        self.out.extend_from_slice(&u.to_be_bytes());
                    }
                } else if let Some(f) = n.as_f64() {
                    if !f.is_finite() {
                        return Err("number");
                    }
                    self.out.push(T_F64);
                    self.out.extend_from_slice(&f.to_be_bytes());
                } else {
                    return Err("number");
                }
            }
            Value::String(s) => {
                self.budget.charge_nodes(1)?;
                self.out.push(T_STR);
                self.push_str_raw(s, META)?;
            }
            Value::Array(items) => {
                self.budget.charge_nodes(1)?;
                if self.budget.nodes.saturating_add(items.len()) > self.budget.node_limit {
                    return Err("node budget");
                }
                self.out.push(T_LIST);
                self.out
                    .extend_from_slice(&(items.len() as u32).to_be_bytes());
                for item in items {
                    self.encode_generic(item, depth + 1)?;
                }
            }
            Value::Object(m) => {
                if m.contains_key("type") {
                    if valid_slots(v) {
                        return self.encode_slots(v["value"].as_array().unwrap(), depth);
                    }
                    if typed(v, true, 0).is_ok() {
                        return self.encode_typed(v, depth, 0);
                    }
                    if v["type"] == "bytes" {
                        return Err("slice");
                    }
                }
                self.budget.charge_nodes(1)?;
                if self.budget.nodes.saturating_add(m.len().saturating_mul(2))
                    > self.budget.node_limit
                {
                    return Err("node budget");
                }
                self.out.push(T_OBJ);
                self.out.extend_from_slice(&(m.len() as u32).to_be_bytes());
                let mut keys: Vec<&String> = m.keys().collect();
                keys.sort_unstable();
                for k in keys {
                    self.budget.charge_nodes(1)?;
                    self.push_str_raw(k, META)?;
                    self.encode_generic(&m[k], depth + 1)?;
                }
            }
        }
        self.check_cap()
    }

    fn encode_slots(&mut self, pairs: &[Value], depth: usize) -> Result<()> {
        self.budget.charge_nodes(1)?;
        self.out.push(V_SLOTS);
        self.out
            .extend_from_slice(&(pairs.len() as u32).to_be_bytes());
        for pair in pairs {
            let name = pair[0].as_str().ok_or("slot name")?;
            self.budget.charge_nodes(1)?;
            self.push_str_raw(name, 64)?;
            self.encode_typed(&pair[1], depth + 1, 0)?;
        }
        self.check_cap()
    }

    fn encode_typed(&mut self, v: &Value, depth: usize, tdepth: usize) -> Result<()> {
        if depth > self.budget.depth_limit || tdepth > MAX_TYPED_DEPTH {
            return Err("depth");
        }
        let kind = v["type"].as_str().ok_or("value type")?;
        let child = &v["value"];
        match kind {
            "null" => {
                self.budget.charge_nodes(1)?;
                self.out.push(V_NULL);
            }
            "boolean" => {
                self.budget.charge_nodes(1)?;
                self.out.push(if child.as_bool().ok_or("boolean")? {
                    V_TRUE
                } else {
                    V_FALSE
                });
            }
            "integer" => {
                self.budget.charge_nodes(1)?;
                let digits = child.as_str().ok_or("integer")?;
                if let Ok(i) = digits.parse::<i64>() {
                    self.out.push(V_I64);
                    self.out.extend_from_slice(&i.to_be_bytes());
                } else if let Ok(u) = digits.parse::<u64>() {
                    self.out.push(V_U64);
                    self.out.extend_from_slice(&u.to_be_bytes());
                } else {
                    self.out.push(V_BIGINT);
                    self.push_str_raw(digits, 4096)?;
                }
            }
            "float" => {
                self.budget.charge_nodes(1)?;
                let f = child.as_f64().filter(|x| x.is_finite()).ok_or("float")?;
                self.out.push(V_F64);
                self.out.extend_from_slice(&f.to_be_bytes());
            }
            "string" => {
                self.budget.charge_nodes(1)?;
                let s = child.as_str().ok_or("string")?;
                self.out.push(V_STR);
                self.push_str_raw(s, META)?;
            }
            "bytes" => {
                self.budget.charge_nodes(1)?;
                let range = byte_range(v)?;
                let slice = self.raw.get(range.clone()).ok_or("tail")?;
                self.used_ranges.push((range.start, range.end));
                self.out.push(V_BYTES);
                self.out
                    .extend_from_slice(&(slice.len() as u32).to_be_bytes());
                self.out.extend_from_slice(slice);
            }
            "list" => {
                self.budget.charge_nodes(1)?;
                let items = child.as_array().ok_or("list")?;
                self.out.push(V_LIST);
                self.out
                    .extend_from_slice(&(items.len() as u32).to_be_bytes());
                for item in items {
                    self.encode_typed(item, depth + 1, tdepth + 1)?;
                }
            }
            "map" => {
                self.budget.charge_nodes(1)?;
                let pairs = child.as_array().ok_or("map")?;
                self.out.push(V_MAP);
                self.out
                    .extend_from_slice(&(pairs.len() as u32).to_be_bytes());
                for pair in pairs {
                    let k = pair[0].as_str().ok_or("map key")?;
                    self.budget.charge_nodes(1)?;
                    self.push_str_raw(k, META)?;
                    self.encode_typed(&pair[1], depth + 1, tdepth + 1)?;
                }
            }
            "handle" => {
                self.budget.charge_nodes(10)?;
                let auth_id = child["authority_id"].as_str().ok_or("handle")?;
                let auth_ep = hex_to_16(child["authority_epoch"].as_str().ok_or("handle")?)?;
                let dom_id = child["domain_id"].as_str().ok_or("handle")?;
                let dom_ep = hex_to_16(child["domain_epoch"].as_str().ok_or("handle")?)?;
                let scope_id = hex_to_16(child["scope_id"].as_str().ok_or("handle")?)?;
                let scope_gen = child["scope_generation"]
                    .as_u64()
                    .filter(|n| *n <= u32::MAX as u64)
                    .ok_or("handle")? as u32;
                let owner_id = child["owner_id"].as_str().ok_or("handle")?;
                let id = hex_to_16(child["id"].as_str().ok_or("handle")?)?;
                let hkind = child["kind"].as_str().ok_or("handle")?;

                self.out.push(V_HANDLE);
                self.push_str_raw(auth_id, 256)?;
                self.out.extend_from_slice(&auth_ep);
                self.push_str_raw(dom_id, 256)?;
                self.out.extend_from_slice(&dom_ep);
                self.out.extend_from_slice(&scope_id);
                self.out.extend_from_slice(&scope_gen.to_be_bytes());
                self.push_str_raw(owner_id, 256)?;
                self.out.extend_from_slice(&id);
                self.push_str_raw(hkind, 256)?;
            }
            "extension" => {
                self.budget.charge_nodes(3)?;
                let ns = v["namespace"].as_str().ok_or("extension")?;
                let name = v["name"].as_str().ok_or("extension")?;
                self.out.push(V_EXT);
                self.push_str_raw(ns, 256)?;
                self.push_str_raw(name, 256)?;
                self.encode_typed(child, depth + 1, tdepth + 1)?;
            }
            _ => return Err("typed value"),
        }
        self.check_cap()
    }

    fn finish(mut self) -> Result<Vec<u8>> {
        if self.used_ranges.is_empty() {
            if !self.raw.is_empty() {
                return Err("tail");
            }
        } else {
            self.used_ranges.sort_unstable();
            for pair in self.used_ranges.windows(2) {
                if pair[0].1 > pair[1].0 {
                    return Err("slice");
                }
            }
        }
        let size = self.out.len() - 4;
        if !(5..=CAP).contains(&size) {
            return Err("limit");
        }
        self.out[..4].copy_from_slice(&(size as u32).to_be_bytes());
        Ok(self.out)
    }
}

// ---------------------------------------------------------------------------
// PG3 Binary Decoder
// ---------------------------------------------------------------------------

// Move already decoded subtrees into their parent. json! would serialize
// every descendant again at each enclosing level.
fn typed_node(kind: &str, child: Value) -> Value {
    Value::Object(Map::from_iter([
        ("type".into(), Value::String(kind.into())),
        ("value".into(), child),
    ]))
}

struct Decoder<'a> {
    buf: &'a [u8],
    pos: usize,
    budget: Budget,
    has_bytes: bool,
}

impl<'a> Decoder<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self {
            buf,
            pos: 8,
            budget: Budget::new(),
            has_bytes: false,
        }
    }

    fn remaining(&self) -> usize {
        self.buf.len() - self.pos
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let end = self.pos.checked_add(n).ok_or("truncated")?;
        let slice = self.buf.get(self.pos..end).ok_or("truncated")?;
        self.pos = end;
        Ok(slice)
    }

    fn read_u8(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn read_u32(&mut self) -> Result<usize> {
        let b = self.take(4)?;
        Ok(u32::from_be_bytes(b.try_into().unwrap()) as usize)
    }

    fn read_str(&mut self, min_len: usize, max_len: usize) -> Result<String> {
        let len = self.read_u32()?;
        if len < min_len || len > max_len {
            return Err("string length");
        }
        self.budget.charge_text(len, max_len)?;
        let bytes = self.take(len)?;
        let s = std::str::from_utf8(bytes).map_err(|_| "utf8")?;
        Ok(s.to_owned())
    }

    fn read_f64(&mut self) -> Result<Value> {
        let b = self.take(8)?;
        let f = f64::from_be_bytes(b.try_into().unwrap());
        if !f.is_finite() {
            return Err("non-finite float");
        }
        Number::from_f64(f).map(Value::Number).ok_or("float")
    }

    fn decode_generic(&mut self, depth: usize) -> Result<Value> {
        if depth > self.budget.depth_limit {
            return Err("depth");
        }
        let tag = self.read_u8()?;
        match tag {
            T_NULL => {
                self.budget.charge_nodes(1)?;
                Ok(Value::Null)
            }
            T_FALSE => {
                self.budget.charge_nodes(1)?;
                Ok(Value::Bool(false))
            }
            T_TRUE => {
                self.budget.charge_nodes(1)?;
                Ok(Value::Bool(true))
            }
            T_I64 => {
                self.budget.charge_nodes(1)?;
                let b = self.take(8)?;
                Ok(i64::from_be_bytes(b.try_into().unwrap()).into())
            }
            T_U64 => {
                self.budget.charge_nodes(1)?;
                let b = self.take(8)?;
                let u = u64::from_be_bytes(b.try_into().unwrap());
                if u < U64_MIN {
                    return Err("non-canonical u64");
                }
                Ok(u.into())
            }
            T_F64 => {
                self.budget.charge_nodes(1)?;
                self.read_f64()
            }
            T_STR => {
                self.budget.charge_nodes(1)?;
                Ok(Value::String(self.read_str(0, META)?))
            }
            T_LIST => {
                self.budget.charge_nodes(1)?;
                let count = self.read_u32()?;
                if count > self.remaining()
                    || self.budget.nodes.saturating_add(count) > self.budget.node_limit
                {
                    return Err("list budget");
                }
                let mut items = Vec::with_capacity(count);
                for _ in 0..count {
                    items.push(self.decode_generic(depth + 1)?);
                }
                Ok(Value::Array(items))
            }
            T_OBJ => {
                self.budget.charge_nodes(1)?;
                let count = self.read_u32()?;
                if count.saturating_mul(5) > self.remaining()
                    || self.budget.nodes.saturating_add(count.saturating_mul(2))
                        > self.budget.node_limit
                {
                    return Err("object budget");
                }
                let mut map = Map::with_capacity(count);
                let mut prev: Option<String> = None;
                for _ in 0..count {
                    self.budget.charge_nodes(1)?;
                    let key = self.read_str(0, META)?;
                    if prev.as_ref().is_some_and(|p| key <= *p) {
                        return Err("object key order");
                    }
                    let val = self.decode_generic(depth + 1)?;
                    prev = Some(key.clone());
                    map.insert(key, val);
                }
                let obj = Value::Object(map);
                if obj.get("type").is_some()
                    && (obj["type"] == "bytes" || typed(&obj, true, 0).is_ok() || valid_slots(&obj))
                {
                    return Err("non-canonical object");
                }
                Ok(obj)
            }
            V_SLOTS => {
                self.budget.charge_nodes(1)?;
                let count = self.read_u32()?;
                if count > 64
                    || count.saturating_mul(6) > self.remaining()
                    || self.budget.nodes.saturating_add(count.saturating_mul(2))
                        > self.budget.node_limit
                {
                    return Err("slots budget");
                }
                let mut pairs = Vec::with_capacity(count);
                let mut prev: Option<String> = None;
                for _ in 0..count {
                    self.budget.charge_nodes(1)?;
                    let name = self.read_str(1, 64)?;
                    if !valid_slot_ident(&name) || prev.as_ref().is_some_and(|p| name <= *p) {
                        return Err("slot name");
                    }
                    let vtag = self.read_u8()?;
                    let val = self.decode_typed_tag(vtag, depth + 1, 0)?;
                    prev = Some(name.clone());
                    pairs.push(Value::Array(vec![Value::String(name), val]));
                }
                Ok(typed_node("slots", Value::Array(pairs)))
            }
            V_NULL..=V_EXT => self.decode_typed_tag(tag, depth, 0),
            _ => Err("unknown tag"),
        }
    }

    fn decode_typed_tag(&mut self, tag: u8, depth: usize, tdepth: usize) -> Result<Value> {
        if depth > self.budget.depth_limit || tdepth > MAX_TYPED_DEPTH {
            return Err("depth");
        }
        match tag {
            V_NULL => {
                self.budget.charge_nodes(1)?;
                Ok(json!({"type": "null"}))
            }
            V_FALSE => {
                self.budget.charge_nodes(1)?;
                Ok(json!({"type": "boolean", "value": false}))
            }
            V_TRUE => {
                self.budget.charge_nodes(1)?;
                Ok(json!({"type": "boolean", "value": true}))
            }
            V_I64 => {
                self.budget.charge_nodes(1)?;
                let b = self.take(8)?;
                let i = i64::from_be_bytes(b.try_into().unwrap());
                Ok(json!({"type": "integer", "value": i.to_string()}))
            }
            V_U64 => {
                self.budget.charge_nodes(1)?;
                let b = self.take(8)?;
                let u = u64::from_be_bytes(b.try_into().unwrap());
                if u < U64_MIN {
                    return Err("non-canonical u64");
                }
                Ok(json!({"type": "integer", "value": u.to_string()}))
            }
            V_BIGINT => {
                self.budget.charge_nodes(1)?;
                let digits = self.read_str(1, 4096)?;
                if !decimal_str(&digits)
                    || digits.parse::<i64>().is_ok()
                    || digits.parse::<u64>().is_ok()
                {
                    return Err("non-canonical bigint");
                }
                Ok(json!({"type": "integer", "value": digits}))
            }
            V_F64 => {
                self.budget.charge_nodes(1)?;
                let f = self.read_f64()?;
                Ok(json!({"type": "float", "value": f}))
            }
            V_STR => {
                self.budget.charge_nodes(1)?;
                let s = self.read_str(0, META)?;
                Ok(json!({"type": "string", "value": s}))
            }
            V_BYTES => {
                self.budget.charge_nodes(1)?;
                let len = self.read_u32()?;
                if len > META {
                    return Err("bytes length");
                }
                let start = self.pos;
                let _ = self.take(len)?;
                self.has_bytes = true;
                Ok(json!({"type": "bytes", "value": {"offset": start, "length": len}}))
            }
            V_LIST => {
                self.budget.charge_nodes(1)?;
                let count = self.read_u32()?;
                if count > 10_000
                    || count > self.remaining()
                    || self.budget.nodes.saturating_add(count) > self.budget.node_limit
                {
                    return Err("list budget");
                }
                let mut items = Vec::with_capacity(count);
                for _ in 0..count {
                    let t = self.read_u8()?;
                    items.push(self.decode_typed_tag(t, depth + 1, tdepth + 1)?);
                }
                Ok(typed_node("list", Value::Array(items)))
            }
            V_MAP => {
                self.budget.charge_nodes(1)?;
                let count = self.read_u32()?;
                if count > 10_000
                    || count.saturating_mul(5) > self.remaining()
                    || self.budget.nodes.saturating_add(count.saturating_mul(2))
                        > self.budget.node_limit
                {
                    return Err("map budget");
                }
                let mut pairs = Vec::with_capacity(count);
                let mut seen = std::collections::HashSet::with_capacity(count);
                for _ in 0..count {
                    self.budget.charge_nodes(1)?;
                    let k = self.read_str(0, META)?;
                    if !seen.insert(k.clone()) {
                        return Err("duplicate map key");
                    }
                    let t = self.read_u8()?;
                    let v = self.decode_typed_tag(t, depth + 1, tdepth + 1)?;
                    pairs.push(Value::Array(vec![Value::String(k), v]));
                }
                Ok(typed_node("map", Value::Array(pairs)))
            }
            V_HANDLE => {
                self.budget.charge_nodes(10)?;
                let auth_id = self.read_str(1, 256)?;
                let auth_ep = bytes16_to_hex(self.take(16)?)?;
                let dom_id = self.read_str(1, 256)?;
                let dom_ep = bytes16_to_hex(self.take(16)?)?;
                let scope_id = bytes16_to_hex(self.take(16)?)?;
                let scope_gen = u32::from_be_bytes(self.take(4)?.try_into().unwrap());
                let owner_id = self.read_str(1, 256)?;
                let id = bytes16_to_hex(self.take(16)?)?;
                let hkind = self.read_str(1, 256)?;
                Ok(json!({
                    "type": "handle",
                    "value": {
                        "authority_id": auth_id,
                        "authority_epoch": auth_ep,
                        "domain_id": dom_id,
                        "domain_epoch": dom_ep,
                        "scope_id": scope_id,
                        "scope_generation": scope_gen,
                        "owner_id": owner_id,
                        "id": id,
                        "kind": hkind,
                    }
                }))
            }
            V_EXT => {
                self.budget.charge_nodes(3)?;
                let ns = self.read_str(1, 256)?;
                let name = self.read_str(1, 256)?;
                let t = self.read_u8()?;
                let child = self.decode_typed_tag(t, depth + 1, tdepth + 1)?;
                let mut node = typed_node("extension", child);
                node["namespace"] = Value::String(ns);
                node["name"] = Value::String(name);
                Ok(node)
            }
            _ => Err("invalid typed tag"),
        }
    }
}

pub fn encode(v: &Value, raw: &[u8]) -> Result<Vec<u8>> {
    encode_limited(v, raw, None)
}
pub fn encode_limited(v: &Value, raw: &[u8], limits: Option<&Value>) -> Result<Vec<u8>> {
    let budget = Budget::selected(limits);
    if raw.len() > budget.frame_limit + 4 {
        return Err("raw buffer limit");
    }
    root(v)?;
    context(v, true, None)?;
    let mut enc = Encoder::new(raw);
    enc.budget = budget;
    enc.encode_generic(v, 0)?;
    enc.finish()
}

pub fn decode<'a>(b: &'a [u8], linked: bool, request: Option<&Value>) -> Result<(Value, &'a [u8])> {
    decode_limited(b, linked, request, None)
}
pub fn decode_limited<'a>(
    b: &'a [u8],
    linked: bool,
    request: Option<&Value>,
    limits: Option<&Value>,
) -> Result<(Value, &'a [u8])> {
    let budget = Budget::selected(limits);
    if !(9..=budget.frame_limit + 4).contains(&b.len()) {
        return Err("size");
    }
    let size = u32::from_be_bytes(b[..4].try_into().unwrap()) as usize;
    if !(5..=budget.frame_limit).contains(&size) || size + 4 != b.len() {
        return Err("length");
    }
    if &b[4..8] != MAGIC {
        return Err("magic");
    }
    let mut dec = Decoder::new(b);
    dec.budget = budget;
    let v = dec.decode_generic(0)?;
    if dec.pos != b.len() {
        return Err("trailing");
    }
    root(&v)?;
    context(&v, linked, request)?;
    let raw = if dec.has_bytes { b } else { &[] };
    Ok((v, raw))
}

#[test]
fn vectors() {
    let corpus: Value =
        serde_json::from_str(include_str!("../../../../contracts/frame-vectors.json")).unwrap();
    let cases = corpus["vectors"].as_array().unwrap();
    for v in cases {
        let s = v["frame_hex"].as_str().unwrap();
        let b: Vec<u8> = (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect();
        let req = cases
            .iter()
            .find(|x| x["name"] == v["context"]["matching_request"])
            .map(|x| &x["metadata"]);
        let result = decode(&b, v["context"]["qualified_linked_custody"] != false, req);
        assert_eq!(result.is_ok(), v["expected"] == "accept", "{}", v["name"]);
        if let Ok((m, raw)) = result {
            let reencoded = encode(&m, raw).unwrap();
            assert_eq!(reencoded, b, "canonical roundtrip {}", v["name"]);
            let (m2, raw2) = decode(&reencoded, true, req).unwrap();
            assert_eq!(
                (m2, raw2),
                (m, reencoded.as_slice().get(..raw.len()).unwrap())
            );
        }
    }
}

/// Handler-local failures preserve foreign completion independently of framing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HandlerError {
    Foreign(String),
    InvalidResult(String),
    Protocol(&'static str),
    Refused(Value),
}
impl From<&'static str> for HandlerError {
    fn from(reason: &'static str) -> Self {
        Self::Protocol(reason)
    }
}
pub type HandlerResult<T> = std::result::Result<T, HandlerError>;

pub trait Handler {
    fn invoke(
        &mut self,
        request: &Value,
        raw: &[u8],
        budget_ms: u64,
    ) -> HandlerResult<(Value, Vec<u8>)>;
    fn commit(&mut self);
    fn abort(&mut self) -> CleanupResult;
    fn close(&mut self) -> CleanupResult;
}

#[cfg(test)]
mod tests;
