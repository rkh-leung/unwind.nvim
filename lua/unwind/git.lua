---@module "unwind.git"
--- Checkout metadata and local source reads scoped to one operation.

local path_util = require("unwind.path")
local uv = vim.uv or vim.loop
local M = {}

M.path = path_util.real_path

function M.sha(value)
  if type(value) == "string" and (#value == 40 or #value == 64) and value:match("^%x+$") then
    return value:lower()
  end
end

local function run(repo, args)
  local command = { "git", "-C", repo, "-c", "core.fsmonitor=false", "--literal-pathspecs", "--no-replace-objects" }
  vim.list_extend(command, args)
  local ok, result = pcall(function()
    return vim.system(command, { env = { GIT_OPTIONAL_LOCKS = "0" }, timeout = 3000 }):wait()
  end)
  if ok and result.code == 0 then
    return result.stdout
  end
end

function M.context()
  local modified, buffers = {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
      local file = M.path(name)
      buffers[file] = buf
      if vim.bo[buf].modified then modified[file] = true end
    end
  end
  return {
    available = vim.fn.executable("git") == 1,
    modified = modified,
    buffers = buffers,
    disk = {},
    stale_buffers = {},
    capture_paths = {},
    stat = {},
    anchors = {},
    roots = {},
    repos = {},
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

function M.disk_lines(file, ctx)
  if ctx.disk[file] == nil then
    local ok, lines = pcall(vim.fn.readfile, file)
    ctx.disk[file] = ok and lines or false
  end
  return ctx.disk[file] or nil
end

-- A Git command in another terminal can change the file under an unmodified buffer.
function M.outdated(file, ctx)
  if ctx.stale_buffers[file] ~= nil then return ctx.stale_buffers[file] end
  local buf = ctx.buffers[file]
  if not buf or ctx.modified[file] or not path_util.is_file(file) then return false end
  local disk = M.disk_lines(file, ctx)
  if not disk then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #disk == 0 and #lines == 1 and lines[1] == "" then return false end
  ctx.stale_buffers[file] = not vim.deep_equal(disk, lines)
  return ctx.stale_buffers[file]
end

function M.root(dir, ctx)
  if not ctx.available or not dir or dir == "" then return end
  if ctx.roots[dir] ~= nil then return ctx.roots[dir] or nil end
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
    if uv.fs_stat(dir .. "/.git") then
      local output = run(dir, { "rev-parse", "--show-toplevel", "HEAD", "--symbolic-full-name", "HEAD" })
      local reported, oid, ref = (output or ""):match("^([^\r\n]+)\r?\n(%x+)\r?\n([^\r\n]+)")
      local sha = M.sha(oid)
      if reported and M.path(reported) == dir and sha then
        root = dir
        ctx.repos[root] = { revision = { sha = sha, branch = ref:match("^refs/heads/(.+)$") } }
      end
      -- A stale .git pointer must not fall back to an enclosing repository.
      break
    end
    local parent = vim.fs.dirname(dir)
    if parent == dir then break end
    dir = parent
  end
  for _, candidate in ipairs(visited) do
    ctx.roots[candidate] = root or false
  end
  return root or nil
end

function M.same_revision(a, b)
  return a and b and a.sha == b.sha and a.branch == b.branch
end

function M.repository(root, ctx)
  if ctx.repos[root] then return ctx.repos[root] end
  if M.root(root, ctx) == root then return ctx.repos[root] end
end

-- Fingerprint the selected line, with a separate cache for disk and buffer
-- text. Store the hash rather than source text in session files.
function M.anchor(file, line, ctx, from_buffer)
  local buf = from_buffer and ctx.buffers[file]
  local key = file .. "\0" .. (buf or "disk")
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
    cached[line] = text and vim.fn.sha256((text:gsub("\r$", ""))) or false
  end
  return cached[line] or nil
end

return M
