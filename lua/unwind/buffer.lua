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
      if not view or view.buf ~= buf or view.session ~= state.current() then
        return
      end
      if vim.bo[buf].modified then
        M.update_view_chrome(view.session, buf)
        return
      end
      local width = render_width(buf)
      if width and width ~= view.width then
        M.render(view.session, buf)
      end
    end,
  })

  local function redraw_clean_trace(args)
    local view = rendered_view
    if args.buf ~= buf or not view or vim.bo[buf].modified or not (view.refresh_pending or next(view.edits)) then
      return
    end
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

  if vim.fn.exists('##BufModifiedSet') == 1 then
    vim.api.nvim_create_autocmd('BufModifiedSet', { group = augroup, buffer = buf, callback = redraw_clean_trace })
  else
    vim.api.nvim_create_autocmd('OptionSet', { group = augroup, pattern = 'modified', callback = redraw_clean_trace })
  end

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
  local view = rendered_view
  if not view or not M.has_staged_edits(session) then
    return false
  end
  view.refresh_pending = true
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

local function mark_frame_row(buf, buf_line, line_text, f, session)
  local _, prefix_end = line_text:find('^%^%d+%s')
  if prefix_end then
    vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, 0, {
      end_col = prefix_end,
      conceal = '',
      invalidate = true,
    })
  end

  local file_entry = (f.file_index and session.files) and session.files[f.file_index] or nil
  local is_avail = true
  if file_entry and file_entry.available ~= nil then
    is_avail = file_entry.available
  elseif f.navigable ~= nil then
    is_avail = f.navigable
  end

  -- Keep the row foreground off the stale label so Neovim can draw its error color.
  local text_start = prefix_end or 0
  if prefix_end and f.location_status and f.location_status.stale then
    text_start = math.min(prefix_end + #stale_label, #line_text)
    vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, prefix_end, {
      end_col = text_start,
      hl_group = 'DiagnosticError',
      invalidate = true,
    })
  end
  if text_start < #line_text then
    if f.note ~= nil and f.note ~= '' then
      vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, text_start, {
        end_col = #line_text,
        hl_group = 'UnwindSidebarAnnotated',
        invalidate = true,
      })
    end
    vim.api.nvim_buf_set_extmark(buf, ns_buffer, buf_line, text_start, {
      end_col = #line_text,
      hl_group = is_avail and 'UnwindSidebarMuted' or 'UnwindSidebarMissing',
      invalidate = true,
    })
  end
end

local function ensure_staging_view(session)
  if state.current() ~= session then
    return
  end
  local buf = M.get_or_create()
  if vim.fn.bufwinid(buf) == -1 then
    require('unwind.sidebar').open(session)
  end
  if state.current() ~= session or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not rendered_view or rendered_view.buf ~= buf or rendered_view.session ~= session then
    M.render(session, buf)
  end
  return buf, assert(rendered_view)
end

--- Stage a captured source location. The buffer row owns the edit, so normal
--- undo, deletion, and copying work before the session changes.
local function stage_frame(session, frame, raw_index, replaced, action, insert_row)
  local buf, view = ensure_staging_view(session)
  if not buf or not view then
    return false
  end
  local uid = frame_model.alloc_uid()
  local rows = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local positions = frame_model.positions(session.raw_frames)
  local hidden = replaced and not frame_model.positions(view.frames)[replaced]
  local row = #rows
  local found = false
  if #rows == 1 and rows[1] == '' then
    row = 0
  end
  for index, text in ipairs(rows) do
    local key = tonumber(text:match('^%^(%d+)%s+'))
    local edit = key and view.edits[key]
    local original = positions[edit and edit.replaced or key]
    if replaced and (key == replaced or (edit and edit.replaced == replaced)) then
      if edit and action ~= 'Delete' then
        if edit.action == 'Delete' then
          return false
        elseif action == 'Annotate' then
          local note = frame.note
          frame = vim.tbl_extend('force', edit.frame, {})
          frame.note = note
          action = edit.action
        else
          frame.note = edit.frame.note
        end
      end
      row = index - 1
      found = true
      break
    elseif not replaced and not insert_row and original and original >= raw_index then
      row = index - 1
      break
    end
  end
  if replaced and not found and not hidden then
    return false
  end
  if insert_row and not (#rows == 1 and rows[1] == '') then
    row = insert_row
  end
  local anchor = not replaced and not insert_row and session.raw_frames[raw_index] or nil
  if anchor and frame_model.positions(view.frames)[anchor.uid] then
    anchor = nil
  end
  view.edits[uid] = {
    frame = frame,
    replaced = replaced,
    before_hidden = anchor,
    action = action,
    hidden = hidden,
  }
  if action == 'Add' or action == 'Replace' then
    view.selected_draft = uid
  end
  local last = (found or (#rows == 1 and rows[1] == '')) and row + 1 or row
  local display = vim.tbl_extend('force', frame, { uid = uid })
  local line = M.format_frame_line(display, row + 1, session, view.width)
  if action == 'Delete' then
    line = ('^%d Delete hidden frame: %s'):format(uid, frame.file or frame.path)
    display.location_status = nil
  end
  vim.api.nvim_buf_set_lines(buf, row, last, false, { line })
  mark_frame_row(buf, row, line, display, session)
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    pcall(vim.api.nvim_win_set_cursor, win, { row + 1, 0 })
  end
  vim.bo[buf].modified = true
  return true
end

function M.stage_location(session, frame, index, row)
  return stage_frame(session, frame, index, nil, 'Add', row)
end

local function preserve_original(current, replacement)
  replacement.note = current.note
  replacement.original_location = current.original_location
    or { path = current.path or current.file, line = current.line, col = current.col, checkout = current.checkout }
end

function M.stage_replacement(session, original, replacement)
  local index, current = frame_model.find(session.raw_frames, frame_model.key(original))
  if not index or not current then
    return false
  end
  preserve_original(current, replacement)
  if stage_frame(session, replacement, index, current.uid, 'Replace') then
    vim.notify('Unwind: Replacement staged. Press = in the trace to sync.', vim.log.levels.INFO)
    return true
  end
  return false
end

--- Find the current draft rows for committed occurrences, including edits
--- that have already replaced a row.
local function trace_draft(buf, view)
  local rows = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #rows == 1 and rows[1] == '' then
    rows = {}
  end
  local visible = frame_model.positions(view.frames)
  local locations, row_frames = {}, {}
  for row, line in ipairs(rows) do
    local uid = tonumber(line:match('^%^(%d+)%s+'))
    if uid then
      local edit = view.edits[uid]
      local original = edit and edit.replaced or uid
      if not locations[original] then
        locations[original] = { row = row, uid = uid, edit = edit }
      end
      row_frames[row] = edit and vim.tbl_extend('force', edit.frame, { uid = uid }) or view.frames[visible[uid]]
    end
  end
  return {
    buf = buf,
    tick = vim.api.nvim_buf_get_changedtick(buf),
    session = view.session,
    rows = rows,
    row_frames = row_frames,
    visible = visible,
    locations = locations,
  }
end

function M.trace_draft(session)
  local buf, view = ensure_staging_view(session)
  if buf and view then
    return trace_draft(buf, view)
  end
end

function M.annotation_note(session, frame)
  local view = rendered_view
  if view and M.has_staged_edits(session) then
    local location = trace_draft(view.buf, view).locations[frame.uid]
    if location and location.edit then
      return location.edit.frame.note
    end
  end
  return frame.note
end

function M.stage_move(session, from, to, after)
  if from.uid == to.uid then
    return false
  end
  local draft = M.trace_draft(session)
  local first = draft and draft.locations[from.uid]
  local last = draft and draft.locations[to.uid]
  if not draft or not first or not last then
    return false
  end
  local destination = after and last.row or last.row - 1
  if destination == first.row or destination == first.row - 1 then
    return false
  end
  vim.api.nvim_buf_call(draft.buf, function()
    vim.cmd.move({ range = { first.row }, args = { tostring(destination) } })
  end)
  return true
end

--- Prepare the rows without changing the trace or its staged edits.
function M.prepare_replacements(draft, replacements, checkpoint)
  local buf, view = draft.buf, rendered_view
  if not view or view.buf ~= buf or view.session ~= draft.session then
    return
  end
  local rows = vim.tbl_extend('force', {}, draft.rows)
  local row_frames = vim.tbl_extend('force', {}, draft.row_frames)
  local edits = {}
  local selected = view.selected_draft
  for _, item in ipairs(replacements) do
    if checkpoint then
      checkpoint()
    end
    local original, frame = item.original, item.frame
    local location = draft.locations[original.uid]
    preserve_original(original, frame)
    if location and location.edit then
      frame.note = location.edit.frame.note
    end
    local uid = frame_model.alloc_uid()
    local row = location and location.row or #rows + 1
    local hidden = not draft.visible[original.uid]
    local display = vim.tbl_extend('force', frame, { uid = uid })
    row_frames[row] = display
    rows[row] = M.format_frame_line(display, row, view.session, view.width)
    edits[uid] = { frame = frame, replaced = original.uid, action = 'Replace', hidden = hidden }
    if not hidden and (not selected or (location and selected == location.uid)) then
      selected = uid
    end
  end
  return { view = view, rows = rows, row_frames = row_frames, edits = edits, selected = selected }
end

--- Publish a reviewed set in a single buffer change and undo step.
function M.stage_replacements(draft, prepared)
  local buf, view = draft.buf, prepared and prepared.view
  if not view or rendered_view ~= view or vim.api.nvim_buf_get_changedtick(buf) ~= draft.tick then
    return false
  end
  local rows, row_frames = prepared.rows, prepared.row_frames
  for uid, edit in pairs(prepared.edits) do
    view.edits[uid] = edit
  end
  view.selected_draft = prepared.selected
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, rows)
  -- Rebuild row marks after the single undoable buffer change.
  vim.api.nvim_buf_clear_namespace(buf, ns_buffer, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, ns_active, 0, -1)
  for row, line in ipairs(rows) do
    if row_frames[row] then
      mark_frame_row(buf, row - 1, line, row_frames[row], view.session)
    end
  end
  vim.bo[buf].modified = true
  return true
end

function M.stage_annotation(session, frame, note)
  local index = frame_model.raw_index(session, frame)
  if index then
    local staged = vim.tbl_extend('force', {}, frame)
    local clean = vim.trim(note or '')
    staged.note = clean ~= '' and clean or nil
    return stage_frame(session, staged, index, frame.uid, 'Annotate')
  end
  return false
end

function M.stage_deletion(session, frame)
  local buf, view = ensure_staging_view(session)
  if not buf or not view then
    return false
  end
  if not frame_model.positions(view.frames)[frame.uid] then
    local index = frame_model.raw_index(session, frame)
    return index and stage_frame(session, frame, index, frame.uid, 'Delete')
  end
  for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local uid = tonumber(line:match('^%^(%d+)%s+'))
    local edit = uid and view.edits[uid]
    if uid == frame.uid or (edit and edit.replaced == frame.uid) then
      vim.api.nvim_buf_set_lines(buf, index - 1, index, false, {})
      return true
    end
  end
  return false
end

local function update_added_frame(session, uid, frame, note_only)
  if state.current() ~= session then
    return
  end
  local view = rendered_view
  local edit = view and view.session == session and view.edits[uid]
  if not view or not edit or edit.action ~= 'Add' then
    return
  end
  for row, text in ipairs(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false)) do
    if tonumber(text:match('^%^(%d+)%s+')) == uid then
      local new_uid = frame_model.alloc_uid()
      view.edits[new_uid] = vim.tbl_extend('force', edit, { frame = frame })
      if view.selected_draft == uid then
        view.selected_draft = new_uid
      end
      local display = vim.tbl_extend('force', frame, { uid = new_uid })
      local line = M.format_frame_line(display, row, session, view.width)
      vim.api.nvim_buf_set_lines(view.buf, row - 1, row, false, { line })
      mark_frame_row(view.buf, row - 1, line, display, session)
      if not note_only then
        vim.notify('Unwind: Replacement staged. Press = in the trace to sync.', vim.log.levels.INFO)
      end
      return
    end
  end
end

--- Render active session frames into the buffer
--- Every line corresponds 1:1 to a frame row (line 1 == frame 1, line N == frame N).
--- Chrome (session title + filter/modified status) rendered in winbar,
--- and active frame summary + keymap hint rendered in statusline.
---@param session table
---@param target_buf? integer
---@param target_win? integer
---@param reset_undo? boolean
function M.render(session, target_buf, target_win, reset_undo)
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

  local previous = rendered_view and rendered_view.buf == buf and rendered_view
  local undo_levels
  if reset_undo or (previous and previous.session ~= session) then
    undo_levels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    previous = nil
  end
  if undo_levels or not vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), lines) then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  if undo_levels then
    vim.bo[buf].undolevels = undo_levels
  end
  if vim.bo[buf].modified then
    vim.bo[buf].modified = false
  end
  if buf == canonical_buf then
    -- Undo and redo can restore draft rows after discard or a same-session redraw.
    rendered_view = {
      buf = buf,
      session = session,
      frames = frames,
      width = win_width,
      shifts = shifts,
      edits = previous and previous.edits or {},
      selected_draft = previous and previous.selected_draft or nil,
    }
  end

  if #frames == 0 then
    local message = session.filter_enabled and #(session.raw_frames or {}) > 0 and ' No frames match the filter'
      or ' No frames yet'
    vim.api.nvim_buf_set_extmark(buf, ns_buffer, 0, 0, {
      virt_text = { { message, 'UnwindSidebarMuted' } },
      virt_text_pos = 'eol',
    })
  end

  for idx, frame in ipairs(frames) do
    mark_frame_row(buf, idx - 1, lines[idx], frame, session)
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

  local title = vim.fn.strtrans(session.name or 'Untitled')
  local origins = { imported = 'Imported stack trace', walkthrough = 'Generated code walkthrough' }
  local label = origins[session.origin] or 'Unwind'
  local width = vim.api.nvim_win_get_width(win) - 1
  local function title_at(budget)
    local heading = label .. ': ' .. title
    if vim.api.nvim_strwidth(heading) > budget then
      heading = title
    end
    if vim.api.nvim_strwidth(heading) > budget and budget > 0 then
      heading = text_util.truncate_display(heading, budget - 1) .. '…'
    end
    -- The statusline parser treats a literal closing brace as the end of %{...}.
    return (vim.json.encode(text_util.truncate_display(heading, budget)):gsub('}', '\\x7d'))
  end
  local winbar_text = (" %%{&modified ? %s : %s}%%=%%{&modified ? '[+] ' : ''}"):format(
    title_at(width - 4), title_at(width)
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
  if (session.stale_locations or 0) > 0 then
    clean_hint = #frames > 0 and 'Enter open  R repair' or 'R repair  = sync'
  end
  local flags = (session.checkout_changed and ' [Git]' or '') .. (session.filter_enabled and ' [filter]' or '')
  local status_text = string.format(
    " %s%%<%s%%= %%{&modified ? '= sync  BS discard' : '%s'}  %%#UnwindSidebarMuted#? ",
    count, flags, clean_hint
  )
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

  vim.api.nvim_buf_set_extmark(buf, ns_active, target_buf_line, 0, {
    line_hl_group = 'UnwindSidebarActive',
  })
end

--- Parse a manually entered line (without ^<uid>) into frame objects
---@param line string
---@param session table
---@param config table
---@return table[]? frames
local function parse_manual_buffer_line(line, session, config)
  local clean_trimmed = vim.trim(line)
  local parsed = parser.parse(line, { root = session.root, path_mappings = config.path_mappings })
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
  local edits = rendered_view and rendered_view.buf == buf and rendered_view.edits or {}
  local selected_draft = rendered_view and rendered_view.buf == buf and rendered_view.selected_draft
  local shifts_to_sync = {}
  local pinned = {}
  local hidden_edits = {}
  local staged_uids = {}
  local staged_candidates = {}
  local selected_uid

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed ~= '' then
      local uid = tonumber(trimmed:match('^%^(%d+)%s+'))
      if uid then
        local raw_frame = raw_frames[positions[uid]]
        -- Undo can restore a hidden row. That occurrence is already preserved by merge_visible.
        local edit = edits[uid]
        if edit then
          local staged = vim.tbl_extend('force', {}, edit.frame)
          if staged.expected_source_anchor then
            staged_candidates[#staged_candidates + 1] = staged
          end
          if edit.action == 'Add' or edit.action == 'Replace' then
            staged.uid = staged_uids[uid] and frame_model.alloc_uid() or uid
            staged.capture_source = true
            if selected_draft == uid and not staged_uids[uid] then
              selected_uid = uid
            end
          elseif staged_uids[uid] and not edit.hidden then
            staged = assert(sessions.clone_frame(staged))
          end
          if edit.action == 'Annotate' and shifts[edit.replaced] then
            shifts_to_sync[staged] = shifts[edit.replaced]
          end
          staged_uids[uid] = true
          if edit.replaced then
            seen_uids[edit.replaced] = true
          end
          if edit.hidden then
            hidden_edits[edit.replaced] = edit.action ~= 'Delete' and staged or false
          elseif edit.before_hidden then
            pinned[#pinned + 1] = { before = edit.before_hidden, frame = staged }
          else
            table.insert(reconciled_visible_frames, staged)
          end
          table.insert(
            actions_summary,
            ('%s: %s:%d'):format(edit.action, staged.file or staged.path, staged.line)
          )
        elseif raw_frame and original_positions[uid] then
          if not seen_uids[uid] then
            seen_uids[uid] = true
            table.insert(reconciled_visible_frames, raw_frame)
            if shifts[uid] then
              shifts_to_sync[raw_frame] = shifts[uid]
            end
          else
            -- Duplicate frame (yyp)
            local cloned = assert(sessions.clone_frame(raw_frame))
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
          vim.notify('Unwind: Unrecognized trace row. Undo the edit or press <BS> to discard it.', vim.log.levels.WARN)
          return false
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

  if #staged_candidates > 0 then
    local ctx = git.context()
    for _, frame in ipairs(staged_candidates) do
      local path = frame.resolved_path
      local anchor = git.anchor(path, frame.line, ctx, ctx.modified[path])
      if anchor ~= frame.expected_source_anchor then
        vim.notify('Unwind: Suggested source changed. Discard the edit and review again.', vim.log.levels.WARN)
        return false
      end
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
  for _, entry in ipairs(pinned) do
    local index = frame_model.raw_index({ raw_frames = reconciled_raw_frames }, entry.before)
    table.insert(reconciled_raw_frames, index or #reconciled_raw_frames + 1, entry.frame)
  end
  for index = #reconciled_raw_frames, 1, -1 do
    local frame = reconciled_raw_frames[index]
    local updated = hidden_edits[frame.uid]
    if updated == false then
      table.remove(reconciled_raw_frames, index)
    elseif updated then
      reconciled_raw_frames[index] = updated
    end
  end

  -- The persisted rows are committed by the time a listener sees the projection.
  local saved_sessions = state.ensure_sessions_loaded(session.root)
  local ok, err = sessions.replace_frames(session, reconciled_raw_frames, saved_sessions, config, function()
    revisions.count_stale(session)
    vim.bo[buf].modified = false
  end, selected_uid)
  if not ok then
    vim.notify('Unwind: Sync failed: ' .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  if state.current() ~= session or not vim.api.nvim_buf_is_valid(buf) then
    return true
  end

  session_actions.refresh_active_presentation(session, true)
  M.render(session, buf, nil, true)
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

  local function frame_under_cursor(session)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ''
    local uid = tonumber(line:match('^%^(%d+)%s+'))
    local edit = uid and rendered_view and rendered_view.buf == buf and rendered_view.edits[uid]
    local index = frame_model.find(session.frames, edit and edit.replaced or uid)
    return index, edit and edit.frame or nil, edit and edit.action == 'Add' and uid or nil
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
    local index, draft = frame_under_cursor(s)
    if draft then
      navigation.open_hidden_frame(s, draft)
    elseif index then
      navigation.jump_to_frame(s, index)
    end
  end)

  local function insert_beside_row(after)
    local session = get_active_session()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local index = session and frame_under_cursor(session)
    local frame = index and session.frames[index]
    if M.has_staged_edits(session) then
      require('unwind').add_current_location({
        draft_row = after and row or row - 1,
        draft_tick = vim.api.nvim_buf_get_changedtick(buf),
      })
    else
      local raw = frame_model.raw_index(session, frame) or (after and 0 or 1)
      require('unwind').add_current_location({ index = after and raw + 1 or raw })
    end
  end

  bind('o', 'o', 'Add source location after frame', function()
    insert_beside_row(true)
  end)

  bind('O', 'O', 'Add source location before frame', function()
    insert_beside_row(false)
  end)

  bind('a', 'a', 'Annotate selected frame', function()
    local s = get_active_session()
    if not s then
      return
    end
    local index, draft, uid = frame_under_cursor(s)
    if index then
      require('unwind').annotate(index, s)
    elseif uid and draft then
      require('unwind.ui').prompt_input('Annotate frame', draft.note or '', function(note)
        local frame = vim.tbl_extend('force', draft, {})
        local clean = vim.trim(note)
        frame.note = clean ~= '' and clean or nil
        update_added_frame(s, uid, frame, true)
      end)
    end
  end)

  bind('e', 'e', 'Replace frame with source location', function()
    local s = get_active_session()
    if not s then
      return
    end
    local index, draft, uid = frame_under_cursor(s)
    if index then
      require('unwind').replace_frame_in_session(s, index)
    elseif uid and draft then
      require('unwind.session_actions').replace_frame_in_session(s, nil, function(frame)
        frame.note = draft.note
        update_added_frame(s, uid, frame, false)
      end)
    end
  end)

  bind('s', 's', 'Save session', function()
    local s = get_active_session()
    if s then
      require('unwind').prompt_save_session(s)
    end
  end, true)

  bind('r', 'r', 'Refresh sources and checkout information', function()
    require('unwind').refresh_availability(true)
  end)

  bind('R', 'R', 'Review and stage stale frame repairs in bulk', function()
    local s = get_active_session()
    if s then
      require('unwind.repair').open(s)
    end
  end)

  bind('E', 'E', 'Export session to Markdown', function()
    local s = get_active_session()
    require('unwind').export(s, { mode = 'full', scope = 'all' }, true)
  end)

  bind({ '/', '<leader>f' }, '/ or <leader>f', 'Search frames', function()
    require('unwind').search()
  end)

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
