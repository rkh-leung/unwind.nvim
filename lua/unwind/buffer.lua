---@module "unwind.buffer"
--- Dedicated modifiable buffer and mini.files-style synchronization engine.
--- Single source of truth for the unwind call-trace buffer ("unwind://sidebar").

local parser = require('unwind.parser')
local sessions = require('unwind.sessions')
local frame_model = require('unwind.frames')
local session_actions = require('unwind.session_actions')
local state = require('unwind.state')
local text_util = require('unwind.text')
local navigation = require('unwind.navigation')
local ui = require('unwind.ui')
local git = require('unwind.git')
local revisions = require('unwind.revisions')

local M = {}

local canonical_buf = nil
local rendered_view = nil

local ns_buffer = vim.api.nvim_create_namespace('unwind_sidebar')
local ns_active = vim.api.nvim_create_namespace('unwind_sidebar_active')
local stale_label = 'Stale'

local function render_width(buf)
  local width
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local win_width = vim.api.nvim_win_get_width(win)
    width = width and math.min(width, win_width) or win_width
  end
  return width
end

--- Set up syntax highlights
local function setup_highlights()
  vim.api.nvim_set_hl(0, 'UnwindSidebarActive', { default = true, link = 'CursorLine' })
  vim.api.nvim_set_hl(0, 'UnwindSidebarMissing', { default = true, link = 'DiagnosticError' })
  vim.api.nvim_set_hl(0, 'UnwindSidebarHeader', { default = true, link = 'Title' })
  vim.api.nvim_set_hl(0, 'UnwindSidebarMuted', { default = true, link = 'Comment' })
  vim.api.nvim_set_hl(0, 'UnwindSidebarAnnotated', { default = true, link = 'Special' })
end

local function can_close_view(buf, keep_staged)
  local session = state.current()
  if not session or #vim.fn.win_findbuf(buf) > 1 or not M.has_unsynced_changes(buf, session) then
    return true
  end

  local buttons = '&Sync\n&Discard\n&Cancel'
  if keep_staged then
    buttons = buttons .. '\n&Keep staged'
  end
  local choice = vim.fn.confirm('Call trace has staged edits.', buttons, keep_staged and 4 or 1)
  if choice == 1 then
    return M.synchronize(buf, session, { skip_confirm = true })
  elseif choice == 2 then
    M.render(session, buf)
    return true
  end
  return keep_staged and choice == 4
end

--- Return the existing canonical unwind buffer if already created, without allocating a new one
---@return integer? bufnr
function M.get()
  if canonical_buf and vim.api.nvim_buf_is_valid(canonical_buf) then
    return canonical_buf
  end

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):find('unwind://sidebar') then
      canonical_buf = b
      return canonical_buf
    end
  end

  return nil
end

--- Get or create the canonical unwind buffer ("unwind://sidebar")
--- Configures buftype=acwrite, bufhidden=hide, buflisted=true, filetype=unwind, modifiable=true, swapfile=false
--- Attaches BufWriteCmd and QuitPre autocmds ONCE.
---@return integer bufnr
function M.get_or_create()
  local existing = M.get()
  if existing then
    return existing
  end

  canonical_buf = vim.api.nvim_create_buf(true, false)
  pcall(vim.api.nvim_buf_set_name, canonical_buf, 'unwind://sidebar')

  local buf = canonical_buf
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].buflisted = true
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'unwind'
  vim.bo[buf].modifiable = true

  -- Attach BufWriteCmd and QuitPre autocmds once for this buffer
  local augroup = vim.api.nvim_create_augroup('UnwindBuffer_' .. buf, { clear = true })

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    group = augroup,
    buffer = buf,
    callback = function()
      local cur_sess = state.current()
      if cur_sess then
        M.synchronize(buf, cur_sess)
      end
    end,
  })

  vim.api.nvim_create_autocmd('QuitPre', {
    group = augroup,
    buffer = buf,
    callback = function()
      -- :q! (cmdbang) skips the prompt entirely and allows the quit
      if vim.v.cmdbang == 1 then
        return
      end
      if not can_close_view(buf) then
        error('Unwind: Closing the trace was cancelled.', 0)
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinResized', {
    group = augroup,
    callback = function()
      local view = rendered_view
      if not view or view.buf ~= buf or view.session ~= state.current() or vim.bo[buf].modified then
        return
      end
      local width = render_width(buf)
      if width and width ~= view.width then
        M.render(view.session, buf)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufModifiedSet', {
    group = augroup,
    buffer = buf,
    callback = function()
      local view = rendered_view
      if view and view.refresh_pending and not vim.bo[buf].modified then
        vim.schedule(function()
          if
            rendered_view == view
            and vim.api.nvim_buf_is_valid(buf)
            and not vim.bo[buf].modified
            and state.current() == view.session
          then
            M.render(view.session, buf)
          end
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWritePost', {
    group = augroup,
    callback = function(args)
      local session = state.current()
      if not session or vim.bo[args.buf].buftype ~= '' or args.file == '' then
        return
      end
      local path = vim.api.nvim_buf_get_name(args.buf)
      if path ~= '' and revisions.refresh_source(session, path) then
        session_actions.refresh_active_presentation(session)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    buffer = buf,
    callback = function()
      if rendered_view and rendered_view.buf == buf then
        rendered_view = nil
      end
      vim.api.nvim_del_augroup_by_id(augroup)
    end,
  })

  M.setup_keymaps(buf)

  return buf
end

--- Configure window options for a window displaying the unwind buffer
---@param win integer
function M.configure_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local options = vim.wo[win][0]
  options.conceallevel = 3
  options.concealcursor = 'nvic'
  options.number = false
  options.relativenumber = false
  options.signcolumn = 'no'
  options.foldcolumn = '0'
  options.statuscolumn = ''
  options.wrap = false
  options.cursorline = false
end

--- Format a single canonical line for a frame
--- Format: `^<uid> <marker><idx> <method_or_NA>  <basename>:<line>`
---@param frame table
---@param idx integer
---@param session table
---@param win_width? integer
---@return string line
function M.format_frame_line(frame, idx, session, win_width)
  local uid = frame.uid or 0
  local file_entry = (frame.file_index and session.files) and session.files[frame.file_index] or nil
  local is_avail = true
  if file_entry and file_entry.available ~= nil then
    is_avail = file_entry.available
  elseif frame.navigable ~= nil then
    is_avail = frame.navigable
  end

  local has_note = frame.note ~= nil and frame.note ~= ''
  local marker = has_note and '●' or ' '
  local num_str = string.format('%2d', idx)
  local prefix = string.format(' %s%s ', marker, num_str)
  local basename = vim.fn.strtrans(vim.fs.basename(frame.file or frame.path or ''))
  local location_status = frame.location_status or {}
  local suffix = location_status.line and '~' or ''
  local line_number = string.format(':%d%s', location_status.line or frame.line or 1, suffix)
  local status = is_avail and vim.fn.strtrans(frame.method or '') or 'N/A'
  local strwidth = vim.api.nvim_strwidth
  win_width = win_width or 36
  local warning = ''
  if location_status.stale then
    warning = stale_label .. ' '
    if #warning + strwidth(line_number) > win_width then
      return string.format('^%d %s', uid, text_util.truncate_display(stale_label, win_width))
    end
    win_width = win_width - #warning
  end

  local width = win_width - strwidth(line_number)
  if width < strwidth(prefix) then
    prefix = ''
  end
  width = width - strwidth(prefix)

  -- Reserve the line suffix first, then share the remaining cells between the filename and method.
  local basename_width = strwidth(basename)
  local filename_budget = math.min(basename_width, math.ceil(width * 2 / 3))
  local status_budget = width - filename_budget - 2
  status = text_util.truncate_display(status, status_budget)
  if status ~= '' then
    status = status .. '  '
  end
  width = width - strwidth(status)

  if basename_width > width then
    local ellipsis = '…'
    basename = width >= strwidth(ellipsis)
        and text_util.truncate_display(basename, width - strwidth(ellipsis)) .. ellipsis
      or ''
  end
  if strwidth(line_number) > win_width then
    line_number = line_number:sub(2)
  end
  return string.format('^%d %s%s%s%s%s', uid, warning, prefix, status, basename, line_number)
end

--- Whether the trace buffer still contains staged edits for this session.
function M.has_staged_edits(session)
  local buf = M.get()
  return buf ~= nil
    and rendered_view ~= nil
    and rendered_view.buf == buf
    and rendered_view.session == session
    and vim.bo[buf].modified
end

--- Require staged rows to be resolved before another operation changes the same session.
function M.allow_session_update(session)
  if session and M.has_staged_edits(session) then
    vim.notify('Unwind: Press = in the trace to sync edits or <BS> to discard them first.', vim.log.levels.WARN)
    return false
  end
  return true
end

--- Defer repainting until the user has finished editing the trace.
function M.defer_refresh_if_editing(session)
  if not M.has_staged_edits(session) then
    return false
  end
  rendered_view.refresh_pending = true
  return true
end

local function editing_frames(buf, session)
  -- The editable rows still refer to the projection from before a deferred refresh.
  if
    rendered_view
    and rendered_view.buf == buf
    and rendered_view.session == session
    and (vim.bo[buf].modified or rendered_view.refresh_pending)
  then
    return rendered_view.frames
  end
  return session.frames or {}
end

--- Check if the unwind buffer has unsynchronized changes
---@param buf integer
---@param session table
---@return boolean
function M.has_unsynced_changes(buf, session)
  buf = buf or canonical_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  if not session then
    return false
  end
  if not vim.bo[buf].modified then
    return false
  end

  -- Verify if content differs from canonical session lines
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local non_blank_lines = {}
  for _, l in ipairs(lines) do
    if vim.trim(l) ~= '' then
      table.insert(non_blank_lines, l)
    end
  end

  local frames = editing_frames(buf, session)
  if #non_blank_lines ~= #frames then
    return true
  end

  for idx, frame in ipairs(frames) do
    local line = non_blank_lines[idx]
    local uid_match = line:match('^%^(%d+)%s+')
    if not uid_match or tonumber(uid_match) ~= frame.uid then
      return true
    end
  end

  return false
end

--- Render active session frames into the buffer
--- Every line corresponds 1:1 to a frame row (line 1 == frame 1, line N == frame N).
--- Chrome (session title + filter/modified status) rendered in winbar,
--- and active frame summary + keymap hint rendered in statusline.
---@param session table
---@param target_buf? integer
---@param target_win? integer
function M.render(session, target_buf, target_win)
  if not session then
    return
  end
  sessions.ensure_uids(session.raw_frames)
  sessions.ensure_uids(session.frames)
  setup_highlights()

  local buf = target_buf or canonical_buf or M.get_or_create()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_clear_namespace(buf, ns_buffer, 0, -1)

  local win_width = render_width(buf) or 36

  local frames = session.frames or {}
  local lines = {}
  local shifts = {}

  if #frames == 0 then
    table.insert(lines, '')
    vim.api.nvim_buf_clear_namespace(buf, ns_active, 0, -1)
  else
    for idx, f in ipairs(frames) do
      table.insert(lines, M.format_frame_line(f, idx, session, win_width))
      if f.location_status and f.location_status.line then
        shifts[f.uid] = f.location_status
      end
    end
  end

  local undo_levels
  if rendered_view and rendered_view.buf == buf and rendered_view.session ~= session then
    -- The shared buffer belongs to a different session now. Its old rows cannot be undone into this one.
    undo_levels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
  end
  if undo_levels or not vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), lines) then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  if undo_levels then
    vim.bo[buf].undolevels = undo_levels
  end
  vim.bo[buf].modified = false
  if buf == canonical_buf then
    rendered_view = { buf = buf, session = session, frames = frames, width = win_width, shifts = shifts }
  end

  if #frames == 0 then
    local message = session.filter_enabled and #(session.raw_frames or {}) > 0 and ' No frames match the filter'
      or ' No frames yet'
    vim.api.nvim_buf_set_extmark(buf, ns_buffer, 0, 0, {
      virt_text = { { message, 'UnwindSidebarMuted' } },
      virt_text_pos = 'eol',
    })
  end

  -- Apply syntax highlights and conceal ^<uid> prefix via extmarks
  for idx, f in ipairs(frames) do
    local buf_line = idx - 1 -- 0-indexed line in buffer
    local line_text = lines[idx] or ''
    local _, prefix_end = line_text:find('^%^%d+%s')
    if prefix_end then
      vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, 0, {
        end_col = prefix_end,
        conceal = '',
      })
    end

    local file_entry = (f.file_index and session.files) and session.files[f.file_index] or nil
    local is_avail = true
    if file_entry and file_entry.available ~= nil then
      is_avail = file_entry.available
    elseif f.navigable ~= nil then
      is_avail = f.navigable
    end

    if f.note ~= nil and f.note ~= '' then
      vim.api.nvim_buf_add_highlight(buf, ns_buffer, 'UnwindSidebarAnnotated', buf_line, 0, -1)
    end

    if not is_avail then
      vim.api.nvim_buf_add_highlight(buf, ns_buffer, 'UnwindSidebarMissing', buf_line, 0, -1)
    else
      vim.api.nvim_buf_add_highlight(buf, ns_buffer, 'UnwindSidebarMuted', buf_line, 0, -1)
    end
    if prefix_end and f.location_status and f.location_status.stale then
      vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, prefix_end, {
        end_col = math.min(prefix_end + #stale_label, #line_text),
        hl_group = 'DiagnosticError',
        priority = 200,
      })
    end
  end

  -- Update chrome (winbar and statusline)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    M.configure_window(win)
  end

  -- Update active frame highlight and cursor
  M.set_active(session, session.active_index or 1, buf, target_win)
end

function M.update_view_chrome(session, buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    M.update_chrome(session, win)
  end
end

function M.clear_view()
  local buf = M.get()
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    M.render({}, buf)
  end
end

--- Update winbar and statusline for window
---@param session table
---@param win? integer
function M.update_chrome(session, win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end

  local title = (session.name or 'Untitled'):gsub('%%', '%%%%')
  local origins = { imported = 'Imported stack trace', walkthrough = 'Generated code walkthrough' }
  local label = origins[session.origin] or 'Unwind'
  local filter_str = session.filter_enabled and ' [filtered]' or ''
  local checkout_str = session.checkout_changed and ' [checkout changed]' or ''
  local winbar_text = string.format(
    " %s: %%<%s%s%s%%=%%{&modified ? '[+] ' : ''}",
    label,
    title,
    filter_str,
    checkout_str
  )
  pcall(function()
    vim.wo[win].winbar = winbar_text
  end)

  local frames = session.frames or {}
  local count = '0 frames'
  local clean_hint = 'o/O add  = sync'
  if #frames > 0 and session.active_index and session.active_index > 0 and frames[session.active_index] then
    count = string.format('%d/%d', session.active_index, #frames)
    clean_hint = 'Enter open  = sync'
  elseif #frames > 0 then
    count = string.format('%d frames', #frames)
    clean_hint = 'Enter open  = sync'
  end
  local status_text =
    string.format(" %s%%=%%< %%{&modified ? '= sync  BS discard' : '%s'}  %%#UnwindSidebarMuted#? ", count, clean_hint)
  pcall(function()
    vim.wo[win].statusline = status_text
  end)
end

--- Update active row highlight and cursor
---@param session table
---@param index number
---@param target_buf? integer
---@param target_win? integer
function M.set_active(session, index, target_buf, target_win)
  local buf = target_buf or canonical_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not session then
    return
  end

  M.update_view_chrome(session, buf)
  if vim.bo[buf].modified or (rendered_view and rendered_view.buf == buf and rendered_view.refresh_pending) then
    return
  end

  local frames = session.frames or {}
  if #frames == 0 then
    return
  end

  index = math.max(1, math.min(index or 1, #frames))
  local target_buf_line = index - 1 -- 0-indexed line

  local win = target_win or vim.fn.bufwinid(buf)
  if
    win ~= -1
    and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_buf(win) == buf
    and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
  then
    pcall(vim.api.nvim_win_set_cursor, win, { index, 0 })
  end

  vim.api.nvim_buf_clear_namespace(buf, ns_active, 0, -1)

  local file_entry = (frames[index].file_index and session.files) and session.files[frames[index].file_index] or nil
  local is_avail = true
  if file_entry then
    is_avail = file_entry.available ~= false
  elseif frames[index].navigable ~= nil then
    is_avail = frames[index].navigable
  end

  vim.api.nvim_buf_add_highlight(buf, ns_active, 'UnwindSidebarActive', target_buf_line, 0, -1)
  if not is_avail then
    vim.api.nvim_buf_add_highlight(buf, ns_active, 'UnwindSidebarMissing', target_buf_line, 0, -1)
  end
end

--- Parse a manually entered line (without ^<uid>) into frame objects
---@param line string
---@param session table
---@param config table
---@return table[]? frames
local function parse_manual_buffer_line(line, session, config)
  local clean_line = line:gsub('^%s*%^%d+%s+', '')
  local clean_trimmed = vim.trim(clean_line)
  local parsed = parser.parse(clean_line, { root = session.root, path_mappings = config.path_mappings })
  if parsed and #parsed > 0 then
    for _, pf in ipairs(parsed) do
      pf.origin = 'manual'
    end
    return parsed
  end

  -- Simple file:line pattern fallback
  local file_cand, line_cand = clean_trimmed:match('^([%w_%-./\\]+%.%w+):(%d+)$')
  local line_number = tonumber(line_cand)
  if file_cand and line_number and line_number >= 1 and line_number < math.huge then
    return {
      {
        path = file_cand,
        file = file_cand,
        line = line_number,
        col = 1,
        origin = 'manual',
      },
    }
  end

  -- Bare file path fallback (if it exists in workspace)
  local is_avail, resolved = navigation.check_file_availability(clean_trimmed, session.root, config.path_mappings)
  if is_avail then
    return {
      {
        path = clean_trimmed,
        file = clean_trimmed,
        resolved_path = resolved,
        line = 1,
        col = 1,
        origin = 'manual',
      },
    }
  end

  return nil
end

--- Diff & Reconciliation Algorithm (triggered by `=` or `:w` or QuitPre)
---@param buf integer
---@param session table
---@param opts? { skip_confirm?: boolean }
---@return boolean success
function M.synchronize(buf, session, opts)
  opts = opts or {}
  buf = buf or canonical_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not session then
    return false
  end
  if rendered_view and rendered_view.buf == buf and rendered_view.session ~= session then
    vim.notify('Unwind: The trace rows belong to a different session.', vim.log.levels.WARN)
    return false
  end

  sessions.ensure_uids(session.raw_frames)
  sessions.ensure_uids(session.frames)

  local unwind = require('unwind')
  local config = unwind.config or {}
  local original_frames = editing_frames(buf, session)

  -- Resolve each staged row against the committed occurrence it represents.
  local raw_frames = session.raw_frames or {}
  local positions = frame_model.positions(raw_frames)
  local original_positions = frame_model.positions(original_frames)

  local seen_uids = {}
  local reconciled_visible_frames = {}
  local actions_summary = {}
  local skipped_lines = {}
  local shifts = rendered_view and rendered_view.buf == buf and rendered_view.shifts or {}
  local shifts_to_sync = {}

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed ~= '' then
      local uid_str = line:match('^%^(%d+)%s+')
      if uid_str then
        local uid = tonumber(uid_str)
        local raw_frame = raw_frames[positions[uid]]
        -- Undo can restore a hidden row. That occurrence is already preserved by merge_visible.
        if raw_frame and original_positions[uid] then
          if not seen_uids[uid] then
            seen_uids[uid] = true
            table.insert(reconciled_visible_frames, raw_frame)
            if shifts[uid] then
              shifts_to_sync[raw_frame] = shifts[uid]
            end
          else
            -- Duplicate frame (yyp)
            local cloned = sessions.clone_frame(raw_frame)
            table.insert(reconciled_visible_frames, cloned)
            if shifts[uid] then
              shifts_to_sync[cloned] = shifts[uid]
            end
            table.insert(
              actions_summary,
              string.format('Duplicate: %s:%d', cloned.file or cloned.path, cloned.line or 1)
            )
          end
        elseif not raw_frame then
          local parsed = parse_manual_buffer_line(line, session, config)
          if parsed then
            for _, pf in ipairs(parsed) do
              table.insert(reconciled_visible_frames, pf)
              table.insert(actions_summary, string.format('Add: %s:%d', pf.file or pf.path, pf.line or 1))
            end
          else
            table.insert(skipped_lines, trimmed)
          end
        end
      else
        -- User opened a line with o/O or pasted path/to/file.lua:42
        local parsed = parse_manual_buffer_line(line, session, config)
        if parsed then
          for _, pf in ipairs(parsed) do
            table.insert(reconciled_visible_frames, pf)
            table.insert(actions_summary, string.format('Add: %s:%d', pf.file or pf.path, pf.line or 1))
          end
        else
          table.insert(skipped_lines, trimmed)
        end
      end
    end
  end

  if #skipped_lines > 0 then
    vim.notify(
      'Unwind: Ignored unrecognized line(s) during sync: ' .. table.concat(skipped_lines, ', '),
      vim.log.levels.WARN
    )
  end

  -- Detect removed frames (uid missing from seen_uids)
  for _, vf in ipairs(original_frames) do
    if vf.uid and not seen_uids[vf.uid] then
      local desc = (vf.method and vf.method ~= '') and vf.method or (vf.file or vf.path or '')
      table.insert(actions_summary, string.format('Delete: %s:%d', desc, vf.line or 1))
    end
  end

  -- Compare the relative order of retained rows so deletions and additions do not count as moves.
  local retained_positions = {}
  local retained_index = 0
  for _, frame in ipairs(original_frames) do
    if seen_uids[frame.uid] then
      retained_index = retained_index + 1
      retained_positions[frame.uid] = retained_index
    end
  end

  local reordered_count = 0
  retained_index = 0
  for _, frame in ipairs(reconciled_visible_frames) do
    local original_position = retained_positions[frame.uid]
    if original_position then
      retained_index = retained_index + 1
      if original_position ~= retained_index then
        reordered_count = reordered_count + 1
      end
    end
  end
  if reordered_count > 0 then
    table.insert(actions_summary, string.format('Reorder: %d frame(s) repositioned', reordered_count))
  end

  for _, frame in ipairs(reconciled_visible_frames) do
    local shift = shifts_to_sync[frame]
    if shift then
      table.insert(actions_summary, string.format('Update line: %s:%d → %d', frame.file, frame.line, shift.line))
    end
  end

  -- 4. If no semantic changes exist
  local has_semantic_changes = (#actions_summary > 0) or (#reconciled_visible_frames ~= #original_frames)

  if not has_semantic_changes then
    vim.bo[buf].modified = false
    M.render(session, buf)
    return true
  end

  -- 5. Confirm sync prompt if enabled and not skipped
  if not opts.skip_confirm and config.confirm_sync ~= false then
    local prompt_lines = { 'Synchronize call trace changes?' }
    table.insert(prompt_lines, '')
    for _, act in ipairs(actions_summary) do
      table.insert(prompt_lines, '  • ' .. act)
    end
    local msg = table.concat(prompt_lines, '\n')
    local choice = vim.fn.confirm(msg, '&Sync\n&Discard\n&Cancel', 1)
    if choice == 2 then
      -- discard and re-render
      vim.bo[buf].modified = false
      M.render(session, buf)
      return false
    elseif choice ~= 1 then
      -- cancel
      return false
    end
  end

  if next(shifts_to_sync) then
    local ctx = git.context()
    ctx.disk_only = true
    for index, frame in ipairs(reconciled_visible_frames) do
      local shift = shifts_to_sync[frame]
      if shift then
        local updated, err = revisions.sync_shift(session, frame, shift, ctx)
        if not updated then
          vim.notify('Unwind: ' .. err, vim.log.levels.WARN)
          return false
        end
        reconciled_visible_frames[index] = updated
      end
    end
  end

  -- 6. Filter preservation:
  -- If session.filter_enabled == true, hidden vendor frames from session.raw_frames
  -- must be preserved in their closest relative positions rather than dropped.
  local reconciled_raw_frames = session.filter_enabled
      and frame_model.merge_visible(session.raw_frames, original_frames, reconciled_visible_frames)
    or reconciled_visible_frames

  -- The persisted rows are committed by the time a listener sees the projection.
  local saved_sessions = state.ensure_sessions_loaded(session.root)
  local ok, err = sessions.replace_frames(session, reconciled_raw_frames, saved_sessions, config, function()
    vim.bo[buf].modified = false
  end)
  if not ok then
    vim.notify('Unwind: Sync failed: ' .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  if state.current() ~= session or not vim.api.nvim_buf_is_valid(buf) then
    return true
  end

  session_actions.refresh_active_presentation(session, true)
  M.render(session, buf)
  return true
end

--- Set up keymaps for the unwind buffer
---@param buf integer
function M.setup_keymaps(buf)
  local shortcuts = {}

  local function bind(lhs, label, desc, action, needs_clean_buffer)
    for _, key in ipairs(type(lhs) == 'table' and lhs or { lhs }) do
      vim.keymap.set('n', key, function()
        if needs_clean_buffer and (vim.bo[buf].modified or (rendered_view and rendered_view.refresh_pending)) then
          vim.notify('Unwind: Press = to sync edits or <BS> to discard them.', vim.log.levels.WARN)
          return
        end
        action()
      end, { silent = true, buffer = buf, desc = 'Unwind: ' .. desc })
    end
    table.insert(shortcuts, { label, desc })
  end

  local function get_active_session()
    return state.current()
  end

  bind('=', '= / :w', 'Sync trace edits and verified line updates', function()
    local s = get_active_session()
    if s then
      M.synchronize(buf, s)
    end
  end)

  bind('<BS>', 'Backspace', 'Discard staged edits', function()
    local s = get_active_session()
    if s then
      M.render(s, buf)
    end
  end)

  bind('<CR>', 'Enter', 'Open selected frame', function()
    local s = get_active_session()
    if not s then
      return
    end
    local cursor = vim.api.nvim_win_get_cursor(0)
    local line_idx = cursor[1] -- 1-indexed line in buffer == frame index
    if s.frames and line_idx >= 1 and line_idx <= #s.frames then
      navigation.jump_to_frame(s, line_idx)
    end
  end, true)

  bind('o', 'o', 'Add source location after frame', function()
    local session = get_active_session()
    local index = vim.api.nvim_win_get_cursor(0)[1]
    local frame = session and session.frames and session.frames[index]
    require('unwind').add_current_location({ index = (frame_model.raw_index(session, frame) or 0) + 1 })
  end, true)

  bind('O', 'O', 'Add source location before frame', function()
    local session = get_active_session()
    local index = vim.api.nvim_win_get_cursor(0)[1]
    local frame = session and session.frames and session.frames[index]
    require('unwind').add_current_location({ index = frame_model.raw_index(session, frame) or 1 })
  end, true)

  bind('a', 'a', 'Annotate selected frame', function()
    local s = get_active_session()
    if not s then
      return
    end
    local cursor = vim.api.nvim_win_get_cursor(0)
    local frame_idx = cursor[1]
    if s.frames and frame_idx >= 1 and frame_idx <= #s.frames then
      require('unwind').annotate(frame_idx, s)
    end
  end, true)

  bind('e', 'e', 'Replace frame with source location', function()
    local s = get_active_session()
    if not s then
      return
    end
    local cursor = vim.api.nvim_win_get_cursor(0)
    local frame_idx = cursor[1]
    if s.frames and frame_idx >= 1 and frame_idx <= #s.frames then
      require('unwind').replace_frame_in_session(s, frame_idx)
    end
  end, true)

  bind('s', 's', 'Save session', function()
    local s = get_active_session()
    if s then
      require('unwind').prompt_save_session(s)
    end
  end, true)

  bind('r', 'r', 'Refresh sources and checkout information', function()
    require('unwind').refresh_availability(true)
  end)

  bind('g?', 'g?', "Show selected frame's recorded location and checkout", function()
    require('unwind').show_location(vim.api.nvim_win_get_cursor(0)[1])
  end, true)

  bind('E', 'E', 'Export session to Markdown', function()
    local s = get_active_session()
    require('unwind').export(s, { mode = 'full', scope = 'all' }, true)
  end)

  bind({ '/', '<leader>f' }, '/ or <leader>f', 'Search frames', function()
    require('unwind').search()
  end, true)

  table.insert(shortcuts, { 'dd', 'Stage frame removal' })
  table.insert(shortcuts, { 'yyp', 'Stage frame duplication' })

  bind('q', 'q', 'Close trace window', function()
    if not can_close_view(buf, true) then
      return
    end

    local sidebar = require('unwind.sidebar')
    local cur_win = vim.api.nvim_get_current_win()
    local tracked_sidebar_win = sidebar.get_sidebar_win()

    if tracked_sidebar_win and cur_win == tracked_sidebar_win then
      sidebar.hide()
      local src = sidebar.get_source_window()
      if src and vim.api.nvim_win_is_valid(src) then
        pcall(vim.api.nvim_set_current_win, src)
      end
    else
      sidebar.close_view(cur_win)
    end
  end)

  vim.keymap.set('n', '?', function()
    ui.open_sidebar_help(shortcuts)
  end, { silent = true, buffer = buf, desc = 'Unwind: Show sidebar shortcuts' })
end

return M
