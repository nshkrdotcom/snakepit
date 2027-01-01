use super::*;
use serde_json::json;

#[test]
fn reverse_insertion_order_encodes_lexically_and_rejects_overlap() {
    let mut object = Map::new();
    object.insert(
        "z".into(),
        json!({"type":"bytes","value":{"offset":2,"length":1}}),
    );
    object.insert(
        "a".into(),
        json!({"type":"bytes","value":{"offset":0,"length":2}}),
    );
    let message = json!({"protocol":4,"kind":"request","method":"invoke",
        "call_id":"11111111111111111111111111111111","delivery_seq":"1","body":object});
    let frame = encode(&message, b"abc").unwrap();
    let (decoded, raw) = decode(&frame, true, None).unwrap();
    assert_eq!(byte_slice(&decoded["body"]["a"], raw).unwrap(), b"ab");
    assert_eq!(byte_slice(&decoded["body"]["z"], raw).unwrap(), b"c");
    assert_eq!(encode(&decoded, raw).unwrap(), frame);

    let mut overlap = message;
    overlap["body"]["z"]["value"]["offset"] = 1.into();
    assert!(encode(&overlap, b"abc").is_err());
}

fn failure(details: Value) -> Value {
    json!({"protocol":4,"kind":"reply","method":"invoke",
        "call_id":"11111111111111111111111111111111","delivery_seq":"1","status":"error",
        "body":{"fence":null,"dispatch":"not_dispatched","error":{"code":"test","message":"","details":details}}})
}

#[test]
fn error_budget_counts_nodes_keys_and_raw_bytes() {
    let pairs: Vec<_> = (0..128)
        .map(|n| json!([n.to_string(), {"type":"null"}]))
        .collect();
    assert!(encode(&failure(json!({"type":"map","value":pairs})), &[]).is_err());
    let details = json!({"type":"map","value":[
        ["a",{"type":"bytes","value":{"offset":0,"length":8192}}],
        ["b",{"type":"bytes","value":{"offset":8192,"length":8192}}]]});
    assert!(encode(&failure(details), &vec![0; 16384]).is_err());
    let details =
        json!({"type":"map","value":[["k",{"type":"bytes","value":{"offset":0,"length":16383}}]]});
    let message = failure(details);
    let raw = vec![0; 16383];
    let frame = encode(&message, &raw).unwrap();
    let (decoded, decoded_raw) = decode(&frame, true, None).unwrap();
    assert_eq!(
        byte_slice(
            &decoded["body"]["error"]["details"]["value"][0][1],
            decoded_raw
        )
        .unwrap(),
        raw.as_slice()
    );
    assert_eq!(encode(&decoded, decoded_raw).unwrap(), frame);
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
    // 4 (magic) + 1 (V_LIST) + 4 (count=8) + 8 * 5 (V_BYTES headers) = 49 bytes overhead
    let last = CAP - 49 - 7 * META;
    let mut offset = 0;
    let mut values = vec![];
    for length in [META, META, META, META, META, META, META, last] {
        values.push(json!({"type":"bytes","value":{"offset":offset,"length":length}}));
        offset += length;
    }
    let message = json!({"type":"list","value":values});
    let raw = vec![0; offset];
    let frame = encode(&message, &raw).unwrap();
    assert_eq!(frame.len(), CAP + 4);
    assert_eq!(encode(&message, &vec![0; CAP + 5]), Err("raw buffer limit"));
    let (decoded, decoded_raw) = decode(&frame, true, None).unwrap();
    assert_eq!(encode(&decoded, decoded_raw).unwrap(), frame);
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
fn adversarial_pg3_inputs_and_pg2_peer_abort_before_allocation() {
    fn framed(payload: &[u8]) -> Vec<u8> {
        let mut result = Vec::with_capacity(payload.len() + 8);
        result.extend(((payload.len() + 4) as u32).to_be_bytes());
        result.extend(b"PG3\0");
        result.extend(payload);
        result
    }

    // 0. PG2 JSON frame rejected immediately on magic
    let pg2_json = br#"{"type":"null"}"#;
    let mut pg2 = Vec::new();
    pg2.extend(((pg2_json.len() + 4) as u32).to_be_bytes());
    pg2.extend((pg2_json.len() as u32).to_be_bytes());
    pg2.extend(pg2_json);
    assert!(decode(&pg2, true, None).is_err());

    // 1. Oversized container counts rejected before allocation
    assert!(decode(&framed(&[0x07, 0xFF, 0xFF, 0xFF, 0xFF]), true, None).is_err());
    assert!(decode(&framed(&[0x19, 0xFF, 0xFF, 0xFF, 0xFF]), true, None).is_err());

    // 2. Dense 7 MiB list claiming 7,000,000 elements (> MAX_NODES)
    let mut dense = Vec::with_capacity(7_000_005);
    dense.push(0x07);
    dense.extend(7_000_000u32.to_be_bytes());
    dense.resize(7_000_005, 0x00);
    assert!(decode(&framed(&dense), true, None).is_err());

    // 3. Deep nesting > 112
    let mut deep = Vec::new();
    for _ in 0..150 {
        deep.push(0x07);
        deep.extend(1u32.to_be_bytes());
    }
    deep.push(0x00);
    assert!(decode(&framed(&deep), true, None).is_err());

    // 4. Duplicate and unsorted object keys
    let dup = [
        0x08, 0, 0, 0, 2, 0, 0, 0, 1, b'a', 0x00, 0, 0, 0, 1, b'a', 0x00,
    ];
    assert!(decode(&framed(&dup), true, None).is_err());

    // 5. Giant 2.5 MiB string
    let mut giant = vec![0x17];
    giant.extend(2_500_000u32.to_be_bytes());
    giant.resize(5 + 2_500_000, b'a');
    assert!(decode(&framed(&giant), true, None).is_err());
}

#[test]
fn negative_zero_and_numeric_boundaries_preserve_exact_semantics() {
    let neg_zero = json!({"type": "float", "value": -0.0});
    let frame = encode(&neg_zero, &[]).unwrap();
    let (decoded, _) = decode(&frame, true, None).unwrap();
    assert!(decoded["value"].as_f64().unwrap().is_sign_negative());
    assert_eq!(encode(&decoded, &[]).unwrap(), frame);

    for s in [
        "-9223372036854775808",
        "0",
        "9223372036854775807",
        "9223372036854775808",
        "18446744073709551615",
        "18446744073709551616",
        "-9223372036854775809",
    ] {
        let val = json!({"type": "integer", "value": s});
        let f = encode(&val, &[]).unwrap();
        let (d, _) = decode(&f, true, None).unwrap();
        assert_eq!(d, val);
    }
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
            "ref": {"operation_id": "op", "interface_hash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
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
    .is_ok());
    assert!(arguments(&op(json!([
        ["under", {"type": "integer", "value": "-9223372036854775809"}]
    ])))
    .is_ok());
}
