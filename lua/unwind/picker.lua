---@module "unwind.picker"
--- Pluggable fuzzy finder and quick search interface for unwind.nvim.
--- Supports fzf-lua, telescope, snacks, mini.pick, and vim.ui.select fallback.

local navigation = require('unwind.navigation')
local session_actions = require('unwind.session_actions')
local hooks = require('unwind.hooks')
local state = require('unwind.state')
local frame_model = require('unwind.frames')
local source = require('unwind.source')
local git = require('unwind.git')

local M = {}

--- Returns normalized items for active session or provided session
---@param session? table Defaults to state.current()
---@param opts? { all?: boolean }
---@return table[] items
function M.get_items(session, opts)
  session = session or state.current()
  opts = opts or {}
  if not session then
    return {}
  end

  local frames
  if opts.all or not session.filter_enabled then
    frames = session.raw_frames or {}
  else
    frames = session.frames or {}
  end

  local items = {}
  local root = session.root or state.get_root()

  for idx, frame in ipairs(frames) do
    local file = frame.file or frame.path or ''
    local line = frame.line or 1
    local col = frame.col or frame.column or 1
    local method = frame.method or ''
    local origin = frame.origin or 'stacktrace'
    local note = frame.note
    local uid = frame.uid

    local resolved_path = source.path_for(session, frame, frame.location_status)
    local file_entry = source.file_group(session, frame)
    local is_available = true
    if file_entry and file_entry.available ~= nil then
      is_available = file_entry.available
    elseif frame.navigable ~= nil then
      is_available = frame.navigable
    else
      local check_ok, avail = pcall(navigation.check_file_availability, resolved_path or file, root)
      if check_ok then
        is_available = avail
      end
    end

    local method_label = (method and method ~= '') and method or '<anonymous>'
    local note_suffix = (note and note ~= '') and ('  [' .. note .. ']') or ''
    local display = string.format('%2d  %s  %s:%d%s', idx, method_label, file, line, note_suffix)

    table.insert(items, {
      index = idx,
      raw_index = frame.raw_index or idx,
      uid = uid,
      file = file,
      resolved_path = resolved_path,
      line = line,
      col = col,
      method = method,
      origin = origin,
      note = note,
      available = is_available,
      display = display,
      frame = frame,
      session = session,
    })
  end

  return items
end

--- Build standard action handlers for a session
---@param session table
---@param config table
---@return table actions
function M.build_actions(session, config)
  local unwind = require('unwind')
  local function resolve(item, frames)
    if not item or item.session ~= session or state.current() ~= session then
      return
    end
    return frame_model.find(frames, item.uid or frame_model.key(item.frame))
  end

  return {
    jump = function(item)
      local index = resolve(item, session.frames)
      if index then
        navigation.jump_to_frame(session, index)
        return
      end
      local _, hidden = resolve(item, session.raw_frames)
      if hidden then
        navigation.open_hidden_frame(session, hidden)
      end
    end,
    delete = function(item)
      local index = resolve(item, session.raw_frames)
      if not index or not require('unwind.buffer').allow_session_update(session) then
        return
      end
      local visible_index = resolve(item, session.frames)
      if visible_index then
        unwind.delete_frame_from_session(session, visible_index)
        return
      end
      local saved = state.ensure_sessions_loaded(session.root)
      local ok, err = require('unwind.sessions').remove_frame(session, index, saved, config)
      if not ok then
        vim.notify('Unwind: Failed to delete frame: ' .. tostring(err), vim.log.levels.ERROR)
        return
      end
      session_actions.refresh_active_presentation(session)
    end,
    annotate = function(item)
      local _, frame = resolve(item, session.raw_frames)
      if frame then
        unwind.annotate(frame, session)
      end
    end,
  }
end

--- Execute search picker
---@param opts? { picker?: string|function, all?: boolean }
function M.search(opts)
  opts = opts or {}
  local session = state.current()
  if
    not session
    or ((not session.frames or #session.frames == 0) and (not session.raw_frames or #session.raw_frames == 0))
  then
    vim.notify('Unwind: No active session or frames to search.', vim.log.levels.WARN)
    return
  end

  local unwind = require('unwind')
  local config = unwind.config or {}
  local picker_opts = vim.tbl_deep_extend('force', config.picker_opts or {}, opts.picker_opts or {})
  local items = M.get_items(session, opts)
  if #items == 0 then
    vim.notify('Unwind: No frames available to search.', vim.log.levels.WARN)
    return
  end

  local actions = M.build_actions(session, config)

  -- 1. Explicit picker override in opts or config
  local backend = opts.picker or config.picker or 'auto'

  if type(backend) == 'function' then
    backend(items, actions, picker_opts)
    return
  end

  -- Check registered picker in hooks
  local registered = hooks.get_picker(backend)
  if registered then
    registered(items, actions, picker_opts)
    return
  end

  local function do_jump(item)
    actions.jump(item)
  end

  local function preview_lines(item)
    if not item or state.current() ~= session then
      return {}
    end
    local _, frame = frame_model.find(session.raw_frames, item.uid or frame_model.key(item.frame))
    if not frame then
      return {}
    end
    local ctx = git.context()
    ctx.source_only = true
    local target = source.review(session, frame, ctx)
    local lines = source.read_lines(target, ctx)
    if not lines then
      local message = target.reason == 'stale' and 'Recorded source changed. Review the frame location.'
        or 'Source file unavailable.'
      return { message }
    end
    local output = {}
    local first = math.max(1, target.line - 15)
    local last = math.min(#lines, target.line + 15)
    for index = first, last do
      local marker = index == target.line and '> ' or '  '
      output[#output + 1] = string.format('%s%4d %s', marker, index, lines[index])
    end
    return output
  end

  -- 2. fzf-lua
  if backend == 'fzf-lua' or (backend == 'auto' and pcall(require, 'fzf-lua')) then
    local ok, fzf = pcall(require, 'fzf-lua')
    if ok and fzf and fzf.fzf_exec then
      local entries = {}
      local entry_map = {}
      for _, it in ipairs(items) do
        table.insert(entries, it.display)
        entry_map[it.display] = it
      end

      local fzf_opts = vim.tbl_deep_extend('force', {
        prompt = 'Unwind Trace> ',
        actions = {
          ['default'] = function(selected)
            if selected and selected[1] then
              local it = entry_map[selected[1]]
              if it then
                do_jump(it)
              end
            end
          end,
          ['ctrl-d'] = function(selected)
            if selected and selected[1] then
              local it = entry_map[selected[1]]
              if it then
                actions.delete(it)
              end
            end
          end,
          ['ctrl-a'] = function(selected)
            if selected and selected[1] then
              local it = entry_map[selected[1]]
              if it then
                actions.annotate(it)
              end
            end
          end,
        },
        previewer = false,
        preview = function(selected)
          return preview_lines(selected and entry_map[selected[1]])
        end,
      }, picker_opts)

      fzf.fzf_exec(entries, fzf_opts)
      return
    elseif backend == 'fzf-lua' then
      vim.notify('Unwind: fzf-lua is configured but not available.', vim.log.levels.ERROR)
      return
    end
  end

  -- 3. telescope
  if backend == 'telescope' or (backend == 'auto' and pcall(require, 'telescope.pickers')) then
    local ok_pickers, pickers = pcall(require, 'telescope.pickers')
    local ok_finders, finders = pcall(require, 'telescope.finders')
    local ok_conf, conf = pcall(require, 'telescope.config')
    local ok_previews, previews = pcall(require, 'telescope.previewers')
    local ok_actions, tele_actions = pcall(require, 'telescope.actions')
    local ok_action_state, action_state = pcall(require, 'telescope.actions.state')

    if ok_pickers and ok_finders and ok_conf and ok_previews and ok_actions and ok_action_state then
      pickers
        .new(vim.deepcopy(picker_opts), { -- (deepcopy prevents Telescope from mutating config.picker_opts)
          prompt_title = 'Unwind Call Trace',
          finder = finders.new_table({
            results = items,
            entry_maker = function(entry)
              return {
                value = entry,
                display = entry.display,
                ordinal = entry.display,
                filename = entry.resolved_path or entry.file,
                lnum = entry.line,
                col = entry.col,
              }
            end,
          }),
          previewer = previews.new_buffer_previewer({
            define_preview = function(self, entry)
              vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, preview_lines(entry.value))
            end,
          }),
          sorter = conf.values.generic_sorter({}),
          attach_mappings = function(prompt_bufnr, _map)
            tele_actions.select_default:replace(function()
              tele_actions.close(prompt_bufnr)
              local selection = action_state.get_selected_entry()
              if selection and selection.value then
                do_jump(selection.value)
              end
            end)
            return true
          end,
        })
        :find()
      return
    elseif backend == 'telescope' then
      vim.notify('Unwind: telescope is configured but not available.', vim.log.levels.ERROR)
      return
    end
  end

  -- 4. snacks
  if backend == 'snacks' or (backend == 'auto' and _G.Snacks and _G.Snacks.picker) then
    if _G.Snacks and _G.Snacks.picker then
      local snacks_items = {}
      for _, it in ipairs(items) do
        table.insert(snacks_items, {
          text = it.display,
          file = it.resolved_path or it.file,
          pos = { it.line, math.max(0, it.col - 1) },
          item = it,
        })
      end
      _G.Snacks.picker(vim.tbl_deep_extend('force', {
        title = 'Unwind Call Trace',
        items = snacks_items,
        preview = function(ctx)
          ctx.preview:reset()
          ctx.preview:set_lines(preview_lines(ctx.item.item))
        end,
        confirm = function(picker, sel)
          picker:close()
          if sel and sel.item then
            do_jump(sel.item)
          end
        end,
      }, picker_opts))
      return
    elseif backend == 'snacks' then
      vim.notify('Unwind: snacks.picker is configured but not available.', vim.log.levels.ERROR)
      return
    end
  end

  -- 5. mini.pick
  if backend == 'mini.pick' or (backend == 'auto' and pcall(require, 'mini.pick')) then
    local ok_mini, mini_pick = pcall(require, 'mini.pick')
    if ok_mini and mini_pick and mini_pick.start then
      local mini_items = {}
      for _, it in ipairs(items) do
        table.insert(mini_items, {
          text = it.display,
          path = it.resolved_path or it.file,
          line = it.line,
          col = it.col,
          item = it,
        })
      end
      mini_pick.start(vim.tbl_deep_extend('force', {
        source = {
          items = mini_items,
          name = 'Unwind Call Trace',
          preview = function(buf, chosen)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, preview_lines(chosen.item))
          end,
          choose = function(chosen)
            if chosen and chosen.item then
              do_jump(chosen.item)
            end
          end,
        },
      }, picker_opts))
      return
    elseif backend == 'mini.pick' then
      vim.notify('Unwind: mini.pick is configured but not available.', vim.log.levels.ERROR)
      return
    end
  end

  -- 6. vim.ui.select fallback
  vim.ui.select(items, {
    prompt = 'Unwind Call Trace',
    format_item = function(it)
      return it.display
    end,
  }, function(choice)
    if choice then
      do_jump(choice)
    end
  end)
end

return M
