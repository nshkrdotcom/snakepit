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
pub use snakepit_wire::{HandlerError, HandlerResult};
use std::io::Write;
fn id() -> Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|_| "random")?;
    if bytes == [0; 16] {
        return Err("random identity");
    }
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}
fn response(packet: &Value, body: Value) -> Value {
    let mut frame = json!({"protocol":2,"kind":"reply","method":packet["method"],"status":"ok","call_id":packet["call_id"]});
    frame["body"] = body;
    frame
}
fn reply(packet: &Value, body: Value, raw: &[u8]) -> Result<Vec<u8>> {
    encode(&response(packet, body), raw)
}
struct Owned<H: Handler> {
    handler: H,
    provisional: bool,
    closed: bool,
}
impl<H: Handler> Owned<H> {
    fn new(handler: H) -> Self {
        Self {
            handler,
            provisional: false,
            closed: false,
        }
    }
    fn invoke(
        &mut self,
        request: &Value,
        raw: &[u8],
        budget: u64,
    ) -> Result<HandlerResult<(Value, Vec<u8>)>> {
        self.provisional = true;
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.handler.invoke(request, raw, budget)
        }))
        .map_err(|_| "handler panic")
    }
    fn commit(&mut self) -> Result<()> {
        if self.provisional {
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.handler.commit()))
                .map_err(|_| "commit panic")?;
            self.provisional = false;
        }
        Ok(())
    }
    fn abort(&mut self) -> Result<()> {
        if self.provisional {
            self.provisional = false;
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.handler.abort()))
                .map_err(|_| "abort panic")?;
        }
        Ok(())
    }
    fn close(&mut self) -> Result<()> {
        if self.closed {
            return Ok(());
        }
        self.closed = true;
        let abort = self.abort();
        let close = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.handler.close()))
            .map_err(|_| "close panic");
        abort.and(close)
    }
    fn finish(&mut self, result: Result<()>) -> Result<()> {
        let cleanup = self.close();
        result.and(cleanup)
    }
}
impl<H: Handler> Drop for Owned<H> {
    fn drop(&mut self) {
        let _ = self.close();
    }
}
fn failure(code: &str, mut message: String) -> (Value, Vec<u8>, Value) {
    let mut end = message.len().min(4096);
    while !message.is_char_boundary(end) {
        end -= 1;
    }
    message.truncate(end);
    (
        json!({"type":"null"}),
        vec![],
        json!({"code":code,"message":message,"details":{"type":"map","value":[]}}),
    )
}
/// Serve one serial guest; terminal cleanup owns the entire constructed handler.
pub fn serve(release: &str, deployment: &str, handler: impl Handler) -> Result<()> {
    let mut handler = Owned::new(handler);
    let result = match streams::open() {
        Ok((mut input, mut sink, prefix)) => {
            let clock = std::time::Instant::now();
            let local = prefix.is_empty();
            run(
                release,
                deployment,
                &mut prefix.as_slice().chain(&mut input),
                &mut sink,
                &mut handler,
                || clock.elapsed().as_millis() as u64,
            )
            .and_then(|()| {
                if local {
                    await_local_close(&mut input)
                } else {
                    Ok(())
                }
            })
        }
        Err(_) => Err("guest channel"),
    };
    handler.finish(result)
}

fn await_local_close(input: &mut impl Read) -> Result<()> {
    // The close reply has been sent and handler cleanup is complete. The
    // controller closes the carrier after receiving it. A disconnected named
    // pipe can report an error instead of EOF; neither permits another request.
    if input.read_exact(&mut [0; 1]).is_ok() {
        Err("trailing data after local close")
    } else {
        Ok(())
    }
}

fn run(
    release: &str,
    deployment: &str,
    input: &mut impl Read,
    sink: &mut impl Write,
    handler: &mut Owned<impl Handler>,
    now: impl Fn() -> u64,
) -> Result<()> {
    let (p, raw) = read_frame(input)?;
    if !raw.is_empty() {
        return Err("hello tail");
    }
    let h = &p["body"];
    if !fields(h,"client_id worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime session_ttl_ms max_frame_bytes required_capabilities")
        || !["authority_epoch","domain_epoch","client_id"].iter().all(|k|valid_id(&h[*k],32))
        || !h["worker_id"].as_str().is_some_and(|s| (1..=256).contains(&s.len()))
        || p["method"] != "hello"
        || p["kind"] != "request"
        || !matches!(h["session_lifetime"].as_str(), Some("linked" | "lease"))
        || h["max_frame_bytes"].as_u64() != Some(CAP as u64)
        || h["release_id"] != release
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
    let mut lease = h["session_ttl_ms"].as_u64().map(|ttl| Lease {
        session: u128::from_str_radix(session["session_id"].as_str().unwrap(), 16)
            .unwrap()
            .to_be_bytes(),
        ttl_ms: ttl as u32,
        until_ms: now().saturating_add(ttl),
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
        let (p, raw) = read_frame(input)?;
        let mut body = p["body"].clone();
        let r = body.as_object_mut().ok_or("body")?.remove("request");
        if p["method"] == "renew" && p["kind"] == "request" && r.is_none() {
            if !raw.is_empty() {
                return Err("renew tail");
            }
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
                if !raw.is_empty() {
                    return Err("close tail");
                }
                handler.close()?;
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
                snakepit_wire::arguments(&req["operation"])?;
                let budget = req["budget_ms"]
                    .as_u64()
                    .filter(|v| (1..=86400000).contains(v))
                    .ok_or("budget")?;
                let (value, tail, error) = match handler.invoke(&req, &raw, budget)? {
                    Ok((v, b)) => {
                        snakepit_wire::value(&v, true)?;
                        (v, b, Value::Null)
                    }
                    Err(HandlerError::Foreign(message)) => {
                        handler.abort()?;
                        failure("foreign_error", message)
                    }
                    Err(HandlerError::InvalidResult(message)) => {
                        handler.abort()?;
                        failure("invalid_foreign_result", message)
                    }
                    Err(HandlerError::Protocol(reason)) => return Err(reason),
                };
                body["outcome"] = json!({"request_id":req["request_id"],"attempt_id":req["attempt_id"],"trace":req["trace"],"status":"completed","error":error,"worker":null,"value":value,"result_validity":"unchecked","resource_safety":"unassessed"});
                let mut frame = response(&p, body);
                let data = match encode(&frame, &tail) {
                    Ok(data) => data,
                    Err("limit" | "metadata budget" | "depth or metadata budget")
                        if req["scope"].is_null()
                            && frame["body"]["outcome"]["error"].is_null() =>
                    {
                        let outcome = &mut frame["body"]["outcome"];
                        snakepit_wire::check_unpublished_copy(&outcome["value"], &tail)?;
                        handler.abort()?;
                        let (null, _, error) =
                            failure("foreign_error", "Result exceeds guest frame limit".into());
                        outcome["value"] = null;
                        outcome["error"] = error;
                        encode(&frame, &[])?
                    }
                    Err(reason) => return Err(reason),
                };
                if lease.as_ref().is_some_and(|l| now() >= l.until_ms) {
                    return Err("expired");
                }
                handler.commit()?;
                send(&data)?;
            }
            _ => return Err("method"),
        }
    }
}

#[cfg(test)]
mod tests;
