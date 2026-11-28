"""Test guest. Its object table stores Python values only for this process."""
import json
from pathlib import Path
import socket
import sys
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv" / "python"))
from snakepit_guest import Extension, Handle, Route, decode, encode
from framing import read_frame, write_frame


def has_handle(value):
    if isinstance(value, dict):
        return any(has_handle(item) for item in value.values())
    if isinstance(value, list):
        return any(has_handle(item) for item in value)
    if isinstance(value, Extension):
        return has_handle(value.value)
    return isinstance(value, Handle)


def serve(route_dict, reader, writer):
    route = Route(**route_dict)
    objects = {}
    while (request := read_frame(reader)) is not None:
        value = None
        status, code = "rejected", None
        scope, op = request["scope"], request["operation"]
        if (route_dict != request["route"] or
                any(scope[k] != route_dict[k] for k in ("authority", "pool", "epoch"))):
            code = "stale_route"
        elif request["contract_version"] != 1 or op["dialect"] != "probe" or op["version"] != 1:
            code = "unsupported_operation"
        else:
            arg = decode(op["payload"])
            opcode = op["opcode"]
            if opcode not in ("use", "release") and has_handle(arg):
                code = "invalid_handle"
            elif opcode == "echo":
                value = encode(arg)
            elif opcode == "add" and isinstance(arg, list) and all(type(x) is int for x in arg):
                value = encode(sum(arg))
            elif opcode == "raise":
                try:
                    raise ValueError("fixture error")
                except ValueError:
                    status, code = "completed", "guest_error"
            elif opcode == "create" and len(objects) >= 16:
                code = "resource_limit"
            elif opcode == "create":
                handle = Handle(route=route, scope_id=scope["id"], id=uuid4().hex, kind="probe.box")
                objects[handle] = arg
                value = encode(handle)
            elif opcode in ("use", "release"):
                if not isinstance(arg, Handle) or arg.route != route or arg.scope_id != scope["id"] or arg not in objects:
                    code = "invalid_handle"
                elif opcode == "use":
                    value = encode(objects[arg])
                else:
                    del objects[arg]
                    value = encode(None)
            else:
                code = "unsupported_operation"
        error = {"code": code, "message": code, "details": {}} if code else None
        outcome = {"status": status if code else "completed", "value": value, "error": error}
        write_frame(writer, {"id": request["id"], "outcome": outcome})


if __name__ == "__main__":
    try:
        owner_route = json.loads(sys.argv[1])
        if len(sys.argv) == 2:
            serve(owner_route, sys.stdin.buffer, sys.stdout.buffer)
        else:
            with socket.create_connection(("127.0.0.1", int(sys.argv[2])), timeout=5) as conn:
                with conn.makefile("rwb") as stream:
                    serve(owner_route, stream, stream)
    except (EOFError, ValueError):
        sys.exit(2)
