# Historical local-model test preview

This archive preserves the proposed payload and test harness for the former nine-excerpt prototype. The excerpts came from saved files in a clean Neovim process. Each heading records an evidence ID, relative path, and starting line at the time of capture. The current workflow shares approved frame metadata. See the [prototype review](walkthrough-review.md) for trial status and the [MCP reference](mcp.md) for current usage.

## Proposed instruction before the JSON

Build an ordered :UnwindClipboard walkthrough with every evidence id and briefly explain each branch. Return only JSON array of objects with id and note fields. Evidence:

## Source excerpts

### command · plugin/unwind.lua line 10

```lua
vim.api.nvim_create_user_command('UnwindClipboard', function()
  require('unwind').ingest_clipboard(true)
end, { desc = 'Ingest stacktrace from clipboard' })

vim.api.nvim_create_user_command('UnwindSelection', function(opts)
```

### guard · lua/unwind/init.lua line 392

```lua
  if not trace.allow_session_update(state.current()) then
    return
  end
  return ingest.from_clipboard(M.config, state, function(sess, capture_context)
    M.activate_session(sess, capture_context)
```

### clipboard · lua/unwind/ingest.lua line 83

```lua
  local text = vim.fn.getreg('+')
  if not text or text == '' then
    vim.notify('Unwind: Clipboard (+) is empty.', vim.log.levels.WARN)
    return nil
  end
```

### empty · lua/unwind/ingest.lua line 84

```lua
  if not text or text == '' then
    vim.notify('Unwind: Clipboard (+) is empty.', vim.log.levels.WARN)
    return nil
  end

```

### parse · lua/unwind/ingest.lua line 101

```lua
  local frames = parser.parse(text, {
    root = root,
    path_mappings = config.path_mappings,
    max_frames = config.max_frames,
  })
```

### invalid · lua/unwind/ingest.lua line 106

```lua
  if #frames == 0 then
    vim.notify('Unwind: No stack frames recognized in clipboard.', vim.log.levels.WARN)
    return nil
  end

```

### capture · lua/unwind/ingest.lua line 15

```lua
    local session = sessions.prepare_create({
      root = root,
      frames = frames,
      runtime_sha = revisions.trace_runtime_sha(text),
      filter_enabled = config.filter_out_of_project or false,
```

### activate · lua/unwind/init.lua line 283

```lua
  sidebar.open(session)
  events.emit('session_activated', session)

  if session.frames and #session.frames > 0 then
    local target = (session.active_index and session.active_index > 0) and session.active_index or 1
```

### jump · lua/unwind/init.lua line 288

```lua
    M.jump_to_frame(target)
  else
    session.active_index = 0
    session.active_file_index = 0
    decorator.clear()
```

## Python test host

This listing reproduces the previously proposed temporary host. The approval was declined before its file was created. The listing is shown for review only.

```python
import subprocess, json, pathlib
directory=pathlib.Path('/private/tmp/unwind-walk-host-dir').read_text().strip()
p=subprocess.Popen(['python3','scripts/walkthrough_mcp.py',directory],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
def rpc(i,method,params):
    p.stdin.write(json.dumps(dict(jsonrpc='2.0',id=i,method=method,params=params))+'\n');p.stdin.flush()
    return json.loads(p.stdout.readline())['result']
rpc(1,'initialize',{'protocolVersion':'2025-06-18','clientInfo':{'name':'local-test','version':'1'},'capabilities':{}})
p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');p.stdin.flush()
rpc(2,'tools/list',{})
r=rpc(3,'tools/call',{'name':'read_investigation','arguments':{}})
s=json.loads(r['content'][0]['text'])
prompt='Build an ordered :UnwindClipboard walkthrough with every evidence id and briefly explain each branch. Return only JSON array of objects with id and note fields. Evidence: '+json.dumps(s['evidence'])
out=subprocess.run(['/private/tmp/unwind-local-model'],input=prompt,text=True,capture_output=True)
if out.returncode: raise SystemExit(out.stderr[:400] or out.stdout[:400])
v=out.stdout
steps=json.loads(v[v.index('['):v.rindex(']')+1])
r=rpc(4,'tools/call',{'name':'propose_walkthrough','arguments':{'snapshot':s['snapshot'],'steps':steps}})
print(r)
assert not r.get('isError')
```

## Swift model process

This source was read from the temporary Swift file. The Python subprocess would execute its compiled binary.

```swift
import Foundation
import FoundationModels
guard SystemLanguageModel.default.isAvailable else {
    print("Local model unavailable: \(SystemLanguageModel.default.availability)")
    exit(2)
}
let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)!
let response = try await LanguageModelSession().respond(to: input)
print(response.content)
```

## Python MCP server

The host also starts the [Unwind stdio server](../mcp/unwind/server.py). It reads the snapshot and writes the accepted draft.
