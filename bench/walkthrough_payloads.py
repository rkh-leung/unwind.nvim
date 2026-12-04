"""Compare synthetic MCP payloads, with optional pinned Codex host and live trials."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import http.server
import importlib.util
import itertools
import json
import os
from pathlib import Path
import random
import re
from statistics import median
import subprocess
import sys
import tempfile
import threading


ROOT = Path(__file__).resolve().parents[1]
PIN = "codex-cli 0.165.0"
ENCODINGS = ("text", "minified", "objects", "rows")
FIXTURES = {"small": (12, 4), "repeated": (50, 4), "distinct": (50, 47)}
COLUMNS = ("id", "file", "line", "column", "method", "origin")
API_ENV = {"OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "OPENAI_API_BASE",
           "CODEX_AUTH_TOKEN", "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"}


def load_server():
    spec = importlib.util.spec_from_file_location("unwind_server", ROOT / "mcp/unwind/server.py")
    server = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(server)
    return server


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def fixture(name, revision=1):
    count, paths = FIXTURES[name]
    frames = []
    for i in range(count):
        coordinate = i - 1 if i % 13 == 1 else i
        path_index = coordinate % paths
        row = {"id": f"frame-{i + 1 + i // 7}", "file": f"src/模块_{path_index}/worker.py",
               "line": coordinate + 2, "column": 1 + coordinate % 15,
               "origin": "manual" if i % 11 == 0 else "stacktrace"}
        if i % 5:
            row["method"] = f"work_{coordinate % 9}"
        frames.append(row)
    return {"version": 1, "snapshot": f"{revision:032x}", "evidence": frames}


def encode(attachment, encoding):
    if encoding in ("text", "minified", "objects"):
        return attachment
    rows = [[frame.get(key) for key in COLUMNS] for frame in attachment["evidence"]]
    envelope = {"version": attachment["version"], "snapshot": attachment["snapshot"], "columns": list(COLUMNS)}
    if encoding == "path-table":
        paths = list(dict.fromkeys(row[1] for row in rows))
        indices = {path: index for index, path in enumerate(paths)}
        for row in rows:
            row[1] = indices[row[1]]
        envelope["paths"] = paths
    return dict(envelope, evidence=rows)


def decode(payload):
    if "columns" not in payload:
        return payload
    if tuple(payload["columns"]) != COLUMNS:
        raise ValueError("Unexpected columns")
    rows = []
    paths = payload.get("paths")
    for values in payload["evidence"]:
        row = dict(zip(COLUMNS, values, strict=True))
        if row["method"] is None:
            del row["method"]
        if paths is not None:
            index = row["file"]
            if type(index) is not int or not 0 <= index < len(paths):
                raise ValueError("Invalid path index")
            row["file"] = paths[index]
        rows.append(row)
    return {"version": payload["version"], "snapshot": payload["snapshot"], "evidence": rows}


def result(attachment, encoding):
    payload = encode(attachment, encoding)
    text = json.dumps(payload, ensure_ascii=False) if encoding == "text" else compact(payload)
    response = {"content": [{"type": "text", "text": text}]}
    if encoding in ("objects", "rows", "path-table"):
        response["structuredContent"] = payload
    return response


def output_schema(encoding):
    integer = {"type": "integer", "minimum": 1}
    string = {"type": "string"}
    origin = {"enum": ["stacktrace", "manual"]}
    if encoding == "objects":
        entry = {"type": "object", "properties": dict(zip(COLUMNS, [string, string, integer, integer, string, origin])),
                 "required": [key for key in COLUMNS if key != "method"], "additionalProperties": False}
    else:
        entry = {"type": "array", "prefixItems": [string, string, integer, integer, {"type": ["string", "null"]}, origin],
                 "minItems": len(COLUMNS), "maxItems": len(COLUMNS)}
    properties = {"version": {"const": 1}, "snapshot": string, "evidence": {"type": "array", "items": entry}}
    if encoding == "rows":
        properties["columns"] = {"const": list(COLUMNS)}
    return {"type": "object", "properties": properties, "required": list(properties), "additionalProperties": False}


def serve(encoding, phase, directory):
    server = load_server()
    for line in sys.stdin:
        request = None
        try:
            request = json.loads(line)
        except ValueError:
            response = server.error_result(-32700, "Parse error")
        else:
            response = server.dispatch(directory, request)
        data = (response or {}).get("result", {})
        if "tools" in data and phase in ("contract", "probe") and encoding in ("objects", "rows"):
            data["tools"] = [
                dict(tool, outputSchema=output_schema(encoding)) if tool["name"] == "read_investigation" else tool
                for tool in data["tools"]
            ]
        if (response and isinstance(request, dict) and request.get("method") == "tools/call"
                and request["params"]["name"] == "read_investigation" and data and not data.get("isError")):
            payload = result(json.loads(data["content"][0]["text"]), encoding)
            if phase == "probe" and "structuredContent" in payload:
                payload["content"][0]["text"] = json.dumps(payload["structuredContent"], ensure_ascii=False, indent=1)
            response["result"] = payload
        if response is not None:
            print(json.dumps(response), flush=True)


def check_host_version():
    version = subprocess.check_output(["codex", "--version"], text=True).strip()
    if version != PIN:
        raise SystemExit(f"Expected {PIN}, got {version}")


def chatgpt_environment():
    return {key: value for key, value in os.environ.items() if key not in API_ENV}


def check_chatgpt_login():
    status = subprocess.run(["codex", "login", "status"], env=chatgpt_environment(),
                            text=True, capture_output=True)
    if status.returncode or "Logged in using ChatGPT" not in status.stdout + status.stderr:
        raise SystemExit("Live trials require an existing Codex CLI ChatGPT login.")


def launch(directory, encoding, phase, model, prompt, provider=None, include_attachment=True):
    args = ["codex", "-a", "never", "exec", "--json", "--ephemeral", "--ignore-user-config", "--ignore-rules",
            "--skip-git-repo-check", "--sandbox", "read-only", "--disable", "shell_tool", "--disable", "apps",
            "--disable", "skill_search", "--enable", "skip_host_skill_discovery", "-c", 'web_search="disabled"',
            "-m", model]
    if include_attachment:
        if phase == "production":
            server_args = ["-I", "-S", "-B", str(ROOT / "mcp/unwind/server.py"), "."]
        else:
            server_args = ["-I", "-S", "-B", str(Path(__file__).resolve()), "--serve", encoding, phase, "."]
        args.extend(["-c", f"mcp_servers.unwind.command={compact(sys.executable)}",
                     "-c", f"mcp_servers.unwind.args={compact(server_args)}",
                     "-c", "mcp_servers.unwind.required=true",
                     "-c", 'code_mode.direct_only_tool_namespaces=["mcp__unwind__", "unwind"]',
                     "-c", 'mcp_servers.unwind.tools.read_investigation.approval_mode="approve"',
                     "-c", 'mcp_servers.unwind.tools.propose_walkthrough.approval_mode="approve"'])
    if provider:
        args.extend(["-c", 'model_provider="fixture"', "-c", 'model_providers.fixture.name="Fixture"',
                     "-c", f"model_providers.fixture.base_url={compact(provider)}",
                     "-c", 'model_providers.fixture.wire_api="responses"',
                     "-c", "model_providers.fixture.request_max_retries=0",
                     "-c", "model_providers.fixture.stream_max_retries=0"])
    else:
        args.extend(["-c", 'forced_login_method="chatgpt"', "-c", 'model_reasoning_effort="low"'])
    return subprocess.run(args + ["-"], cwd=directory, input=prompt, capture_output=True, text=True,
                          timeout=180, env=chatgpt_environment())


def run_turn(data, encoding, phase, model, prompt, provider=None, include_attachment=True):
    with tempfile.TemporaryDirectory(prefix="unwind-bench-") as directory:
        path = Path(directory)
        if include_attachment:
            (path / "snapshot.json").write_text(compact(data), encoding="utf-8")
        try:
            process = launch(directory, encoding, phase, model, prompt, provider, include_attachment)
        except subprocess.TimeoutExpired:
            return {"usage": {}, "calls": 0, "trace_reads": 0, "retries": 0, "failure": "Turn timed out",
                    "reply": "", "draft": None, "prompt_bytes": len(prompt.encode("utf-8"))}
        events = []
        for line in process.stdout.splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                continue
        items = [event["item"] for event in events if event["type"] == "item.completed"]
        completion = next((event for event in events if event["type"] == "turn.completed"), {})
        errors = [event for event in events if event["type"] in ("error", "turn.failed")]
        draft_path = path / "draft.json"
        usage = completion.get("usage", {})
        requests = [item for item in items if item["type"] == "mcp_tool_call"]
        trace_reads = sum(str(item.get("tool", "")).endswith("read_investigation") for item in requests)
        return {
            "usage": usage, "calls": len(requests), "trace_reads": trace_reads,
            "retries": sum(bool(re.search(r"retry|reconnect", compact(error), re.I)) for error in errors),
            "failure": (process.stderr[-2000:] or compact(errors)) if process.returncode or not completion or any(event["type"] == "turn.failed" for event in errors) else None,
            "reply": next((item["text"] for item in reversed(items) if item["type"] == "agent_message"), ""),
            "draft": json.loads(draft_path.read_text(encoding="utf-8")) if draft_path.exists() else None,
            "prompt_bytes": len(prompt.encode("utf-8")),
        }


def bytes_for(data, encoding):
    payload = result(data, encoding)
    return {"text_bytes": len(payload["content"][0]["text"].encode("utf-8")),
            "result_bytes": len(json.dumps(payload).encode("utf-8"))}


def request_and_score(data):
    frames = data["evidence"]
    sample = [frames[index] for index in (0, 1, len(frames) // 2, len(frames) - 1)]
    ids = [row["id"] for row in sample]
    request = ("Call read_investigation. Reply with just a JSON object with keys count (the number of attached frames) "
               "and citations (the complete frame objects, with absent fields omitted) for these IDs in order: "
               + ", ".join(ids) + ". Also call propose_walkthrough with one step for each of those frames.")
    reference = {row["id"]: row for row in sample}

    def score(turn):
        match = re.search(r"\{.*\}", turn["reply"], re.S)
        try:
            answer = json.loads(match[0]) if match else {}
        except ValueError:
            answer = {}
        rows = answer.get("citations")
        rows = rows if isinstance(rows, list) else []
        observed = {row["id"]: row for row in rows if isinstance(row, dict) and isinstance(row.get("id"), str)}
        draft_ids = [step["id"] for step in (turn["draft"] or {}).get("steps", [])]
        return {"frame_count_correct": answer.get("count") == len(frames),
                "sample_ids_covered": len(reference.keys() & observed.keys()), "sample_size": len(sample),
                "citations_correct": sum(observed.get(key) == row for key, row in reference.items()),
                "draft_selection_correct": draft_ids == ids}
    return request, score


def run_followups(model, repetitions, jobs):
    data = fixture("repeated")
    first_request, _ = request_and_score(data)
    queries = ("Reply with READY without using tools.", "Read the current attachment and cite its final frame.",
               "Explain the included earlier draft step without looking up its frame.")
    for repetition in range(repetitions):
        first = run_turn(data, "text", "encoding", model, first_request)
        print(compact(dict(first, phase="followup-baseline", repetition=repetition)), flush=True)
        if first["failure"] or not first["draft"]:
            continue
        def qualify(message):
            return re.sub(r"\bframe-\d+\b", lambda match: data["snapshot"] + "/" + match[0], message)
        history = compact([{"role": "user", "text": qualify(first_request)},
                           {"role": "assistant", "text": qualify(first["reply"])}])
        changed = fixture("repeated", revision=2)
        changed["evidence"] = changed["evidence"][1:]
        revised_data = ((False, data), (True, changed))
        def followup(case):
            replay, (revision_changed, current), scenario = case
            step = first["draft"]["steps"][0]
            context = "" if scenario != 2 else "\nIncluded step: " + compact({
                "reference": data["snapshot"] + "/" + step["id"], "note": step["note"],
            })
            prompt = "Frame references qualified by snapshot refer only to that snapshot."
            if replay:
                prompt += "\nConversation: " + history
            prompt += context + "\nRequest: " + queries[scenario]
            turn = run_turn(current, "text", "encoding", model, prompt)
            expected_reads = int(scenario == 1)
            print(compact(dict(turn, phase="followup", scenario=scenario, replay=replay,
                               changed=revision_changed, repetition=repetition,
                               expected_reads=expected_reads,
                               replay_bytes=len(history.encode("utf-8")) if replay else 0,
                               context_bytes=len(context.encode("utf-8")))), flush=True)
            return (replay, revision_changed, scenario), turn

        cases = list(itertools.product((False, True), revised_data, range(3)))
        random.Random(73 + repetition).shuffle(cases)
        with ThreadPoolExecutor(max_workers=jobs) as executor:
            turns = dict(executor.map(followup, cases))

        def difference(first, second):
            return {key: second["usage"][key] - first["usage"][key]
                    for key in ("input_tokens", "cached_input_tokens", "output_tokens")
                    if key in first["usage"] and key in second["usage"]}

        for changed, scenario in itertools.product((False, True), range(3)):
            print(compact(dict(phase="replay-delta", changed=changed, scenario=scenario, repetition=repetition,
                               **difference(turns[False, changed, scenario], turns[True, changed, scenario]))),
                  flush=True)
        for replay, changed in itertools.product((False, True), repeat=2):
            print(compact(dict(phase="reread-delta", changed=changed, replay=replay, repetition=repetition,
                               **difference(turns[replay, changed, 0], turns[replay, changed, 1]))), flush=True)


def forwarded_text(output):
    texts = [output] if isinstance(output, str) else [item["text"] for item in output if item["type"] == "input_text"]
    texts = [re.sub(r"^Wall time: [^\n]+\nOutput:\n?", "", text) for text in texts]
    payloads = [text for text in texts if text.lstrip().startswith("{")]
    assert len(payloads) == 1, "Expected one JSON payload in the model-facing result"
    return payloads[0]


def verify_host(fixtures):
    """Drive the pinned CLI from a loopback provider and compare model-facing results."""
    check_host_version()
    pages = []
    tool = None
    error = None
    page_limit = None

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            nonlocal tool, error
            try:
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                output = next((item["output"] for item in request["input"]
                               if item["type"] == "function_call_output"
                               and item["call_id"] == f"call_fixture_{len(pages)}"), None)
                args = {"limit": page_limit} if page_limit else {}
                if output is not None:
                    forwarded = forwarded_text(output)
                    page = json.loads(forwarded)
                    pages.append(forwarded)
                    cursor = page.get("next_after")
                    if cursor:
                        assert len(pages) < 50, "Pagination did not terminate"
                        args.update(after=cursor, snapshot=page["snapshot"])
                    else:
                        item = {"type": "message", "id": "msg_fixture", "role": "assistant",
                                "content": [{"type": "output_text", "text": "Fixture complete."}]}
                        self.respond(item)
                        return
                if tool is None:
                    declared = [(item, None) for item in request.get("tools", [])]
                    declared.extend((member, namespace["name"]) for namespace in request.get("tools", [])
                                    if namespace.get("type") == "namespace" for member in namespace["tools"])
                    tool = next((entry for entry in declared if entry[0].get("name", "").endswith("read_investigation")),
                                None)
                    assert tool is not None, "Fixture could not find the read tool"
                definition, namespace = tool
                sequence = len(pages)
                item = {"type": "function_call", "id": f"fc_fixture_{sequence}",
                        "call_id": f"call_fixture_{sequence}", "name": definition["name"], "arguments": compact(args)}
                if namespace:
                    item["namespace"] = namespace
                self.respond(item)
            except (AssertionError, ValueError, KeyError) as caught:
                error = str(caught)
                self.send_error(400, "Fixture could not read the tool result")

        def respond(self, item):
            events = [{"type": "response.output_item.done", "item": item},
                      {"type": "response.completed", "response": {"id": f"resp_{len(pages)}"}}]
            body = "".join(f"data: {compact(event)}\n\n" for event in events).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        provider = f"http://127.0.0.1:{server.server_port}/v1"

        def probe(data, encoding, phase, limit=None):
            nonlocal tool, error, page_limit
            tool, error, page_limit = None, None, limit
            pages.clear()
            turn = run_turn(data, encoding, phase, "gpt-5", "Read the synthetic fixture.", provider)
            if error or turn["failure"] or turn["reply"] != "Fixture complete.":
                raise RuntimeError(f"{encoding}: {error or turn['failure'] or turn['reply']}")
            assert turn["trace_reads"] == len(pages)

        try:
            for name, encoding in itertools.product(fixtures, ENCODINGS):
                data = fixture(name)
                probe(data, encoding, "probe")
                assert len(pages) == 1
                forwarded = pages[0]
                assert decode(json.loads(forwarded)) == data
                expected = (result(data, encoding)["content"][0]["text"] if encoding in ("text", "minified")
                            else json.dumps(encode(data, encoding), ensure_ascii=False, indent=1))
                assert (forwarded == expected) == (encoding in ("text", "minified"))
                print(compact({"host": PIN, "fixture": name, "encoding": encoding, "copies": 1, "roundtrip": True,
                               "model_result_bytes": len(forwarded.encode("utf-8"))}), flush=True)

            data = fixture("distinct")
            for limit, expected_sizes in ((None, [50]), (20, [20, 20, 10])):
                probe(data, "minified", "production", limit)
                approved = []
                sizes = []
                for index, raw in enumerate(pages):
                    page = json.loads(raw)
                    assert page["snapshot"] == data["snapshot"] and page["version"] == data["version"]
                    approved.extend(page["evidence"])
                    sizes.append(len(page["evidence"]))
                    if index + 1 < len(pages):
                        assert page["next_after"] == page["evidence"][-1]["id"]
                    else:
                        assert "next_after" not in page
                assert sizes == expected_sizes and approved == data["evidence"]
                print(compact({"host": PIN, "production": True, "approved_frames": len(approved),
                               "page_sizes": sizes}), flush=True)
        finally:
            server.shutdown()
            thread.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", nargs=3, metavar=("ENCODING", "PHASE", "DIRECTORY"), help=argparse.SUPPRESS)
    parser.add_argument("--preflight", action="store_true", help="Run one live ChatGPT-authenticated synthetic turn.")
    parser.add_argument("--verify-host", action="store_true", help="Exercise the pinned CLI with a local fake model.")
    parser.add_argument("--live", choices=("encodings", "followups"), help="Send synthetic fixtures to the chosen model.")
    parser.add_argument("--model", help="Required for live trials.")
    parser.add_argument("--fixture", choices=FIXTURES, action="append")
    parser.add_argument("--repetitions", type=int, default=3)
    parser.add_argument("--jobs", type=int, default=1, help="Number of independent fixture sequences to interleave.")
    args = parser.parse_args()
    if args.serve:
        encoding, phase, directory = args.serve
        serve(encoding, phase, Path(directory))
        return
    if args.verify_host:
        verify_host(args.fixture or FIXTURES)
        return
    if args.repetitions < 1 or args.jobs < 1:
        parser.error("--repetitions and --jobs must be positive")
    if (args.live or args.preflight) and not args.model:
        parser.error("--model is required for live trials")
    if args.live or args.preflight:
        check_host_version()
        check_chatgpt_login()
        data = fixture("small")
        prompt, score = request_and_score(data)
        turn = run_turn(data, "text", "encoding", args.model, prompt)
        print(compact(dict(turn, **score(turn), phase="preflight", model=args.model)), flush=True)
        if turn["failure"] or turn["trace_reads"] < 1:
            raise SystemExit("The preflight did not complete an attachment read using the selected model.")
        if args.preflight:
            return
    if args.live == "followups":
        run_followups(args.model, args.repetitions, args.jobs)
        return
    names = args.fixture or FIXTURES
    for name in names:
        data = fixture(name)
        for encoding in (*ENCODINGS, "path-table"):
            assert decode(encode(data, encoding)) == data
            print(compact(dict(bytes_for(data, encoding), fixture=name, encoding=encoding, phase="local")), flush=True)
    if args.live != "encodings":
        return

    def trial(name):
        samples = {}
        data = fixture(name)
        prompt, score = request_and_score(data)
        rng = random.Random(73)
        for phase in ("encoding", "contract"):
            for repetition in range(args.repetitions):
                order = list(ENCODINGS)
                rng.shuffle(order)
                for encoding in order:
                    turn = run_turn(data, encoding, phase, args.model, prompt)
                    key = name, phase, encoding
                    samples.setdefault(key, []).append(turn)
                    print(compact(dict(turn, **score(turn), **bytes_for(data, encoding), fixture=name, phase=phase,
                                       encoding=encoding, repetition=repetition)), flush=True)
        return samples

    samples = {}
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        for results in executor.map(trial, names):
            samples.update(results)
    for (name, phase, encoding), turns in samples.items():
        usage = [turn["usage"] for turn in turns if not turn["failure"] and turn["usage"]]
        print(compact({"fixture": name, "phase": phase, "encoding": encoding, "failures": len(turns) - len(usage),
                       **{"median_" + key: median(item.get(key, 0) for item in usage) if usage else None
                          for key in ("input_tokens", "cached_input_tokens", "output_tokens")}}), flush=True)


if __name__ == "__main__":
    main()
