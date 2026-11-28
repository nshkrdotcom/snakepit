// Test guest. The exercised subset deliberately has no host or codec dependencies.
import net from "node:net";
import { randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { once } from "node:events";

const maxFrame = 8192;
const route = JSON.parse(process.argv[2]);
const objects = new Map();

class HandleOperandError extends Error {}

function decode(node) {
  switch (node.t) {
    case "null": return null;
    case "handle": throw new HandleOperandError();
    case "bool":
    case "float":
    case "text": return node.v;
    case "int": return BigInt(node.v);
    case "bytes": return Buffer.from(node.v, "base64");
    case "list": return node.v.map(decode);
    case "map": return new Map(Object.entries(node.v).map(([k, v]) => [k, decode(v)]));
    default: throw new Error("outside the probe value subset");
  }
}

function encode(value) {
  if (value === null) return { t: "null" };
  if (typeof value === "boolean") return { t: "bool", v: value };
  if (typeof value === "number") return { t: "float", v: value };
  if (typeof value === "string") return { t: "text", v: value };
  if (typeof value === "bigint") return { t: "int", v: value.toString() };
  if (Buffer.isBuffer(value)) return { t: "bytes", v: value.toString("base64") };
  if (Array.isArray(value)) return { t: "list", v: value.map(encode) };
  if (value instanceof Map) {
    return { t: "map", v: Object.fromEntries(Array.from(value, ([k, v]) => [k, encode(v)])) };
  }
  throw new Error("unrepresentable probe value");
}

function failure(status, code) {
  return { status, value: null, error: { code, message: code, details: {} } };
}

function execute(request) {
  const { scope, operation: op } = request;
  const completed = value => ({ status: "completed", value, error: null });
  if (!isDeepStrictEqual(route, request.route) ||
      ["authority", "pool", "epoch"].some(k => scope[k] !== route[k])) {
    return failure("rejected", "stale_route");
  }
  if (request.contract_version !== 1 || op.dialect !== "probe" || op.version !== 1) {
    return failure("rejected", "unsupported_operation");
  }
  if (op.opcode === "use" || op.opcode === "release") {
    const handle = op.payload;
    const box = objects.get(handle.id);
    if (!box || handle.scope_id !== scope.id || !isDeepStrictEqual(box.handle, handle)) {
      return failure("rejected", "invalid_handle");
    }
    if (op.opcode === "use") return completed(encode(box.content));
    objects.delete(handle.id);
    return completed(encode(null));
  }
  let arg;
  try {
    arg = decode(op.payload);
  } catch (err) {
    if (err instanceof HandleOperandError) return failure("rejected", "invalid_handle");
    throw err;
  }
  switch (op.opcode) {
    case "echo": return completed(encode(arg));
    case "add":
      if (Array.isArray(arg) && arg.every(v => typeof v === "bigint")) {
        return completed(encode(arg.reduce((sum, v) => sum + v, 0n)));
      }
      return failure("rejected", "unsupported_operation");
    case "raise":
      try { throw new Error("fixture error"); }
      catch { return failure("completed", "guest_error"); }
    case "create": {
      if (objects.size >= 16) return failure("rejected", "resource_limit");
      const handle = { t: "handle", route, scope_id: scope.id, id: randomUUID(), kind: "probe.box" };
      objects.set(handle.id, { handle, content: arg });
      return completed(handle);
    }
    default: return failure("rejected", "unsupported_operation");
  }
}

async function serve(reader, writer) {
  let pending = Buffer.alloc(0);
  for await (const chunk of reader) {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 4) {
      const size = pending.readUInt32BE(0);
      if (size === 0 || size > maxFrame) throw new Error("invalid length");
      if (pending.length < 4 + size) break;
      const request = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(pending.subarray(4, 4 + size)));
      pending = pending.subarray(4 + size);
      const response = Buffer.from(JSON.stringify({ id: request.id, outcome: execute(request) }));
      if (response.length > maxFrame) throw new Error("invalid reply length");
      const header = Buffer.alloc(4);
      header.writeUInt32BE(response.length);
      if (!writer.write(Buffer.concat([header, response]))) await once(writer, "drain");
    }
  }
  if (pending.length) throw new Error("incomplete frame");
}

const socket = process.argv[3] ? net.connect(Number(process.argv[3]), "127.0.0.1") : null;
try {
  await serve(socket || process.stdin, socket || process.stdout);
} catch {
  process.exitCode = 2;
} finally {
  socket?.destroy();
}
