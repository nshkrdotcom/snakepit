#![deny(unsafe_code)]
#[allow(unsafe_code)]
mod streams;
use serde_json::Value;
use snakepit_wire::{decode, Result, CAP};
use std::io::Read;
fn fields(v: &Value, names: &str) -> bool {
    v.as_object().is_some_and(|m| {
        m.len() == names.split_whitespace().count()
            && names.split_whitespace().all(|k| m.contains_key(k))
    })
}
fn valid_id(v: &Value, n: usize) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == n
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            && s.bytes().any(|b| b != b'0')
    })
}
fn labels(map: &Value) -> bool {
    let Some(rows) = map["value"].as_array() else {
        return false;
    };
    let mut seen = std::collections::HashSet::new();
    let mut size = 0;
    fields(map, "type value")
        && map["type"] == "map"
        && rows.len() <= 64
        && rows.iter().all(|row| {
            let Some([key, label]) = row.as_array().map(Vec::as_slice) else {
                return false;
            };
            let Some(key) = key.as_str() else {
                return false;
            };
            size += key.len();
            if !seen.insert(key) || !fields(label, "type value") {
                return false;
            }
            let v = &label["value"];
            let valid = match label["type"].as_str() {
                Some("boolean") => {
                    size += 1;
                    v.is_boolean()
                }
                Some("string") => v.as_str().is_some_and(|s| {
                    size += s.len();
                    true
                }),
                Some("integer") => v.as_str().is_some_and(|s| {
                    size += s.len();
                    s.parse::<i64>().is_ok_and(|i| i.to_string() == s)
                }),
                _ => false,
            };
            valid && size <= 4096
        })
}
fn valid_request(r: &Value) -> bool {
    let t = &r["trace"];
    fields(
        r,
        "request_id attempt_id budget_ms scope requirements trace operation",
    ) && r["requirements"].is_null()
        && valid_id(&r["attempt_id"], 32)
        && valid_id(&r["request_id"], 32)
        && fields(
            t,
            "trace_id span_id parent_span_id trace_flags tracestate metadata",
        )
        && valid_id(&t["trace_id"], 32)
        && valid_id(&t["span_id"], 16)
        && (t["parent_span_id"].is_null() || valid_id(&t["parent_span_id"], 16))
        && t["trace_flags"] == "00"
        && t["tracestate"].is_null()
        && labels(&t["metadata"])
        && fields(&r["operation"], "name namespace ref payload")
}
pub fn read_frame(input: &mut impl Read) -> Result<(Value, Vec<u8>)> {
    let mut prefix = [0u8; 4];
    input.read_exact(&mut prefix).map_err(|_| "EOF")?;
    let n = u32::from_be_bytes(prefix) as usize;
    if !(5..=CAP).contains(&n) {
        return Err("frame limit");
    }
    let mut buf = vec![0; n + 4];
    buf[..4].copy_from_slice(&prefix);
    input.read_exact(&mut buf[4..]).map_err(|_| "truncated")?;
    let (v, raw) = decode(&buf, true, None)?;
    if !fields(&v, "kind protocol method call_id body") || !valid_id(&v["call_id"], 32) {
        return Err("envelope");
    }
    Ok((v, raw.to_vec()))
}

use serde_json::json;
use snakepit_wire::{encode, Handler, Lease};
use std::io::Write;
fn id() -> Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|_| "random")?;
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}
fn reply(packet: &Value, body: Value, raw: &[u8]) -> Result<Vec<u8>> {
    encode(
        &json!({"protocol":2,"kind":"reply","method":packet["method"],"status":"ok","call_id":packet["call_id"],"body":body}),
        raw,
    )
}
pub fn serve(digest: &str, deployment: &str, mut handler: impl Handler) -> Result<()> {
    let (mut input, mut sink, prefix) = streams::open().map_err(|_| "guest channel")?;
    let (p, _) = read_frame(&mut prefix.as_slice().chain(&mut input))?;
    let h = &p["body"];
    if !fields(h,"client_id worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime session_ttl_ms max_frame_bytes required_capabilities")
        || !["authority_epoch","domain_epoch","client_id"].iter().all(|k|valid_id(&h[*k],32))
        || !h["worker_id"].as_str().is_some_and(|s| (1..=128).contains(&s.len()))
        || p["method"] != "hello"
        || p["kind"] != "request"
        || !matches!(h["session_lifetime"].as_str(), Some("linked" | "lease"))
        || h["max_frame_bytes"] != CAP
        || h["release_id"] != digest
        || h["deployment_sha256"] != deployment
        || h["required_capabilities"] != json!(["copied", "scoped_buffer", "serial"])
    {
        return Err("hello");
    }
    let session = json!({"worker_id":h["worker_id"],"authority_epoch":h["authority_epoch"],"domain_epoch":h["domain_epoch"],
 "session_id":id()?,"incarnation_id":id()?});
    let mut body = session.clone();
    for k in [
        "release_id",
        "deployment_sha256",
        "max_frame_bytes",
        "session_lifetime",
    ] {
        body[k] = h[k].clone()
    }
    let clock = std::time::Instant::now();
    let now = || clock.elapsed().as_millis() as u64;
    let mut lease = h["session_ttl_ms"].as_u64().map(|ttl| Lease {
        session: u128::from_str_radix(session["session_id"].as_str().unwrap(), 16)
            .unwrap()
            .to_be_bytes(),
        ttl_ms: ttl as u32,
        until_ms: ttl,
        last: None,
    });
    body["lease_ms"] = h["session_ttl_ms"].clone();
    let capabilities =
        ["copied", "scoped_buffer", "serial"].map(|k| json!([k,{"type":"boolean","value":true}]));
    body["capabilities"] = json!({"type":"map","value":capabilities});
    let mut send = |data: &[u8]| {
        sink.write_all(data)
            .and_then(|_| sink.flush())
            .map_err(|_| "write")
    };
    send(&reply(&p, body, &[])?)?;
    loop {
        let (p, raw) = read_frame(&mut input)?;
        let mut body = p["body"].clone();
        let r = body.as_object_mut().ok_or("body")?.remove("request");
        if p["method"] == "renew" && p["kind"] == "request" && r.is_none() {
            let seq = body
                .as_object_mut()
                .unwrap()
                .remove("renewal_seq")
                .ok_or("sequence")?;
            let digits = seq.as_str().ok_or("sequence")?;
            let n: u64 = digits.parse().map_err(|_| "sequence")?;
            if digits.starts_with('+')
                || (digits.len() > 1 && digits.starts_with('0'))
                || body != session
            {
                return Err("renew");
            }
            let call = u128::from_str_radix(p["call_id"].as_str().ok_or("call")?, 16)
                .map_err(|_| "call")?;
            let l = lease.as_mut().ok_or("linked")?;
            body["lease_ms"] = l.renew(l.session, n, call.to_be_bytes(), now())?.into();
            body["renewal_seq"] = seq;
            send(&reply(&p, body, &[])?)?;
            continue;
        }
        if body != session || p["kind"] != "request" {
            return Err("session");
        }
        match p["method"].as_str() {
            Some("close") if r.is_none() => {
                handler.close();
                body["closing"] = true.into();
                return send(&reply(&p, body, &[])?);
            }
            Some("invoke") => {
                if lease.as_ref().is_some_and(|l| now() >= l.until_ms) {
                    return Err("expired");
                }
                let req = r.ok_or("request")?;
                if !valid_request(&req) {
                    return Err("invalid request");
                }
                let budget = req["budget_ms"]
                    .as_u64()
                    .filter(|v| (1..=86400000).contains(v))
                    .ok_or("budget")?;
                let (value, tail, error) = match std::panic::catch_unwind(
                    std::panic::AssertUnwindSafe(|| handler.invoke(&req, &raw, budget)),
                )
                .map_err(|_| "handler panic")?
                {
                    Ok((v, b)) => (v, b, Value::Null),
                    Err("foreign_error") => (
                        json!({"type":"null"}),
                        vec![],
                        json!({"code":"foreign_error","message":"Rust call failed","details":{"type":"map","value":[]}}),
                    ),
                    Err(e) => return Err(e),
                };
                body["outcome"] = json!({"request_id":req["request_id"],"attempt_id":req["attempt_id"],"trace":req["trace"],"status":"completed","error":error,"worker":null,"value":value,"result_validity":"unchecked","resource_safety":"unassessed"});
                match reply(&p, body, &tail) {
                    Ok(data) => {
                        if lease.as_ref().is_some_and(|l| now() >= l.until_ms) {
                            handler.abort();
                            return Err("expired");
                        }
                        handler.commit();
                        send(&data)?
                    }
                    Err(e) => {
                        handler.abort();
                        return Err(e);
                    }
                }
            }
            _ => return Err("method"),
        }
    }
}
