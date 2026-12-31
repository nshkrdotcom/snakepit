#![forbid(unsafe_code)]
pub mod session;
use serde::de::{DeserializeSeed, Deserializer, Error, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::fmt;
pub const CAP: usize = 8388608;
pub const META: usize = 1048576;
const JSON_LIMIT: usize = 7 * META;
const MAX_JSON_NODES: usize = 131_072;
const MAX_JSON_TEXT_BYTES: usize = 2 * META;
const MAX_JSON_DEPTH: usize = 112;
pub type Result<T> = std::result::Result<T, &'static str>;

struct DecodeBudget {
    nodes: usize,
    text_bytes: usize,
}

impl DecodeBudget {
    fn new() -> Self {
        Self {
            nodes: 0,
            text_bytes: 0,
        }
    }

    fn charge_node<E: Error>(&mut self) -> std::result::Result<(), E> {
        self.nodes += 1;
        if self.nodes > MAX_JSON_NODES {
            return Err(E::custom("node budget"));
        }
        Ok(())
    }

    fn charge_text<E: Error>(&mut self, len: usize) -> std::result::Result<(), E> {
        if len > META {
            return Err(E::custom("string length"));
        }
        self.text_bytes = self
            .text_bytes
            .checked_add(len)
            .ok_or_else(|| E::custom("text budget"))?;
        if self.text_bytes > MAX_JSON_TEXT_BYTES {
            return Err(E::custom("text budget"));
        }
        Ok(())
    }
}

struct BoundedKeySeed<'a>(&'a mut DecodeBudget);

impl<'de> DeserializeSeed<'de> for BoundedKeySeed<'_> {
    type Value = String;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> std::result::Result<String, D::Error> {
        d.deserialize_str(self)
    }
}

impl<'de> Visitor<'de> for BoundedKeySeed<'_> {
    type Value = String;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("object key")
    }
    fn visit_str<E: Error>(self, x: &str) -> std::result::Result<String, E> {
        self.0.charge_node()?;
        self.0.charge_text(x.len())?;
        Ok(x.to_owned())
    }
    fn visit_string<E: Error>(self, x: String) -> std::result::Result<String, E> {
        self.0.charge_node()?;
        self.0.charge_text(x.len())?;
        Ok(x)
    }
}

struct BoundedSeed<'a> {
    depth: usize,
    budget: &'a mut DecodeBudget,
}

impl<'de> DeserializeSeed<'de> for BoundedSeed<'_> {
    type Value = Value;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> std::result::Result<Value, D::Error> {
        if self.depth > MAX_JSON_DEPTH {
            return Err(D::Error::custom("depth"));
        }
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for BoundedSeed<'_> {
    type Value = Value;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("guest frame metadata")
    }
    fn visit_unit<E: Error>(self) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        Ok(Value::Null)
    }
    fn visit_bool<E: Error>(self, x: bool) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        Ok(x.into())
    }
    fn visit_i64<E: Error>(self, x: i64) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        Ok(x.into())
    }
    fn visit_u64<E: Error>(self, x: u64) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        Ok(x.into())
    }
    fn visit_f64<E: Error>(self, x: f64) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        if !x.is_finite() {
            return Err(E::custom("non-finite float"));
        }
        Ok(x.into())
    }
    fn visit_str<E: Error>(self, x: &str) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        self.budget.charge_text(x.len())?;
        Ok(x.into())
    }
    fn visit_string<E: Error>(self, x: String) -> std::result::Result<Value, E> {
        self.budget.charge_node()?;
        self.budget.charge_text(x.len())?;
        Ok(x.into())
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> std::result::Result<Value, A::Error> {
        self.budget.charge_node()?;
        let mut v = Vec::new();
        while let Some(x) = a.next_element_seed(BoundedSeed {
            depth: self.depth + 1,
            budget: self.budget,
        })? {
            v.push(x);
        }
        Ok(Value::Array(v))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> std::result::Result<Value, A::Error> {
        self.budget.charge_node()?;
        let mut v = Map::new();
        while let Some(k) = a.next_key_seed(BoundedKeySeed(self.budget))? {
            if v.contains_key(&k) {
                return Err(A::Error::custom("duplicate"));
            }
            let x = a.next_value_seed(BoundedSeed {
                depth: self.depth + 1,
                budget: self.budget,
            })?;
            v.insert(k, x);
        }
        Ok(Value::Object(v))
    }
}

fn decode_bounded_json(bytes: &[u8]) -> Result<Value> {
    let mut de = serde_json::Deserializer::from_slice(bytes);
    let mut budget = DecodeBudget::new();
    let v = BoundedSeed {
        depth: 0,
        budget: &mut budget,
    }
    .deserialize(&mut de)
    .map_err(|_| "metadata")?;
    de.end().map_err(|_| "metadata")?;
    Ok(v)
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
fn decimal(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        if s.is_empty() || s.len() > 4096 {
            return false;
        }
        if s == "0" {
            return true;
        }
        let digits = s.strip_prefix('-').unwrap_or(s);
        !digits.is_empty() && !digits.starts_with('0') && digits.bytes().all(|b| b.is_ascii_digit())
    })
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
        if name <= last
            || name.len() > 64
            || !name
                .bytes()
                .enumerate()
                .all(|(i, c)| c.is_ascii_alphabetic() || c == b'_' || (i > 0 && c.is_ascii_digit()))
        {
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
    if depth > 32 {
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
                && child["offset"].as_u64().is_some_and(|n| n <= CAP as u64)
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
            let mut keys = std::collections::HashSet::new();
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
    if depth > 32 || state.0 > 10_000 || state.1 > META {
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
            } else if copied {
                return Err("integer range");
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
fn error(v: &Value) -> Result<()> {
    if !fields(v, &["code", "message", "details"])
        || !text(&v["code"], 1, 256)
        || !text(&v["message"], 0, 4096)
        || v["details"]["type"] != "map"
    {
        return Err("error");
    }
    typed(&v["details"], false, 0)?;
    portable_budget(&v["details"], 0, &mut (0, 0, 0), false)
}
fn root(v: &Value) -> Result<()> {
    if v.get("type").is_some() {
        return typed(v, true, 0);
    }
    if v["protocol"].as_u64() != Some(2)
        || !identity(&v["call_id"])
        || !matches!(
            v["method"].as_str(),
            Some("hello" | "invoke" | "renew" | "close" | "cancel" | "settlement")
        )
    {
        return Err("protocol");
    }
    let valid = match (v["kind"].as_str(), v.get("status")) {
        (Some("request"), None) => {
            fields(v, &["protocol", "kind", "method", "call_id", "body"]) && v["body"].is_object()
        }
        (Some("reply"), Some(status)) if status == "ok" => {
            fields(
                v,
                &["protocol", "kind", "method", "call_id", "status", "body"],
            ) && v["body"].is_object()
        }
        (Some("reply"), Some(status)) if status == "rejected" || status == "unknown" => {
            if !fields(
                v,
                &["protocol", "kind", "method", "call_id", "status", "error"],
            ) {
                return Err("fields");
            }
            error(&v["error"])?;
            true
        }
        _ => false,
    };
    if valid {
        Ok(())
    } else {
        Err("envelope")
    }
}
fn check(v: &Value, pos: &mut usize, depth: usize, budget: &mut usize) -> Result<()> {
    if depth > 112 || *budget == 0 {
        return Err("depth or metadata budget");
    }
    *budget -= 1;
    match v {
        Value::Object(m) => {
            for key in m.keys() {
                *budget = budget.checked_sub(key.len()).ok_or("metadata budget")?;
            }
            if v["type"] == "bytes" {
                let range = byte_range(v)?;
                if range.start != *pos {
                    return Err("slice");
                }
                *pos = range.end;
            } else {
                // serde_json/preserve_order can be unified by another consumer.
                let mut keys: Vec<_> = m.keys().collect();
                keys.sort_unstable();
                for key in keys {
                    check(&m[key], pos, depth + 1, budget)?;
                }
            }
        }
        Value::Array(a) => {
            if a.len() > *budget {
                return Err("metadata budget");
            }
            for x in a {
                check(x, pos, depth + 1, budget)?;
            }
        }
        Value::String(s) => {
            *budget = budget.checked_sub(s.len()).ok_or("metadata budget")?;
        }
        Value::Number(n) if n.is_f64() && !n.as_f64().is_some_and(f64::is_finite) => {
            return Err("number")
        }
        _ => {}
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
        .filter(|n| *n <= CAP as u64)
        .ok_or("offset")? as usize;
    let len = d["length"]
        .as_u64()
        .filter(|n| *n <= META as u64)
        .ok_or("length")? as usize;
    let end = start.checked_add(len).filter(|n| *n <= CAP).ok_or("tail")?;
    Ok(start..end)
}

/// Resolve one argument after the frame codec has checked global order and coverage.
pub fn byte_slice<'a>(value: &Value, raw: &'a [u8]) -> Result<&'a [u8]> {
    raw.get(byte_range(value)?).ok_or("tail")
}

fn slices(v: &Value, raw: &[u8]) -> Result<()> {
    let mut pos = 0;
    let mut budget = 2 * META;
    check(v, &mut pos, 0, &mut budget)?;
    if pos != raw.len() {
        return Err("tail");
    }
    Ok(())
}
// serde_json may represent an out-of-range integer token as f64. Preserve the
// lexical integer domain before decoding; serde remains the JSON grammar owner.
// Its special floating representation for the integer token -0 must not change
// integer-only field acceptance relative to the Elixir and Python codecs.
fn numbers(meta: &[u8]) -> Result<std::borrow::Cow<'_, [u8]>> {
    let mut normalized = std::borrow::Cow::Borrowed(meta);
    let mut i = 0;
    while i < meta.len() {
        if meta[i] == b'"' {
            i += 1;
            while i < meta.len() && meta[i] != b'"' {
                if meta[i] == b'\\' {
                    i += 1;
                }
                i += 1;
            }
            i += 1;
        } else if meta[i] == b'-' || meta[i].is_ascii_digit() {
            let start = i;
            while i < meta.len()
                && (meta[i].is_ascii_digit() || matches!(meta[i], b'-' | b'+' | b'.' | b'e' | b'E'))
            {
                i += 1;
            }
            let token = std::str::from_utf8(&meta[start..i]).map_err(|_| "number")?;
            if !token.bytes().any(|b| matches!(b, b'.' | b'e' | b'E')) {
                let valid = if token.starts_with('-') {
                    token.parse::<i64>().is_ok()
                } else {
                    token.parse::<u64>().is_ok()
                };
                if !valid {
                    return Err("integer range");
                }
                if token == "-0" {
                    normalized.to_mut()[start] = b' ';
                }
            }
        } else {
            i += 1;
        }
    }
    Ok(normalized)
}
fn context(v: &Value, linked: bool, request: Option<&Value>) -> Result<()> {
    if v["method"] != "hello" || v.get("body").is_none() {
        return Ok(());
    }
    let body = &v["body"];
    let ttl = body
        .get(if v["kind"] == "request" {
            "session_ttl_ms"
        } else {
            "lease_ms"
        })
        .ok_or("ttl")?;
    match body["session_lifetime"].as_str() {
        Some("linked") if linked && ttl.is_null() => {}
        Some("lease") if matches!(ttl.as_u64(), Some(300..=300000)) => {}
        _ => return Err("lifetime"),
    }
    if let Some(req) = request {
        if req["call_id"] != v["call_id"]
            || [
                "worker_id",
                "authority_epoch",
                "domain_epoch",
                "deployment_sha256",
                "release_id",
                "session_lifetime",
            ]
            .iter()
            .any(|k| {
                body.get(*k).is_none()
                    || req["body"].get(*k).is_none()
                    || body[*k] != req["body"][*k]
            })
        {
            return Err("correlation");
        }
    }
    Ok(())
}
pub fn encode(v: &Value, raw: &[u8]) -> Result<Vec<u8>> {
    root(v)?;
    context(v, true, None)?;
    slices(v, raw)?;
    let meta = serde_json::to_vec(v).map_err(|_| "metadata")?;
    let size = 4 + meta.len() + raw.len();
    if !(5..=CAP).contains(&size) || meta.is_empty() || meta.len() > JSON_LIMIT {
        return Err("limit");
    }
    let mut b = Vec::with_capacity(size + 4);
    b.extend((size as u32).to_be_bytes());
    b.extend((meta.len() as u32).to_be_bytes());
    b.extend(meta);
    b.extend(raw);
    Ok(b)
}
pub fn decode<'a>(b: &'a [u8], linked: bool, request: Option<&Value>) -> Result<(Value, &'a [u8])> {
    if !(9..=CAP + 4).contains(&b.len()) {
        return Err("size");
    }
    let size = u32::from_be_bytes(b[..4].try_into().unwrap()) as usize;
    let n = u32::from_be_bytes(b[4..8].try_into().unwrap()) as usize;
    if !(5..=CAP).contains(&size)
        || size + 4 != b.len()
        || n == 0
        || n > JSON_LIMIT
        || 8 + n > b.len()
    {
        return Err("length");
    }
    let metadata = numbers(&b[8..8 + n])?;
    let v = decode_bounded_json(metadata.as_ref())?;
    let raw = &b[n + 8..];
    slices(&v, raw)?;
    root(&v)?;
    context(&v, linked, request)?;
    Ok((v, raw))
}
/// Renewal of an already negotiated lease. Linked sessions have no lease.
pub struct Lease {
    pub session: [u8; 16],
    pub ttl_ms: u32,
    pub until_ms: u64,
    pub last: Option<(u64, [u8; 16])>,
}
impl Lease {
    pub fn renew(
        &mut self,
        session: [u8; 16],
        sequence: u64,
        call: [u8; 16],
        now_ms: u64,
    ) -> Result<u32> {
        if self.session != session
            || session == [0; 16]
            || now_ms >= self.until_ms
            || !(300..=300000).contains(&self.ttl_ms)
        {
            return Err("expired or stale");
        }
        if self.last == Some((sequence, call)) {
            return Ok(self.ttl_ms);
        }
        if self.last.map_or(0, |p| p.0).checked_add(1) != Some(sequence) || call == [0; 16] {
            return Err("renewal sequence");
        }
        self.until_ms = now_ms.checked_add(self.ttl_ms.into()).ok_or("deadline")?;
        self.last = Some((sequence, call));
        Ok(self.ttl_ms)
    }
}

#[test]
fn vectors() {
    let mut lease = Lease {
        session: [1; 16],
        ttl_ms: 500,
        until_ms: 500,
        last: Some((4, [2; 16])),
    };
    assert_eq!(lease.renew([1; 16], 5, [3; 16], 499), Ok(500));
    assert_eq!(lease.renew([1; 16], 5, [3; 16], 998), Ok(500));
    assert!(lease.renew([1; 16], 5, [4; 16], 998).is_err());
    assert!(lease.renew([1; 16], 6, [4; 16], 999).is_err());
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
            assert_eq!(
                decode(&encode(&m, raw).unwrap(), true, req).unwrap(),
                (m, raw)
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
    fn abort(&mut self);
    fn close(&mut self);
}

#[cfg(test)]
mod tests;
