import copy
import unittest
from unittest.mock import patch
from snakepit_guest import decode, encode
from snakepit_guest.context import Complete, Unresolved, Refused, cleanup_result
from snakepit_guest.driver import run, _Owned, _normal_error
from support import DESCRIPTOR, CONFIG, FENCE, hello, packet, invocation, Handler, MemoryIO


class Driver(unittest.TestCase):
    def session(self, data, *, handler=None, io=None, now=lambda:1):
        events=[]; owner=_Owned()
        def factory(context):
            events.append("factory")
            return handler(context,events) if handler else Handler(context,events)
        io=io or MemoryIO(data)
        with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32):
            try:
                result=run(DESCRIPTOR,factory,io,config=CONFIG,process_origin=0,incarnation="5"*32,
                           readiness_end=10,now=now,owned=owner)
                return result,events,io,owner
            except BaseException:
                owner.close()
                raise

    def test_factory_after_validated_hello_and_before_ready(self):
        result,events,io,owner=self.session(hello()+packet("close",dict(fence=FENCE),1))
        self.assertEqual(events,["factory","close"])
        self.assertEqual(result[0].cleanup,Complete())
        self.assertEqual(io.frames()[0]["body"]["fence"],FENCE)
        with self.assertRaises(TypeError):owner.handler.context.fence["worker_id"]="mutated"
        with self.assertRaises(TypeError):owner.handler.context.limits["scopes"]=500

    def test_worker_utf8_byte_boundaries_before_factory(self):
        for worker in ("w", "a"*128, "a"*129, "a"*256, "é"*128, "é"*64+"a"):
            _,events,_,_=self.session(hello(worker_id=worker)+packet("close",dict(fence=dict(FENCE,worker_id=worker)),1))
            self.assertEqual(events,["factory","close"])
        for worker in ("", "a"*257, "é"*129):
            events=[]
            with self.assertRaises(ValueError):
                run(DESCRIPTOR,lambda c:events.append("factory"),MemoryIO(hello(worker_id=worker)),
                    config=CONFIG,process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1)
            self.assertEqual(events,[])

    def test_exact_integer_limits_refuse_float_and_boolean_before_factory(self):
        for invalid in (True,8388608.0):
            limits=dict(DESCRIPTOR.supported_limits,frame_bytes=invalid);events=[]
            with self.assertRaises(ValueError):
                run(DESCRIPTOR,lambda c:events.append("factory"),MemoryIO(hello(limits=limits)),
                    config=CONFIG,process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1)
            self.assertEqual(events,[])

    def test_hello_write_and_eof_cleanup_once_after_construction(self):
        for data,fail,created in ((b"",None,False),(hello(),None,True),(hello(),"hello",True)):
            events=[];owner=_Owned()
            with self.assertRaises((ValueError,OSError,EOFError)):
                run(DESCRIPTOR,lambda c:Handler(c,events),MemoryIO(data,fail=fail),config=CONFIG,
                    process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
            owner.close();owner.close()
            self.assertEqual(events.count("close"),int(created))

    def test_secondary_abort_close_failures_preserve_primary_invalid_result(self):
        class Failing(Handler):
            def abort(self,staged):self.events.append("abort");raise RuntimeError("secondary abort")
            def close_all(self):self.events.append("close");raise RuntimeError("secondary close")
        events=[];owner=_Owned()
        with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises(ValueError):
            run(DESCRIPTOR,lambda c:Failing(c,events,staged=(object(),None)),MemoryIO(hello()+invocation()),
                config=CONFIG,process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
        self.assertEqual(owner.close(),Unresolved("abort_failed"));owner.close()
        self.assertEqual(events.count("abort"),1);self.assertEqual(events.count("close"),1)

    def test_linked_route_qualification_precedes_factory(self):
        from dataclasses import replace
        from snakepit_guest.driver import receive
        self.assertEqual(receive(MemoryIO(hello()), 10, linked=True)["method"], "hello")
        with self.assertRaises(ValueError):
            receive(MemoryIO(hello()), 10, linked=False)
        events = []
        with self.assertRaises(ValueError):
            run(DESCRIPTOR, lambda ctx: events.append("factory"), MemoryIO(hello()),
                config=replace(CONFIG, qualified_linked_custody=False), process_origin=0,
                incarnation="5"*32, readiness_end=10, now=lambda:1)
        self.assertEqual(events, [])

    def test_wrong_identity_profile_principal_and_version_precede_factory(self):
        for value in (hello(release_id="c"*64),hello(codec_version=4),hello(access_profile="trusted_dynamic"),
                      hello(session_principal=dict(kind="authenticated",subject="wrong",tenant=None,delegation_id=None))):
            events=[]
            with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises(ValueError):
                run(DESCRIPTOR,lambda context:events.append("factory"),MemoryIO(value),config=CONFIG,
                    process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1)
            self.assertEqual(events,[])

    def test_constrained_service_refuses_reflection_and_control_before_handler_effects(self):
        from dataclasses import replace
        limits = dict(DESCRIPTOR.supported_limits, payload_handles=0, live_handles=0, scopes=0)
        descriptor = replace(DESCRIPTOR, allowed_access_profiles=("constrained_service",),
                             capabilities=dict(copied=True, serial=True, scoped_buffer=False), supported_limits=limits)
        initial = hello(access_profile="constrained_service", required_capabilities=["copied", "serial"], limits=limits)
        operations = [dict(namespace=namespace, name="call", ref=None, payload=dict(type="null"))
                      for namespace in ("snakebridge.python/2", "snakepit.resource", "unapproved", "app.fixture/1")]
        data = initial + b"".join(invocation(index+1, str(index), operation=op) for index,op in enumerate(operations))
        data += packet("close", dict(fence=FENCE), 5)
        events = []
        io = MemoryIO(data)
        with patch("snakepit_guest.driver.secrets.token_hex", return_value="4"*32):
            run(descriptor, lambda context: Handler(context, events), io, config=CONFIG,
                process_origin=0, incarnation="5"*32, readiness_end=10, now=lambda:1)
        self.assertEqual(events, ["prepare", "invoke", "commit", "close"])
        frames = io.frames()
        self.assertEqual([reply["body"]["dispatch"] for reply in frames[1:4]], ["not_dispatched"]*3)
        self.assertEqual(frames[4]["body"]["outcome"]["status"], "completed")

    def test_fragmentation_and_partial_writes_preserve_one_frame(self):
        io=MemoryIO(hello()+invocation()+packet("close",dict(fence=FENCE),2),fragment=3)
        _,events,io,_=self.session(b"",io=io)
        self.assertEqual(events,["factory","prepare","invoke","commit","close"])
        self.assertEqual([v["method"] for v in io.frames()],["hello","invoke","close"])

    def test_delivery_duplicate_gap_and_stale_fence_do_not_invoke_twice(self):
        for second in (invocation(),invocation(3,"second"),packet("invoke",dict(fence=dict(FENCE,session_id="9"*32)),2)):
            events=[]
            def factory(ctx):events.append("factory");return Handler(ctx,events)
            owner=_Owned()
            with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises(ValueError):
                run(DESCRIPTOR,factory,MemoryIO(hello()+invocation()+second),config=CONFIG,
                    process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
            owner.close()
            self.assertEqual(events.count("invoke"),1)

    def test_known_attempt_reuse_is_pre_effect_refusal(self):
        _,events,io,_=self.session(hello()+invocation()+invocation(2)+packet("close",dict(fence=FENCE),3))
        self.assertEqual(events.count("invoke"),1)
        self.assertEqual(io.frames()[2]["body"]["error"]["code"],"attempt_identity_reused")

    def test_legitimate_next_call_after_foreign_error_uses_new_attempt(self):
        def handler(ctx,events):return Handler(ctx,events,staged=(dict(type="null"),_normal_error("foreign_error")))
        _,events,io,_=self.session(hello()+invocation()+invocation(2,"fresh")+packet("close",dict(fence=FENCE),3),handler=handler)
        self.assertEqual(events.count("invoke"),2)
        self.assertEqual(io.frames()[2]["body"]["outcome"]["status"],"completed")

    def test_pre_effect_refused_does_not_become_completion(self):
        class Deny(Handler):
            def prepare(self,op,scope):raise Refused(_normal_error("operation_not_admitted"))
        _,events,io,_=self.session(hello()+invocation()+packet("close",dict(fence=FENCE),2),handler=lambda c,e:Deny(c,e))
        self.assertNotIn("invoke",events)
        self.assertEqual(io.frames()[1]["body"]["dispatch"],"not_dispatched")

    def test_payload_aggregate_is_checked_before_prepare(self):
        malformed=invocation(operation=dict(namespace="test",name="call",ref=None,
                     payload=dict(type="list",value=[dict(type="null")]*10000)))
        events=[]
        with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises(ValueError):
            run(DESCRIPTOR,lambda c:Handler(c,events),MemoryIO(hello()+malformed),config=CONFIG,
                process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1)
        self.assertNotIn("prepare",events)

    def test_encode_or_commit_failure_aborts_once_and_closes_once(self):
        for failing,staged in (("commit",None),(None,(object(),None))):
            owner=_Owned();events=[]
            with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises((ValueError,RuntimeError)):
                run(DESCRIPTOR,lambda c:Handler(c,events,fail=failing,staged=staged),MemoryIO(hello()+invocation()),
                    config=CONFIG,process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
            owner.close();owner.close()
            self.assertEqual(events.count("abort"),1);self.assertEqual(events.count("close"),1)

    def test_lost_delivery_after_commit_never_aborts_committed_resources(self):
        events=[];owner=_Owned()
        with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32),self.assertRaises(OSError):
            run(DESCRIPTOR,lambda c:Handler(c,events),MemoryIO(hello()+invocation(),fail="invoke"),config=CONFIG,
                process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
        owner.close()
        self.assertEqual(events,["prepare","invoke","commit","close"])

    def test_cleanup_failure_is_cached_and_encoded_without_truthiness(self):
        for result in (Unresolved("finalizer_failed"),None,True,{},1):
            with self.subTest(result=result):
                owner=_Owned();events=[]
                class Closing(Handler):
                    def close_all(self):self.action("close");return result
                io=MemoryIO(hello()+packet("close",dict(fence=FENCE),1))
                with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32):
                    termination,_=run(DESCRIPTOR,lambda c:Closing(c,events),io,config=CONFIG,
                        process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1,owned=owner)
                self.assertEqual(termination.cleanup,cleanup_result(result))
                self.assertEqual(owner.close(),termination.cleanup)
                self.assertEqual(events,["close"])
                self.assertEqual(io.frames()[1]["body"]["cleanup"],termination.cleanup.to_wire())

    def test_same_hello_is_idempotent_before_positive_sequence_only(self):
        _,events,io,_=self.session(hello()+hello()+packet("close",dict(fence=FENCE),1))
        self.assertEqual(events.count("factory"),1)
        self.assertEqual(io.frames()[0]["body"]["fence"],io.frames()[1]["body"]["fence"])
        with self.assertRaises(ValueError):self.session(hello()+invocation()+hello())

    def test_no_trailing_eof_wait_after_close_reply(self):
        io=MemoryIO(hello()+packet("close",dict(fence=FENCE),1)+b"unread peer data")
        self.session(b"",io=io)
        self.assertEqual(io.input.read(),b"unread peer data")

    def test_close_resources_precede_success_reply(self):
        events=[]
        class ObservedIO(MemoryIO):
            def write(self, data, end):
                if decode(bytes(data))["method"] == "close":
                    events.append("close_reply")
                return super().write(data, end)
        io=ObservedIO(hello()+packet("close",dict(fence=FENCE),1))
        with patch("snakepit_guest.driver.secrets.token_hex",return_value="4"*32):
            result,_=run(DESCRIPTOR,lambda context:Handler(context,events),io,config=CONFIG,
                process_origin=0,incarnation="5"*32,readiness_end=10,now=lambda:1)
        self.assertEqual(result.cleanup,Complete())
        self.assertEqual(events,["close","close_reply"])
