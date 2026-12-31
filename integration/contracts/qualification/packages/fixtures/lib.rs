//! A detached consumer of all three exact extracted public SDK packages.
//! No source include!, sibling path or private observer dependency is allowed.
#[cfg(test)]
mod tests {
    use snakebridge_guest::linked::{Budget, CopyValue, Json};
    use snakepit_guest::{CleanupResult, TransportConfig};

    fn object(fields: &[(&str, Json)]) -> Json {
        Json::Object(fields.iter().map(|(k, v)| ((*k).to_owned(), v.clone())).collect())
    }
    fn text(s: &str) -> Json { Json::String(s.to_owned()) }

    #[test]
    fn copied_values_cross_public_packages_and_share_one_cumulative_budget() {
        let mut budget = Budget::new(4, 16, 4).unwrap();
        let (first, raw) = 23_i64.write(&mut budget).unwrap();
        assert!(raw.is_empty());
        assert_eq!(snakepit_wire::value(&first, false), Ok(()));
        assert_eq!(i64::read(&first, &raw, &mut budget), Ok(23));
        assert!(1_i64.write(&mut budget).is_err());
        assert_eq!(CleanupResult::Complete.to_wire(), object(&[("state", text("complete"))]));
    }

    #[test]
    fn public_codec_and_transport_identity_are_usable_without_private_crates() {
        let principal = object(&[("kind", text("local_host")), ("subject", text("package-consumer")),
            ("tenant", Json::Null), ("delegation_id", Json::Null)]);
        let transport = TransportConfig::managed("fixture".to_owned(), principal.clone()).unwrap();
        assert_eq!(transport.principal_policies.get("fixture"), Some(&principal));
        let epoch = text(&"1".repeat(32));
        let fence = object(&[("worker_id", text("worker")), ("authority_id", text("host")),
            ("authority_epoch", epoch.clone()), ("domain_epoch", epoch.clone()),
            ("session_id", text(&"2".repeat(32))), ("incarnation_id", epoch), ("custody_ref", Json::Null)]);
        let request = object(&[("protocol", Json::from(4)), ("kind", text("request")),
            ("method", text("close")), ("delivery_seq", text("1")),
            ("call_id", text(&"3".repeat(32))), ("body", object(&[("fence", fence)]))]);
        let encoded = snakepit_wire::encode(&request, &[]).unwrap();
        let (decoded, bytes) = snakepit_wire::decode(&encoded, false, None).unwrap();
        assert_eq!(decoded, request);
        assert!(bytes.is_empty());
    }
}
