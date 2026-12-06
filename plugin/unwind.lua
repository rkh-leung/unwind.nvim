-- plugin/unwind.lua
-- Auto-loaded entrypoint; commands and default keybindings

if vim.g.loaded_unwind == 1 then
  return
end
vim.g.loaded_unwind = 1

-- User Commands (using inline require("unwind") calls to preserve lazy loading)
vim.api.nvim_create_user_command('UnwindClipboard', function()
  require('unwind').ingest_clipboard(true)
end, { desc = 'Ingest stacktrace from clipboard' })

vim.api.nvim_create_user_command('UnwindSelection', function(opts)
  if opts.range and opts.range > 0 then
    require('unwind').ingest_range(opts.line1, opts.line2, true)
  else
    require('unwind').ingest_selection(true)
  end
end, { range = true, desc = 'Ingest stacktrace from visual selection' })

vim.api.nvim_create_user_command('UnwindFile', function(opts)
  require('unwind').ingest_file(opts.args, true)
end, { nargs = 1, complete = 'file', desc = 'Ingest stacktrace from file' })

vim.api.nvim_create_user_command('UnwindInput', function()
  require('unwind').open_input()
end, { desc = 'Open interactive input buffer to paste/type stacktrace' })

vim.api.nvim_create_user_command('Unwind', function(opts)
  require('unwind').unwind(opts.args, true)
end, { nargs = '?', complete = 'file', desc = 'Ingest stacktrace from file or open interactive input window' })

vim.api.nvim_create_user_command('UnwindMenu', function()
  vim.schedule(function()
    require('unwind').menu()
  end)
end, { desc = 'Toggle persistent session manager' })

vim.api.nvim_create_user_command('UnwindCompare', function()
  require('unwind').compare_saved_traces()
end, { desc = 'Compare two saved traces in the current project' })

vim.api.nvim_create_user_command('UnwindAdd', function(opts)
  local arg = vim.trim(opts.args)
  if arg == '' then
    require('unwind').add_current_location()
  elseif arg:match('^%d+$') then
    require('unwind').add_current_location({ index = tonumber(arg) })
  else
    vim.notify('Unwind: Enter a whole-number frame insertion index.', vim.log.levels.WARN)
  end
end, { nargs = '?', desc = 'Add current source location to active debugging session' })

vim.api.nvim_create_user_command('UnwindAddBefore', function()
  require('unwind').add_current_location({ position = 'before_active' })
end, { desc = 'Add current source location before active frame' })

vim.api.nvim_create_user_command('UnwindAddAfter', function()
  require('unwind').add_current_location({ position = 'after_active' })
end, { desc = 'Add current source location after active frame' })

vim.api.nvim_create_user_command('UnwindSidebar', function()
  require('unwind').toggle_sidebar()
end, { desc = 'Toggle persistent call-trace sidebar' })

vim.api.nvim_create_user_command('UnwindBuffer', function()
  require('unwind').open_buffer()
end, { desc = 'Open unwind buffer in current window' })

vim.api.nvim_create_user_command('UnwindRefresh', function()
  require('unwind').refresh_availability(true)
end, { desc = 'Refresh source availability and Git checkout information' })

local function frame_index(args, action)
  if args == '' then
    action()
  elseif args:match('^%d+$') then
    action(tonumber(args))
  else
    vim.notify('Unwind: Enter a frame number from the visible trace.', vim.log.levels.WARN)
  end
end

vim.api.nvim_create_user_command('UnwindLocation', function(opts)
  frame_index(opts.args, require('unwind').show_location)
end, { nargs = '?', desc = 'Show frame checkout and source discrepancies' })

vim.api.nvim_create_user_command('UnwindReplace', function(opts)
  frame_index(opts.args, require('unwind').replace_location)
end, { nargs = '?', desc = 'Replace a frame with the current source location' })

vim.api.nvim_create_user_command('UnwindRuntimeRevision', function(opts)
  require('unwind').set_runtime_revision(opts.args)
end, { nargs = '?', desc = 'Set or clear the trace runtime commit SHA' })

local function search_frames(opts)
  require('unwind').search({ all = opts.bang })
end

vim.api.nvim_create_user_command(
  'UnwindSearch',
  search_frames,
  { bang = true, desc = 'Fuzzy search call trace frames' }
)
vim.api.nvim_create_user_command(
  'UnwindFind',
  search_frames,
  { bang = true, desc = 'Fuzzy search call trace frames (alias for UnwindSearch)' }
)

vim.api.nvim_create_user_command('UnwindAnnotate', function()
  require('unwind').annotate()
end, { desc = 'Annotate the active debugging frame' })

vim.api.nvim_create_user_command('UnwindNext', function()
  require('unwind').next()
end, { desc = 'Jump to next stack frame' })

vim.api.nvim_create_user_command('UnwindPrev', function()
  require('unwind').prev()
end, { desc = 'Jump to previous stack frame' })

vim.api.nvim_create_user_command('UnwindNextFile', function()
  require('unwind').next_file()
end, { desc = 'Jump to next stacktrace file' })

vim.api.nvim_create_user_command('UnwindPrevFile', function()
  require('unwind').prev_file()
end, { desc = 'Jump to previous stacktrace file' })

vim.api.nvim_create_user_command('UnwindToggleFilter', function()
  require('unwind').toggle_filter()
end, { desc = 'Toggle filtering out vendor and external library files' })

vim.api.nvim_create_user_command('UnwindQuickfix', function()
  require('unwind').quickfix()
end, { desc = "Populate Neovim's quickfix list for frame navigation" })

local export_modes = { 'full', 'compact', 'mcp' }
local export_scopes = { 'all', 'visible' }
vim.api.nvim_create_user_command('UnwindExport', function(opts)
  local mode, scope, extra = unpack(opts.fargs)
  if not scope and vim.tbl_contains(export_scopes, mode) then
    mode, scope = 'full', mode
  end
  if
    extra
    or (mode and not vim.tbl_contains(export_modes, mode))
    or (scope and (mode == 'mcp' or not vim.tbl_contains(export_scopes, scope)))
  then
    vim.notify('Unwind: Use UnwindExport [full|compact] [all|visible] or UnwindExport mcp.', vim.log.levels.ERROR)
    return
  end
  if mode == 'mcp' then
    require('unwind.walkthrough').export()
    return
  end
  require('unwind').export(
    nil,
    { mode = mode or 'full', scope = scope or (mode == 'compact' and 'visible' or 'all') },
    true
  )
end, {
  nargs = '*',
  complete = function(arg, line, cursor)
    local command = line:sub(1, cursor - #arg)
    local parsed
    repeat
      local ok
      ok, parsed = pcall(vim.api.nvim_parse_cmd, command, {})
      if not ok then
        return {}
      end
      command = parsed.nextcmd
    until command == ''

    local choices = {}
    local args = parsed.args
    if #args == 0 then
      choices = vim.list_extend(vim.deepcopy(export_modes), export_scopes)
    elseif #args == 1 and (args[1] == 'full' or args[1] == 'compact') then
      choices = export_scopes
    end
    return vim.tbl_filter(function(choice)
      return vim.startswith(choice, arg)
    end, choices)
  end,
  desc = 'Export Markdown or inspect a walkthrough attachment',
})

vim.api.nvim_create_user_command('UnwindClear', function()
  require('unwind').clear()
end, { desc = 'Clear active decorations and state' })

vim.api.nvim_create_user_command('UnwindRubyInfo', function()
  require('unwind').ruby_info()
end, { desc = 'Display Unwind Ruby environment diagnostics' })

-- Keymaps are managed by require("unwind").setup()

vim.api.nvim_create_user_command('UnwindWalkthroughStart', function()
  require('unwind.walkthrough').start()
end, { desc = 'Select and approve trace frames for an external MCP host' })

vim.api.nvim_create_user_command('UnwindWalkthroughOpen', function(opts)
  require('unwind.walkthrough').open(opts.args)
end, { nargs = '?', desc = 'Open a draft from a chosen external walkthrough exchange' })

vim.api.nvim_create_user_command('UnwindWalkthroughClose', function(opts)
  require('unwind.walkthrough').close(opts.args)
end, { nargs = '?', desc = 'Close a chosen external walkthrough exchange' })

vim.api.nvim_create_user_command('UnwindWalkthrough', function(opts)
  require('unwind.walkthrough').preview(opts.bang)
end, { bang = true, desc = 'Open Codex chat with the active trace, or without it using !' })

vim.api.nvim_create_user_command('UnwindWalkthroughNew', function(opts)
  require('unwind.walkthrough').preview(opts.bang, true)
end, { bang = true, desc = 'Start a new Codex chat' })
