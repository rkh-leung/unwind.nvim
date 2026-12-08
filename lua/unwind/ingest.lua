-- lua/unwind/ingest.lua
-- Stacktrace ingestion from text, clipboard, files, line ranges, and visual selections

local parser = require('unwind.parser')
local sessions = require('unwind.sessions')
local revisions = require('unwind.revisions')
local events = require('unwind.events')
local git = require('unwind.git')

local M = {}
local default_max_bytes = 2 * 1024 * 1024

local function capture_session(root, frames, text, config, activate, prepare, report)
  local function capture(checkouts, work)
    local context = git.context(checkouts, work)
    if work then
      local resolution = parser.resolution_context(root, config.path_mappings, nil, work)
      for _, frame in ipairs(frames) do
        work.checkpoint()
        parser.resolve_frame(frame, resolution)
      end
    end
    local session = sessions.prepare_create({
      root = root,
      frames = frames,
      origin = 'imported',
      runtime_sha = revisions.trace_runtime_sha(text),
      filter_enabled = config.filter_out_of_project or false,
    }, context, work and work.checkpoint)
    return session, context
  end

  local function publish(session, context, still_current)
    context.track_buffer, context.track_path = nil, nil
    -- Creation listeners can change buffers or checkouts before activation.
    local can_reuse = not events.has_listeners('session_created')
    events.emit('session_created', session)
    if not can_reuse and still_current and not still_current() then
      return
    end
    if activate(session, can_reuse and context or nil) == false then
      return
    end
    report()
    return session
  end

  if prepare and prepare(root, frames, capture, publish) then
    return
  end
  return publish(capture())
end

local function report_import(count, byte_limit, frame_limit, input)
  local lines = { ('Unwind: Retained %d frame%s.'):format(count, count == 1 and '' or 's') }
  if byte_limit then
    lines[#lines + 1] = ('Byte limit truncated input (%d byte%s).'):format(byte_limit, byte_limit == 1 and '' or 's')
  end
  if frame_limit then
    lines[#lines + 1] = ('Frame limit truncated trace (%d frame%s).'):format(
      frame_limit,
      frame_limit == 1 and '' or 's'
    )
  end
  if count == 0 then
    lines[#lines + 1] = ('No stack frames recognized in %s.'):format(input)
  end
  local level = (byte_limit or frame_limit or count == 0) and vim.log.levels.WARN or vim.log.levels.INFO
  vim.notify(table.concat(lines, ' '), level)
end

local function ingest_text(text, config, activate, prepare, input)
  local max_bytes = math.floor(config.max_input_bytes or default_max_bytes)
  local byte_limit = #text > max_bytes and max_bytes or nil
  if byte_limit then
    local next_byte = text:sub(byte_limit + 1, byte_limit + 1)
    text = text:sub(1, byte_limit)
    if next_byte ~= '\r' and next_byte ~= '\n' then
      -- A coordinate or method can look complete even when cut in the middle.
      text = text:sub(1, text:match('^.*()[\r\n]') or 0)
    end
  end

  local root = vim.fs.normalize(vim.fn.getcwd())
  local frames, frame_limit = parser.parse_for_import(text, {
    root = root,
    path_mappings = config.path_mappings,
    max_frames = config.max_frames,
  })
  local retained = #frames
  local function report()
    report_import(retained, byte_limit, frame_limit, input)
  end
  if retained == 0 then
    report()
    return nil
  end

  return capture_session(root, frames, text, config, activate, prepare, report)
end

--- Ingest a raw plain-text stacktrace string
---@param text string
---@param config table
---@param activate_fn fun(session: table, capture_context?: table): boolean?
---@return table|nil session
function M.from_text(text, config, activate_fn, prepare)
  if text == nil or text == '' then
    vim.notify('Unwind: Ingested text is empty.', vim.log.levels.WARN)
    return nil
  end
  if type(text) ~= 'string' then
    vim.notify('Unwind: Stacktrace text must be a string.', vim.log.levels.WARN)
    return nil
  end
  return ingest_text(text, config, activate_fn, prepare, 'input')
end

--- Ingest stacktrace from clipboard register '+'
--- Always creates a NEW unnamed transient session rather than mutating active session.
---@param config table
---@param activate_fn fun(session: table, capture_context?: table): boolean?
---@return table|nil session
function M.from_clipboard(config, activate_fn, prepare)
  local text = vim.fn.getreg('+')
  if not text or text == '' then
    vim.notify('Unwind: Clipboard (+) is empty.', vim.log.levels.WARN)
    return nil
  end
  return ingest_text(text, config, activate_fn, prepare, 'clipboard')
end

--- Ingest stacktrace from a 1-indexed line range
---@param line1 number
---@param line2 number
---@param config table
---@param activate_fn fun(session: table, capture_context?: table): boolean?
function M.from_range(line1, line2, config, activate_fn, prepare)
  local bufnr = vim.api.nvim_get_current_buf()
  local last_line = vim.api.nvim_buf_line_count(bufnr)
  local function valid_line(line)
    return type(line) == 'number' and line % 1 == 0 and line >= 1 and line <= last_line
  end
  if not valid_line(line1) or not valid_line(line2) then
    vim.notify(('Unwind: Range endpoints must be whole numbers from 1 to %d.'):format(last_line), vim.log.levels.WARN)
    return nil
  end
  line1, line2 = math.min(line1, line2), math.max(line1, line2)
  local lines = vim.api.nvim_buf_get_lines(bufnr, line1 - 1, line2, true)
  return M.from_text(table.concat(lines, '\n'), config, activate_fn, prepare)
end

--- Ingest stacktrace from visual selection range
---@param config table
---@param activate_fn fun(session: table, capture_context?: table): boolean?
function M.from_selection(config, activate_fn, prepare)
  local mode = vim.fn.mode()
  if mode:find('[vV\22]') then
    vim.cmd([[execute "normal! \<ESC>"]])
  end

  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")
  local s_buf, s_row = start_pos[1], start_pos[2]
  local e_row = end_pos[2]

  local cur_buf = vim.api.nvim_get_current_buf()
  if s_row == 0 or e_row == 0 or (s_buf ~= 0 and s_buf ~= cur_buf) then
    vim.notify('Unwind: No visual selection found.', vim.log.levels.WARN)
    return
  end

  if s_row > e_row then
    s_row, e_row = e_row, s_row
  end

  return M.from_range(s_row, e_row, config, activate_fn, prepare)
end

local function read_prefix(file, bytes)
  local chunks = {}
  while bytes > 0 do
    local size = math.min(bytes, 64 * 1024)
    local chunk, err = file:read(size)
    if err then
      return nil, err
    end
    if chunk then
      chunks[#chunks + 1] = chunk
    end
    if not chunk or #chunk < size then
      break
    end
    bytes = bytes - size
  end
  return table.concat(chunks)
end

--- Ingest stacktrace from a file path
---@param filepath string
---@param config table
---@param activate_fn fun(session: table, capture_context?: table): boolean?
function M.from_file(filepath, config, activate_fn, prepare)
  if type(filepath) ~= 'string' or filepath == '' then
    vim.notify('Unwind: File path must be a nonempty string.', vim.log.levels.ERROR)
    return
  end

  local expanded_path = vim.fn.expand(filepath)
  local f = io.open(expanded_path, 'rb')
  if not f then
    vim.notify('Unwind: Could not open file: ' .. tostring(expanded_path), vim.log.levels.ERROR)
    return
  end

  -- One extra byte distinguishes exact-size input from a truncated read.
  local limit = math.floor(config.max_input_bytes or default_max_bytes)
  local ok, content, read_error = pcall(read_prefix, f, limit + 1)
  f:close()

  if not ok or read_error then
    vim.notify(
      'Unwind: Error reading file ' .. tostring(expanded_path) .. ': ' .. tostring(ok and read_error or content),
      vim.log.levels.ERROR
    )
    return
  end

  if not content or content == '' then
    vim.notify('Unwind: File is empty: ' .. tostring(expanded_path), vim.log.levels.WARN)
    return
  end

  return ingest_text(content, config, activate_fn, prepare, 'file')
end

return M
