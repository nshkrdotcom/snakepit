"""Version-one inert value trees. Frame decoding, authentication and admission are separate."""
import base64
import binascii
import math
from dataclasses import dataclass


@dataclass(frozen=True)
class Route:
    authority: str
    pool: str
    epoch: str
    slot: str
    generation: str


@dataclass(frozen=True)
class Handle:
    route: Route
    scope_id: str
    id: str
    kind: str


@dataclass(frozen=True)
class Extension:
    namespace: str
    version: int
    value: object


class _Budget:
    def __init__(self):
        self.items = 1024
        self.bytes = 1048576

    def charge(self, size=0):
        self.items -= 1
        self.bytes -= size + 1
        if self.items < 0 or self.bytes < 0:
            raise ValueError("value limit")

    def payload(self, size):
        self.bytes -= size
        if self.bytes < 0:
            raise ValueError("byte limit")

    def text(self, value):
        if type(value) is not str or len(value) > self.bytes:
            raise ValueError("invalid text")
        self.charge(len(value.encode("utf-8")))


def _id(value):
    if type(value) is not str or not 0 < len(value) <= 256 or len(value.encode("utf-8")) > 256:
        raise ValueError("invalid identifier")
    return value


def _version(value):
    if type(value) is not int or not 0 < value <= 2147483647:
        raise ValueError("invalid version")
    return value


def _int(value):
    if type(value) is not int or not -(1 << 255) <= value < (1 << 255):
        raise ValueError("integer outside signed 256-bit range")
    return value


def _keys(node, *keys):
    if type(node) is not dict or len(node) != len(keys) or not all(k in node for k in keys):
        raise ValueError("invalid fields")


def _route(node):
    names = ("authority", "pool", "epoch", "slot", "generation")
    _keys(node, *names)
    return Route(*(_id(node[n]) for n in names))


def validate(value):
    """Check the neutral value algebra and its bounds before publishing resource state."""
    _encode(value, 0, _Budget())


def encode(value):
    """Convert an explicitly supported Python value to an inert wire node."""
    return _encode(value, 0, _Budget())


def _encode(value, depth, budget):
    if depth > 32:
        raise ValueError("depth limit")
    kind = type(value)
    if kind is str:
        budget.text(value)
        return {"t": "text", "v": value}
    budget.charge()
    if value is None:
        return {"t": "null"}
    if kind is bool:
        return {"t": "bool", "v": value}
    if kind is int:
        budget.payload(32)
        return {"t": "int", "v": str(_int(value))}
    if kind is float and math.isfinite(value):
        budget.payload(8)
        return {"t": "float", "v": value}
    if kind is bytes:
        if len(value) > budget.bytes:
            raise ValueError("byte limit")
        budget.bytes -= len(value)
        return {"t": "bytes", "v": base64.b64encode(value).decode("ascii")}
    if kind is list:
        return {"t": "list", "v": [_encode(v, depth + 1, budget) for v in value]}
    if kind is dict:
        result = {}
        for key, val in value.items():
            budget.text(key)
            result[key] = _encode(val, depth + 1, budget)
        return {"t": "map", "v": result}
    if kind is Handle and type(value.route) is Route:
        route = {k: _id(v) for k, v in vars(value.route).items()}
        _route(route)
        fields = {"scope_id": _id(value.scope_id), "id": _id(value.id), "kind": _id(value.kind)}
        budget.bytes -= sum(len(v.encode("utf-8")) for v in (*route.values(), *fields.values()))
        if budget.bytes < 0:
            raise ValueError("byte limit")
        return {"t": "handle", "route": route, **fields}
    if kind is Extension:
        name = _id(value.namespace)
        budget.bytes -= len(name.encode("utf-8")) + 4
        if budget.bytes < 0:
            raise ValueError("byte limit")
        return {"t": "ext", "ns": name, "version": _version(value.version),
                "v": _encode(value.value, depth + 1, budget)}
    raise ValueError("unsupported value")


def decode(node):
    """Validate tags, scalar grammars, logical byte limits and tree size on receipt."""
    return _decode(node, 0, _Budget())


def _decode(node, depth, budget):
    if depth > 32 or type(node) is not dict or type(node.get("t")) is not str:
        raise ValueError("invalid node")
    tag = node["t"]
    if tag == "text":
        _keys(node, "t", "v")
        budget.text(node["v"])
        return node["v"]
    budget.charge()
    if tag == "null":
        _keys(node, "t")
        return None
    if tag == "handle":
        _keys(node, "t", "route", "scope_id", "id", "kind")
        route = _route(node["route"])
        fields = [_id(node[k]) for k in ("scope_id", "id", "kind")]
        budget.bytes -= sum(len(v.encode("utf-8")) for v in (*vars(route).values(), *fields))
        if budget.bytes < 0:
            raise ValueError("byte limit")
        return Handle(route, *fields)
    if tag == "ext":
        _keys(node, "t", "ns", "version", "v")
        name = _id(node["ns"])
        budget.bytes -= len(name.encode("utf-8")) + 4
        if budget.bytes < 0:
            raise ValueError("byte limit")
        return Extension(name, _version(node["version"]), _decode(node["v"], depth + 1, budget))
    _keys(node, "t", "v")
    val = node["v"]
    if tag == "bool" and type(val) is bool:
        return val
    if tag == "int" and type(val) is str and 0 < len(val) < 80:
        budget.payload(32)
        number = _int(int(val))
        if str(number) == val:
            return number
    if tag == "float" and type(val) in (int, float):
        budget.payload(8)
        try:
            number = float(val)
        except OverflowError as exc:
            raise ValueError("float out of range") from exc
        if math.isfinite(number):
            return number
    if tag == "bytes" and type(val) is str and len(val) <= 4 * ((budget.bytes + 2) // 3):
        try:
            buf = base64.b64decode(val, validate=True)
        except (binascii.Error, UnicodeError) as exc:
            raise ValueError("invalid base64") from exc
        if base64.b64encode(buf).decode("ascii") == val and len(buf) <= budget.bytes:
            budget.bytes -= len(buf)
            return buf
    if tag == "list" and type(val) is list:
        return [_decode(v, depth + 1, budget) for v in val]
    if tag == "map" and type(val) is dict:
        result = {}
        for key, v in val.items():
            budget.text(key)
            result[key] = _decode(v, depth + 1, budget)
        return result
    raise ValueError("invalid wire value")
