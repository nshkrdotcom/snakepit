use super::*;
use snakepit_wire::decode;
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    io::{self, Cursor, Read},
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
    clock: Rc<Cell<Instant>>,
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
            self.clock.set(self.clock.get() + Duration::from_secs(40));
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
    fn abort(&mut self) -> CleanupResult {
        self.action("abort");
        CleanupResult::Complete
    }
    fn close(&mut self) -> CleanupResult {
        self.action("close");
        CleanupResult::Complete
    }
}
fn limits() -> Value {
    let mut result = json!({});
    for (k, n) in context::LIMITS {
        result[k] = n.into();
    }
    result["live_handles"] = 32.into();
    result["scopes"] = 1.into();
    result
}
fn principal() -> Value {
    json!({"kind":"local_host","subject":"application","tenant":null,"delegation_id":null})
}
fn descriptor() -> GuestDescriptor {
    GuestDescriptor::new(json!({"release_id":"a".repeat(64),"deployment_sha256":"b".repeat(64),"codec_version":3,"guest_protocol":4,"allowed_access_profiles":["contract_bound"],"capabilities":{"copied":true,"serial":true,"scoped_buffer":true},"supported_limits":limits(),"configured_hard_ms":86400000,"session_principal_policy_ref":"controller"})).unwrap()
}
fn config() -> TransportConfig {
    let mut c = TransportConfig::managed("controller".into(), principal()).unwrap();
    c.qualified_linked_custody = true;
    c
}
fn request(method: &str, body: Value, sequence: u64) -> Vec<u8> {
    encode(&json!({"protocol":4,"kind":"request","method":method,"call_id":"1".repeat(32),"delivery_seq":sequence.to_string(),"body":body}),&[]).unwrap()
}
fn hello_packet(worker: &str) -> Vec<u8> {
    request(
        "hello",
        json!({"client_id":"1".repeat(32),"worker_id":worker,"authority_id":"a","authority_epoch":"2".repeat(32),"access_profile":"contract_bound","session_principal":principal(),"release_id":"a".repeat(64),"deployment_sha256":"b".repeat(64),"codec_version":3,"required_capabilities":["copied","scoped_buffer","serial"],"limits":limits(),"custody_ref":null,"session_grant":{"mode":"linked","grant_ms":30000,"ttl_ms":null,"hard_ms":86400000,"cleanup_reserve_ms":500},"launch_proof":null}),
        0,
    )
}
fn invocation(attempt: u64) -> Value {
    json!({"request_id":"request","attempt_id":format!("attempt-{attempt}"),"budget_ms":1000,"scope":null,"trace":{"trace_id":"6".repeat(32),"span_id":"7".repeat(16),"parent_span_id":null,"trace_flags":"00","tracestate":null,"metadata":{"type":"map","value":[]}},"operation":{"namespace":"test","name":"call","ref":null,"payload":{"type":"null"}}})
}
struct MemoryIo {
    input: Cursor<Vec<u8>>,
    next: VecDeque<&'static str>,
    sequence: u64,
    log: Rc<RefCell<Log>>,
    fragment: usize,
}
impl DeadlineIo for MemoryIo {
    fn read(&mut self, bytes: &mut [u8], _: Instant) -> io::Result<usize> {
        if self.input.position() as usize == self.input.get_ref().len() {
            let Some(method) = self.next.pop_front() else {
                return Ok(0);
            };
            let fence = {
                let log = self.log.borrow();
                let n = u32::from_be_bytes(log.output[..4].try_into().unwrap()) as usize;
                decode(&log.output[..n + 4], true, None).unwrap().0["body"]["fence"].clone()
            };
            let mut sequence = self.sequence;
            self.sequence += 1;
            let mut body = json!({"fence":fence});
            let invoked = method != "close";
            if invoked {
                let mut value = invocation(sequence);
                match method {
                    "bad_payload" => value["operation"]["payload"]["extra"] = true.into(),
                    "oversize_payload" => {
                        value["operation"]["payload"] =
                            json!({"type":"list","value":vec![json!({"type":"null"});10000]})
                    }
                    "duplicate" => sequence = 1,
                    "known_attempt" => value["attempt_id"] = "attempt-1".into(),
                    "gap" => sequence += 1,
                    "wrong_scope" => value["scope"] = json!({"id":"incomplete"}),
                    _ => {}
                }
                body["request"] = value;
            }
            self.input = Cursor::new(request(
                if invoked { "invoke" } else { "close" },
                body,
                sequence,
            ));
        }
        let n = bytes.len().min(self.fragment);
        self.input.read(&mut bytes[..n])
    }
    fn write(&mut self, bytes: &[u8], _: Instant) -> io::Result<usize> {
        let mut log = self.log.borrow_mut();
        // Failure cuts are at the handoff of a complete production encoded frame.
        if bytes.len() >= 9 {
            if let Ok((frame, _)) = decode(bytes, true, None) {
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
            }
        }
        let n = bytes.len().min(self.fragment);
        log.output.extend(&bytes[..n]);
        Ok(n)
    }
    fn retire(&mut self, _: Instant) -> io::Result<()> {
        self.log.borrow_mut().events.push("transport_retired");
        Ok(())
    }
}
fn execute(
    initial: Vec<u8>,
    next: &[&'static str],
    log: Rc<RefCell<Log>>,
) -> (Result<Instant>, CleanupResult) {
    let origin = Instant::now();
    let clock = Rc::new(Cell::new(origin));
    let mut owner = Owned::new();
    let f_log = log.clone();
    let f_clock = clock.clone();
    let mut factory = Some(move |_: SessionContext| {
        f_log.borrow_mut().events.push("factory");
        Ok(TestHandler {
            log: f_log,
            clock: f_clock,
        })
    });
    let mut io = MemoryIo {
        input: Cursor::new(initial),
        next: next.iter().copied().collect(),
        sequence: 1,
        log,
        fragment: usize::MAX,
    };
    let result = run(
        Handshake {
            descriptor: &descriptor(),
            transport: &config(),
            client: None,
            secret: None,
            origin,
            incarnation: &"5".repeat(32),
            end: origin + Duration::from_secs(10),
        },
        &mut io,
        &mut factory,
        &mut owner,
        || {},
        || clock.get(),
    );
    let cleanup = owner.close();
    assert_eq!(owner.close(), cleanup);
    io.retire(origin + Duration::from_secs(1)).unwrap();
    (result, cleanup)
}
fn count(log: &Rc<RefCell<Log>>, event: &'static str) -> usize {
    log.borrow()
        .events
        .iter()
        .filter(|name| **name == event)
        .count()
}
fn frames(log: &Rc<RefCell<Log>>) -> Vec<Value> {
    let log = log.borrow();
    let mut bytes = log.output.as_slice();
    let mut result = vec![];
    while !bytes.is_empty() {
        let n = u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize;
        result.push(decode(&bytes[..n + 4], true, None).unwrap().0);
        bytes = &bytes[n + 4..];
    }
    result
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
        assert!(execute(hello_packet(&worker), &["close"], log.clone())
            .0
            .is_ok());
        assert_eq!(count(&log, "close"), 1);
    }
    for worker in [String::new(), "a".repeat(257), "é".repeat(129)] {
        let log = Rc::new(RefCell::new(Log::default()));
        let (result, cleanup) = execute(hello_packet(&worker), &[], log.clone());
        assert!(result.is_err());
        assert_eq!(cleanup, CleanupResult::Complete);
        assert_eq!(count(&log, "factory"), 0);
    }
}
#[test]
fn bad_hello_eof_and_hello_write_close_once() {
    for (initial, fail, constructed) in [
        (vec![], None, false),
        (hello_packet("w"), None, true),
        (hello_packet("w"), Some("hello_write"), true),
    ] {
        let log = Rc::new(RefCell::new(Log {
            fail,
            ..Log::default()
        }));
        assert!(execute(initial, &[], log.clone()).0.is_err());
        assert_eq!(count(&log, "close"), usize::from(constructed));
    }
}
#[test]
fn close_precedes_reply_panic_is_cached_and_never_awaits_trailing_eof() {
    let log = Rc::new(RefCell::new(Log::default()));
    assert!(
        execute(hello_packet("w"), &["close", "invoke"], log.clone())
            .0
            .is_ok()
    );
    assert_eq!(
        log.borrow().events,
        [
            "factory",
            "reply",
            "close",
            "close_reply",
            "transport_retired"
        ]
    );
    let log = Rc::new(RefCell::new(Log {
        fail: Some("close"),
        ..Log::default()
    }));
    let (result, cleanup) = execute(hello_packet("w"), &["close"], log.clone());
    assert!(result.is_ok());
    assert_eq!(
        cleanup,
        CleanupResult::Unresolved(CleanupReason::FinalizerFailed)
    );
    assert_eq!(count(&log, "close"), 1);
    assert_eq!(frames(&log)[1]["body"]["cleanup"]["state"], "unresolved");
}
#[test]
fn provisional_cleanup_covers_panic_commit_encode_and_expiry() {
    for (fail, result) in [
        (Some("invoke"), None),
        (Some("commit"), None),
        (Some("expire"), None),
        (
            None,
            Some(Ok((
                json!({"type":"bytes","value":{"offset":0,"length":1}}),
                vec![],
            ))),
        ),
        (None, Some(Err(HandlerError::Protocol("integrity")))),
    ] {
        let log = Rc::new(RefCell::new(Log {
            fail,
            results: result.into_iter().collect(),
            ..Log::default()
        }));
        assert!(execute(hello_packet("w"), &["invoke"], log.clone())
            .0
            .is_err());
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
    let (result, cleanup) = execute(hello_packet("w"), &["invoke"], log.clone());
    assert_eq!(result, Err("original"));
    assert_eq!(
        cleanup,
        CleanupResult::Unresolved(CleanupReason::AbortFailed)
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
        execute(hello_packet("w"), &["invoke"], log.clone()).0,
        Err("transport write")
    );
    assert_eq!(count(&log, "commit"), 1);
    assert_eq!(count(&log, "abort"), 0);
    assert_eq!(count(&log, "close"), 1);
}
#[test]
fn typed_errors_keep_messages_and_allow_the_next_request() {
    for (first, code) in [
        (
            Err(HandlerError::Foreign("expected foreign message".into())),
            "foreign_error",
        ),
        (
            Err(HandlerError::InvalidResult("bad result".into())),
            "invalid_foreign_result",
        ),
    ] {
        let log = Rc::new(RefCell::new(Log {
            results: [first].into(),
            ..Log::default()
        }));
        assert!(execute(
            hello_packet("w"),
            &["invoke", "invoke", "close"],
            log.clone()
        )
        .0
        .is_ok());
        let frames = frames(&log);
        assert_eq!(frames[1]["body"]["outcome"]["error"]["code"], code);
        assert_eq!(frames[1]["body"]["outcome"]["status"], "completed");
        assert!(frames[2]["body"]["outcome"]["error"].is_null());
        assert_eq!(count(&log, "abort"), 1);
        assert_eq!(count(&log, "commit"), 1);
    }
}
#[test]
fn invalid_payload_and_scope_cannot_reach_foreign_invocation() {
    for method in ["bad_payload", "oversize_payload", "wrong_scope"] {
        let log = Rc::new(RefCell::new(Log::default()));
        assert!(execute(hello_packet("w"), &[method], log.clone())
            .0
            .is_err());
        assert_eq!(count(&log, "invoke"), 0);
        assert_eq!(count(&log, "close"), 1);
    }
}
#[test]
fn duplicate_gap_and_known_attempt_are_distinct_refusals() {
    for method in ["duplicate", "gap"] {
        let log = Rc::new(RefCell::new(Log::default()));
        assert!(execute(hello_packet("w"), &["invoke", method], log.clone())
            .0
            .is_err());
        assert_eq!(count(&log, "invoke"), 1);
    }
    let log = Rc::new(RefCell::new(Log::default()));
    assert!(execute(
        hello_packet("w"),
        &["invoke", "known_attempt", "close"],
        log.clone()
    )
    .0
    .is_ok());
    assert_eq!(count(&log, "invoke"), 1);
    assert_eq!(frames(&log)[2]["body"]["dispatch"], "not_dispatched");
}
#[test]
fn grant_origin_duplicate_renewal_and_expiry_are_causal() {
    let origin = Instant::now();
    let request = json!({"mode":"managed_lease","grant_ms":3000,"ttl_ms":3000,"hard_ms":8000,"cleanup_reserve_ms":500});
    let mut grant = Grant::new(&request, origin, 8000, origin + Duration::from_secs(1)).unwrap();
    let receipt = grant
        .renew(1, "one", origin + Duration::from_secs(2))
        .unwrap();
    let end = grant.until;
    assert_eq!(
        grant
            .renew(1, "one", origin + Duration::from_secs(3))
            .unwrap(),
        receipt
    );
    assert_eq!(grant.until, end);
    assert_eq!(grant.hard, origin + Duration::from_secs(8));
    assert!(grant
        .renew(1, "different", origin + Duration::from_secs(3))
        .is_err());
    assert!(grant.check(end, 0).is_err());
    assert!(grant.check(end - Duration::from_millis(500), 0).is_err());
}
