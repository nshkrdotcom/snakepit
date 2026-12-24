//! Test-only JSON-lines adapter over the production frame codec.
use serde_json::{json, Value};
use std::io::{self, BufRead};
fn bytes(value: &Value) -> Option<Vec<u8>> {
    let s = value.as_str()?;
    if s.len() % 2 != 0 || s.len() > (snakepit_wire::CAP + 4) * 2 {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok())
        .collect()
}
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn probe(row: Value) -> Value {
    let Some(frame) = bytes(&row["frame_hex"]) else {
        return json!({"accepted":false});
    };
    let request = bytes(&row["request_hex"])
        .and_then(|b| snakepit_wire::decode(&b, true, None).ok().map(|(v, _)| v));
    match snakepit_wire::decode(&frame, row["linked"] == true, request.as_ref()) {
        Ok((value, raw)) => {
            let roundtrip = snakepit_wire::encode(&value, raw).expect("accepted frame must encode");
            json!({"accepted":true,"frame_hex":hex(&roundtrip)})
        }
        Err(_) => json!({"accepted":false}),
    }
}
fn main() -> io::Result<()> {
    for line in io::stdin().lock().lines() {
        let row: Value = serde_json::from_str(&line?).expect("probe input JSON");
        println!("{}", probe(row));
    }
    Ok(())
}
