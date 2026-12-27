use super::*;
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    io::{self, Cursor, Read, Write},
    rc::Rc,
};

#[derive(Default)]
struct Log {
    events: Vec<&'static str>,
    output: Vec<u8>,
    fail: Option<&'static str>,
    results: VecDeque<HandlerResult<(Value, Vec<u8>)>>,
}
struct TestHandler {
    log: Rc<RefCell<Log>>,
    clock: Rc<Cell<u64>>,
}
impl TestHandler {
    fn action(&self, name: &'static str) {
        let mut log = self.log.borrow_mut();
        log.events.push(name);
        assert_ne!(log.fail, Some(name), "injected {name}");
    }
}
impl Handler for TestHandler {
    fn invoke(&mut self, _: &Value, _: &[u8], _: u64) -> HandlerResult<(Value, Vec<u8>)> {
        self.action("invoke");
        if self.log.borrow().fail == Some("expire") {
            self.clock.set(400);
        }
        self.log
            .borrow_mut()
            .results
            .pop_front()
            .unwrap_or_else(|| Ok((json!({"type":"null"}), vec![])))
    }
    fn commit(&mut self) {
        self.action("commit");
    }
    fn abort(&mut self) {
        self.action("abort");
    }
    fn close(&mut self) {
        self.action("close");
    }
}
struct Sink(Rc<RefCell<Log>>);
impl Write for Sink {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut log = self.0.borrow_mut();
        let (frame, _) = decode(bytes, true, None).map_err(|_| io::ErrorKind::InvalidData)?;
        let method = frame["method"].as_str().unwrap();
        if log.fail
            == Some(if method == "hello" {
                "hello_write"
            } else {
                "write"
            })
        {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        log.events.push(if method == "close" {
            "close_reply"
        } else {
            "reply"
        });
        log.output.extend(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
fn request(method: &str, body: Value) -> Vec<u8> {
    encode(&json!({"protocol":2,"kind":"request","method":method,"call_id":"11111111111111111111111111111111","body":body}), &[]).unwrap()
}
fn hello(worker: &str, leased: bool) -> Vec<u8> {
    request(
        "hello",
        json!({
            "client_id":"11111111111111111111111111111111", "worker_id":worker,
            "authority_epoch":"22222222222222222222222222222222",
            "domain_epoch":"33333333333333333333333333333333", "release_id":"r",
            "deployment_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "session_lifetime":if leased { "lease" } else { "linked" },
            "session_ttl_ms":if leased { json!(300) } else { Value::Null },
            "max_frame_bytes":CAP, "required_capabilities":["copied","scoped_buffer","serial"]
        }),
    )
}
fn invocation() -> Value {
    json!({"request_id":"44444444444444444444444444444444",
        "attempt_id":"55555555555555555555555555555555", "budget_ms":1000,
        "scope":null,"requirements":null,
        "trace":{"trace_id":"66666666666666666666666666666666","span_id":"7777777777777777",
        "parent_span_id":null,"trace_flags":"00","tracestate":null,"metadata":{"type":"map","value":[]}},
        "operation":{"namespace":"test","name":"call","ref":null,"payload":{"type":"null"}}})
}
struct Source {
    current: Cursor<Vec<u8>>,
    next: VecDeque<&'static str>,
    log: Rc<RefCell<Log>>,
}
impl Read for Source {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        if self.current.position() as usize == self.current.get_ref().len() {
            let Some(method) = self.next.pop_front() else {
                return Ok(0);
            };
            let log = self.log.borrow();
            let n = u32::from_be_bytes(log.output[..4].try_into().unwrap()) as usize;
            let (hello, _) = decode(&log.output[..n + 4], true, None).unwrap();
            let mut body = Map::new();
            for key in [
                "worker_id",
                "authority_epoch",
                "domain_epoch",
                "session_id",
                "incarnation_id",
            ] {
                body.insert(key.into(), hello["body"][key].clone());
            }
            let invoked = matches!(method, "invoke" | "bad_payload" | "oversize_payload");
            if invoked {
                let mut value = invocation();
                if method == "bad_payload" {
                    value["operation"]["payload"]["extra"] = true.into();
                }
                if method == "oversize_payload" {
                    value["operation"]["payload"] =
                        json!({"type":"list","value":vec![json!({"type":"null"});10000]});
                }
                body.insert("request".into(), value);
            }
            self.current = Cursor::new(request(
                if invoked { "invoke" } else { method },
                body.into(),
            ));
        }
        self.current.read(bytes)
    }
}
use serde_json::Map;
fn execute(initial: Vec<u8>, next: &[&'static str], log: Rc<RefCell<Log>>) -> Result<()> {
    let clock = Rc::new(Cell::new(0));
    let mut handler = Owned::new(TestHandler {
        log: log.clone(),
        clock: clock.clone(),
    });
    let mut source = Source {
        current: Cursor::new(initial),
        next: next.iter().copied().collect(),
        log: log.clone(),
    };
    let mut sink = Sink(log);
    let result = run(
        "r",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        &mut source,
        &mut sink,
        &mut handler,
        || clock.get(),
    );
    handler.finish(result)
}
fn count(log: &Rc<RefCell<Log>>, event: &'static str) -> usize {
    log.borrow()
        .events
        .iter()
        .filter(|name| **name == event)
        .count()
}

#[test]
fn worker_identity_is_measured_in_utf8_bytes() {
    for worker in [
        "w".into(),
        "a".repeat(128),
        "a".repeat(129),
        "a".repeat(256),
        "é".repeat(128),
    ] {
        let log = Rc::new(RefCell::new(Log::default()));
        assert_eq!(
            execute(hello(&worker, false), &["close"], log.clone()),
            Ok(())
        );
        assert_eq!(count(&log, "close"), 1);
    }
    for worker in [String::new(), "a".repeat(257), "é".repeat(129)] {
        let log = Rc::new(RefCell::new(Log::default()));
        assert!(execute(hello(&worker, false), &[], log.clone()).is_err());
        assert_eq!(count(&log, "close"), 1);
        assert!(log.borrow().output.is_empty());
    }
}

#[test]
fn bad_hello_eof_and_hello_write_close_once() {
    for (initial, fail) in [
        (vec![], None),
        (hello("w", false), None),
        (hello("w", false), Some("hello_write")),
    ] {
        let log = Rc::new(RefCell::new(Log {
            fail,
            ..Log::default()
        }));
        assert!(execute(initial, &[], log.clone()).is_err());
        assert_eq!(count(&log, "close"), 1);
    }
}

#[test]
fn close_precedes_reply_and_close_panic_is_not_retried() {
    let log = Rc::new(RefCell::new(Log::default()));
    execute(hello("w", false), &["close"], log.clone()).unwrap();
    assert_eq!(log.borrow().events, ["reply", "close", "close_reply"]);
    assert_eq!(await_local_close(&mut Cursor::new([])), Ok(()));
    assert_eq!(
        await_local_close(&mut Cursor::new([1])),
        Err("trailing data after local close")
    );
    let log = Rc::new(RefCell::new(Log {
        fail: Some("close"),
        ..Log::default()
    }));
    assert_eq!(
        execute(hello("w", false), &["close"], log.clone()),
        Err("close panic")
    );
    assert_eq!(count(&log, "close"), 1);
    assert_eq!(count(&log, "close_reply"), 0);
}

#[test]
fn provisional_cleanup_covers_panic_commit_encode_and_expiry() {
    for (fail, result, expected) in [
        (Some("invoke"), None, "handler panic"),
        (Some("commit"), None, "commit panic"),
        (Some("expire"), None, "expired"),
        (
            None,
            Some(Ok((
                json!({"type":"bytes","value":{"offset":0,"length":1}}),
                vec![],
            ))),
            "tail",
        ),
        (
            None,
            Some(Err(HandlerError::Protocol("integrity"))),
            "integrity",
        ),
    ] {
        let log = Rc::new(RefCell::new(Log {
            fail,
            results: result.into_iter().collect(),
            ..Log::default()
        }));
        assert_eq!(
            execute(hello("w", fail == Some("expire")), &["invoke"], log.clone()),
            Err(expected)
        );
        assert_eq!(count(&log, "abort"), 1);
        assert_eq!(count(&log, "close"), 1);
        assert_eq!(count(&log, "reply"), 1);
    }
}

#[test]
fn abort_panic_preserves_integrity_failure_and_closes_once() {
    let log = Rc::new(RefCell::new(Log {
        fail: Some("abort"),
        results: [Err(HandlerError::Protocol("original"))].into(),
        ..Log::default()
    }));
    assert_eq!(
        execute(hello("w", false), &["invoke"], log.clone()),
        Err("original")
    );
    assert_eq!(count(&log, "abort"), 1);
    assert_eq!(count(&log, "close"), 1);
}

#[test]
fn write_failure_after_commit_does_not_abort_a_committed_result() {
    let log = Rc::new(RefCell::new(Log {
        fail: Some("write"),
        ..Log::default()
    }));
    assert_eq!(
        execute(hello("w", false), &["invoke"], log.clone()),
        Err("write")
    );
    assert_eq!(count(&log, "commit"), 1);
    assert_eq!(count(&log, "abort"), 0);
    assert_eq!(count(&log, "close"), 1);
}

#[test]
fn typed_errors_keep_messages_and_allow_the_next_request() {
    for (first, expected) in [
        (
            Err(HandlerError::Foreign("expected foreign message".into())),
            "foreign_error",
        ),
        (
            Err(HandlerError::InvalidResult("bad result".into())),
            "invalid_foreign_result",
        ),
        (
            Ok((
                json!({"type":"string","value":"x".repeat(1_048_576)}),
                vec![],
            )),
            "foreign_error",
        ),
        (
            Ok((
                json!({"type":"string","value":"\0".repeat(180_000)}),
                vec![],
            )),
            "foreign_error",
        ),
    ] {
        let log = Rc::new(RefCell::new(Log {
            results: [first].into(),
            ..Log::default()
        }));
        execute(
            hello("w", false),
            &["invoke", "invoke", "close"],
            log.clone(),
        )
        .unwrap();
        let data = &log.borrow().output;
        let mut offset = 0;
        let mut outcomes = vec![];
        while offset < data.len() {
            let size = u32::from_be_bytes(data[offset..offset + 4].try_into().unwrap()) as usize;
            let (frame, _) = decode(&data[offset..offset + size + 4], true, None).unwrap();
            if frame["method"] == "invoke" {
                outcomes.push(frame["body"]["outcome"].clone());
            }
            offset += size + 4;
        }
        assert_eq!(outcomes[0]["error"]["code"], expected);
        assert_eq!(outcomes[0]["status"], "completed");
        assert!(!outcomes[0]["error"]["message"].as_str().unwrap().is_empty());
        assert!(outcomes[1]["error"].is_null());
        assert_eq!(count(&log, "abort"), 1);
        assert_eq!(count(&log, "commit"), 1);
        assert_eq!(count(&log, "close"), 1);
    }
}

#[test]
fn invalid_payload_cannot_reach_foreign_invocation() {
    for method in ["bad_payload", "oversize_payload"] {
        let log = Rc::new(RefCell::new(Log::default()));
        assert!(execute(hello("w", false), &[method], log.clone()).is_err());
        assert_eq!(count(&log, "invoke"), 0);
        assert_eq!(count(&log, "close"), 1);
    }
}
