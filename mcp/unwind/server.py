"""Unwind metadata-only MCP tools. Usage: python3 server.py EXCHANGE."""

import json
import os
from pathlib import Path
import re
import sys
import tempfile

VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")
MAX_PAGE_FRAMES = 50
# Leave room for the host's tool-result wrapper and serialization.
TARGET_PAGE_BYTES = 8000
STEP = {
    "type": "object",
    "properties": {"id": {"type": "string"}, "note": {"type": "string", "maxLength": 1000}},
    "required": ["id", "note"],
    "additionalProperties": False,
}
TOOLS = [
    {
        "name": "read_investigation",
        "description": (
            "Read up to 50 approved frames in committed order. If the result includes next_after, "
            "pass it as after with the returned snapshot to retrieve the next page. "
            "An omitted next_after means the attachment is exhausted."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": MAX_PAGE_FRAMES, "default": MAX_PAGE_FRAMES},
                "after": {"type": "string", "description": "The preceding result's next_after frame ID."},
                "snapshot": {"type": "string", "description": "The preceding result's snapshot. Required with after."},
            },
            "dependentRequired": {"after": ["snapshot"]},
            "additionalProperties": False,
        },
    },
    {
        "name": "propose_walkthrough",
        "description": "Submit 1 to 64 distinct steps from the approved attachment. You can select a subset.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "snapshot": {"type": "string"},
                "steps": {"type": "array", "items": STEP, "minItems": 1, "maxItems": 64},
            },
            "required": ["snapshot", "steps"],
            "additionalProperties": False,
        },
    },
]


class ToolError(Exception):
    """An error safe to pass to a host."""


def validate_attachment(data):
    if (not isinstance(data, dict) or data.keys() != {"version", "snapshot", "evidence"}
            or type(data["version"]) is not int or data["version"] != 1
            or not isinstance(data["snapshot"], str) or not data["snapshot"]
            or not isinstance(data["evidence"], list)):
        raise ValueError("Invalid attachment contract")
    required = {"id", "file", "line", "column", "origin"}
    # JSON escape sequences can decode to unpaired surrogates in Python.
    # Reject them at the input boundary before sizing or sending a UTF-8 page.
    data["snapshot"].encode("utf-8")
    previous = 0
    for row in data["evidence"]:
        if (not isinstance(row, dict) or not required <= row.keys() <= required | {"method"}
                or not all(isinstance(row[key], str) for key in ("id", "file"))
                or not row["file"] or row["file"].startswith(("/", "\\", "../", "..\\"))
                or re.match(r"^[a-zA-Z]:", row["file"])
                or not re.fullmatch(r"frame-[1-9][0-9]*", row["id"])
                or not all(type(row[key]) is int and row[key] >= 1 for key in ("line", "column"))
                or row["origin"] not in ("stacktrace", "manual")
                or ("method" in row and (not isinstance(row["method"], str) or not row["method"]))):
            raise ValueError("Invalid attachment frame")
        number = int(row["id"][6:])
        if number <= previous:
            raise ValueError("Invalid attachment order")
        previous = number
        row["file"].encode("utf-8")
        if "method" in row:
            row["method"].encode("utf-8")
    return data


def validate_proposal(attachment, draft):
    if draft.keys() != {"snapshot", "steps"} or draft["snapshot"] != attachment["snapshot"]:
        raise ToolError("invalid_proposal: wrong snapshot or fields")
    steps = draft["steps"]
    if not isinstance(steps, list) or not 1 <= len(steps) <= 64:
        raise ToolError("invalid_proposal: expected 1 to 64 steps")
    ids = {entry["id"] for entry in attachment["evidence"]}
    for step in steps:
        if (not isinstance(step, dict) or step.keys() != {"id", "note"}
                or not isinstance(step["id"], str) or step["id"] not in ids):
            raise ToolError("invalid_proposal: expected a distinct attached frame ID")
        ids.remove(step["id"])
        note = step["note"]
        if (not isinstance(note, str) or not note.strip() or len(note) > 1000
                or re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029\ud800-\udfff]", note)):
            raise ToolError("invalid_proposal: expected a single-line note of up to 1000 characters")


def load_attachment(directory):
    if directory is None:
        raise ToolError("attachment_unavailable: choose an approved exchange in Neovim")
    try:
        return validate_attachment(json.loads((directory / "snapshot.json").read_text(encoding="utf-8")))
    except (ValueError, OSError) as error:
        print(error, file=sys.stderr)
        raise ToolError("attachment_unavailable: choose an approved exchange in Neovim") from error


def compact(data):
    return json.dumps(data, ensure_ascii=False, separators=(",", ":"))


def read_page(attachment, args):
    limit = args.get("limit", MAX_PAGE_FRAMES)
    if args.keys() - {"limit", "after", "snapshot"}:
        raise ToolError("invalid_arguments: expected only limit, after, and snapshot")
    if type(limit) is not int or not 1 <= limit <= MAX_PAGE_FRAMES:
        raise ToolError("invalid_arguments: limit must be an integer from 1 to 50")
    if ("snapshot" in args and args["snapshot"] != attachment["snapshot"]
            or "after" in args and "snapshot" not in args):
        raise ToolError("invalid_arguments: expected the approved snapshot")
    frames = attachment["evidence"]
    start = 0
    if "after" in args:
        for index, frame in enumerate(frames):
            if frame["id"] == args["after"]:
                start = index + 1
                break
        else:
            raise ToolError("invalid_arguments: cursor must reference an approved frame")

    page = dict(attachment, evidence=[])
    for index in range(start, min(len(frames), start + limit)):
        frame = frames[index]
        page["evidence"].append(frame)
        if index + 1 < len(frames):
            page["next_after"] = frame["id"]
        else:
            page.pop("next_after", None)
        if len(page["evidence"]) > 1 and len(compact(page).encode("utf-8")) > TARGET_PAGE_BYTES:
            page["evidence"].pop()
            page["next_after"] = page["evidence"][-1]["id"]
            break
    return page


def call(directory, name, args):
    if name not in ("read_investigation", "propose_walkthrough"):
        raise ToolError("invalid_tool: unknown tool")
    attachment = load_attachment(directory)
    if name == "read_investigation":
        return read_page(attachment, args)
    validate_proposal(attachment, args)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=directory, delete=False) as stream:
            temporary = Path(stream.name)
            json.dump(args, stream, ensure_ascii=False)
        temporary.replace(directory / "draft.json")
    except OSError as error:
        print(error, file=sys.stderr)
        raise ToolError("proposal_unavailable: exchange is closed or unwritable") from error
    finally:
        if temporary is not None:
            try:
                temporary.unlink(missing_ok=True)
            except OSError as error:
                print(error, file=sys.stderr)
    return {"snapshot": attachment["snapshot"], "accepted": len(args["steps"])}


def error_result(code, message, request_id=None):
    return {"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}}


def dispatch(directory, request):
    if not isinstance(request, dict):
        return error_result(-32600, "Invalid request")
    request_id = request.get("id")
    if "id" in request and type(request_id) not in (int, str):
        return error_result(-32600, "Invalid request ID")
    method = request.get("method")
    if request.get("jsonrpc") != "2.0" or not isinstance(method, str) or not method:
        return error_result(-32600, "Invalid request")
    if "id" not in request:
        return None

    params = request.get("params", {})
    if not isinstance(params, dict):
        return error_result(-32602, "Invalid params", request_id)
    if method == "initialize":
        version = params.get("protocolVersion")
        if not isinstance(version, str):
            return error_result(-32602, "Expected protocolVersion", request_id)
        result = {"protocolVersion": version if version in VERSIONS else VERSIONS[-1],
                  "capabilities": {"tools": {}}, "serverInfo": {"name": "unwind", "version": "0.2"}}
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "tools/call":
        name, args = params.get("name"), params.get("arguments", {})
        if not isinstance(name, str) or not isinstance(args, dict):
            return error_result(-32602, "Expected a tool name and arguments object", request_id)
        try:
            data = call(directory, name, args)
            result = {"content": [{"type": "text", "text": compact(data)}]}
        except ToolError as error:
            result = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
    else:
        return error_result(-32601, "Method not found", request_id)
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def main():
    exchange = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("UNWIND_EXCHANGE")
    directory = Path(exchange) if exchange else None
    for line in sys.stdin:
        try:
            request = json.loads(line)
        except ValueError:
            response = error_result(-32700, "Parse error")
        else:
            response = dispatch(directory, request)
        if response is not None:
            print(json.dumps(response, ensure_ascii=True), flush=True)


if __name__ == "__main__":
    main()
