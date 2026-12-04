-- tests/export_spec.lua
-- Comprehensive regression and functional tests for :UnwindExport filtering and markdown generation

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      string.format('%s: expected %s, got %s', msg or 'assertion failed', vim.inspect(expected), vim.inspect(actual))
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or 'expected truthy value')
  end
end

local unwind = require('unwind')
local sessions = require('unwind.sessions')
local state = require('unwind.state')
local export = require('unwind.export')
local test_env = require('tests.helpers.environment')

local isolated = test_env.setup_isolated_env()
local test_root = test_env.create_temp_dir('unwind_export_spec_')

-- Create sample project files
local proj_file1 = test_root .. '/app/models/user.lua'
local proj_file2 = test_root .. '/app/controllers/account.lua'
local vendor_file = test_root .. '/vendor/bundle/gems/helper.lua'
local missing_file = test_root .. '/app/missing.lua'

vim.fn.mkdir(test_root .. '/app/models', 'p')
vim.fn.mkdir(test_root .. '/app/controllers', 'p')
vim.fn.mkdir(test_root .. '/vendor/bundle/gems', 'p')

local f1 = io.open(proj_file1, 'w')
f1:write("local function find_user(id)\n  return { id = id, name = 'Alice' }\nend\nreturn find_user\n")
f1:close()

local f2 = io.open(proj_file2, 'w')
f2:write(
  'local function update_account(user, data)\n  user.name = data.name\n  return user\nend\nreturn update_account\n'
)
f2:close()

local fv = io.open(vendor_file, 'w')
fv:write('local function vendor_helper()\n  return 42\nend\nreturn vendor_helper\n')
fv:close()

state.set_root(test_root)

print('--> [Export Spec 1] Full export includes all committed frames in a filtered session...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Filtered Test Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user', note = 'Project note 1' },
      { file = 'vendor/bundle/gems/helper.lua', line = 2, method = 'vendor_helper', note = 'Vendor annotation' },
      { file = 'app/models/user.lua', line = 3, method = 'find_user', origin = 'manual' },
      { file = 'app/controllers/account.lua', line = 2, method = 'update_account', note = 'Project note 2' },
    },
  })
  unwind.activate_session(sess)

  -- Verify session derived frames filtered out the vendor file
  assert_eq(#sess.frames, 3, '3 project frames survived filter')
  assert_eq(#sess.raw_frames, 4, '4 raw frames total in session')

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')
  assert_true(full_text:find('Sidebar filter: project source only', 1, true))
  assert_true(full_text:find('Export scope: all committed frames', 1, true))
  assert_eq(res.manifest.included_frames, 4)
  assert_eq(res.manifest.excluded_frames, 0)

  local project = assert(full_text:find('### Frame 1\n\nfind_user', 1, true))
  local vendor = assert(full_text:find('### Frame 2\n\nvendor_helper', 1, true))
  local manual = assert(full_text:find('### Frame 3\n\nfind_user [manual]', 1, true))
  local final = assert(full_text:find('### Frame 4\n\nupdate_account', 1, true))
  assert_true(project < vendor and vendor < manual and manual < final, 'full export preserves committed sequence')
  assert_true(full_text:find('Vendor annotation', 1, true))
  assert_true(full_text:find('return 42', 1, true), 'vendor source is extracted')
  assert_true(full_text:find('Trace frames: [Frame 1, line 2](#frame-1), [Frame 3, line 3](#frame-3)', 1, true))
  assert_true(full_text:find('Trace frames: [Frame 2, line 2](#frame-2)', 1, true))
  assert_eq(#sess.frames, 3, 'export leaves the sidebar filter applied')
end

print('--> [Export Spec 2] Unfiltered mode exports all frames including libraries & unavailable files...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Unfiltered Test Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user', note = 'Project note 1' },
      { file = 'vendor/bundle/gems/helper.lua', line = 2, method = 'vendor_helper', note = 'Vendor note visible' },
      { file = 'app/missing.lua', line = 10, method = 'missing_method' },
    },
  })
  unwind.activate_session(sess)

  assert_eq(#sess.frames, 3, 'all 3 frames present in unfiltered collection')

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')

  assert_true(full_text:find('Sidebar filter: all sources', 1, true), 'header records unfiltered sidebar')
  assert_true(full_text:find('Frames in session: 3') ~= nil, 'total frames is 3')
  assert_true(full_text:find('Frames included: 3') ~= nil, 'included frames is 3')
  assert_true(full_text:find('Frames excluded by filter: 0') ~= nil, 'excluded frames is 0')

  -- Vendor and project methods both appear
  assert_true(full_text:find('find_user') ~= nil, 'includes find_user')
  assert_true(full_text:find('vendor_helper') ~= nil, 'vendor_helper included when unfiltered')
  assert_true(full_text:find('Vendor note visible') ~= nil, 'vendor annotation included when unfiltered')

  -- Missing file is reported without crashing
  assert_true(full_text:find('missing.lua') ~= nil, 'missing file entry present in path')
  assert_true(
    full_text:find('missing.lua:10\n- Source: Unavailable\n- Warning: Source file unavailable.', 1, true),
    'the missing source has an inline reason'
  )
  assert_true(full_text:find('Unavailable sources: 1') ~= nil, 'export summary counts unavailable sources')
end

print('--> [Export Spec 3] Filter toggling before export updates output...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Toggle Before Export Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
      { file = 'vendor/bundle/gems/helper.lua', line = 2, method = 'vendor_helper' },
    },
  })
  unwind.activate_session(sess)

  -- Toggle filter on before export
  unwind.toggle_filter()
  assert_eq(sess.filter_enabled, true, 'filter toggled to true')

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')
  assert_true(full_text:find('Sidebar filter: project source only', 1, true), 'reflects toggled sidebar filter')
  assert_true(full_text:find('vendor_helper', 1, true), 'full export still includes vendor frame')
end

print('--> [Export Spec 4] Snapshot behavior: toggling filter after export does not alter existing buffer...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Snapshot Test Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
      { file = 'vendor/bundle/gems/helper.lua', line = 2, method = 'vendor_helper' },
    },
  })
  unwind.activate_session(sess)

  -- Open a split window to keep the export buffer visible while navigating in source window
  local export_win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, {
    relative = 'editor',
    width = 80,
    height = 20,
    row = 0,
    col = 0,
  })
  local bufnr = export.export_to_buffer(sess, { mode = 'compact' })
  assert_true(bufnr > 0, 'export buffer created')
  vim.api.nvim_win_set_buf(export_win, bufnr)

  local snap_lines_before = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local snap_text_before = table.concat(snap_lines_before, '\n')
  assert_true(snap_text_before:find('Filter: project only · 1/2 frames included', 1, true))
  assert_true(snap_text_before:find('vendor_helper') == nil)

  -- Toggle filter to disabled afterward (navigates in source window)
  unwind.toggle_filter()
  assert_eq(sess.filter_enabled, false, 'filter now disabled')

  -- Check existing buffer: must remain completely unchanged while visible
  assert_true(vim.api.nvim_buf_is_valid(bufnr), 'export buffer remains valid while visible')
  local snap_lines_after = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local snap_text_after = table.concat(snap_lines_after, '\n')
  assert_eq(
    snap_text_before,
    snap_text_after,
    'existing export buffer snapshot is immutable to subsequent filter toggle'
  )

  if vim.api.nvim_win_is_valid(export_win) then
    vim.api.nvim_win_close(export_win, true)
  end
  assert_true(
    not vim.api.nvim_buf_is_valid(bufnr),
    'abandoning/closing export buffer releases its resources via bufhidden=wipe'
  )
  unwind.clear()
end

print('--> [Export Spec 5] Remote deployment path mapped into local project is classified correctly...')
do
  unwind.clear()
  local local_target_dir = test_root .. '/mapped_src'
  vim.fn.mkdir(local_target_dir, 'p')
  local local_target_file = local_target_dir .. '/handler.lua'
  local f = io.open(local_target_file, 'w')
  f:write("local function handle_req()\n  return 'ok'\nend\nreturn handle_req\n")
  f:close()

  unwind.setup({
    path_mappings = {
      ['/var/task/'] = local_target_dir .. '/',
    },
  })

  local sess = sessions.create({
    root = test_root,
    name = 'Mapped Remote Path Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = '/var/task/handler.lua', line = 2, method = 'handle_req' },
      { file = 'vendor/bundle/gems/helper.lua', line = 2, method = 'vendor_helper' },
    },
  })
  unwind.activate_session(sess)

  -- Mapped remote path belongs to workspace so it survives filtering!
  assert_eq(#sess.frames, 1, 'only mapped local frame survives filter')
  assert_eq(sess.frames[1].method, 'handle_req')

  local res = export.build(sess, { mode = 'compact' })
  local markdown = table.concat(res.lines, '\n')
  assert_true(markdown:find('handle_req', 1, true), 'mapped file included in compact export')
  assert_true(not markdown:find('vendor_helper', 1, true), 'vendor file excluded from compact export')

  unwind.setup({ path_mappings = {} })
end

print('--> [Export Spec 6] Method deduplication across repeated frames...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Dedup Test Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
      { file = 'app/models/user.lua', line = 3, method = 'find_user' }, -- Same method body
      { file = 'app/controllers/account.lua', line = 2, method = 'update_account' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')

  -- Both occurrences in investigation path
  assert_true(full_text:find('### Frame 1\n\nfind_user', 1, true))
  assert_true(full_text:find('### Frame 2\n\nfind_user', 1, true))
  assert_true(full_text:find('### Frame 3\n\nupdate_account', 1, true))

  -- Both frame 1 and 2 reference Method 1
  local _, references = full_text:gsub(vim.pesc('Source: [Method 1](#method-1)'), '')
  assert_eq(references, 2, 'both frames link to the same method block')
  assert_true(full_text:find('### Method 1\n\nfind_user', 1, true), 'method heading has a stable link target')
  assert_true(not full_text:find('<a id=', 1, true), 'links do not need raw HTML anchors')
  assert_true(
    full_text:find('Trace frames: [Frame 1, line 2](#frame-1), [Frame 2, line 3](#frame-2)', 1, true),
    'deduplicated source links back to every frame and its trace line'
  )

  -- Unique methods extracted should be 2 (find_user and update_account)
  assert_true(full_text:find('Unique methods extracted: 2') ~= nil)
end

print('--> [Export Spec 7] Exporting does not alter session, sidebar state, or source buffers...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Safety Test Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
    },
  })
  unwind.activate_session(sess)

  local initial_active_idx = sess.active_index
  local initial_filter = sess.filter_enabled

  -- Run export command
  local bufnr = unwind.export()
  assert_true(bufnr > 0, 'export buffer opened')

  -- Assert session unchanged
  assert_eq(sess.active_index, initial_active_idx, 'active_index unchanged')
  assert_eq(sess.filter_enabled, initial_filter, 'filter_enabled unchanged')
  assert_eq(#sess.frames, 1, 'frames unchanged')
  assert_eq(#sess.raw_frames, 1, 'raw_frames unchanged')

  pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  unwind.clear()
end

print('--> [Export Spec 8] Methods longer than 400 lines export completely without truncation...')
do
  unwind.clear()
  local long_file = test_root .. '/app/long_method.lua'
  local lines = { 'local function huge_controller_action()' }
  for i = 1, 450 do
    table.insert(lines, '  local v' .. i .. ' = ' .. i)
  end
  table.insert(lines, '  return true')
  table.insert(lines, 'end')
  table.insert(lines, 'return huge_controller_action')

  local fl = io.open(long_file, 'w')
  fl:write(table.concat(lines, '\n') .. '\n')
  fl:close()

  local sess = sessions.create({
    root = test_root,
    name = 'Long Method Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/long_method.lua', line = 10, method = 'huge_controller_action' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')

  assert_true(full_text:find('local v1 = 1') ~= nil, 'start of method present')
  assert_true(full_text:find('local v450 = 450') ~= nil, 'end of method past 400 lines present')
  assert_true(full_text:find('truncated') == nil, 'no truncation string in document')
  assert_eq(res.manifest.extracted_methods[1].incomplete, false, 'manifest records method is complete')
  assert_eq(
    res.manifest.extracted_methods[1].end_line - res.manifest.extracted_methods[1].start_line + 1,
    453,
    'full line span extracted'
  )
end

print('--> [Export Spec 9] Exports larger than 2 MiB generate without truncation...')
do
  unwind.clear()
  local big_file = test_root .. '/app/big_file.lua'
  -- Generate > 2.1 MiB of code
  local lines = { 'local function big_function()' }
  -- 2.1 MiB / ~50 bytes per line ≈ 45,000 lines
  for i = 1, 45000 do
    table.insert(lines, '  local var_' .. i .. " = 'abcdefghijklmnopqrstuvwxyz0123456789'")
  end
  table.insert(lines, '  return 0')
  table.insert(lines, 'end')
  table.insert(lines, 'return big_function')

  local fb = io.open(big_file, 'w')
  fb:write(table.concat(lines, '\n') .. '\n')
  fb:close()

  local sess = sessions.create({
    root = test_root,
    name = 'Big File Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/big_file.lua', line = 2, method = 'big_function' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')

  assert_true(res.manifest.export_bytes > 2 * 1024 * 1024, 'export size exceeds 2 MiB')
  assert_true(full_text:find('Warning: Total export size exceeded max_bytes') == nil, 'no max_bytes warning')
  assert_true(full_text:find('truncated') == nil, 'no truncation occurred')
  assert_eq(#res.warnings, 0, 'no warnings generated for >2 MiB export')
  assert_true(full_text:find('var_45000') ~= nil, 'contains line from end of 45k line method')
end

print('--> [Export Spec 10] Export byte-size reporting is exact and accurately describes finished document...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Accuracy Check Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
      { file = 'app/controllers/account.lua', line = 2, method = 'update_account' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')
  local actual_bytes = #full_text

  assert_eq(res.manifest.export_bytes, actual_bytes, 'manifest export_bytes equals exact document byte count')
  assert_true(
    full_text:find(string.format('Export size: %d bytes', actual_bytes)) ~= nil,
    'exact byte count rendered in document summary'
  )
end

print('--> [Export Spec 11] Session-size reporting distinguishes persisted metadata from extracted source...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Metadata vs Source Size Session',
    transient = false,
    saved = true,
    filter_enabled = false,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
    },
  })

  -- Persist the session to disk
  local saved_sessions = { sess }
  sessions.save(test_root, saved_sessions)

  local meta_size_bytes, is_exact = sessions.get_size(sess)
  assert_true(is_exact, 'saved session size is exact')
  assert_true(meta_size_bytes > 50 and meta_size_bytes < 1000, 'persisted metadata size is small JSON (<1 KB)')

  -- Export includes source code, headers, preamble, and markdown fences
  local res = export.build(sess)
  assert_true(
    res.manifest.export_bytes > meta_size_bytes,
    'export size includes extracted source and is much larger than session metadata'
  )
  assert_true(res.manifest.export_bytes > 1000, 'export document has full Markdown structure')
end

print('--> [Export Spec 12] Missing source and parser failures remain visible in report...')
do
  unwind.clear()
  local excerpt_file = test_root .. '/app/outside_fn.lua'
  local fe = io.open(excerpt_file, 'w')
  fe:write('-- Top level file without function\nlocal x = 1\nlocal y = 2\n')
  fe:close()

  local sess = sessions.create({
    root = test_root,
    name = 'Missing and Incomplete Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/missing_file_xyz.lua', line = 5, method = 'not_here' },
      { file = 'app/outside_fn.lua', line = 2, method = 'top_level' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')

  assert_eq(res.manifest.unavailable_sources, 1, 'manifest records 1 unavailable source')
  assert_eq(res.manifest.incomplete_extractions, 1, 'manifest records 1 incomplete extraction')
  assert_true(full_text:find('Unavailable sources: 1') ~= nil, 'report summary displays unavailable count')
  assert_true(full_text:find('Incomplete extractions: 1') ~= nil, 'report summary displays incomplete count')
  assert_true(full_text:find('Source: Unavailable') ~= nil, 'investigation path marks missing source')
  assert_true(full_text:find('Excerpt') ~= nil, 'extracted source labels fallback as Excerpt')
end

print('--> [Export Spec 13] Repeated exports do not create unnecessary resource leaks...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Leak Test Session',
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
    },
  })
  unwind.activate_session(sess)

  local bufs_created = {}
  for _ = 1, 20 do
    local bufnr = unwind.export(sess)
    assert_true(bufnr > 0, 'export buffer handle valid')
    table.insert(bufs_created, bufnr)
  end

  -- Clean up all created scratch buffers
  for _, b in ipairs(bufs_created) do
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_delete(b, { force = true })
    end
  end

  unwind.clear()
end

print('--> [Export Spec 14] Size exactness near unit boundaries and binary unit formatting...')
do
  unwind.clear()
  local text_util = require('unwind.text')

  -- Format bytes binary unit assertions
  assert_eq(text_util.format_bytes(0), '0 B')
  assert_eq(text_util.format_bytes(512), '512 B')
  assert_eq(text_util.format_bytes(1024), '1.0 KiB')
  assert_eq(text_util.format_bytes(1024 * 1024), '1.00 MiB')
  assert_eq(text_util.format_bytes(1024 * 1024 * 1024), '1.00 GiB')

  -- Create a file of exact size near 1 KiB
  local bound_file = test_root .. '/app/boundary.lua'
  local f = io.open(bound_file, 'w')
  f:write('local function bound_fn()\n' .. string.rep('  -- pad\n', 40) .. '  return 0\nend\nreturn bound_fn\n')
  f:close()

  local sess = sessions.create({
    root = test_root,
    name = 'Boundary Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/boundary.lua', line = 2, method = 'bound_fn' },
    },
  })
  unwind.activate_session(sess)

  local res = export.build(sess)
  local full_text = table.concat(res.lines, '\n')
  assert_eq(res.manifest.export_bytes, #full_text, 'exact match near 1 KiB')
  assert_true(full_text:find(string.format('Export size: %d bytes', #full_text)) ~= nil)
  assert_true(res.manifest.export_size:find('KiB') ~= nil, 'human readable size uses KiB')
end

print('--> [Export Spec 15] Unique export buffer naming and independent buffers...')
do
  unwind.clear()
  local sess = sessions.create({
    root = test_root,
    name = 'Unique Naming Session',
    transient = true,
    filter_enabled = false,
    frames = {
      { file = 'app/models/user.lua', line = 2, method = 'find_user' },
    },
  })
  unwind.activate_session(sess)

  local b1 = export.export_to_buffer(sess)
  assert_true(b1 > 0)
  local name1 = vim.api.nvim_buf_get_name(b1)
  assert_true(name1:find('^unwind://export/') ~= nil, 'follows unwind://export/ schema')

  -- Open split so b1 remains visible
  vim.cmd('split')
  local b2 = export.export_to_buffer(sess)
  assert_true(b2 > 0)
  local name2 = vim.api.nvim_buf_get_name(b2)

  assert_true(b1 ~= b2, 'two distinct buffer handles')
  assert_true(name1 ~= name2, 'two distinct unique buffer names')

  -- Both buffers are independent
  vim.api.nvim_buf_set_lines(b1, 0, 1, false, { '# Modified In B1' })
  local lines_b2 = vim.api.nvim_buf_get_lines(b2, 0, 1, false)
  assert_true(lines_b2[1] ~= '# Modified In B1', 'b2 is independent of modifications to b1')

  pcall(vim.api.nvim_buf_delete, b1, { force = true })
  pcall(vim.api.nvim_buf_delete, b2, { force = true })
  unwind.clear()
end

print('--> [Export Spec 16] Per-export extraction context reuses source & parser across 100 frames...')
do
  unwind.clear()
  -- Build a session with 100 frames all pointing into the same file/method
  local frames = {}
  for _ = 1, 100 do
    table.insert(frames, { file = 'app/models/user.lua', line = 2, method = 'find_user' })
  end

  local sess = sessions.create({
    root = test_root,
    name = 'Hundred Frames Session',
    transient = true,
    filter_enabled = false,
    frames = frames,
  })
  unwind.activate_session(sess)

  local bufs_before = #vim.api.nvim_list_bufs()
  local res = export.build(sess)
  local bufs_after = #vim.api.nvim_list_bufs()

  -- Deduplication works: 100 frames result in 1 unique method extracted
  assert_eq(#res.manifest.extracted_methods, 1, 'exactly 1 unique method extracted')
  assert_eq(bufs_before, bufs_after, 'all temporary parser buffers cleaned up by context dispose')

  local full_text = table.concat(res.lines, '\n')
  assert_eq(res.manifest.export_bytes, #full_text, 'export size exact for 100-frame trace')
  assert_true(full_text:find('Unique methods extracted: 1') ~= nil)
  assert_true(full_text:find('Frames in session: 100') ~= nil)
  assert_true(full_text:find('Frames included: 100') ~= nil)
end

print('--> [Export Spec 17] Signature mode respects the frame filter and omits source bodies and excerpts...')
do
  unwind.clear()
  local inline_file = test_root .. '/app/inline_signatures.lua'
  local source = "local function first(a) return 'body_one' end; local function second(b) return 'body_two' end"
  vim.fn.writefile({
    source,
    '-- fallback_source_must_stay_hidden',
    'local function multiline(',
    '  left,',
    '  right)',
    "  return 'body_three'",
    'end',
  }, inline_file)
  local session = sessions.create({
    root = test_root,
    transient = true,
    filter_enabled = true,
    frames = {
      { file = inline_file, line = 1, col = 16, method = 'file', note = 'Keep this note' },
      { file = 'app/inline_signatures.lua', line = 1, col = 32, method = 'first', origin = 'manual' },
      { file = inline_file, line = 1, col = assert(source:find('second', 1, true)), method = 'second' },
      { file = inline_file, line = 2 },
      { file = inline_file, line = 6, method = 'multiline' },
      { file = inline_file, line = 100, method = 'file' },
      { file = vendor_file, line = 2, method = 'vendor_helper' },
      { file = missing_file, line = 1, method = 'missing_method' },
    },
  })
  unwind.activate_session(session)

  local result = export.build(session, { mode = 'compact' })
  local markdown = table.concat(result.lines, '\n')
  assert_eq(result.manifest.included_frames, 7, 'current repo filter is applied')
  assert_eq(#result.manifest.extracted_methods, 3, 'repeat frames deduplicate and same-line methods remain distinct')
  assert_eq(result.manifest.extracted_methods[1].code, 'local function first(a)', 'inline body stays out of signature')
  assert_eq(
    result.manifest.extracted_methods[2].code,
    'local function second(b)',
    'adjacent method stays out of signature'
  )
  assert_eq(
    result.manifest.extracted_methods[3].code,
    'local function multiline(\n  left,\n  right)',
    'multiline signatures retain all parameters'
  )
  assert_eq(result.manifest.export_bytes, #markdown, 'signature export has an exact byte count')
  assert_true(markdown:find('Keep this note', 1, true), 'path annotations remain available')
  assert_true(markdown:find('missing_method', 1, true), 'missing source retains the trace method name')
  assert_true(markdown:find('Source file unavailable.', 1, true), 'missing source is clearly marked')
  assert_true(
    markdown:find('No enclosing method declaration', 1, true),
    'parsed source explains an out-of-method frame'
  )
  assert_true(
    markdown:find('Recorded line 100 is outside the current source (7 lines).', 1, true),
    'a stale trace line is distinguished from an in-range non-method location'
  )
  assert_true(
    markdown:find('Coverage: 4/7 included frames, 3 distinct signatures.', 1, true),
    'frame coverage includes reused signatures'
  )
  assert_true(not markdown:find("differs from trace method 'file'", 1, true), 'generic file labels do not warn')
  for _, unwanted in ipairs({
    'body_one',
    'body_two',
    'body_three',
    'fallback_source_must_stay_hidden',
    'vendor_helper',
  }) do
    assert_true(not markdown:find(unwanted, 1, true), 'signature export excludes ' .. unwanted)
  end

  assert_true(markdown:find('- F1: app/inline_signatures.lua', 1, true), 'index uses a project-relative path')
  assert_true(
    markdown:find('| 2 | F1:1:32 | S1 | manual |', 1, true),
    'relative alias reuses the file and signature IDs'
  )
  assert_true(
    markdown:find('| 1 | F1:1:16 | S1<br>Note: Keep this note | trace |', 1, true),
    'notes, columns and origin are retained'
  )
  assert_true(
    markdown:find('| 6 | F1:100 | Recorded line 100 is outside the current source (7 lines). | trace |', 1, true),
    'stale locations have inline reasons'
  )
  assert_true(
    markdown:find('Source file unavailable. Trace method: missing_method', 1, true),
    'unavailable source keeps the recorded method hint'
  )
  assert_true(not markdown:find('### Warnings', 1, true), 'compact report keeps warnings inline')

  local full = export.build(session)
  assert_true(table.concat(full.lines, '\n'):find('body_one', 1, true), 'full export still includes source bodies')

  unwind.toggle_filter()
  vim.cmd.runtime('plugin/unwind.lua')
  local original_buffer = vim.api.nvim_get_current_buf()
  pcall(vim.cmd, 'UnwindExport signatures')
  assert_eq(vim.api.nvim_get_current_buf(), original_buffer, 'removed mode does not fall back to exporting full source')
  assert_eq(pcall(export.build, session, { mode = 'signatures' }), false, 'Lua rejects the removed mode')
  vim.cmd('UnwindExport compact')
  assert_eq(vim.bo.filetype, 'markdown', 'compact command opens a Markdown buffer')
  assert_eq(
    vim.api.nvim_buf_get_lines(0, 0, 1, false)[1],
    '# Trace signatures',
    'compact command selects the new layout'
  )
  local unfiltered = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  assert_true(
    unfiltered:find('local function vendor_helper()', 1, true),
    'unfiltered command export includes vendor signatures'
  )
  assert_true(not unfiltered:find('return 42', 1, true), 'vendor bodies stay out of compact mode')
  unwind.clear()
end

print('--> [Export Spec 18] Missing signature parsers are reported once per language...')
do
  local java_file = test_root .. '/app/Service.java'
  local ruby_file = test_root .. '/app/service.rb'
  vim.fn.writefile({ 'class Service {', '  void run() {}', '}' }, java_file)
  vim.fn.writefile({ 'def run', '  puts :ok', 'end' }, ruby_file)
  local session = sessions.create({
    root = test_root,
    transient = true,
    frames = {
      { file = java_file, line = 1, method = 'file' },
      { file = java_file, line = 2, method = 'file' },
      { file = ruby_file, line = 1, method = 'file' },
    },
  })
  local get_parser = vim.treesitter.get_parser
  vim.treesitter.get_parser = function()
    return nil, 'parser unavailable for test'
  end
  local ok, result = pcall(export.build, session, { mode = 'compact' })
  local full_ok, full = pcall(export.build, session)
  vim.treesitter.get_parser = get_parser
  assert_true(ok, tostring(result))
  assert_eq(result.manifest.unavailable_sources, 0, 'files exist on disk')
  assert_eq(result.manifest.incomplete_extractions, 3, 'every affected frame is counted')
  assert_eq(#result.warnings, 2, 'one warning for each language')
  assert_true(result.warnings[1]:find("Tree-sitter parser for 'java'", 1, true))
  assert_true(result.warnings[2]:find("Tree-sitter parser for 'ruby'", 1, true))
  local markdown = table.concat(result.lines, '\n')
  assert_true(markdown:find('- F1: app/Service.java', 1, true), 'file index identifies frames without a method')
  assert_true(not markdown:find('puts :ok', 1, true), 'a parser failure does not expose the source body')
  assert_true(full_ok, tostring(full))
  local full_markdown = table.concat(full.lines, '\n')
  assert_true(full_markdown:find('Unique methods extracted: 0', 1, true), 'excerpts are not counted as methods')
  assert_true(full_markdown:find('Context excerpts: 2', 1, true), 'deduplicated excerpts have their own count')
  assert_true(full_markdown:find('puts :ok', 1, true), 'full export preserves fallback excerpts')
  assert_eq(#full.warnings, 2, 'full export also groups parser warnings by language')
end

print('--> [Export Spec 19] Full export omits EOF excerpts and warns on the affected frame...')
do
  local shortened_file = test_root .. '/app/shortened.lua'
  vim.fn.writefile({ '-- unrelated EOF text' }, shortened_file)
  local session = sessions.create({
    root = test_root,
    transient = true,
    frames = {
      { file = shortened_file, line = 2, method = 'gone' },
      { file = 'app/models/user.lua', line = 4, method = 'file' },
    },
  })
  unwind.rebuild_derived(session)
  local result = export.build(session, { mode = 'full' })
  local markdown = table.concat(result.lines, '\n')
  assert_eq(result.manifest.unavailable_sources, 0, 'stale locations do not count as missing files')
  assert_eq(result.manifest.incomplete_extractions, 2, 'both the stale frame and the valid excerpt are counted')
  assert_eq(#result.manifest.extracted_methods, 1, 'the in-range frame still gets an excerpt')
  assert_true(not markdown:find('unrelated EOF text', 1, true), 'stale frame never emits the end of the file')
  local warning = 'Recorded line 2 is outside the current source (1 line).'
  assert_true(
    markdown:find('shortened.lua:2\n- Source: Unavailable\n- Warning: ' .. warning, 1, true),
    'warning appears on the stale frame'
  )
  local _, warning_count = markdown:gsub(vim.pesc(warning), '')
  assert_eq(warning_count, 1, 'warning does not repeat in the summary')
  assert_true(
    table.concat(result.warnings, '\n'):find(warning, 1, true),
    'export warning status includes the stale frame'
  )
  assert_true(markdown:find('[Excerpt 1](#excerpt-1)', 1, true), 'in-range excerpt has a forward link')
  assert_true(markdown:find('[Frame 2, line 4](#frame-2)', 1, true), 'in-range excerpt links back to its frame')
end

print('--> Full and compact exports can read a source that exists only in a loaded buffer...')
do
  local path = test_root .. '/app/unsaved-new.lua'
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local function new_source()', '  return 73', 'end' })
  local session = { root = test_root, raw_frames = { { path = path, file = path, line = 2, navigable = false } } }
  for _, mode in ipairs({ 'full', 'compact' }) do
    local result = export.build(session, { mode = mode })
    assert_eq(result.manifest.unavailable_sources, 0)
    assert_eq(result.manifest.extracted_methods[1].source_type, 'buffer (unsaved)')
    assert_true(table.concat(result.lines, '\\n'):find('buffer (unsaved)', 1, true) ~= nil)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

print('--> Full export links same-line methods independently and attributes warnings to the right frame')
do
  local path = test_root .. '/same-line.lua'
  assert_eq(
    vim.fn.writefile({
      'local function first() return 1 end; local function second() return 2 end',
    }, path),
    0
  )
  local first = { file = path, line = 1, col = 16, method = 'first' }
  local second = { file = path, line = 1, col = 52, method = 'second' }
  local mismatched = { file = path, line = 1, col = 18, method = 'unrelated' }
  for _, frames in ipairs({ { first, second, mismatched }, { mismatched, second, first } }) do
    local report = export.build(sessions.create({ root = test_root, frames = frames }))
    local methods = report.manifest.extracted_methods
    assert_eq(#methods, 2)
    assert_eq(methods[1].code, 'local function first() return 1 end')
    assert_eq(methods[2].code, 'local function second() return 2 end')
    assert_eq(#report.warnings, 1)
    local warning_frame = frames[1] == mismatched and 1 or 3
    assert_true(report.warnings[1]:find('Frame ' .. warning_frame, 1, true))
    assert_true(report.warnings[1]:find('unrelated', 1, true))
  end
end

print('--> Markdown command and sidebar E support independent scopes and source detail...')
do
  unwind.clear()
  local session = sessions.create({
    root = test_root,
    filter_enabled = true,
    frames = {
      { file = proj_file1, line = 2, method = 'find_user' },
      { file = vendor_file, line = 2, method = 'vendor_helper' },
      { file = proj_file1, line = 2, method = 'find_user', origin = 'manual' },
      { file = missing_file, line = 2 },
    },
  })
  unwind.activate_session(session)
  local function report()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  end
  local function run(command)
    vim.cmd(command)
    assert_eq(vim.bo.filetype, 'markdown')
    return report()
  end
  local bare = run('UnwindExport')
  assert_eq(run('UnwindExport full'), bare)
  assert_eq(run('UnwindExport full all'), bare)
  assert_true(bare:find('Frames included: 4', 1, true) ~= nil)
  assert_true(bare:find('Export scope: all committed frames', 1, true) ~= nil)
  assert_true(bare:find('Source detail: methods', 1, true) ~= nil)
  assert_true(bare:find('vendor_helper', 1, true) ~= nil)
  assert_true(bare:find('[manual]', 1, true) ~= nil)
  assert_true(bare:find('Source file unavailable', 1, true) ~= nil)
  local visible = run('UnwindExport full visible')
  assert_eq(run('UnwindExport visible'), visible)
  assert_true(visible:find('Frames included: 3', 1, true) ~= nil)
  assert_true(visible:find('vendor_helper', 1, true) == nil)
  local compact = run('UnwindExport compact')
  assert_eq(run('UnwindExport compact visible'), compact)
  assert_true(compact:find('Source detail: declarations', 1, true) ~= nil)
  local all_compact = run('UnwindExport compact all')
  assert_true(all_compact:find('4/4 frames included', 1, true) ~= nil)
  assert_true(all_compact:find('### S1', 1, true) ~= nil)
  local side = require('unwind.sidebar')
  side.open(session)
  vim.api.nvim_set_current_win(side.get_sidebar_win())
  vim.fn.maparg('E', 'n', false, true).callback()
  assert_eq(report(), bare)
  print('--> Complete and execute exports in the active filtered session with Ex modifiers')
  for _, prefix in ipairs({ '', 'silent ', 'silent! keepalt ', '0verbose ', 'set number | silent ' }) do
    local command = prefix .. 'UnwindExport'
    assert_eq(table.concat(vim.fn.getcompletion(command .. ' c', 'cmdline'), ','), 'compact', command)
    assert_eq(table.concat(vim.fn.getcompletion(command .. ' compact ', 'cmdline'), ','), 'all,visible', command)
    assert_eq(table.concat(vim.fn.getcompletion(command .. ' full v', 'cmdline'), ','), 'visible', command)
    assert_eq(#vim.fn.getcompletion(command .. ' mcp ', 'cmdline'), 0, command)
  end
  assert_eq(run('silent! keepalt UnwindExport full visible'), visible)
  assert_eq(pcall(export.build, session, { scope = 'wrong' }), false)
end

isolated.cleanup()
test_env.cleanup_all()

print('All export spec tests PASSED successfully!')
