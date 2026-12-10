local M = {}
local attachment = require('unwind.attachment')
local revisions = require('unwind.revisions')
local state = require('unwind.state')
local api = vim.api
local chats, exchanges, directories, views = {}, {}, {}, {}
local floating_window
local reply_namespace = api.nvim_create_namespace('UnwindChatReply')

local function warn(message)
  vim.notify(message, vim.log.levels.WARN)
end

local function remove_directory(dir)
  if vim.fn.delete(dir, 'rf') == 0 or vim.fn.isdirectory(dir) == 0 then
    directories[dir] = nil
    return true
  end
  return false
end

api.nvim_create_autocmd('VimLeavePre', {
  callback = function()
    for dir in pairs(directories) do
      remove_directory(dir)
    end
  end,
})

local function publish(selected)
  local dir = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. '-unwind-XXXXXX'))
  directories[dir] = true
  local ok, result = pcall(vim.fn.writefile, attachment.lines(selected), dir .. '/snapshot.json')
  if not ok or result ~= 0 then
    remove_directory(dir)
    error('Cannot publish walkthrough attachment')
  end
  return dir
end

local function read_draft(dir, selected)
  local filename = dir .. '/draft.json'
  if vim.fn.filereadable(filename) ~= 1 then
    return
  end
  return attachment.validate(selected, vim.json.decode(table.concat(vim.fn.readfile(filename), '\n')))
end

local function open_draft(selected, proposal)
  attachment.validate(selected, proposal)
  local original = state.current()
  if not require('unwind.buffer').allow_session_update(original) then
    return false
  end
  local capture = selected.capture
  local frames, entries = {}, {}
  for _, step in ipairs(proposal.steps) do
    local entry = selected.entries[step.id]
    local frame = vim.tbl_extend('force', entry, { origin = 'manual', note = step.note })
    frame.uid = nil
    frames[#frames + 1] = frame
    entries[#entries + 1] = entry
  end
  local session = require('unwind.sessions').prepare_create({
    root = capture.root,
    frames = frames,
    origin = 'walkthrough',
    runtime_sha = capture.runtime_sha,
  })
  -- Keep the captured checks even when local source has changed since approval.
  session.primary_repo = capture.primary_repo
  session.checkout_revisions = vim.deepcopy(capture.checkout_revisions)
  for index, frame in ipairs(session.raw_frames) do
    local entry = entries[index]
    frame.checkout = vim.deepcopy(entry.checkout)
    frame.checkout_pending = entry.checkout_pending
    frame.runtime_source = capture.runtime_sha and revisions.from_runtime(entry) or nil
    frame.source_anchor = entry.source_anchor
    frame.method_anchor = vim.deepcopy(entry.method_anchor)
    frame.original_location = vim.deepcopy(entry.original_location)
  end
  require('unwind.events').emit('session_created', session)
  if state.current() ~= original then
    return false
  end
  return require('unwind').activate_session(session)
end

local function with_exchange(id, prompt, action)
  if id and id ~= '' then
    local exchange = exchanges[id]
    if exchange then
      action(exchange)
    else
      warn('Walkthrough exchange is unavailable.')
    end
    return
  end
  local items = vim.tbl_values(exchanges)
  table.sort(items, function(a, b)
    return a.id < b.id
  end)
  if #items == 0 then
    warn('No approved external exchange. Run :UnwindWalkthroughStart to select frames.')
    return
  end
  vim.ui.select(items, {
    prompt = prompt,
    format_item = function(item)
      return ('%s · %d frames · %s'):format(item.selected.capture.name, #item.selected.wire.evidence, item.id)
    end,
  }, function(item)
    if item and exchanges[item.id] == item then
      action(item)
    end
  end)
end

function M.open(id)
  with_exchange(id, 'Open draft from which external exchange?', function(exchange)
    local ok, draft = pcall(read_draft, exchange.dir, exchange.selected)
    if not ok then
      warn('Invalid walkthrough draft. ' .. tostring(draft))
    elseif draft then
      open_draft(exchange.selected, draft)
    else
      warn('No draft in the selected exchange.')
    end
  end)
end

function M.close(id)
  with_exchange(id, 'Close which external exchange?', function(exchange)
    if not remove_directory(exchange.dir) then
      warn('Could not remove exchange ' .. exchange.id .. ' at ' .. exchange.dir)
      return
    end
    exchanges[exchange.id] = nil
    for _, view in pairs(views) do
      if view.exchange == exchange then
        view.exchange, view.approved = nil, nil
        if api.nvim_get_current_buf() == view.buf then
          view.show()
        end
      end
    end
    vim.notify('Closed walkthrough exchange ' .. exchange.id)
  end)
end

local function inspect(title, lines, filetype)
  local buf = api.nvim_create_buf(true, false)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = filetype
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  if api.nvim_win_get_config(0).relative ~= '' then
    local width = math.max(1, math.min(vim.o.columns - 4, math.floor(vim.o.columns * 0.8)))
    local height = math.max(1, math.min(#lines, vim.o.lines - 6))
    api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = 2,
      col = 2,
      width = width,
      height = height,
      style = 'minimal',
      border = 'rounded',
      title = ' ' .. title .. ' ',
    })
  else
    vim.cmd('botright split')
    api.nvim_win_set_buf(0, buf)
  end
  vim.keymap.set('n', 'q', function()
    require('unwind.sidebar').close_view(api.nvim_get_current_win(), true)
  end, { buffer = buf })
  return buf
end

local function inspect_attachment(selected, approved)
  local count = #selected.wire.evidence
  local title = ('Inspect attachment · %d frames · %s'):format(count, approved and 'approved' or 'unapproved')
  vim.notify(title)
  return inspect(title, attachment.lines(selected), 'json')
end

local function owner_key(root, session, plain)
  return vim.json.encode({ root, session and session.id or '', plain and 'plain' or 'trace' })
end

function M.export()
  local view = views[api.nvim_get_current_buf()]
  if view then
    return inspect_attachment(view.capture.attachment, view.approved == view.capture.attachment)
  end
  local session = state.current()
  local root = session and session.root or vim.fn.getcwd()
  local chat = chats[owner_key(root, session, false)]
  local candidates = {}
  if chat then
    candidates[chat.capture.attachment] = chat.approved == chat.capture.attachment
  end
  for _, exchange in pairs(exchanges) do
    local capture = exchange.selected.capture
    if capture.root == root and capture.owner == (session and session.id) then
      candidates[exchange.selected] = true
    end
  end
  local options = vim.tbl_keys(candidates)
  if #options == 1 then
    local selected = options[1]
    return inspect_attachment(selected, candidates[selected])
  end
  warn('Choose an attachment in :UnwindWalkthrough or :UnwindWalkthroughStart and press i to inspect it.')
end

local function codex_result(stdout)
  local reply, usage, failure, completed, diagnostic
  local calls = 0
  for line in vim.gsplit(stdout or '', '\n', { plain = true, trimempty = true }) do
    local ok, event = pcall(vim.json.decode, line)
    if ok and type(event) == 'table' then
      if event.type == 'turn.completed' then
        completed, usage = true, event.usage
      elseif event.type == 'item.completed' and type(event.item) == 'table' then
        if event.item.type == 'agent_message' and type(event.item.text) == 'string' then
          reply = event.item.text
        elseif event.item.type == 'mcp_tool_call' then
          calls = calls + 1
        end
      elseif event.type == 'turn.failed' then
        failure = type(event.error) == 'table' and event.error.message or 'Turn failed'
      elseif event.type == 'error' then
        diagnostic = type(event.message) == 'string' and event.message or nil
      end
    end
  end
  return vim.trim(reply or ''), usage, calls, failure, completed, diagnostic
end

local function usage_label(turn)
  local usage = turn.usage
  local label = 'Token usage unavailable'
  if type(usage) == 'table' and type(usage.input_tokens) == 'number' and type(usage.output_tokens) == 'number' then
    label = ('Tokens · %d input'):format(usage.input_tokens)
    if type(usage.cached_input_tokens) == 'number' then
      label = label .. (' (%d cached)'):format(usage.cached_input_tokens)
    end
    label = label .. (' · %d output'):format(usage.output_tokens)
  end
  if turn.calls > 0 then
    label = label .. (' · MCP calls: %d'):format(turn.calls)
  end
  return label
end

local function qualified(text, snapshot)
  return (
    text:gsub('()%f[%w](frame%-%d+)%f[^%w_%-]', function(position, ref)
      local prefix = text:sub(math.max(1, position - 33), position - 1)
      local previous_snapshot = prefix:match('([0-9a-f]+)/$')
      if (previous_snapshot and #previous_snapshot == 32) or prefix:match('no%-attachment/$') then
        return ref
      end
      return (snapshot or 'no-attachment') .. '/' .. ref
    end)
  )
end

local function build_prompt(turns, selected, request, context)
  local history = {}
  for _, turn in ipairs(turns) do
    history[#history + 1] = { role = 'user', text = qualified(turn.request, turn.snapshot) }
    history[#history + 1] = { role = 'assistant', text = qualified(turn.reply, turn.snapshot) }
  end
  local instruction = 'Answer the request. A snapshot/frame-N reference belongs only to that snapshot.'
    .. ' Earlier conversations may refer to attachments that are unavailable.'
  if #selected.wire.evidence > 0 then
    instruction = instruction
      .. '\nCurrent attachment: '
      .. selected.wire.snapshot
      .. '. Use read_investigation only when the request needs attached frame metadata.'
      .. ' If more frames are needed, pass next_after as after with the returned snapshot.'
      .. ' Use propose_walkthrough for an ordered subset of up to 64 distinct current frame IDs when requested.'
  end
  local lines = { instruction, 'Conversation: ' .. vim.json.encode(history) }
  if #context > 0 then
    lines[#lines + 1] = 'Explicitly included draft steps: ' .. vim.json.encode(context)
  end
  lines[#lines + 1] = 'Request:\n' .. request
  return table.concat(lines, '\n')
end

local function codex_args(dir)
  local argv = {
    'codex',
    '-a',
    'never',
    'exec',
    '--json',
    '--ephemeral',
    '--ignore-user-config',
    '--ignore-rules',
    '--skip-git-repo-check',
    '--sandbox',
    'read-only',
    '--disable',
    'shell_tool',
    '--disable',
    'apps',
    '--disable',
    'skill_search',
    '--enable',
    'skip_host_skill_discovery',
    '-c',
    'web_search="disabled"',
  }
  if dir then
    local python = vim.fn.exepath('python3')
    local server = api.nvim_get_runtime_file('mcp/unwind/server.py', false)[1]
    assert(python ~= '' and server, 'Trace attachments require python3 and the bundled Unwind MCP server.')
    assert(vim.uv.fs_copyfile(server, dir .. '/server.py'))
    local command, args = python, { '-I', '-S', 'server.py', '.' }
    if vim.fn.has('unix') == 1 then
      command = '/usr/bin/env'
      args = { '-i', python, '-I', '-S', 'server.py', '.' }
    end
    vim.list_extend(argv, {
      '-c',
      'mcp_servers.unwind.command=' .. vim.json.encode(command),
      '-c',
      'mcp_servers.unwind.args=' .. vim.json.encode(args),
      '-c',
      'mcp_servers.unwind.required=true',
      '-c',
      'code_mode.direct_only_tool_namespaces=["mcp__unwind__", "unwind"]',
      '-c',
      'mcp_servers.unwind.tools.read_investigation.approval_mode="approve"',
      '-c',
      'mcp_servers.unwind.tools.propose_walkthrough.approval_mode="approve"',
    })
  end
  argv[#argv + 1] = '-'
  return argv
end

local function create_view(session, plain, external, chat_key)
  local view = { capture = attachment.capture(not plain and session or nil) }
  local buf = api.nvim_create_buf(true, true)
  view.buf = buf
  views[buf] = view
  api.nvim_buf_set_name(buf, 'unwind://walkthrough/' .. attachment.id())
  vim.bo[buf].bufhidden = external and 'wipe' or 'hide'
  vim.bo[buf].swapfile = false
  local win, origin, job, completed_draft
  local closed = false
  local prefix, turns, context = {}, {}, {}
  local row_offset
  local cursor = { 1, 0 }
  local title = external and 'External walkthrough' or 'Unwind chat'

  local function request_text()
    if external then
      return ''
    end
    return table.concat(api.nvim_buf_get_lines(buf, #prefix, -1, false), '\n')
  end

  local function freshness()
    return plain and 'current' or attachment.freshness(view.capture, state.current())
  end

  local function render(request, target)
    prefix = {
      title,
      external and 'y approve and publish · q close'
        or 'e edit request · y approve and send · p inspect request · o open draft · Ctrl-C cancel · q hide',
      'Space toggle row or range · a select all · x clear · R restore visible · i inspect attachment · r recapture',
    }
    local capture = view.capture
    local selected = capture.attachment
    local attached = #selected.wire.evidence
    view.freshness = freshness()
    local freshness_label = ({
      evidence = ' · earlier capture; r to recapture',
      visibility = ' · sidebar visibility changed; r to recapture',
    })[view.freshness] or ''
    prefix[#prefix + 1] = ('Source: %s · %d/%d frames · %s%s'):format(
      capture.name,
      attached,
      #capture.rows,
      view.approved == selected and 'approved' or 'unapproved',
      freshness_label
    )
    if not external then
      vim.list_extend(prefix, {
        'd include a draft step · D clear included steps',
        'Follow-ups replay earlier messages, which may retain shared context. Use a fresh chat to omit history.',
      })
    end
    if view.exchange and exchanges[view.exchange.id] then
      prefix[#prefix + 1] = 'Published exchange: ' .. view.exchange.id
    end
    row_offset = #prefix
    for index, row in ipairs(capture.rows) do
      prefix[#prefix + 1] = ('[%s] %s %s:%d:%d%s%s'):format(
        capture.selected[index] and 'x' or ' ',
        row.id,
        row.file,
        row.line,
        row.column,
        row.method and ' ' .. row.method or '',
        capture.visible[index] and '' or ' [hidden in sidebar]'
      )
    end
    local replies = {}
    if not external then
      for _, turn in ipairs(turns) do
        vim.list_extend(prefix, { '', 'You' })
        vim.list_extend(prefix, vim.split(qualified(turn.request, turn.snapshot), '\n', { plain = true }))
        replies[#replies + 1] = { #prefix, 0 }
        prefix[#prefix + 1] = 'Codex  |  ' .. usage_label(turn)
        vim.list_extend(prefix, vim.split(qualified(turn.reply, turn.snapshot), '\n', { plain = true }))
        replies[#replies][2] = #prefix
        if turn.draft then
          prefix[#prefix + 1] = 'Walkthrough draft · o opens the latest completed draft'
          for _, step in ipairs(turn.draft.proposal.steps) do
            prefix[#prefix + 1] = ('- [%s/%s] %s'):format(turn.snapshot, step.id, step.note)
          end
        end
      end
      if #context > 0 then
        prefix[#prefix + 1] = ('Draft context for next send: %d step(s) · p to inspect'):format(#context)
      end
      vim.list_extend(prefix, { '', 'Request' })
    end
    local lines = vim.deepcopy(prefix)
    if not external then
      vim.list_extend(lines, vim.split(request, '\n', { plain = true }))
    end
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modified = false
    vim.bo[buf].modifiable = not external and not job
    api.nvim_buf_clear_namespace(buf, reply_namespace, 0, -1)
    for _, range in ipairs(replies) do
      api.nvim_buf_set_extmark(buf, reply_namespace, range[1], 0, { end_row = range[2], hl_group = 'UnwindChatReply' })
    end
    if target == 'request' then
      cursor = { #prefix + 1, 0 }
    elseif target == 'reply' and #replies > 0 then
      cursor = { replies[#replies][1] + 1, 0 }
    end
    cursor = { math.min(cursor[1], #lines), 0 }
    if win and api.nvim_win_is_valid(win) then
      api.nvim_win_set_config(win, { title = (' %s · %d selected '):format(title, attached) })
      api.nvim_win_set_cursor(win, cursor)
    end
  end

  function view.show()
    api.nvim_set_hl(0, 'UnwindChatReply', { default = true, link = 'DiagnosticInfo' })
    if win and api.nvim_win_is_valid(win) then
      api.nvim_set_current_win(win)
      cursor = api.nvim_win_get_cursor(win)
      render(request_text())
      return
    end
    if floating_window and api.nvim_win_is_valid(floating_window) then
      api.nvim_win_close(floating_window, true)
    end
    origin = api.nvim_get_current_win()
    local width = math.max(1, math.min(vim.o.columns - 2, math.floor(vim.o.columns * 0.86)))
    local height = math.max(1, math.min(vim.o.lines - 3, math.floor(vim.o.lines * 0.72)))
    win = api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
      col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
      width = width,
      height = height,
      style = 'minimal',
      border = 'rounded',
      title = ' ' .. title .. ' ',
      title_pos = 'center',
    })
    floating_window = win
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    render(request_text())
  end

  local function hide()
    if win and api.nvim_win_is_valid(win) then
      cursor = api.nvim_win_get_cursor(win)
      api.nvim_win_close(win, true)
    end
  end

  api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    callback = function()
      if win and api.nvim_get_current_win() == win then
        cursor = api.nvim_win_get_cursor(win)
      end
    end,
  })
  local function dispose()
    if closed then
      return
    end
    closed = true
    views[buf] = nil
    if chat_key and chats[chat_key] == view then
      chats[chat_key] = nil
    end
    if job then
      job.cancelled = true
      pcall(job.process.kill, job.process, 15)
      if job.dir then
        remove_directory(job.dir)
      end
    end
  end

  function view.close()
    dispose()
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end

  api.nvim_create_autocmd('BufWipeout', { buffer = buf, once = true, callback = dispose })

  local function map(key, callback, desc, mode)
    vim.keymap.set(mode or 'n', key, callback, { buffer = buf, desc = desc })
  end
  local function select_rows(action, first, last)
    cursor = api.nvim_win_get_cursor(win)
    attachment.select(view.capture, action, first, last)
    render(request_text())
  end
  map('q', external and view.close or hide, external and 'Close external selector' or 'Hide walkthrough')
  map('i', function()
    inspect_attachment(view.capture.attachment, view.approved == view.capture.attachment)
  end, 'Inspect attachment')
  map('<Space>', function()
    local row = api.nvim_win_get_cursor(win)[1] - row_offset
    if row >= 1 and row <= #view.capture.rows then
      select_rows('toggle', row, row)
    end
  end, 'Toggle frame selection')
  map('<Space>', function()
    local first, last = vim.fn.line('v') - row_offset, vim.fn.line('.') - row_offset
    vim.cmd('normal! ' .. string.char(27))
    select_rows('toggle', math.min(first, last), math.max(first, last))
  end, 'Toggle frame range', 'x')
  map('a', function()
    select_rows('all')
  end, 'Select all frames')
  map('x', function()
    select_rows('clear')
  end, 'Clear selection')
  map('R', function()
    select_rows('visible')
  end, 'Restore initially visible frames')
  map('r', function()
    local active = state.current()
    if not active or active.id ~= view.capture.owner or active.root ~= view.capture.root then
      warn('Activate the source trace before recapturing its current committed frames.')
      return
    end
    view.capture = attachment.capture(active)
    render(request_text(), not external and 'request' or nil)
  end, 'Recapture committed frames')

  local function capture_changed_since_preview(request)
    local current = freshness()
    if current ~= 'current' and current ~= view.freshness then
      render(request, not external and 'request' or nil)
      local reason = current == 'visibility' and 'Sidebar visibility changed.' or 'The source trace changed.'
      warn(reason .. ' Review this earlier attachment or press r to recapture before approving.')
      return true
    end
  end

  if external then
    map('y', function()
      if capture_changed_since_preview('') then
        return
      end
      local selected = view.capture.attachment
      if #selected.wire.evidence == 0 then
        warn('Select at least one frame to publish an external attachment.')
        return
      end
      if exchanges[selected.wire.snapshot] then
        vim.notify('Walkthrough exchange ' .. view.exchange.id .. ' is already published at ' .. view.exchange.dir)
        return
      end
      local ok, dir = pcall(publish, selected)
      if not ok then
        warn(tostring(dir))
        return
      end
      local exchange = { id = selected.wire.snapshot, selected = selected, dir = dir }
      exchanges[exchange.id] = exchange
      view.approved, view.exchange = selected, exchange
      render('')
      vim.notify('Walkthrough exchange ' .. exchange.id .. ' published at ' .. dir)
    end, 'Approve and publish external attachment')
    render('')
    return view
  end

  local function prompt()
    if not vim.deep_equal(api.nvim_buf_get_lines(buf, 0, #prefix, false), prefix) then
      warn('Undo changes above Request and edit only the request text.')
      return
    end
    local request = vim.trim(request_text())
    if request == '' then
      warn('Enter a request before sending.')
      return
    end
    return build_prompt(turns, view.capture.attachment, request, context), request
  end

  map('<C-c>', function()
    if job then
      job.cancelled = true
      pcall(job.process.kill, job.process, 15)
      remove_directory(job.dir)
    end
  end, 'Cancel the Codex request')
  map('o', function()
    if not completed_draft then
      warn('No completed walkthrough draft in this chat.')
      return
    end
    hide()
    if origin and api.nvim_win_is_valid(origin) then
      api.nvim_set_current_win(origin)
    end
    open_draft(completed_draft.selected, completed_draft.proposal)
  end, 'Open the latest completed draft')
  map('e', function()
    if not job then
      api.nvim_win_set_cursor(win, { #prefix + 1, 0 })
      vim.cmd('startinsert')
    end
  end, 'Edit the request')
  map('d', function()
    if job then
      return
    end
    local choices = {}
    for index = #turns, 1, -1 do
      local turn = turns[index]
      if turn.draft then
        for _, step in ipairs(turn.draft.proposal.steps) do
          choices[#choices + 1] = {
            reference = turn.snapshot .. '/' .. step.id,
            note = qualified(step.note, turn.snapshot),
          }
        end
      end
    end
    if #choices == 0 then
      warn('No completed walkthrough draft in this chat.')
      return
    end
    vim.ui.select(choices, {
      prompt = 'Include a draft step in the next request',
      format_item = function(step)
        return step.reference .. ' · ' .. step.note
      end,
    }, function(step)
      if not step or closed or job then
        return
      end
      for _, included in ipairs(context) do
        if vim.deep_equal(included, step) then
          return
        end
      end
      context[#context + 1] = step
      render(request_text(), 'request')
    end)
  end, 'Include a draft step')
  map('D', function()
    context = {}
    render(request_text(), 'request')
  end, 'Clear included draft context')
  map('p', function()
    local input = prompt()
    if input then
      inspect('Inspect request', vim.split(input, '\n', { plain = true }), 'text')
    end
  end, 'Inspect request and replay')

  map('y', function()
    if job then
      return
    end
    local input, request = prompt()
    if not input or capture_changed_since_preview(request) then
      return
    end
    local selected = view.capture.attachment
    local has_frames = #selected.wire.evidence > 0
    local turn = { snapshot = has_frames and selected.wire.snapshot or nil, request = request }
    local run = {}
    local function complete(result)
      local ok, proposal = true, nil
      local reply, usage, calls, failure, completed, diagnostic = codex_result(result.stdout)
      if run.dir then
        if not closed and not run.cancelled and result.code == 0 and completed and not failure then
          ok, proposal = pcall(read_draft, run.dir, selected)
        end
        remove_directory(run.dir)
      end
      job = nil
      if closed then
        return
      end
      if run.cancelled then
        render(request, 'request')
        vim.notify('Codex request cancelled.')
      elseif result.code ~= 0 or failure or not completed then
        render(request, 'request')
        warn('Codex request failed. ' .. (failure or diagnostic or vim.trim(result.stderr or ''):sub(-600)))
      else
        if not ok then
          warn('Invalid walkthrough draft. ' .. tostring(proposal))
        elseif proposal then
          completed_draft = { selected = selected, proposal = proposal }
          turn.draft = completed_draft
        end
        turn.reply, turn.usage, turn.calls = reply, usage, calls
        turns[#turns + 1] = turn
        context = {}
        render('', 'reply')
      end
    end

    local ok, err = pcall(function()
      if has_frames then
        run.dir = publish(selected)
      else
        run.dir = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. '-unwind-XXXXXX'))
        directories[run.dir] = true
      end
      run.process = vim.system(
        codex_args(has_frames and run.dir or nil),
        { cwd = run.dir, text = true, stdin = input },
        vim.schedule_wrap(complete)
      )
    end)
    if not ok then
      if run.dir then
        remove_directory(run.dir)
      end
      warn('Unable to start Codex. ' .. tostring(err))
      return
    end
    view.approved = selected
    job = run
    render(request, 'request')
    vim.notify('Codex is running in the background.')
  end, 'Approve attachment and send request')

  render(
    #view.capture.attachment.wire.evidence > 0
        and 'Explain this trace and propose a walkthrough of the relevant frames.'
      or '',
    'request'
  )
  return view
end

function M.preview(plain, new_chat)
  local session = state.current()
  local root = session and session.root or vim.fn.getcwd()
  local key = owner_key(root, session, plain)
  local previous = chats[key]
  if previous and (new_chat or not api.nvim_buf_is_valid(previous.buf)) then
    previous.close()
  end
  if not chats[key] then
    chats[key] = create_view(session, plain, false, key)
  end
  chats[key].show()
end

function M.start()
  local session = state.current()
  if not session or #(session.raw_frames or {}) == 0 then
    warn('Open a trace before selecting frames for an external host.')
    return
  end
  local view = create_view(session, false, true)
  view.show()
  return view.buf
end

return M
