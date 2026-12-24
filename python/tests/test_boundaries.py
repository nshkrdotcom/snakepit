import io
import json
import struct
import unittest
from unittest.mock import patch
from snakepit_guest import decode, encode
from snakepit_guest.driver import run


def raw_frame(value):
    data = json.dumps(value, ensure_ascii=True, separators=(',', ':')).encode()
    return struct.pack('>II', len(data) + 4, len(data)) + data


class Boundaries(unittest.TestCase):
    def test_arbitrary_map_is_not_a_frame_root(self):
        with self.assertRaises(ValueError):
            decode(raw_frame({'x': 1}))

    def test_typed_extra_field_is_rejected(self):
        with self.assertRaises(ValueError):
            decode(raw_frame({'type': 'null', 'extra': 1}))

    def test_typed_surrogate_is_rejected(self):
        with self.assertRaises(ValueError):
            decode(raw_frame({'type': 'string', 'value': '\ud800'}))

    def test_root_encoder_validates_same_grammar(self):
        with self.assertRaises(ValueError):
            encode({'x': 1})

    def test_metadata_integer_domain_is_bounded(self):
        value = {'protocol': 2, 'kind': 'request', 'method': 'invoke',
                 'call_id': '1' * 32, 'body': {'unbounded': 2**80}}
        with self.assertRaises(ValueError):
            decode(raw_frame(value))

    def test_bad_hello_cleans_constructed_handler(self):
        class Handler:
            closed = 0
            def close_all(self):
                self.closed += 1
        handler = Handler()
        with self.assertRaises(ValueError):
            run(handler, io.BytesIO(b''), io.BytesIO())
        self.assertEqual(handler.closed, 1)

    def test_close_resources_precede_success_reply(self):
        events = []
        class Handler:
            def describe(self): return ('r', 'a' * 64)
            def close_all(self): events.append('closed')
        class Sink(io.BytesIO):
            def write(self, data):
                if decode(bytes(data), linked=True).get('method') == 'close':
                    events.append('close_reply')
                return super().write(data)
        session = dict(worker_id='w', authority_epoch='2'*32, domain_epoch='3'*32,
                       session_id='4'*32, incarnation_id='5'*32)
        hello = dict(client_id='1'*32, worker_id='w', authority_epoch='2'*32,
                     domain_epoch='3'*32, release_id='r', deployment_sha256='a'*64,
                     session_lifetime='linked', session_ttl_ms=None,
                     max_frame_bytes=8388608, required_capabilities=['copied','scoped_buffer','serial'])
        request = lambda method, body: raw_frame(dict(protocol=2,kind='request',method=method,call_id='6'*32,body=body))
        with patch('snakepit_guest.driver.secrets.token_hex', side_effect=['4'*32,'5'*32]):
            run(Handler(),io.BytesIO(request('hello',hello)+request('close',session)),Sink())
        self.assertEqual(events,['closed','close_reply'])

if __name__ == '__main__': unittest.main(verbosity=2)
