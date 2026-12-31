#!/usr/bin/env python3
"""Emit the closed protocol4 JSON projection; PG3 production codecs enforce byte budgets."""
import argparse
import copy
import json
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
ID=dict(type='string',minLength=1,maxLength=256)
NONCE=dict(type='string',pattern='^(?!0{32}$)[0-9a-f]{32}$',minLength=32,maxLength=32)
DIGEST=dict(type='string',pattern='^[0-9a-f]{64}$',minLength=64,maxLength=64)
SEQ=dict(type='string',pattern='^(0|[1-9][0-9]{0,19})$',description='Canonical decimal uint64; semantic maximum 18446744073709551615.')
MS=dict(type='integer',minimum=1,maximum=86400000)
NULL=dict(type='null')
def obj(fields):return dict(type='object',properties=fields,required=list(fields),additionalProperties=False)
def ref(name):return {'$ref':'#/$defs/'+name}
def nullable(value):return {'oneOf':[value,NULL]}
def core(name):return {'$ref':'pit-core.schema.json#/$defs/'+name}
def envelope(method,body,reply=False,status='ok'):
 fields=dict(protocol={'const':4},kind={'const':'reply' if reply else 'request'},method={'const':method},call_id=NONCE,delivery_seq=SEQ,body=body)
 if reply:fields['status']={'const':status}
 return obj(fields)
def schema():
 d={}
 d['CustodyRef']=obj(dict(provider=ID,identity_sha256=DIGEST))
 d['Fence']=obj(dict(worker_id=ID,authority_id=ID,authority_epoch=NONCE,domain_epoch=NONCE,session_id=NONCE,incarnation_id=NONCE,custody_ref=nullable(ref('CustodyRef'))))
 d['Fence']['description']='domain_epoch equals incarnation_id; the host retains the complete original provider identity separately.'
 d['Principal']=obj(dict(kind={'enum':['local_host','authenticated']},subject=ID,tenant=nullable(ID),delegation_id=nullable(ID)))
 d['Capabilities']=obj(dict(copied={'const':True},serial={'const':True},scoped_buffer={'type':'boolean'}))
 caps=dict(frame_bytes=8388608,wire_nodes=131072,wire_depth=112,metadata_field_bytes=1048576,metadata_total_bytes=2097152,value_bytes=1048576,value_nodes=10000,value_depth=32,argument_slots=64,payload_handles=64,live_handles=1024,scopes=4096,release_batch_handles=32)
 d['Limits']=obj({k:dict(type='integer',minimum=0 if k in ('payload_handles','live_handles','scopes') else 1,maximum=v) for k,v in caps.items()})
 d['Limits']['description']='Intersect supported and requested limits. Linked defaults live_handles32/scopes1. Copied-only selects payload_handles/live_handles/scopes0. Enforce cumulative semantic and preallocation wire bounds.'
 d['Grant']=obj(dict(mode={'enum':['linked','managed_lease','fixed']},grant_ms=MS,ttl_ms=nullable(dict(type='integer',minimum=3000,maximum=300000)),hard_ms=MS,cleanup_reserve_ms=MS))
 d['Grant']['description']='cleanup_reserve_ms < grant_ms. managed_lease grant equals ttl; other modes require null ttl. Hard elapsed age starts before bootstrap and factory.'
 d['Cleanup']={'oneOf':[obj(dict(state={'const':'complete'})),obj(dict(state={'const':'unresolved'},reason_code={'enum':['finalizer_failed','abort_failed','handler_invalid','handler_panic','cleanup_unknown']}))]}
 d['Trace']=copy.deepcopy(json.loads((ROOT/'contracts/pit-core.schema.json').read_text())['$defs']['Trace'])
 d['Trace']['properties'].update(trace_flags={'const':'00'},tracestate=NULL,metadata=core('MapValue'))
 d['Trace']['description']='At most64 scalar labels and4096 semantic bytes; IDs are correlation, never authority.'
 d['GuestRequest']=obj(dict(request_id=ID,attempt_id=ID,budget_ms=MS,scope=nullable(core('Scope')),trace=ref('Trace'),operation=core('Operation')))
 d['GuestOutcome']=obj(dict(status={'const':'completed'},request_id=ID,attempt_id=ID,trace=ref('Trace'),value=core('Value'),error=nullable(core('Error')),worker=NULL,result_validity={'const':'unchecked'},resource_safety={'const':'unassessed'}))
 d['GuestOutcome']['description']='Foreign error and non-null result are mutually exclusive. Error details <=16384 semantic bytes,256 nodes,depth8.'
 common=dict(client_id=NONCE,release_id=DIGEST,deployment_sha256=DIGEST,codec_version={'const':3},access_profile={'enum':['contract_bound','constrained_service','trusted_dynamic']},session_principal=ref('Principal'),limits=ref('Limits'),session_grant=ref('Grant'),launch_proof=nullable(DIGEST))
 h=dict(common,worker_id=ID,authority_id=ID,authority_epoch=NONCE,required_capabilities={'type':'array','items':{'enum':['copied','scoped_buffer','serial']},'uniqueItems':True,'minItems':2,'maxItems':3},custody_ref=nullable(ref('CustodyRef')))
 d['hello_Request']=envelope('hello',obj(h));d['hello_Request']['properties']['delivery_seq']={'const':'0'}
 d['hello_Success']=envelope('hello',obj(dict(common,fence=ref('Fence'),capabilities=ref('Capabilities'),grant_remaining_ms=MS,hard_remaining_ms=MS)),True);d['hello_Success']['properties']['delivery_seq']={'const':'0'}
 for method,body,result in [('invoke',obj(dict(fence=ref('Fence'),request=ref('GuestRequest'))),obj(dict(fence=ref('Fence'),outcome=ref('GuestOutcome')))),('renew',obj(dict(fence=ref('Fence'),renewal_seq=SEQ)),obj(dict(fence=ref('Fence'),renewal_seq=SEQ,lease_ms=dict(type='integer',minimum=3000,maximum=300000),grant_remaining_ms=MS,hard_remaining_ms=MS))),('close',obj(dict(fence=ref('Fence'))),obj(dict(fence=ref('Fence'),cleanup=ref('Cleanup'))))]:
  d[method+'_Request']=envelope(method,body);d[method+'_Success']=envelope(method,result,True)
 d['Failure']=envelope('',obj(dict(fence=nullable(ref('Fence')),dispatch={'enum':['not_dispatched','possibly_dispatched']},error=core('Error'))),True,'error');d['Failure']['properties']['method']={'enum':['hello','invoke','renew','close']}
 d['GuestDescriptor']=obj(dict(release_id=DIGEST,deployment_sha256=DIGEST,codec_version={'const':3},guest_protocol={'const':4},allowed_access_profiles={'type':'array','items':common['access_profile'],'uniqueItems':True,'minItems':1,'maxItems':3},capabilities=ref('Capabilities'),supported_limits=ref('Limits'),configured_hard_ms=MS,session_principal_policy_ref=ID))
 d['SessionContext']=obj(dict(fence=ref('Fence'),release_id=DIGEST,deployment_sha256=DIGEST,codec_version={'const':3},guest_protocol={'const':4},access_profile=common['access_profile'],session_principal=ref('Principal'),capabilities=ref('Capabilities'),limits=ref('Limits')))
 return {'$schema':'https://json-schema.org/draft/2020-12/schema','title':'Snakepit guest protocol4 / SDK2','description':'Closed semantic JSON projection of PG3 codec3. Byte, canonical ordering, exact correlation and cumulative allocation budgets are additionally enforced by all production codecs. No cancel/settlement/replay grammar.','$defs':d,'oneOf':[ref(m+'_'+kind) for m in ('hello','invoke','renew','close') for kind in ('Request','Success')]+[ref('Failure')]}
def main():
 p=argparse.ArgumentParser();p.add_argument('--check',action='store_true');a=p.parse_args();path=ROOT/'contracts/pit-guest.schema.json';data=json.dumps(schema(),indent=2,ensure_ascii=False)+'\n'
 if a.check:
  if path.read_text()!=data:raise SystemExit('stale protocol schema')
 else:path.write_text(data)
if __name__=='__main__':main()
