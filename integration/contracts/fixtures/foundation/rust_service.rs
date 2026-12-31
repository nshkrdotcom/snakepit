//! Fresh external service consuming the public SDK from verified .crate files.
use std::{fs::{self,OpenOptions},io::{self,Read,Write},path::PathBuf};
use serde_json::{json,Value};
use snakepit_guest::{CleanupResult,CleanupReason,GuestDescriptor,HandlerError,HandlerResult,
    Route,SessionContext,TlsConfig,TlsRole,TransportConfig};
use snakepit_wire::Handler;

fn mark(path:&PathBuf,kind:&str,value:Value) {
    let line=serde_json::to_vec(&json!({"kind":kind,"pid":std::process::id(),"value":value})).expect("fixture JSON");
    assert!(line.len()<=4096);
    let mut file=OpenOptions::new().create(true).append(true).open(path).expect("effect journal");
    file.write_all(&line).expect("effect record");file.write_all(b"\n").expect("record boundary");file.sync_all().expect("durable effect");
}
struct Foreign { journal:PathBuf, unresolved:bool, signal_commit:bool }
impl Handler for Foreign {
    fn invoke(&mut self,request:&Value,raw:&[u8],budget:u64)->HandlerResult<(Value,Vec<u8>)> {
        let operation=&request["operation"];
        if !request["scope"].is_null() || operation["namespace"]!="app.foundation/1" || !matches!(operation["name"].as_str(),Some("echo"|"hold"|"fail"|"invalid")) {
            return Err(HandlerError::Refused(json!({"code":"unapproved_operation","message":"","details":{"type":"map","value":[]}})));
        }
        mark(&self.journal,"effect",json!({"budget_positive":budget>0}));
        match operation["name"].as_str().unwrap() {
            "hold" => {self.signal_commit=true;io::stdout().write_all(b"PEFX").unwrap();io::stdout().flush().unwrap();let mut next=[0u8;1];io::stdin().read_exact(&mut next).unwrap();assert_eq!(&next,b"R");},
            "fail" => return Err(HandlerError::Foreign("selected actual foreign exception".into())),
            "invalid" => return Ok((json!({"type":"unsupported"}),Vec::new())),
            _ => {}
        }
        Ok((operation["payload"].clone(),raw.to_vec()))
    }
    fn commit(&mut self){mark(&self.journal,"committed",Value::Null);if self.signal_commit{io::stdout().write_all(b"PCOM").unwrap();io::stdout().flush().unwrap();self.signal_commit=false;}}
    fn abort(&mut self)->CleanupResult{mark(&self.journal,"aborted",Value::Null);CleanupResult::Complete}
    fn close(&mut self)->CleanupResult{mark(&self.journal,"closed",Value::Null);if self.unresolved{CleanupResult::Unresolved(CleanupReason::FinalizerFailed)}else{CleanupResult::Complete}}
}
fn bytes(value:&Value)->Vec<u8>{let b=fs::read(value.as_str().expect("approved file")).expect("read approved fixture file");assert!(b.len()<=262144);b}
fn main(){
    let args:Vec<_>=std::env::args_os().collect();assert_eq!(args.len(),2);
    let raw=fs::read(&args[1]).expect("fixture configuration");assert!(raw.len()<=65536);
    let input:Value=serde_json::from_slice(&raw).expect("fixture JSON");
    let descriptor=GuestDescriptor::new(input["descriptor"].clone()).expect("static descriptor");
    let cfg=&input["transport"];
    let mut transport=TransportConfig::managed("foundation-controller".into(),cfg["principal_policies"]["foundation-controller"].clone()).expect("principal policy");
    let role=if cfg["role"]=="accept"{TlsRole::Accept}else{TlsRole::Dial};
    let leaf=cfg["peer_leaf_sha256"].as_str().map(|s|{
        assert_eq!(s.len(),64);let mut result=[0u8;32];
        for (i,pair) in s.as_bytes().chunks_exact(2).enumerate(){result[i]=u8::from_str_radix(std::str::from_utf8(pair).unwrap(),16).unwrap();}result
    });
    transport.readiness_ms=cfg["readiness_ms"].as_u64().unwrap();
    transport.route=Route::Tls(TlsConfig{role,address:cfg["address"].as_str().expect("numeric route").into(),
        port:cfg["port"].as_u64().filter(|p|*p<=65535).expect("bounded port")as u16,
        peer_name:cfg["peer_name"].as_str().unwrap().into(),certificates_der:vec![bytes(&cfg["certificate_der"])],
        private_key_der:bytes(&cfg["private_key_der"]),trust_roots_der:vec![bytes(&cfg["trust_der"])],expected_peer_leaf_sha256:leaf});
    let mut blocked_reader:Option<fs::File>=None;
    if input["observe"]=="ready" {
        #[cfg(target_os="linux")] {
            use std::os::fd::{AsFd,IntoRawFd};
            let owned=io::stdout().as_fd().try_clone_to_owned().expect("one-shot observer");
            std::env::set_var("SNAKEPIT_QUALIFICATION_READY",owned.into_raw_fd().to_string());
        }
        #[cfg(windows)] {
            use std::os::windows::io::{AsHandle,IntoRawHandle};
            let owned=io::stdout().as_handle().try_clone_to_owned().expect("one-shot observer");
            std::env::set_var("SNAKEPIT_QUALIFICATION_READY",(owned.into_raw_handle()as usize).to_string());
        }
    }
    if input["observe"]=="blocked" {
        #[cfg(target_os="linux")] {
            use std::os::fd::{FromRawFd,IntoRawFd};
            let mut pair=[-1i32;2];assert_eq!(unsafe{libc::pipe2(pair.as_mut_ptr(),libc::O_CLOEXEC|libc::O_NONBLOCK)},0);
            let reader=unsafe{fs::File::from_raw_fd(pair[0])};let mut writer=unsafe{fs::File::from_raw_fd(pair[1])};
            let mut total=0;loop {match writer.write(b"x") {Ok(1)=>{total+=1;assert!(total<=1_048_576);},Err(e)if e.kind()==io::ErrorKind::WouldBlock=>break,other=>panic!("pipe fill {other:?}")}}
            std::env::set_var("SNAKEPIT_QUALIFICATION_READY",writer.into_raw_fd().to_string());blocked_reader=Some(reader);
        }
        #[cfg(windows)] {
            use std::os::windows::io::{FromRawHandle,IntoRawHandle};
            use windows_sys::Win32::{System::Pipes::CreatePipe,Storage::FileSystem::WriteFile};
            let mut read=std::ptr::null_mut();let mut write=std::ptr::null_mut();
            assert_ne!(unsafe{CreatePipe(&mut read,&mut write,std::ptr::null(),4096)},0);
            let reader=unsafe{fs::File::from_raw_handle(read)};let writer=unsafe{fs::File::from_raw_handle(write)};
            let fill=[b'x';4096];let mut done=0;
            assert_ne!(unsafe{WriteFile(write,fill.as_ptr(),fill.len()as u32,&mut done,std::ptr::null_mut())},0);assert_eq!(done,4096);
            std::env::set_var("SNAKEPIT_QUALIFICATION_READY",(writer.into_raw_handle()as usize).to_string());blocked_reader=Some(reader);
        }
    }
    let journal=PathBuf::from(input["journal"].as_str().unwrap());let record=journal.clone();
    let unresolved=input["cleanup"]!="complete";let factory_failure=input["factory_failure"]==true;
    let repeat_active=input["repeat_active"]==true;
    let active_descriptor=descriptor.clone();let active_transport=transport.clone();
    let result=snakepit_guest::serve(descriptor.clone(),transport.clone(),move|context:SessionContext|{
        mark(&record,"factory_entered",Value::Null);
        if repeat_active {
            let repeated=snakepit_guest::serve(active_descriptor,active_transport,|_:SessionContext|->HandlerResult<Foreign>{
                mark(&record,"second_factory_entered",Value::Null);panic!("active one-use guard entered a second factory")
            });
            mark(&record,"repeat_active",json!({"reason":format!("{:?}",repeated.reason),"cleanup":repeated.cleanup.to_wire()}));
            assert_eq!(repeated.reason,snakepit_guest::TerminationReason::InitializationFailed);
            assert_eq!(repeated.cleanup,CleanupResult::Unresolved(CleanupReason::CleanupUnknown));
        }
        if factory_failure {return Err(HandlerError::Foreign("selected partial factory failure".into()));}
        mark(&record,"constructed",context.fence().clone());Ok(Foreign{journal:record,unresolved,signal_commit:false})
    });
    drop(blocked_reader);
    mark(&journal,"terminated",json!({"reason":format!("{:?}",result.reason),"cleanup":result.cleanup.to_wire()}));
    if input["repeat"]==true {
        let repeated=snakepit_guest::serve(descriptor,transport,|_:SessionContext|->HandlerResult<Foreign>{panic!("one-use guard called a second factory")});
        mark(&journal,"repeat",json!({"reason":format!("{:?}",repeated.reason),"cleanup":repeated.cleanup.to_wire()}));
    }
    let done=serde_json::to_vec(&json!({"reason":format!("{:?}",result.reason),"cleanup":result.cleanup.to_wire()})).unwrap();
    let mut output=io::stdout().lock();output.write_all(b"PDON").unwrap();output.write_all(&(done.len()as u32).to_be_bytes()).unwrap();output.write_all(&done).unwrap();output.flush().unwrap();drop(output);
    let mut end=[0u8;1];io::stdin().read_exact(&mut end).expect("external owner release");assert_eq!(&end,b"E");
}
