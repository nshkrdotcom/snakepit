#![forbid(unsafe_code)]
pub mod session;
use serde::de::{Deserialize, Deserializer, Error, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::fmt;
pub const CAP: usize = 8388608;
pub const META: usize = 1048576;
pub type Result<T> = std::result::Result<T, &'static str>;
struct Unique(Value);
struct Strict;
impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        d.deserialize_any(Strict)
    }
}
impl<'de> Visitor<'de> for Strict {
    type Value = Unique;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("PG2 metadata")
    }
    fn visit_unit<E: Error>(self) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::Null))
    }
    fn visit_bool<E: Error>(self, x: bool) -> std::result::Result<Unique, E> {
        Ok(Unique(x.into()))
    }
    fn visit_i64<E: Error>(self, x: i64) -> std::result::Result<Unique, E> {
        Ok(Unique(x.into()))
    }
    fn visit_u64<E: Error>(self, x: u64) -> std::result::Result<Unique, E> {
        Ok(Unique(x.into()))
    }
    fn visit_f64<E: Error>(self, x: f64) -> std::result::Result<Unique, E> {
        Ok(Unique(x.into()))
    }
    fn visit_str<E: Error>(self, x: &str) -> std::result::Result<Unique, E> {
        Ok(Unique(x.into()))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> std::result::Result<Unique, A::Error> {
        let mut v = vec![];
        while let Some(Unique(x)) = a.next_element()? {
            v.push(x)
        }
        Ok(Unique(Value::Array(v)))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> std::result::Result<Unique, A::Error> {
        let mut v = Map::new();
        while let Some((k, Unique(x))) = a.next_entry()? {
            if v.insert(k, x).is_some() {
                return Err(A::Error::custom("duplicate"));
            }
        }
        Ok(Unique(Value::Object(v)))
    }
}
fn check(v: &Value, pos: &mut usize, depth: usize) -> Result<()> {
    if depth > 64 {
        return Err("depth");
    }
    match v {
        Value::Object(m) if v["type"] == "bytes" => {
            let d = &v["value"];
            let n = d["length"].as_u64().ok_or("length")?;
            if m.len() != 2
                || d.as_object().ok_or("descriptor")?.len() != 2
                || d["offset"].as_u64() != Some(*pos as u64)
                || n > META as u64
            {
                return Err("slice");
            }
            *pos += n as usize;
        }
        Value::Object(m) => {
            for x in m.values() {
                check(x, pos, depth + 1)?
            }
        }
        Value::Array(a) => {
            for x in a {
                check(x, pos, depth + 1)?
            }
        }
        _ => {}
    }
    Ok(())
}
/// The unary bytes contract consumes exactly one full tail.
pub fn unary_bytes<'a>(v: &Value, raw: &'a [u8]) -> Result<&'a [u8]> {
    if v["type"] != "bytes" {
        return Err("bytes");
    }
    slices(v, raw)?;
    Ok(raw)
}

fn slices(v: &Value, raw: &[u8]) -> Result<()> {
    let mut pos = 0;
    check(v, &mut pos, 0)?;
    if pos != raw.len() {
        return Err("tail");
    }
    Ok(())
}
pub fn encode(v: &Value, raw: &[u8]) -> Result<Vec<u8>> {
    slices(v, raw)?;
    let meta = serde_json::to_vec(v).map_err(|_| "metadata")?;
    let size = 4 + meta.len() + raw.len();
    if size > CAP || meta.len() > META {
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
    if !(8..=CAP + 4).contains(&b.len()) {
        return Err("size");
    }
    let size = u32::from_be_bytes(b[..4].try_into().unwrap()) as usize;
    let n = u32::from_be_bytes(b[4..8].try_into().unwrap()) as usize;
    if size + 4 != b.len() || n > META || 8 + n > b.len() {
        return Err("length");
    }
    let Unique(v) = serde_json::from_slice(&b[8..8 + n]).map_err(|_| "metadata")?;
    let raw = &b[n + 8..];
    slices(&v, raw)?;
    if !v.is_object() || (v.get("method").is_some() && v["protocol"] != 2) {
        return Err("protocol");
    }
    if v["method"] == "hello" {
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
                .any(|k| body[*k] != req["body"][*k])
            {
                return Err("correlation");
            }
        }
    }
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

pub trait Handler {
    fn invoke(&mut self, request: &Value, raw: &[u8], budget_ms: u64) -> Result<(Value, Vec<u8>)>;
    fn commit(&mut self);
    fn abort(&mut self);
    fn close(&mut self);
}
