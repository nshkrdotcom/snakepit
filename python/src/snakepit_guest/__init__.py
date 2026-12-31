"""Strict serial PG3 (D03 compact binary) guest frames with bounded pre-allocation."""

import math
import re
import struct

FRAME = 8_388_608
META = 1_048_576
CODEC_VERSION = 3
GUEST_PROTOCOL = 4
MAGIC = b"PG3\x00"
MAX_NODES = 131_072
MAX_TEXT_BYTES = 2 * META
MAX_DEPTH = 112
MAX_TYPED_DEPTH = 32
_I64_MIN = -(1 << 63)
_I64_MAX = (1 << 63) - 1
_U64_MIN = 1 << 63
_U64_MAX = (1 << 64) - 1

# Generic / envelope tags
_T_NULL = 0x00
_T_FALSE = 0x01
_T_TRUE = 0x02
_T_I64 = 0x03
_T_U64 = 0x04
_T_F64 = 0x05
_T_STR = 0x06
_T_LIST = 0x07
_T_OBJ = 0x08

# Compact typed guest value tags
_V_NULL = 0x10
_V_FALSE = 0x11
_V_TRUE = 0x12
_V_I64 = 0x13
_V_U64 = 0x14
_V_BIGINT = 0x15
_V_F64 = 0x16
_V_STR = 0x17
_V_BYTES = 0x18
_V_LIST = 0x19
_V_MAP = 0x1A
_V_HANDLE = 0x1B
_V_EXT = 0x1C
_V_SLOTS = 0x1D

_PACK_U32 = struct.Struct(">I").pack
_PACK_I64 = struct.Struct(">q").pack
_PACK_U64 = struct.Struct(">Q").pack
_PACK_F64 = struct.Struct(">d").pack
_UNPACK_U32 = struct.Struct(">I").unpack_from
_UNPACK_I64 = struct.Struct(">q").unpack_from
_UNPACK_U64 = struct.Struct(">Q").unpack_from
_UNPACK_F64 = struct.Struct(">d").unpack_from

METHODS = frozenset(("hello", "invoke", "renew", "close"))
_INTEGER = re.compile(r"(?:0|-?[1-9][0-9]*)\Z")
_HEX_ID = re.compile(r"[0-9a-f]{32}\Z")
_SLOT_IDENT = re.compile(r"[a-zA-Z_][a-zA-Z_0-9]{0,63}\Z")
_HANDLE_FIELDS = frozenset((
    "authority_id", "authority_epoch", "domain_id", "domain_epoch",
    "scope_id", "scope_generation", "owner_id", "id", "kind",
))


def require(condition):
    if not condition:
        raise ValueError("invalid guest frame")


def text(value, maximum=META, minimum=0):
    if type(value) is not str:
        return False
    try:
        return minimum <= len(value.encode("utf-8")) <= maximum
    except UnicodeEncodeError:
        return False


def identity(value):
    return type(value) is str and _HEX_ID.fullmatch(value) is not None and value != "0" * 32


def _utf8(value, maximum=META, minimum=0):
    if type(value) is not str:
        raise ValueError("expected string")
    try:
        raw = value.encode("utf-8")
    except UnicodeEncodeError as exc:
        raise ValueError("invalid utf-8") from exc
    if not (minimum <= len(raw) <= maximum):
        raise ValueError("string length")
    return raw


def _valid_slots(value):
    if type(value) is not dict or value.get("type") != "slots" or set(value) != {"type", "value"}:
        return False
    pairs = value["value"]
    if type(pairs) is not list or len(pairs) > 64:
        return False
    prev = None
    for pair in pairs:
        if type(pair) is not list or len(pair) != 2:
            return False
        name, item = pair
        if type(name) is not str or _SLOT_IDENT.fullmatch(name) is None:
            return False
        if prev is not None and name <= prev:
            return False
        try:
            typed(item)
        except ValueError:
            return False
        prev = name
    return True


def _is_typed(value):
    try:
        typed(value)
        return True
    except ValueError:
        return False


def typed(value, *, handles=True, depth=0):
    """Validate the wire Value grammar, independently of profile capabilities."""
    require(depth <= MAX_TYPED_DEPTH and type(value) is dict and type(value.get("type")) is str)
    kind = value["type"]
    if kind == "null":
        require(set(value) == {"type"})
        return
    if kind == "extension":
        require(set(value) == {"type", "namespace", "name", "value"})
        require(text(value["namespace"], 256, 1) and text(value["name"], 256, 1))
        typed(value["value"], handles=handles, depth=depth + 1)
        return
    require(set(value) == {"type", "value"})
    child = value["value"]
    if kind == "boolean":
        require(type(child) is bool)
    elif kind == "integer":
        require(text(child, 4096, 1) and _INTEGER.fullmatch(child) is not None)
    elif kind == "float":
        require(type(child) is float and math.isfinite(child))
    elif kind == "string":
        require(text(child))
    elif kind == "bytes":
        require(type(child) is bytes and len(child) <= META)
    elif kind == "list":
        require(type(child) is list and len(child) <= 10_000)
        for item in child:
            typed(item, handles=handles, depth=depth + 1)
    elif kind == "map":
        require(type(child) is list and len(child) <= 10_000)
        seen = set()
        for pair in child:
            require(type(pair) is list and len(pair) == 2 and text(pair[0]))
            require(pair[0] not in seen)
            seen.add(pair[0])
            typed(pair[1], handles=handles, depth=depth + 1)
    elif kind == "handle":
        require(handles and type(child) is dict and set(child) == _HANDLE_FIELDS)
        require(all(text(child[k], 256, 1) for k in ("authority_id", "domain_id", "owner_id", "kind")))
        require(all(identity(child[k]) for k in ("authority_epoch", "domain_epoch", "scope_id", "id")))
        require(type(child["scope_generation"]) is int and 0 <= child["scope_generation"] < 2**32)
    else:
        require(False)


def _portable_budget(value, depth=0, state=None, *, copied=False, limits=None):
    limits = limits or {}
    node_cap, byte_cap, depth_cap = limits.get("value_nodes", 10000), limits.get("value_bytes", META), limits.get("value_depth", MAX_TYPED_DEPTH)
    handle_cap = limits.get("payload_handles", 64)
    if state is None:
        state = [0, 0, 0]
    kind = value["type"]
    child = value.get("value")
    extra = {"boolean": 1, "float": 8}.get(kind, 0)
    if kind == "integer":
        parsed = int(child) if len(child) <= 20 else None
        signed = parsed is not None and _I64_MIN <= parsed <= _I64_MAX
        unsigned = parsed is not None and 0 <= parsed <= _U64_MAX
        extra = 8 if (signed or (copied and unsigned)) else len(child)
    elif kind == "handle":
        require(state[2] < handle_cap)
        state[2] += 1
    elif kind == "string":
        extra = len(child.encode("utf-8"))
    elif kind == "bytes":
        extra = len(child)
    elif kind == "extension":
        extra = len(value["namespace"].encode()) + len(value["name"].encode())
    state[0] += 1
    state[1] += extra
    require(depth <= depth_cap and state[0] <= node_cap and state[1] <= byte_cap)
    if kind == "extension":
        _portable_budget(child, depth + 1, state, copied=copied, limits=limits)
    elif kind == "list":
        for item in child:
            _portable_budget(item, depth + 1, state, copied=copied, limits=limits)
    elif kind == "handle":
        for key, item in child.items():
            state[0] += 2
            state[1] += len(key.encode()) + (8 if type(item) is int else len(item.encode()))
            require(depth + 1 <= depth_cap and state[0] <= node_cap and state[1] <= byte_cap)
    elif kind == "map":
        for key, item in child:
            state[0] += 1
            state[1] += len(key.encode("utf-8"))
            require(depth + 1 <= depth_cap and state[0] <= node_cap and state[1] <= byte_cap)
            _portable_budget(item, depth + 1, state, copied=copied, limits=limits)


def arguments(operation, *, limits=None):
    limits = limits or {}
    payload = operation["payload"]
    require(type(payload) is dict)
    if payload.get("type") != "slots":
        portable(payload, handles=limits.get("payload_handles", 64) > 0, limits=limits)
        return
    require(operation["ref"] is not None and set(payload) == {"type", "value"})
    pairs = payload["value"]
    require(type(pairs) is list and len(pairs) <= limits.get("argument_slots", 64))
    last, state = "", [0, 0, 0]
    for pair in pairs:
        require(type(pair) is list and len(pair) == 2)
        name, item = pair
        require(type(name) is str and name > last and _SLOT_IDENT.fullmatch(name) is not None)
        last = name
        typed(item)
        if item["type"] == "handle":
            require(state[2] < limits.get("payload_handles", 64))
            state[2] += 1
        else:
            _portable_budget(item, state=state, copied=True, limits=limits)


def portable(value, *, handles=True, limits=None):
    """Validate a semantic value at use, including aggregate Core budgets."""
    typed(value, handles=handles)
    _portable_budget(value, limits=limits)


def error(value):
    require(type(value) is dict and set(value) == {"code", "message", "details"})
    require(text(value["code"], 256, 1) and text(value["message"], 4096))
    details = value["details"]
    require(type(details) is dict and details.get("type") == "map")
    portable(details, handles=False, limits={"value_bytes": 16384, "value_nodes": 256, "value_depth": 8})


def validate_root(message):
    require(type(message) is dict)
    if "type" in message:
        typed(message)
        return
    require(type(message.get("protocol")) is int and message["protocol"] == GUEST_PROTOCOL)
    require(type(message.get("method")) is str and message["method"] in METHODS)
    require(identity(message.get("call_id")))
    seq = message.get("delivery_seq")
    require(type(seq) is str and 1 <= len(seq) <= 20 and
            seq.isascii() and seq.isdecimal() and str(int(seq)) == seq and int(seq) < 2**64)
    common = {"protocol", "kind", "method", "call_id", "delivery_seq", "body"}
    require(type(message.get("body")) is dict)
    if message.get("kind") == "request":
        require(set(message) == common)
    else:
        require(message.get("kind") == "reply" and message.get("status") in ("ok", "error")
                and set(message) == common | {"status"})
        if message["status"] == "error":
            body = message["body"]
            require(set(body) == {"fence", "dispatch", "error"} and body["dispatch"] in ("not_dispatched", "possibly_dispatched"))
            error(body["error"])


def _context(message, linked, request):
    # Route qualification is a trusted decoder context, never a peer choice.
    if message.get("method") == "hello" and message.get("kind") == "request":
        require(linked or message["body"].get("session_grant", {}).get("mode") != "linked")
    if request is not None:
        require(type(request) is dict and all(message.get(k) == request.get(k)
                for k in ("protocol", "method", "call_id", "delivery_seq")))
        if request.get("method") == "hello" and message.get("status") == "ok":
            sent, body = request["body"], message["body"]
            require(all(body.get(k) == sent.get(k) for k in ("client_id", "release_id", "deployment_sha256", "codec_version", "access_profile", "session_principal")))
            require(all(body.get("fence", {}).get(k) == sent.get(k) for k in ("worker_id", "authority_id", "authority_epoch", "custody_ref")))


def encode(value, *, _generic=False, limits=None):
    limits = limits or {}
    frame_limit = limits.get("frame_bytes", FRAME)
    node_limit = limits.get("wire_nodes", MAX_NODES)
    depth_limit = limits.get("wire_depth", MAX_DEPTH)
    text_limit = limits.get("metadata_total_bytes", MAX_TEXT_BYTES)
    field_limit = limits.get("metadata_field_bytes", META)
    if not _generic:
        validate_root(value)
    else:
        require(type(value) is dict and "type" not in value)
    out = bytearray(b"\x00\x00\x00\x00" + MAGIC)
    nodes = 0
    text_bytes = 0

    def charge_nodes(delta):
        nonlocal nodes
        nodes += delta
        if nodes > node_limit:
            raise ValueError("node budget")

    def write_str(s, maximum=META, minimum=0):
        nonlocal text_bytes
        raw = _utf8(s, min(maximum, field_limit), minimum)
        text_bytes += len(raw)
        if text_bytes > text_limit:
            raise ValueError("text budget")
        out.extend(_PACK_U32(len(raw)))
        out.extend(raw)

    def enc_generic(v, depth):
        if depth > depth_limit:
            raise ValueError("depth")
        if v is None:
            charge_nodes(1)
            out.append(_T_NULL)
        elif type(v) is bool:
            charge_nodes(1)
            out.append(_T_TRUE if v else _T_FALSE)
        elif type(v) is int:
            charge_nodes(1)
            if _I64_MIN <= v <= _I64_MAX:
                out.append(_T_I64)
                out.extend(_PACK_I64(v))
            elif _U64_MIN <= v <= _U64_MAX:
                out.append(_T_U64)
                out.extend(_PACK_U64(v))
            else:
                raise ValueError("integer range")
        elif type(v) is float:
            require(math.isfinite(v))
            charge_nodes(1)
            out.append(_T_F64)
            out.extend(_PACK_F64(v))
        elif type(v) is str:
            charge_nodes(1)
            out.append(_T_STR)
            write_str(v)
        elif type(v) is list:
            charge_nodes(1)
            if nodes + len(v) > node_limit:
                raise ValueError("node budget")
            out.append(_T_LIST)
            out.extend(_PACK_U32(len(v)))
            for item in v:
                enc_generic(item, depth + 1)
        elif type(v) is dict:
            if "type" in v:
                if _valid_slots(v):
                    enc_slots(v["value"], depth)
                    return
                if _is_typed(v):
                    enc_typed(v, depth, 0)
                    return
                if v.get("type") == "bytes":
                    raise ValueError("invalid bytes")
            charge_nodes(1)
            if nodes + len(v) * 2 > node_limit:
                raise ValueError("node budget")
            out.append(_T_OBJ)
            out.extend(_PACK_U32(len(v)))
            for k in sorted(v.keys()):
                charge_nodes(1)
                write_str(k)
                enc_generic(v[k], depth + 1)
        else:
            raise ValueError("unsupported type")
        if len(out) > frame_limit + 4:
            raise ValueError("frame size")

    def enc_slots(pairs, depth):
        charge_nodes(1)
        out.append(_V_SLOTS)
        out.extend(_PACK_U32(len(pairs)))
        for name, item in pairs:
            charge_nodes(1)
            write_str(name, 64, 1)
            enc_typed(item, depth + 1, 0)

    def enc_typed(v, depth, tdepth):
        if depth > depth_limit or tdepth > MAX_TYPED_DEPTH:
            raise ValueError("depth")
        kind = v["type"]
        if kind == "null":
            charge_nodes(1)
            out.append(_V_NULL)
        elif kind == "boolean":
            charge_nodes(1)
            out.append(_V_TRUE if v["value"] else _V_FALSE)
        elif kind == "integer":
            charge_nodes(1)
            digits = v["value"]
            if len(digits) <= 20:
                n = int(digits)
                if _I64_MIN <= n <= _I64_MAX:
                    out.append(_V_I64)
                    out.extend(_PACK_I64(n))
                elif _U64_MIN <= n <= _U64_MAX:
                    out.append(_V_U64)
                    out.extend(_PACK_U64(n))
                else:
                    out.append(_V_BIGINT)
                    write_str(digits, 4096, 1)
            else:
                out.append(_V_BIGINT)
                write_str(digits, 4096, 1)
        elif kind == "float":
            charge_nodes(1)
            out.append(_V_F64)
            out.extend(_PACK_F64(v["value"]))
        elif kind == "string":
            charge_nodes(1)
            out.append(_V_STR)
            write_str(v["value"])
        elif kind == "bytes":
            charge_nodes(1)
            b = v["value"]
            out.append(_V_BYTES)
            out.extend(_PACK_U32(len(b)))
            out.extend(b)
        elif kind == "list":
            charge_nodes(1)
            items = v["value"]
            out.append(_V_LIST)
            out.extend(_PACK_U32(len(items)))
            for item in items:
                enc_typed(item, depth + 1, tdepth + 1)
        elif kind == "map":
            charge_nodes(1)
            pairs = v["value"]
            out.append(_V_MAP)
            out.extend(_PACK_U32(len(pairs)))
            for k, item in pairs:
                charge_nodes(1)
                write_str(k)
                enc_typed(item, depth + 1, tdepth + 1)
        elif kind == "handle":
            charge_nodes(10)
            h = v["value"]
            out.append(_V_HANDLE)
            write_str(h["authority_id"], 256, 1)
            out.extend(bytes.fromhex(h["authority_epoch"]))
            write_str(h["domain_id"], 256, 1)
            out.extend(bytes.fromhex(h["domain_epoch"]))
            out.extend(bytes.fromhex(h["scope_id"]))
            out.extend(_PACK_U32(h["scope_generation"]))
            write_str(h["owner_id"], 256, 1)
            out.extend(bytes.fromhex(h["id"]))
            write_str(h["kind"], 256, 1)
        elif kind == "extension":
            charge_nodes(3)
            out.append(_V_EXT)
            write_str(v["namespace"], 256, 1)
            write_str(v["name"], 256, 1)
            enc_typed(v["value"], depth + 1, tdepth + 1)
        else:
            raise ValueError("typed value")
        if len(out) > frame_limit + 4:
            raise ValueError("frame size")

    enc_generic(value, 0)
    size = len(out) - 4
    if not (5 <= size <= frame_limit):
        raise ValueError("frame size")
    struct.pack_into(">I", out, 0, size)
    return bytes(out)


def decode(frame, *, linked=False, request=None, limits=None):
    limits = limits or {}
    frame_limit = limits.get("frame_bytes", FRAME)
    node_limit = limits.get("wire_nodes", MAX_NODES)
    depth_limit = limits.get("wire_depth", MAX_DEPTH)
    text_limit = limits.get("metadata_total_bytes", MAX_TEXT_BYTES)
    field_limit = limits.get("metadata_field_bytes", META)
    require(type(frame) is bytes and 9 <= len(frame) <= frame_limit + 4)
    size = _UNPACK_U32(frame, 0)[0]
    require(5 <= size <= frame_limit and size == len(frame) - 4)
    require(frame[4:8] == MAGIC)

    total_len = len(frame)
    pos = 8
    nodes = 0
    text_bytes = 0

    def charge_nodes(delta):
        nonlocal nodes
        nodes += delta
        if nodes > node_limit:
            raise ValueError("node budget")

    def read_u32():
        nonlocal pos
        if pos + 4 > total_len:
            raise ValueError("truncated")
        val = _UNPACK_U32(frame, pos)[0]
        pos += 4
        return val

    def read_str(minimum=0, maximum=META):
        nonlocal pos, text_bytes
        length = read_u32()
        if not (minimum <= length <= min(maximum, field_limit)) or pos + length > total_len:
            raise ValueError("string length")
        text_bytes += length
        if text_bytes > text_limit:
            raise ValueError("text budget")
        raw = frame[pos:pos + length]
        pos += length
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValueError("utf-8") from exc

    def read_id16():
        nonlocal pos
        if pos + 16 > total_len:
            raise ValueError("truncated")
        raw = frame[pos:pos + 16]
        pos += 16
        if raw == b"\x00" * 16:
            raise ValueError("zero id")
        return raw.hex()

    def read_f64():
        nonlocal pos
        if pos + 8 > total_len:
            raise ValueError("truncated")
        val = _UNPACK_F64(frame, pos)[0]
        pos += 8
        if not math.isfinite(val):
            raise ValueError("non-finite float")
        return val

    def dec_generic(depth):
        nonlocal pos
        if depth > depth_limit or pos >= total_len:
            raise ValueError("depth or truncated")
        tag = frame[pos]
        pos += 1
        if tag == _T_NULL:
            charge_nodes(1)
            return None
        if tag == _T_FALSE:
            charge_nodes(1)
            return False
        if tag == _T_TRUE:
            charge_nodes(1)
            return True
        if tag == _T_I64:
            charge_nodes(1)
            if pos + 8 > total_len:
                raise ValueError("truncated")
            val = _UNPACK_I64(frame, pos)[0]
            pos += 8
            return val
        if tag == _T_U64:
            charge_nodes(1)
            if pos + 8 > total_len:
                raise ValueError("truncated")
            val = _UNPACK_U64(frame, pos)[0]
            pos += 8
            if val < _U64_MIN:
                raise ValueError("non-canonical u64")
            return val
        if tag == _T_F64:
            charge_nodes(1)
            return read_f64()
        if tag == _T_STR:
            charge_nodes(1)
            return read_str()
        if tag == _T_LIST:
            charge_nodes(1)
            count = read_u32()
            if count > total_len - pos or nodes + count > node_limit:
                raise ValueError("list budget")
            return [dec_generic(depth + 1) for _ in range(count)]
        if tag == _T_OBJ:
            charge_nodes(1)
            count = read_u32()
            if count * 5 > total_len - pos or nodes + count * 2 > node_limit:
                raise ValueError("object budget")
            obj = {}
            prev = None
            for _ in range(count):
                charge_nodes(1)
                key = read_str()
                if prev is not None and key <= prev:
                    raise ValueError("object key order")
                prev = key
                obj[key] = dec_generic(depth + 1)
            if "type" in obj and (obj["type"] == "bytes" or _is_typed(obj) or _valid_slots(obj)):
                raise ValueError("non-canonical object")
            return obj
        if tag == _V_SLOTS:
            charge_nodes(1)
            count = read_u32()
            if count > 64 or count * 6 > total_len - pos or nodes + count * 2 > node_limit:
                raise ValueError("slots budget")
            pairs = []
            prev = None
            for _ in range(count):
                charge_nodes(1)
                name = read_str(1, 64)
                if _SLOT_IDENT.fullmatch(name) is None or (prev is not None and name <= prev):
                    raise ValueError("slot name")
                prev = name
                if pos >= total_len:
                    raise ValueError("truncated")
                vtag = frame[pos]
                pos += 1
                pairs.append([name, dec_typed(vtag, depth + 1, 0)])
            return {"type": "slots", "value": pairs}
        if _V_NULL <= tag <= _V_EXT:
            return dec_typed(tag, depth, 0)
        raise ValueError("unknown tag")

    def dec_typed(tag, depth, tdepth):
        nonlocal pos
        if depth > depth_limit or tdepth > MAX_TYPED_DEPTH:
            raise ValueError("depth")
        if tag == _V_NULL:
            charge_nodes(1)
            return {"type": "null"}
        if tag == _V_FALSE:
            charge_nodes(1)
            return {"type": "boolean", "value": False}
        if tag == _V_TRUE:
            charge_nodes(1)
            return {"type": "boolean", "value": True}
        if tag == _V_I64:
            charge_nodes(1)
            if pos + 8 > total_len:
                raise ValueError("truncated")
            val = _UNPACK_I64(frame, pos)[0]
            pos += 8
            return {"type": "integer", "value": str(val)}
        if tag == _V_U64:
            charge_nodes(1)
            if pos + 8 > total_len:
                raise ValueError("truncated")
            val = _UNPACK_U64(frame, pos)[0]
            pos += 8
            if val < _U64_MIN:
                raise ValueError("non-canonical u64")
            return {"type": "integer", "value": str(val)}
        if tag == _V_BIGINT:
            charge_nodes(1)
            digits = read_str(1, 4096)
            if _INTEGER.fullmatch(digits) is None:
                raise ValueError("invalid bigint")
            if len(digits) <= 20:
                n = int(digits)
                if _I64_MIN <= n <= _U64_MAX:
                    raise ValueError("non-canonical bigint")
            return {"type": "integer", "value": digits}
        if tag == _V_F64:
            charge_nodes(1)
            return {"type": "float", "value": read_f64()}
        if tag == _V_STR:
            charge_nodes(1)
            return {"type": "string", "value": read_str()}
        if tag == _V_BYTES:
            charge_nodes(1)
            length = read_u32()
            if length > META or pos + length > total_len:
                raise ValueError("bytes length")
            data = frame[pos:pos + length]
            pos += length
            return {"type": "bytes", "value": data}
        if tag == _V_LIST:
            charge_nodes(1)
            count = read_u32()
            if count > 10_000 or count > total_len - pos or nodes + count > node_limit:
                raise ValueError("list budget")
            items = []
            for _ in range(count):
                if pos >= total_len:
                    raise ValueError("truncated")
                t = frame[pos]
                pos += 1
                items.append(dec_typed(t, depth + 1, tdepth + 1))
            return {"type": "list", "value": items}
        if tag == _V_MAP:
            charge_nodes(1)
            count = read_u32()
            if count > 10_000 or count * 5 > total_len - pos or nodes + count * 2 > node_limit:
                raise ValueError("map budget")
            pairs = []
            seen = set()
            for _ in range(count):
                charge_nodes(1)
                key = read_str()
                if key in seen:
                    raise ValueError("duplicate map key")
                seen.add(key)
                if pos >= total_len:
                    raise ValueError("truncated")
                t = frame[pos]
                pos += 1
                pairs.append([key, dec_typed(t, depth + 1, tdepth + 1)])
            return {"type": "map", "value": pairs}
        if tag == _V_HANDLE:
            charge_nodes(10)
            auth_id = read_str(1, 256)
            auth_ep = read_id16()
            dom_id = read_str(1, 256)
            dom_ep = read_id16()
            scope_id = read_id16()
            scope_gen = read_u32()
            owner_id = read_str(1, 256)
            hid = read_id16()
            hkind = read_str(1, 256)
            return {
                "type": "handle",
                "value": {
                    "authority_id": auth_id,
                    "authority_epoch": auth_ep,
                    "domain_id": dom_id,
                    "domain_epoch": dom_ep,
                    "scope_id": scope_id,
                    "scope_generation": scope_gen,
                    "owner_id": owner_id,
                    "id": hid,
                    "kind": hkind,
                },
            }
        if tag == _V_EXT:
            charge_nodes(3)
            ns = read_str(1, 256)
            name = read_str(1, 256)
            if pos >= total_len:
                raise ValueError("truncated")
            t = frame[pos]
            pos += 1
            return {
                "type": "extension",
                "namespace": ns,
                "name": name,
                "value": dec_typed(t, depth + 1, tdepth + 1),
            }
        raise ValueError("invalid typed tag")

    try:
        message = dec_generic(0)
    except RecursionError as exc:
        raise ValueError("invalid guest frame") from exc
    require(pos == total_len)
    validate_root(message)
    _context(message, linked, request)
    return message


def canonical_map_payload(value):
    """Canonical PG3 generic-map bytes for validated identity records."""
    return encode(value, _generic=True)[4:]

from .context import (GuestDescriptor, SessionContext, Complete, Unresolved, Refused, ServeTermination)
from .transport import TransportConfig, TLSCredentials
from .driver import serve
