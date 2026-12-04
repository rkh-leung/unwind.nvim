---@module "unwind.git"
--- Checkout metadata and local source reads scoped to one operation.

local path_util = require('unwind.path')
local uv = vim.uv or vim.loop
local M = {}

M.path = path_util.real_path

function M.sha(value)
  if type(value) == 'string' and (#value == 40 or #value == 64) and value:match('^%x+$') then
    return value:lower()
  end
end

local function command(repo)
  return {
    'git',
    '-C',
    repo,
    '-c',
    'core.fsmonitor=false',
    '--literal-pathspecs',
    '--no-replace-objects',
    'rev-parse',
    '--show-toplevel',
    'HEAD',
    '--symbolic-full-name',
    'HEAD',
  }
end

local function read_revision(repo, callback)
  local ok, process = pcall(vim.system, command(repo), { env = { GIT_OPTIONAL_LOCKS = '0' }, timeout = 3000 }, callback)
  if ok then
    return process
  end
end

local function store_revision(ctx, root, result)
  local output = result and result.code == 0 and result.stdout or ''
  local reported, oid, ref = output:match('^([^\r\n]+)\r?\n(%x+)\r?\n([^\r\n]+)')
  local sha = M.sha(oid)
  ctx.repos[root] = reported
      and M.path(reported) == root
      and sha
      and {
        revision = { sha = sha, branch = ref:match('^refs/heads/(.+)$') },
      }
    or false
end

function M.context(checkouts, work)
  local modified, buffers = {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= '' and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local file = M.path(name)
      buffers[file] = buf
      if work then
        work.observe_buffer(buf, name)
      end
      if vim.bo[buf].modified then
        modified[file] = true
      end
    end
  end
  return {
    available = vim.fn.executable('git') == 1,
    modified = modified,
    buffers = buffers,
    disk = {},
    stale_buffers = {},
    capture_paths = {},
    stat = {},
    source_stats = {},
    track_buffer = work and work.track_buffer,
    track_path = work and work.track_path,
    anchors = {},
    roots = checkouts and checkouts.roots or {},
    repos = checkouts and checkouts.repos or {},
  }
end

function M.cached_path(path, ctx)
  local resolved = ctx.capture_paths[path]
  if not resolved then
    resolved = M.path(path)
    ctx.capture_paths[path] = resolved
  end
  return resolved
end

function M.source_stat(file, ctx)
  local stat = ctx.source_stats[file]
  if stat == nil then
    stat = uv.fs_stat(file)
    ctx.source_stats[file] = stat or false
    ctx.stat[file] = stat ~= nil and stat.type == 'file'
    if ctx.track_path then
      ctx.track_path(file, stat)
    end
  end
  return stat or nil
end

function M.disk_lines(file, ctx)
  if ctx.disk[file] == nil then
    if ctx.track_path then
      M.source_stat(file, ctx)
    end
    local ok, lines = pcall(vim.fn.readfile, file)
    ctx.disk[file] = ok and lines or false
  end
  return ctx.disk[file] or nil
end

-- A Git command in another terminal can change the file under an unmodified buffer.
function M.outdated(file, ctx)
  if ctx.stale_buffers[file] ~= nil then
    return ctx.stale_buffers[file]
  end
  local buf = ctx.buffers[file]
  if not buf or ctx.modified[file] or not path_util.is_file(file, ctx.stat) then
    return false
  end
  local disk = M.disk_lines(file, ctx)
  if not disk then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #disk == 0 and #lines == 1 and lines[1] == '' then
    return false
  end
  ctx.stale_buffers[file] = not vim.deep_equal(disk, lines)
  return ctx.stale_buffers[file]
end

local function discover_root(dir, ctx)
  if not ctx.available or not dir or dir == '' then
    return
  end
  if ctx.roots[dir] ~= nil then
    return ctx.roots[dir] or nil
  end
  dir = M.path(dir)
  local visited = {}
  local root
  while dir do
    local cached = ctx.roots[dir]
    if cached ~= nil then
      root = cached
      break
    end
    table.insert(visited, dir)
    if uv.fs_stat(dir .. '/.git') then
      root = dir
      -- A stale .git pointer must not fall back to an enclosing repository.
      break
    end
    local parent = vim.fs.dirname(dir)
    if parent == dir then
      break
    end
    dir = parent
  end
  for _, candidate in ipairs(visited) do
    ctx.roots[candidate] = root or false
  end
  return root or nil
end

function M.root(dir, ctx)
  local root = discover_root(dir, ctx)
  if not root then
    return
  end
  if ctx.repos[root] == nil then
    local process = read_revision(root)
    store_revision(ctx, root, process and process:wait())
  end
  if ctx.repos[root] then
    return root
  end
end

-- Start at most four Git probes at a time. The callback runs on the editor
-- loop and receives checkout data only. Source and buffer state are read at apply.
function M.prefetch(directories, complete)
  local ctx = { available = vim.fn.executable('git') == 1, roots = {}, repos = {} }
  if not ctx.available then
    return
  end

  local roots, seen = {}, {}
  for _, dir in ipairs(directories) do
    local root = discover_root(dir, ctx)
    if root and not seen[root] then
      roots[#roots + 1] = root
      seen[root] = true
    end
  end
  if #roots == 0 then
    return
  end

  local next_root, pending = 1, 0
  local running, cancelled = {}, false
  local function advance()
    if cancelled then
      return
    end
    while pending < 4 and next_root <= #roots do
      local root = roots[next_root]
      next_root = next_root + 1
      local process = read_revision(
        root,
        vim.schedule_wrap(function(result)
          running[root] = nil
          pending = pending - 1
          if cancelled then
            return
          end
          store_revision(ctx, root, result)
          advance()
        end)
      )
      if process then
        running[root] = process
        pending = pending + 1
      else
        ctx.repos[root] = false
      end
    end
    if pending == 0 then
      complete(ctx)
    end
  end
  vim.schedule(advance)
  return function()
    cancelled = true
    for _, process in pairs(running) do
      pcall(process.kill, process, 15)
    end
  end
end

function M.same_revision(a, b)
  return a and b and a.sha == b.sha and a.branch == b.branch
end

function M.repository(root, ctx)
  if ctx.repos[root] then
    return ctx.repos[root]
  end
  if M.root(root, ctx) == root then
    return ctx.repos[root]
  end
end

-- Fingerprint the selected line, with a separate cache for disk and buffer
-- text. Store the hash rather than source text in session files.
function M.anchor(file, line, ctx, from_buffer)
  local buf = from_buffer and ctx.buffers[file]
  local key = file .. '\0' .. (buf or 'disk')
  local cached = ctx.anchors[key] or {}
  ctx.anchors[key] = cached
  if cached[line] == nil then
    local text
    if buf and vim.api.nvim_buf_is_loaded(buf) then
      text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1]
    elseif path_util.is_file(file, ctx.stat) then
      local lines = M.disk_lines(file, ctx)
      text = lines and lines[line]
    end
    cached[line] = text and vim.fn.sha256((text:gsub('\r$', ''))) or false
  end
  return cached[line] or nil
end

return M
