"""Strict serial guest frames with bounded metadata and contiguous raw slices."""

import json
from json.decoder import scanstring as _scanstring
import math
import re
import struct

FRAME = 8_388_608
META = 1_048_576
JSON_LIMIT = 7 * META
MAX_JSON_NODES = 131_072
MAX_JSON_TEXT_BYTES = 2 * META
MAX_JSON_DEPTH = 112
METHODS = frozenset(("hello", "invoke", "renew", "close", "cancel", "settlement"))
_INTEGER = re.compile(r"(?:0|-?[1-9][0-9]*)\Z")
_HEX_ID = re.compile(r"[0-9a-f]{32}\Z")
_WS = re.compile(r"[ \t\n\r]*")
_NUM = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")
_HANDLE_FIELDS = frozenset(("authority_id", "authority_epoch", "domain_id", "domain_epoch",
                            "scope_id", "scope_generation", "owner_id", "id", "kind"))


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


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def _integer(raw):
    require(len(raw) <= 20)
    value = int(raw)
    require(-(2**63) <= value < 2**64)
    return value


def _float(raw):
    value = float(raw)
    require(math.isfinite(value))
    return value


def _parse_bounded_json(raw_str):
    """Streaming RFC-8259 JSON parser charging depth, nodes, UTF-8 text bytes,
    and duplicate keys BEFORE materializing collections."""
    n = len(raw_str)
    ws_match = _WS.match
    num_match = _NUM.match
    nodes = 0
    text_bytes = 0

    def charge_node():
        nonlocal nodes
        nodes += 1
        if nodes > MAX_JSON_NODES:
            raise ValueError("json node budget")

    def read_str(idx):
        nonlocal text_bytes
        charge_node()
        try:
            s, nxt = _scanstring(raw_str, idx + 1, True)
        except json.JSONDecodeError as exc:
            raise ValueError("invalid json string") from exc
        # Reject lone surrogates and enforce per-string + cumulative UTF-8 byte caps.
        try:
            blen = len(s.encode("utf-8"))
        except UnicodeEncodeError as exc:
            raise ValueError("invalid utf-8 string") from exc
        if blen > META:
            raise ValueError("string too large")
        text_bytes += blen
        if text_bytes > MAX_JSON_TEXT_BYTES:
            raise ValueError("json text budget")
        return s, nxt

    def parse_value(idx, depth):
        if depth > MAX_JSON_DEPTH:
            raise ValueError("json depth")
        idx = ws_match(raw_str, idx).end()
        if idx >= n:
            raise ValueError("unexpected end of json")
        ch = raw_str[idx]
        if ch == '"':
            return read_str(idx)
        if ch == "{":
            charge_node()
            if depth + 1 > MAX_JSON_DEPTH + 1:
                raise ValueError("json depth")
            obj = {}
            idx = ws_match(raw_str, idx + 1).end()
            if idx < n and raw_str[idx] == "}":
                return obj, idx + 1
            while True:
                if idx >= n or raw_str[idx] != '"':
                    raise ValueError("expected object key")
                key, idx = read_str(idx)
                if key in obj:
                    raise ValueError("duplicate key")
                idx = ws_match(raw_str, idx).end()
                if idx >= n or raw_str[idx] != ":":
                    raise ValueError("expected colon")
                val, idx = parse_value(idx + 1, depth + 1)
                obj[key] = val
                idx = ws_match(raw_str, idx).end()
                if idx >= n:
                    raise ValueError("unterminated object")
                sep = raw_str[idx]
                if sep == "}":
                    return obj, idx + 1
                if sep != ",":
                    raise ValueError("expected comma or }")
                idx = ws_match(raw_str, idx + 1).end()
        if ch == "[":
            charge_node()
            if depth + 1 > MAX_JSON_DEPTH + 1:
                raise ValueError("json depth")
            arr = []
            idx = ws_match(raw_str, idx + 1).end()
            if idx < n and raw_str[idx] == "]":
                return arr, idx + 1
            while True:
                val, idx = parse_value(idx, depth + 1)
                arr.append(val)
                idx = ws_match(raw_str, idx).end()
                if idx >= n:
                    raise ValueError("unterminated array")
                sep = raw_str[idx]
                if sep == "]":
                    return arr, idx + 1
                if sep != ",":
                    raise ValueError("expected comma or ]")
                idx += 1
        if ch == "t" and raw_str.startswith("true", idx):
            charge_node()
            return True, idx + 4
        if ch == "f" and raw_str.startswith("false", idx):
            charge_node()
            return False, idx + 5
        if ch == "n" and raw_str.startswith("null", idx):
            charge_node()
            return None, idx + 4
        if ch == "-" or ("0" <= ch <= "9"):
            m = num_match(raw_str, idx)
            if m is None:
                raise ValueError("invalid number")
            charge_node()
            tok = m.group(0)
            if "." in tok or "e" in tok or "E" in tok:
                return _float(tok), m.end()
            return _integer(tok), m.end()
        raise ValueError("unexpected json token")

    val, end = parse_value(0, 0)
    end = ws_match(raw_str, end).end()
    if end != n:
        raise ValueError("trailing json data")
    return val


def walk(value, convert, depth=0, budget=None):
    """Visit raw slices in UTF-8 key order; bound every metadata scalar."""
    if budget is None:
        budget = [2 * META]
    budget[0] -= 1
    if depth > 112 or budget[0] < 0:
        raise ValueError("frame depth or size")
    if type(value) is list:
        if len(value) > budget[0]:
            raise ValueError("frame size")
        return [walk(v, convert, depth + 1, budget) for v in value]
    if type(value) is dict:
        require(all(text(k) for k in value))
        if len(value) > budget[0]:
            raise ValueError("frame size")
        budget[0] -= sum(len(k.encode("utf-8")) for k in value)
        if budget[0] < 0:
            raise ValueError("frame size")
        if value.get("type") == "bytes":
            require(set(value) == {"type", "value"})
            return {"type": "bytes", "value": convert(value["value"])}
        return {k: walk(v, convert, depth + 1, budget) for k, v in sorted(value.items())}
    if type(value) is str:
        require(text(value))
        budget[0] -= len(value.encode("utf-8"))
    elif type(value) is int:
        require(-(2**63) <= value < 2**64)
    elif type(value) is float:
        require(math.isfinite(value))
    else:
        require(value is None or type(value) is bool)
    if budget[0] < 0:
        raise ValueError("frame size")
    return value


def typed(value, *, handles=True, depth=0):
    """Validate the wire Value grammar, independently of profile capabilities."""
    require(depth <= 32 and type(value) is dict and type(value.get("type")) is str)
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


def _portable_budget(value, depth=0, state=None, *, copied=False):
    # Same semantic budget as Core.Value: keys are nodes and byte payloads
    # count once. This is independent of JSON framing depth/metadata size.
    if state is None:
        state = [0, 0, 0]
    kind = value["type"]
    child = value.get("value")
    extra = {"boolean": 1, "float": 8}.get(kind, 0)
    if kind == "integer":
        parsed = int(child) if len(child) <= 20 else None
        signed = parsed is not None and -(2**63) <= parsed < 2**63
        unsigned = parsed is not None and 0 <= parsed < 2**64
        require(signed or (copied and unsigned) or not copied)
        extra = 8 if (signed or (copied and unsigned)) else len(child)
    elif copied and kind == "handle":
        require(state[2] < 64)
        state[2] += 1
    elif kind == "string":
        extra = len(child.encode("utf-8"))
    elif kind == "bytes":
        extra = len(child)
    elif kind == "extension":
        extra = len(value["namespace"].encode()) + len(value["name"].encode())
    state[0] += 1
    state[1] += extra
    require(depth <= 32 and state[0] <= 10_000 and state[1] <= META)
    if kind == "extension":
        _portable_budget(child, depth + 1, state, copied=copied)
    elif kind == "list":
        for item in child:
            _portable_budget(item, depth + 1, state, copied=copied)
    elif kind == "handle":
        # Core represents an inert handle as its ordinary nine-field map.
        for key, item in child.items():
            state[0] += 2
            state[1] += len(key.encode()) + (8 if type(item) is int else len(item.encode()))
            require(depth + 1 <= 32 and state[0] <= 10_000 and state[1] <= META)
    elif kind == "map":
        for key, item in child:
            state[0] += 1
            state[1] += len(key.encode("utf-8"))
            require(depth + 1 <= 32 and state[0] <= 10_000 and state[1] <= META)
            _portable_budget(item, depth + 1, state, copied=copied)


def arguments(operation):
    payload = operation["payload"]
    require(type(payload) is dict)
    if payload.get("type") != "slots":
        portable(payload)
        return
    require(operation["ref"] is not None and set(payload) == {"type", "value"})
    pairs = payload["value"]
    require(type(pairs) is list and len(pairs) <= 64)
    last, state = "", [0, 0, 0]
    for pair in pairs:
        require(type(pair) is list and len(pair) == 2)
        name, item = pair
        require(type(name) is str and name > last and re.fullmatch(r"[a-zA-Z_][a-zA-Z_0-9]{0,63}", name))
        last = name
        typed(item)
        if item["type"] == "handle":
            require(state[2] < 64)
            state[2] += 1
        else:
            _portable_budget(item, state=state, copied=True)


def portable(value, *, handles=True):
    """Validate a semantic value at use, including aggregate Core budgets."""
    typed(value, handles=handles)
    _portable_budget(value)


def error(value):
    require(type(value) is dict and set(value) == {"code", "message", "details"})
    require(text(value["code"], 256, 1) and text(value["message"], 4096))
    details = value["details"]
    require(type(details) is dict and details.get("type") == "map")
    portable(details, handles=False)


def validate_root(message):
    require(type(message) is dict)
    if "type" in message:
        typed(message)
        return
    require(type(message.get("protocol")) is int and message["protocol"] == 2)
    require(type(message.get("method")) is str and message["method"] in METHODS)
    require(identity(message.get("call_id")))
    common = {"protocol", "kind", "method", "call_id"}
    if message.get("kind") == "request":
        require(set(message) == common | {"body"} and type(message["body"]) is dict)
    elif message.get("kind") == "reply" and message.get("status") == "ok":
        require(set(message) == common | {"status", "body"} and type(message["body"]) is dict)
    elif message.get("kind") == "reply" and message.get("status") in ("rejected", "unknown"):
        require(set(message) == common | {"status", "error"})
        error(message["error"])
    else:
        require(False)


def _context(message, linked, request):
    if message.get("method") == "hello" and "body" in message:
        body = message["body"]
        ttl = body.get("session_ttl_ms" if message["kind"] == "request" else "lease_ms", False)
        mode = body.get("session_lifetime")
        require((mode == "linked" and linked and ttl is None)
                or (mode == "lease" and type(ttl) is int and 300 <= ttl <= 300_000))
        if request is not None:
            require(type(request) is dict and type(request.get("body")) is dict)
            require(message["call_id"] == request.get("call_id") and all(
                k in body and k in request["body"] and body[k] == request["body"][k]
                for k in ("worker_id", "authority_epoch", "domain_epoch", "release_id",
                          "deployment_sha256", "session_lifetime")))


def encode(value):
    validate_root(value)
    _context(value, True, None)
    raw = bytearray()

    def pack(data):
        require(type(data) is bytes and len(data) <= META and len(raw) + len(data) <= FRAME)
        descriptor = dict(offset=len(raw), length=len(data))
        raw.extend(data)
        return descriptor

    meta = json.dumps(walk(value, pack), ensure_ascii=False, separators=(",", ":"),
                      allow_nan=False).encode("utf-8")
    size = 4 + len(meta) + len(raw)
    if len(meta) > JSON_LIMIT or size > FRAME:
        raise ValueError("frame size")
    return struct.pack(">II", size, len(meta)) + meta + raw


def decode(frame, *, linked=False, request=None):
    require(type(frame) is bytes and 9 <= len(frame) <= FRAME + 4)
    size, n = struct.unpack_from(">II", frame)
    require(5 <= size <= FRAME and size == len(frame) - 4 and 1 <= n <= min(size - 4, JSON_LIMIT))
    pos = n + 8

    def unpack(d):
        nonlocal pos
        require(type(d) is dict and set(d) == {"offset", "length"}
                and type(d["offset"]) is int and d["offset"] == pos - n - 8
                and type(d["length"]) is int and 0 <= d["length"] <= META)
        start = pos
        pos += d["length"]
        require(pos <= len(frame))
        return frame[start:pos]

    try:
        meta = _parse_bounded_json(frame[8:pos].decode("utf-8"))
        message = walk(meta, unpack)
    except (UnicodeError, RecursionError) as exc:
        raise ValueError("invalid guest frame") from exc
    require(pos == len(frame))
    validate_root(message)
    _context(message, linked, request)
    return message
