//! Installed managed SDK2 guest with a private finite causal Q-19 barrier.
use std::{fs, io::{Read, Write}, net::{IpAddr, SocketAddr, TcpStream}, time::{Duration, Instant}};
use serde_json::{json, Value};
use serde::{Deserialize, Deserializer, de::{self, MapAccess, SeqAccess, Visitor}};
use sha2::{Digest, Sha256};
use snakepit_guest::{CleanupResult, GuestDescriptor, HandlerError, HandlerResult, SessionContext, TransportConfig, TerminationReason};
use snakepit_wire::Handler;

fn hash(bytes: &[u8]) -> String { format!("{:x}", Sha256::digest(bytes)) }
// The configuration boundary preserves duplicate object keys until rejection.
// It is not the permissive Value deserializer used for already-decoded data.
struct Unique(Value);
impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct JsonVisitor;
        impl<'de> Visitor<'de> for JsonVisitor {
            type Value = Unique;
            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("bounded JSON with unique object keys")
            }
            fn visit_unit<E: de::Error>(self) -> Result<Unique, E> { Ok(Unique(Value::Null)) }
            fn visit_bool<E: de::Error>(self, value: bool) -> Result<Unique, E> { Ok(Unique(Value::Bool(value))) }
            fn visit_i64<E: de::Error>(self, value: i64) -> Result<Unique, E> { Ok(Unique(Value::from(value))) }
            fn visit_u64<E: de::Error>(self, value: u64) -> Result<Unique, E> { Ok(Unique(Value::from(value))) }
            fn visit_f64<E: de::Error>(self, value: f64) -> Result<Unique, E> {
                serde_json::Number::from_f64(value).map(|n| Unique(Value::Number(n)))
                    .ok_or_else(|| E::custom("nonfinite JSON number"))
            }
            fn visit_str<E: de::Error>(self, value: &str) -> Result<Unique, E> { Ok(Unique(Value::String(value.to_owned()))) }
            fn visit_string<E: de::Error>(self, value: String) -> Result<Unique, E> { Ok(Unique(Value::String(value))) }
            fn visit_seq<A: SeqAccess<'de>>(self, mut items: A) -> Result<Unique, A::Error> {
                let mut values = Vec::new();
                while let Some(Unique(value)) = items.next_element()? {
                    if values.len() == 4096 { return Err(de::Error::custom("configuration sequence bound")); }
                    values.push(value);
                }
                Ok(Unique(Value::Array(values)))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut items: A) -> Result<Unique, A::Error> {
                let mut values = serde_json::Map::new();
                while let Some((key, Unique(value))) = items.next_entry::<String, Unique>()? {
                    if values.len() == 4096 || values.insert(key, value).is_some() {
                        return Err(de::Error::custom("duplicate or oversized configuration object"));
                    }
                }
                Ok(Unique(Value::Object(values)))
            }
        }
        deserializer.deserialize_any(JsonVisitor)
    }
}
fn exact(value: &Value, keys: &[&str]) {
    let fields = value.as_object().expect("closed configuration object");
    assert_eq!(fields.len(), keys.len(), "unknown or missing configuration field");
    assert!(keys.iter().all(|key| fields.contains_key(*key)));
}
fn configuration(path: &std::ffi::OsStr) -> (Vec<u8>, Value) {
    let path = std::path::Path::new(path);
    assert!(path.is_absolute(), "absolute approved configuration");
    let info = fs::symlink_metadata(path).expect("configuration metadata");
    assert!(info.is_file() && info.len() <= 65536, "bounded regular configuration");
    #[cfg(windows)] {
        use std::os::windows::fs::MetadataExt;
        assert_eq!(info.file_attributes() & 1024, 0, "linked configuration");
    }
    let mut raw = Vec::new();
    fs::File::open(path).expect("approved configuration").take(65537)
        .read_to_end(&mut raw).expect("bounded configuration read");
    assert_eq!(raw.len() as u64, info.len(), "configuration changed during read");
    assert!(raw.len() <= 65536);
    let mut decoder = serde_json::Deserializer::from_slice(&raw);
    let Unique(value) = Unique::deserialize(&mut decoder).expect("unique configuration JSON");
    decoder.end().expect("trailing configuration data");
    exact(&value, &["schema", "descriptor", "principal", "barrier", "target"]);
    assert_eq!(value["schema"], "snakepit.foundation.native-renewal.config/1");
    exact(&value["barrier"], &["address", "port", "token"]);
    let address: IpAddr = value["barrier"]["address"].as_str().expect("numeric address").parse().expect("numeric route");
    assert!(!address.is_unspecified() && !address.is_multicast());
    assert!(value["barrier"]["port"].as_u64().filter(|p| (1..=65535).contains(p)).is_some());
    let token = value["barrier"]["token"].as_str().expect("barrier token");
    assert!(token.len() == 64 && token.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)));
    (raw, value)
}

fn target() -> String {
    let arch = if cfg!(target_arch="x86_64") { "x86_64" } else if cfg!(target_arch="aarch64") { "aarch64" } else { panic!("unsupported target") };
    let system = if cfg!(target_os="windows") { "-pc-windows-msvc" } else if cfg!(target_os="linux") { "-unknown-linux-gnu" } else { panic!("unsupported OS") };
    #[cfg(windows)] {
        use windows_sys::Win32::System::Threading::{GetCurrentProcess, IsWow64Process2};
        let (mut process,mut native)=(0u16,0u16);
        // SAFETY: current-process pseudo handle and two writable scalar outputs.
        assert_ne!(unsafe{IsWow64Process2(GetCurrentProcess(),&mut process,&mut native)},0);
        assert_eq!(process,0,"emulated Windows process is not native evidence");
        assert!(matches!((arch,native),("x86_64",0x8664)|("aarch64",0xaa64)));
    }
    #[cfg(target_os="linux")] {
        let mut header=[0u8;64];fs::File::open("/proc/self/exe").unwrap().read_exact(&mut header).unwrap();
        assert_eq!(&header[..6],b"\x7fELF\x02\x01");
        let machine=u16::from_le_bytes([header[18],header[19]]);
        // SAFETY: uname writes one correctly sized live utsname; read C strings
        // only after success and while that original output remains allocated.
        let mut uname=std::mem::MaybeUninit::<libc::utsname>::uninit();
        assert_eq!(unsafe{libc::uname(uname.as_mut_ptr())},0);
        let uname=unsafe{uname.assume_init()};
        let kernel=unsafe{std::ffi::CStr::from_ptr(uname.machine.as_ptr())}.to_str().unwrap();
        let release=unsafe{std::ffi::CStr::from_ptr(uname.release.as_ptr())}.to_str().unwrap();
        assert!(!release.to_ascii_lowercase().contains("microsoft"));
        assert!(matches!((arch,kernel,machine),("x86_64","x86_64",62)|("aarch64","aarch64",183)));
    }
    format!("{arch}{system}")
}
fn left(end:Instant) -> Duration { end.checked_duration_since(Instant::now()).filter(|d| !d.is_zero()).expect("original barrier deadline") }
struct Foreign { config:Value, config_hash:String, context:SessionContext, used:bool }
impl Handler for Foreign {
    fn invoke(&mut self, request:&Value, raw:&[u8], budget:u64) -> HandlerResult<(Value,Vec<u8>)> {
        let op=&request["operation"];
        if !request["scope"].is_null() || op["namespace"]!="app.native-renewal/1" || op["name"]!="hold" || self.used || !raw.is_empty() {
            return Err(HandlerError::Refused(json!({"code":"unapproved_operation","message":"","details":{"type":"map","value":[]}})));
        }
        let marker=op["payload"]["value"].as_str().filter(|m|m.len()==32).expect("copied marker");
        assert_eq!(op["payload"]["type"], "string");
        self.used=true;
        let end=Instant::now()+Duration::from_millis(budget);
        let barrier=&self.config["barrier"];
        let address:IpAddr=barrier["address"].as_str().expect("numeric address").parse().expect("numeric route");
        assert!(!address.is_unspecified()&&!address.is_multicast());
        let port=barrier["port"].as_u64().filter(|p| (1..=65535).contains(p)).expect("port") as u16;
        let receipt=json!({"schema":"snakepit.foundation.native-renewal.entered/1","language":"rust",
            "target":target(),"pid":std::process::id(),"marker":marker,"fence":self.context.as_value()["fence"],
            "token":barrier["token"],"source_sha256":hash(include_bytes!(concat!(env!("CARGO_MANIFEST_DIR"),"/src/bin/native_renewal.rs"))),
            "executable_sha256":hash(&fs::read(std::env::current_exe().expect("executable")).expect("actual executable")),
            "config_sha256":self.config_hash,"sdk_version":"0.15.0","interpreter":Value::Null,"sdk_files":Value::Null});
        let packet=serde_json::to_vec(&receipt).expect("receipt");assert!(packet.len()<=4096);
        let mut peer=TcpStream::connect_timeout(&SocketAddr::new(address,port),left(end)).expect("entered barrier");
        let mut bytes=(packet.len()as u32).to_be_bytes().to_vec();bytes.extend(packet);
        let mut offset=0;while offset<bytes.len(){peer.set_write_timeout(Some(left(end))).unwrap();let n=peer.write(&bytes[offset..]).unwrap();assert!(n>0);offset+=n;}
        peer.set_read_timeout(Some(left(end))).unwrap();let mut release=[0u8;1];peer.read_exact(&mut release).expect("release");assert_eq!(&release,b"R");
        Ok((op["payload"].clone(),Vec::new()))
    }
    fn commit(&mut self) {}
    fn close(&mut self)->CleanupResult { CleanupResult::Complete }
    fn abort(&mut self)->CleanupResult { CleanupResult::Complete }
}
fn main() {
    let args:Vec<_>=std::env::args_os().collect();assert_eq!(args.len(),2);
    let (raw,config)=configuration(&args[1]);
    assert_eq!(config["target"],target());
    let descriptor=GuestDescriptor::new(config["descriptor"].clone()).expect("descriptor");
    let mut transport=TransportConfig::managed("foundation-controller".into(),config["principal"].clone()).expect("principal");
    transport.bootstrap=true;
    let result=snakepit_guest::serve(descriptor,transport,move|context:SessionContext|Ok(Foreign{config,config_hash:hash(&raw),context,used:false}));
    assert_eq!(result.reason,TerminationReason::Closed);assert_eq!(result.cleanup,CleanupResult::Complete);
}
