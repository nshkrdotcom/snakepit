use super::*;
use serde_json::json;

#[test]
fn reverse_insertion_order_uses_lexical_tail_order() {
    let mut object = Map::new();
    object.insert(
        "z".into(),
        json!({"type":"bytes","value":{"offset":2,"length":1}}),
    );
    object.insert(
        "a".into(),
        json!({"type":"bytes","value":{"offset":0,"length":2}}),
    );
    let message = json!({"protocol":2,"kind":"request","method":"invoke",
        "call_id":"11111111111111111111111111111111","body":object});
    let frame = encode(&message, b"abc").unwrap();
    assert_eq!(
        decode(&frame, true, None).unwrap(),
        (message.clone(), b"abc".as_slice())
    );
    let mut overlap = message;
    overlap["body"]["z"]["value"]["offset"] = 1.into();
    assert!(encode(&overlap, b"abc").is_err());
}
fn failure(details: Value) -> Value {
    json!({"protocol":2,"kind":"reply","method":"invoke",
        "call_id":"11111111111111111111111111111111","status":"unknown",
        "error":{"code":"test","message":"","details":details}})
}
#[test]
fn error_budget_counts_nodes_keys_and_raw_bytes() {
    let pairs: Vec<_> = (0..5000)
        .map(|n| json!([n.to_string(), {"type":"null"}]))
        .collect();
    assert!(encode(&failure(json!({"type":"map","value":pairs})), &[]).is_err());
    let details = json!({"type":"map","value":[
        ["a",{"type":"bytes","value":{"offset":0,"length":META / 2}}],
        ["b",{"type":"bytes","value":{"offset":META / 2,"length":META / 2}}]]});
    assert!(encode(&failure(details), &vec![0; META]).is_err());
    let details = json!({"type":"map","value":[["k",{"type":"bytes","value":{"offset":0,"length":META - 1}}]]});
    let message = failure(details);
    let raw = vec![0; META - 1];
    assert_eq!(
        decode(&encode(&message, &raw).unwrap(), true, None).unwrap(),
        (message, raw.as_slice())
    );
}
#[test]
fn semantic_error_depth_is_independent_of_framing() {
    let mut value = json!({"type":"null"});
    for _ in 0..32 {
        value = json!({"type":"extension","namespace":"n","name":"e","value":value});
    }
    let message =
        json!({"code":"test","message":"","details":{"type":"map","value":[["k",value]]}});
    assert!(error(&message).is_err());
}

#[test]
fn full_physical_frame_limit_and_partial_tail() {
    let mut last = META - 1024;
    let (message, size) = loop {
        let mut offset = 0;
        let mut values = vec![];
        for length in [META, META, META, META, META, META, META, last] {
            values.push(json!({"type":"bytes","value":{"offset":offset,"length":length}}));
            offset += length;
        }
        let message = json!({"type":"list","value":values});
        let metadata = serde_json::to_vec(&message).unwrap();
        let adjusted = CAP - 4 - metadata.len() - 7 * META;
        if adjusted == last {
            break (message, offset);
        }
        last = adjusted;
    };
    let raw = vec![0; size];
    let frame = encode(&message, &raw).unwrap();
    assert_eq!(frame.len(), CAP + 4);
    assert_eq!(
        decode(&frame, true, None).unwrap(),
        (message, raw.as_slice())
    );
    assert!(decode(&frame[..frame.len() - 1], true, None).is_err());
    let mut oversized = frame;
    oversized[..4].copy_from_slice(&((CAP + 1) as u32).to_be_bytes());
    oversized.push(0);
    assert!(decode(&oversized, true, None).is_err());
}

#[test]
fn semantic_use_is_stricter_than_neutral_framing() {
    let message = json!({"type":"list","value":vec![json!({"type":"null"});10000]});
    assert!(encode(&message, &[]).is_ok());
    assert!(value(&message, true).is_err());
}

#[test]
fn adversarial_7mib_json_aborts_before_materialization() {
    fn framed(metadata: &[u8]) -> Vec<u8> {
        let mut result = Vec::with_capacity(metadata.len() + 8);
        result.extend(((metadata.len() + 4) as u32).to_be_bytes());
        result.extend((metadata.len() as u32).to_be_bytes());
        result.extend(metadata);
        result
    }

    // 1. Dense ~7 MiB array (~3.5M elements) must abort at MAX_JSON_NODES
    let mut dense = String::with_capacity(7_000_004);
    dense.push('[');
    for _ in 0..3_500_000 {
        dense.push_str("0,");
    }
    dense.push_str("0]");
    assert!(dense.len() <= 7 * META);
    assert!(decode(&framed(dense.as_bytes()), true, None).is_err());

    // 2. Deep nesting > 112
    let deep = format!("{}0{}", "[".repeat(200), "]".repeat(200));
    assert!(decode(&framed(deep.as_bytes()), true, None).is_err());

    // 3. Duplicate key
    assert!(decode(&framed(br#"{"type":"null","type":"null"}"#), true, None).is_err());

    // 4. Giant 2.5 MiB string
    let giant = format!(r#"{{"type":"string","value":"{}"}}"#, "a".repeat(2_500_000));
    assert!(decode(&framed(giant.as_bytes()), true, None).is_err());
}

#[test]
fn lexical_integer_negative_zero_keeps_integer_semantics() {
    fn framed(metadata: &[u8]) -> Vec<u8> {
        let mut result = Vec::new();
        result.extend(((metadata.len() + 4) as u32).to_be_bytes());
        result.extend((metadata.len() as u32).to_be_bytes());
        result.extend(metadata);
        result
    }
    let bytes = framed(br#"{"type":"bytes","value":{"offset":-0,"length":0}}"#);
    let (value, raw) = decode(&bytes, true, None).unwrap();
    assert_eq!(value["value"]["offset"].as_u64(), Some(0));
    assert!(raw.is_empty());
    assert!(decode(&framed(br#"{"type":"float","value":-0}"#), true, None).is_err());
    let (value, _) = decode(&framed(br#"{"type":"float","value":-0.0}"#), true, None).unwrap();
    assert!(value["value"].as_f64().unwrap().is_sign_negative());
    let (value, _) = decode(&framed(br#"{"type":"string","value":"-0"}"#), true, None).unwrap();
    assert_eq!(value["value"], "-0");
}

#[test]
fn slots_allow_bounded_handles_extensions_and_u64() {
    let handle = |id: &str| {
        json!({
            "type": "handle",
            "value": {
                "authority_id": "auth",
                "authority_epoch": "11111111111111111111111111111111",
                "domain_id": "worker",
                "domain_epoch": "22222222222222222222222222222222",
                "scope_id": "33333333333333333333333333333333",
                "scope_generation": 0,
                "owner_id": "owner",
                "id": id,
                "kind": "resource"
            }
        })
    };
    let h1 = handle("44444444444444444444444444444444");
    let h2 = handle("55555555555555555555555555555555");
    let op = |pairs: Value| {
        json!({
            "ref": {"operation_id": "op", "interface_id": "if"},
            "payload": {"type": "slots", "value": pairs}
        })
    };
    assert!(arguments(&op(json!([
        ["a", h1],
        ["b", h2],
        ["flags", {"type": "integer", "value": "18446744073709551615"}],
        ["nested", {"type": "extension", "namespace": "sb", "name": "rec", "value": {"type": "list", "value": [h1]}}]
    ])))
    .is_ok());
    assert!(arguments(&op(json!([
        ["too_many", {"type": "list", "value": vec![h1.clone(); 65]}]
    ])))
    .is_err());
    assert!(arguments(&op(json!([
        ["over", {"type": "integer", "value": "18446744073709551616"}]
    ])))
    .is_err());
    assert!(arguments(&op(json!([
        ["under", {"type": "integer", "value": "-9223372036854775809"}]
    ])))
    .is_err());
}
