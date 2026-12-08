---@module "unwind.parser"
--- Pure Lua In-Memory Text Parsing for plain-text crash stacktraces.
--- Zero external binary dependencies. Uses high-performance pattern matching.

local M = {}

--- Check if a path represents a non-navigable pseudo-path (e.g. node:*, <frozen ...>, <string>, etc.)
---@param path string
---@return boolean
function M.is_non_navigable_path(path)
  if not path or path == '' then
    return true
  end
  local trimmed = vim.trim(path)
  if
    trimmed:match('^node:')
    or trimmed:match('^file://')
    or trimmed:match('^https?://')
    or trimmed:match('^ftp://')
  then
    return true
  end
  if trimmed:match('^<.*>$') then
    return true
  end
  if trimmed == '[native code]' or trimmed:match('^unknown%s*source') then
    return true
  end
  return false
end

--- Check if a file is readable or exists
local path_util = require('unwind.path')

--- Backwards-compatible canonicalize_lexical function
local function canonicalize_lexical(path)
  return path_util.canonicalize(path)
end

--- Compiles and sorts path mappings longest-prefix first (backwards-compatible)
---@param mappings? table<string, string>
---@return table[] sorted_mappings List of { prefix, target }
function M.compile_path_mappings(mappings)
  return path_util.compile_mappings(mappings)
end

--- Index exact absolute buffer paths once per resolution batch.
local function loaded_file_paths(opts)
  if opts.loaded_file_paths then
    return opts.loaded_file_paths
  end

  local paths = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= '' then
        paths[path_util.comparison_key(canonicalize_lexical(name))] = buf
      end
    end
  end

  if opts.cache or opts.stat_cache then
    opts.loaded_file_paths = paths
  end
  return paths
end

--- Resolve a stripped subpath against the parent directory of `root` (sibling repos).
--- Requires at least 2 path segments (`<sibling-repo>/<file>`) and skips filesystem roots.
---@param segments string[]
---@param root string Normalized root ending with "/"
---@param file_exists fun(p: string): boolean
---@return string? display_path
---@return string? resolved_path
local function resolve_in_sibling_repo(segments, root, file_exists)
  local trimmed_root = root:gsub('/+$', '')
  local parent_root = vim.fs.dirname(trimmed_root)
  if
    not parent_root
    or parent_root == ''
    or parent_root == trimmed_root
    or parent_root == '/'
    or parent_root:match('^%a:/?$')
  then
    return nil, nil
  end
  if parent_root:sub(-1) ~= '/' then
    parent_root = parent_root .. '/'
  end

  local seg_count = #segments
  for i = 2, seg_count do
    local remaining = seg_count - i + 1
    if remaining >= 2 then
      local sub_path = table.concat(segments, '/', i)
      local parent_candidate = canonicalize_lexical(parent_root .. sub_path)
      if file_exists(parent_candidate) then
        return sub_path, parent_candidate
      end
    end
  end

  return nil, nil
end

---@class UnwindPathResolutionOptions
---@field root? string
---@field path_mappings? table<string, string>
---@field compiled_mappings? table[]
---@field cache? table<string, table>
---@field stat_cache? table<string, boolean>
---@field track_path? function
---@field track_buffer? function
---@field ruby_environment? table|false
---@field ruby_cache? table
---@field ruby_git_directories? table

--- Normalizes a file path:
--- Strips container / virtual prefixes (e.g. /app/, /var/task/, C:\workspace\)
--- if a corresponding relative path exists within Neovim's cwd / root.
--- Also supports configurable path_mappings, per-operation stat cache, and memoizes resolutions.
--- Returns:
---   display_path: string (relative or display presentation)
---   resolved_path: string (canonical resolved filesystem path or best canonicalized path)
---   navigable: boolean (whether resolved_path points to an actual file or is a non-navigable pseudo-path)
---   metadata: table? (optional enrichment from language resolvers: external, source_kind, resolution)
---@param raw_path string
---@param opts? UnwindPathResolutionOptions
---@return string display_path
---@return string resolved_path
---@return boolean navigable
---@return table? metadata
function M.resolve_and_normalize_path(raw_path, opts)
  if not raw_path or raw_path == '' then
    return raw_path, raw_path, false, nil
  end

  opts = opts or {}
  local cache = opts.cache
  if cache and cache[raw_path] then
    local entry = cache[raw_path]
    return entry.display, entry.resolved, entry.navigable, entry.metadata
  end

  local stat_cache = opts.stat_cache
  local function file_exists(p)
    if not p or p == '' or M.is_non_navigable_path(p) then
      return false
    end
    return path_util.is_file(p, stat_cache, opts.track_path)
  end

  local function store_cache(display, resolved, navigable, metadata)
    display = canonicalize_lexical(display)
    resolved = canonicalize_lexical(resolved)
    if cache then
      cache[raw_path] = {
        display = display,
        resolved = resolved,
        navigable = navigable,
        metadata = metadata,
      }
    end
    return display, resolved, navigable, metadata
  end

  if M.is_non_navigable_path(raw_path) then
    return store_cache(raw_path, raw_path, false, nil)
  end

  local normalized = canonicalize_lexical(raw_path)

  local root = opts.root or vim.fn.getcwd()
  root = canonicalize_lexical(root)
  if root:sub(-1) ~= '/' then
    root = root .. '/'
  end

  local is_windows = path_util.is_windows_path(normalized) or path_util.is_windows_path(root)

  -- 1. Apply explicit path_mappings if provided
  local compiled_mappings = opts.compiled_mappings
  if not compiled_mappings and opts.path_mappings then
    compiled_mappings = M.compile_path_mappings(opts.path_mappings)
  end

  if compiled_mappings then
    for _, item in ipairs(compiled_mappings) do
      local norm_prefix = item.prefix
      local norm_target = item.target

      local is_match = false
      local rest = ''

      local check_norm = is_windows and normalized:lower() or normalized
      local check_prefix = is_windows and norm_prefix:lower() or norm_prefix

      if check_norm == check_prefix then
        is_match = true
        rest = ''
      elseif norm_prefix:sub(-1) == '/' and check_norm:sub(1, #norm_prefix) == check_prefix then
        is_match = true
        rest = normalized:sub(#norm_prefix + 1)
      elseif norm_prefix:sub(-1) ~= '/' and check_norm:sub(1, #norm_prefix + 1) == check_prefix .. '/' then
        is_match = true
        rest = normalized:sub(#norm_prefix + 2)
      end

      if is_match then
        if norm_target:sub(-1) == '/' and rest:sub(1, 1) == '/' then
          rest = rest:sub(2)
        elseif norm_target:sub(-1) ~= '/' and rest:sub(1, 1) ~= '/' and norm_target ~= '' and rest ~= '' then
          rest = '/' .. rest
        end
        local candidate = canonicalize_lexical(norm_target .. rest)
        candidate = candidate:gsub('^%./', '')

        local resolved = candidate
        if candidate:sub(1, 1) ~= '/' and not candidate:match('^%a:[/\\]') then
          resolved = canonicalize_lexical(root .. candidate)
        end
        local exists = file_exists(resolved)
        return store_cache(candidate, resolved, exists, nil)
      end
    end
  end

  -- Fast-path: If it's already an absolute path inside root, make display relative
  local check_norm = is_windows and normalized:lower() or normalized
  local check_root = is_windows and root:lower() or root
  local is_in_root = check_norm:sub(1, #check_root) == check_root

  if is_in_root then
    local rel = normalized:sub(#root + 1)
    if file_exists(normalized) then
      return store_cache(rel, normalized, true, nil)
    end
  end

  -- If directly readable as-is, return it immediately
  local abs_norm = normalized
  if normalized:sub(1, 1) ~= '/' and not normalized:match('^%a:[/\\]') then
    abs_norm = canonicalize_lexical(root .. normalized)
  end
  if file_exists(abs_norm) then
    local display = normalized
    if is_in_root then
      display = normalized:sub(#root + 1)
    end
    return store_cache(display, abs_norm, true, nil)
  end

  local loaded_paths = loaded_file_paths(opts)
  local loaded = loaded_paths[path_util.comparison_key(abs_norm)]
  if loaded then
    if opts.track_buffer and type(loaded) == 'number' then
      opts.track_buffer(loaded)
    end
    local display = normalized
    if is_in_root then
      display = normalized:sub(#root + 1)
    end
    return store_cache(display, abs_norm, true, nil)
  end

  -- Check language resolvers (e.g. Ruby gems, git gems, stdlib)
  local has_ruby_hint = raw_path:find('%.rb') ~= nil
    or raw_path:find('/gems/', 1, true) ~= nil
    or raw_path:find('/bundler/gems/', 1, true) ~= nil
  if has_ruby_hint then
    local ok_ruby, ruby_resolver = pcall(require, 'unwind.resolvers.ruby')
    if ok_ruby and ruby_resolver and ruby_resolver.resolve then
      local r_res = ruby_resolver.resolve(raw_path, {
        root = root,
        environment = opts.ruby_environment,
        cache = opts.ruby_cache,
        git_directories = opts.ruby_git_directories,
      })
      if r_res and r_res.path and file_exists(r_res.path) then
        local display = normalized
        if is_in_root then
          display = normalized:sub(#root + 1)
        end
        return store_cache(display, r_res.path, true, {
          external = true,
          source_kind = r_res.source_kind,
          resolution = r_res.resolution,
        })
      end
    end
  end

  -- Common container / build prefixes to strip
  local known_prefixes = {
    '^/app/',
    '^/var/task/',
    '^/usr/src/[^/]+/',
    '^%a:[/\\]workspace[/\\]?',
    '^%a:[/\\]project[/\\]?',
    '^%a:[/\\]',
    '^/[^/]+/',
  }

  for _, prefix in ipairs(known_prefixes) do
    local stripped = normalized:gsub(prefix, '')
    if stripped ~= normalized and stripped ~= '' then
      local stripped_segments_count = 0
      for _ in stripped:gmatch('[^/]+') do
        stripped_segments_count = stripped_segments_count + 1
      end
      local orig_segments_count = 0
      for _ in normalized:gmatch('[^/]+') do
        orig_segments_count = orig_segments_count + 1
      end

      if stripped_segments_count >= 2 or orig_segments_count <= 2 then
        local abs_candidate = canonicalize_lexical(root .. stripped)
        if file_exists(abs_candidate) then
          return store_cache(stripped, abs_candidate, true, nil)
        end
      end
    end
  end

  -- Try incrementally stripping leading directory segments to find a match in root.
  local segments = {}
  for segment in normalized:gmatch('[^/]+') do
    table.insert(segments, segment)
  end

  local seg_count = #segments

  for i = 2, seg_count do
    local remaining = seg_count - i + 1

    if remaining >= 2 or seg_count <= 2 then
      local sub_path = table.concat(segments, '/', i)
      local abs_candidate = canonicalize_lexical(root .. sub_path)

      if file_exists(abs_candidate) then
        return store_cache(sub_path, abs_candidate, true, nil)
      end
    end
  end

  -- Fallback: check sibling repositories under the parent directory of root
  local sibling_display, sibling_abs = resolve_in_sibling_repo(segments, root, file_exists)
  if sibling_display and sibling_abs then
    return store_cache(sibling_display, sibling_abs, true, nil)
  end

  -- If no local match found, return the sanitized path
  return store_cache(normalized, abs_norm, false, nil)
end

--- Share path mappings, stat checks, and lookup results across an operation.
function M.resolution_context(root, mappings, stat_cache, work)
  local ctx = {
    root = root,
    compiled_mappings = M.compile_path_mappings(mappings),
    cache = {},
    stat_cache = stat_cache or {},
  }
  if work then
    ctx.track_path = work.track_path
    ctx.track_buffer = work.track_buffer
    ctx.ruby_environment = work.ruby_environment
    if ctx.ruby_environment ~= nil then
      ctx.ruby_cache = {}
      ctx.ruby_git_directories = {}
    end
    loaded_file_paths(ctx)
  end
  return ctx
end

function M.resolve_frame(frame, ctx)
  local display, resolved, navigable, metadata = M.resolve_and_normalize_path(frame.path or frame.file, ctx)
  frame.file = display
  frame.resolved_path = resolved
  frame.navigable = navigable
  frame.external = metadata and metadata.external
  frame.source_kind = metadata and metadata.source_kind
  frame.resolution = metadata and metadata.resolution
end

--- Backwards-compatible normalize_path function
---@param raw_path string
---@param opts? table
---@return string
function M.normalize_path(raw_path, opts)
  local display, _ = M.resolve_and_normalize_path(raw_path, opts)
  return display
end

--- Matchers list: functions that accept a line and return { file, line, col, method, raw_line } or nil
local matchers = {
  -- 1. Raygun / .NET / C# style:
  -- "at Namespace.Class.Method(...) in /path/to/file.cs:line 123"
  function(line)
    local method, file, lnum = line:match('^%s*at%s+(.-)%s+in%s+(.-):line%s+(%d+)')
    if file and lnum then
      return {
        file = file,
        line = tonumber(lnum),
        col = 1,
        method = method or '',
      }
    end
    return nil
  end,

  -- 2. Java / .NET without "in ... :line":
  -- "at Class.Method(File.java:123)" or "at Class.Method(Unknown Source)"
  -- Supports inner classes ($), lambdas ($ and /), Kotlin coroutines ($)
  function(line)
    local method, file, lnum = line:match('^%s*at%s+(.-)%s*%(([%w_%-./\\]+%.%w+):(%d+)%)')
    if file and lnum then
      return {
        file = file,
        line = tonumber(lnum),
        col = 1,
        method = method or '',
      }
    end
    return nil
  end,

  -- 3. Rust / Cargo compiler style:
  -- "--> src/main.rs:45:12" or "--> src/main.rs:45" or "--> C:\project\src\main.rs:45:12"
  function(line)
    local file, lnum, col = line:match('^%s*%-%-%>%s+([%a]:[/\\]?[%w_%-./\\]+%.%w+):(%d+):?(%d*)')
    if not file then
      file, lnum, col = line:match('^%s*%-%-%>%s+([%w_%-./\\]+%.%w+):(%d+):?(%d*)')
    end
    if file and lnum then
      return {
        file = file,
        line = tonumber(lnum),
        col = tonumber(col) or 1,
        method = 'compiler',
      }
    end
    return nil
  end,

  -- 4. Node.js / V8 with method:
  -- "at Method (/path/to/file.js:45:12)" or "at async Method (/path/to/file.js:45:12)"
  function(line)
    local method, file, lnum, col = line:match('^%s*at%s+(.-)%s*%(%s*(.-):(%d+):(%d+)%s*%)')
    if not file then
      method, file, lnum = line:match('^%s*at%s+(.-)%s*%(%s*(.-):(%d+)%s*%)')
      col = 1
    end
    if file and lnum then
      return {
        file = vim.trim(file),
        line = tonumber(lnum),
        col = tonumber(col) or 1,
        method = method or '',
      }
    end
    return nil
  end,

  -- 5. Rust backtrace or Node.js without parenthesized method:
  -- "at /path/to/main.rs:45:12" or "at /path/to/file.js:45"
  function(line)
    local file, lnum, col = line:match('^%s*at%s+(.-):(%d+):(%d+)')
    if not file then
      file, lnum = line:match('^%s*at%s+(.-):(%d+)')
      col = 1
    end
    if file and lnum then
      return {
        file = vim.trim(file),
        line = tonumber(lnum),
        col = tonumber(col) or 1,
        method = '',
      }
    end
    return nil
  end,

  -- 6. Python style:
  -- 'File "/path/to/file.py", line 45, in method_name'
  -- allow angle brackets, spaces, and optional method names (<module>, <listcomp>, <lambda>)
  function(line)
    local file, lnum, method = line:match('File%s+"([^"]+)",%s*line%s+(%d+),?%s*(.*)')
    if file and lnum then
      local m = method:match('^in%s+(.+)$') or method
      return {
        file = file,
        line = tonumber(lnum),
        col = 1,
        method = vim.trim(m),
      }
    end
    return nil
  end,

  -- 7. Ruby style:
  -- 'from /path/to/file.rb:12:in `method_name\'\'' or '/path/to/file.rb:12:in `method_name\': error msg'
  -- or with single quotes: 'from /path/to/file.rb:12:in \'\'method_name\'\'''
  -- or blocks: 'from /path/to/file.rb:12:in `block in foo\'\''
  function(line)
    local has_in = line:find(":in%s+[`']")
    if has_in then
      local file, lnum, method = line:match("([%a]:[/\\][^:]+%.%w+):(%d+):in%s+[`'](.-)['`]")
      if not file then
        file, lnum, method = line:match("([^:]+%.%w+):(%d+):in%s+[`'](.-)['`]")
      end
      if file and lnum then
        file = file:match('^%s*from%s+(.+)$') or file
        return {
          file = vim.trim(file),
          line = tonumber(lnum),
          col = 1,
          method = method or '',
        }
      end
    end
    if line:find('^%s*from%s+') or line:find('%.rb:%d+') then
      local f2, l2 = line:match('([%a]:[/\\][^:]+%.%w+):(%d+):?')
      if not f2 then
        f2, l2 = line:match('([^:]+%.%w+):(%d+):?')
      end
      if f2 and l2 then
        f2 = f2:match('^%s*from%s+(.+)$') or f2
        return {
          file = vim.trim(f2),
          line = tonumber(l2),
          col = 1,
          method = '',
        }
      end
    end
    return nil
  end,

  -- 8. Generic fallback:
  -- matches path:line:col or path:line
  -- support paths with spaces, @, +, (), etc.
  -- enforce that file extension begins with an alphabetical character to prevent matching timestamps
  function(line)
    -- Reject lines that cannot contain the file:line form required by this matcher.
    if not line:find(':%d+') then
      return nil
    end

    -- Preserve the original URL exclusion behavior.
    if line:match('https?://') or line:match('ftp://') then
      return nil
    end

    local file, lnum, col

    -- 1. Quoted paths with spaces or special characters
    file, lnum, col = line:match('["\']([^:\r\n"\']+%.%a%w*):(%d+):?(%d*)["\']?')

    -- 2. Windows absolute paths (with or without spaces), anchored after delimiter or at line start
    if not file then
      file, lnum, col = line:match('[%s%["\'%(]([%a]:[/\\][^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('^%s*([%a]:[/\\][^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end

    -- 3. Unix absolute paths, anchored after a delimiter or at the start
    --    Example: "[ERROR] /Users/Jane Doe/project/main.go:50:10"
    if not file then
      file, lnum, col = line:match('[%s%["\'%(](/[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('^%s*(/[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end

    -- 4. Explicit relative paths starting with ./ or ../
    if not file then
      file, lnum, col = line:match('[%s%["\'%(](%.%./[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('[%s%["\'%(](%./[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('^%s*(%.%./[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('^%s*(%./[^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end

    -- 5. Standard path token without spaces, such as "src/main.rs" in "[ERROR] src/main.rs:45:12"
    --    or "test/runner.py" in "failed in test/runner.py:10"
    if not file then
      file, lnum, col = line:match('([%a]:[/\\][%w_%-./\\]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('([%w_%-./\\]+%.%a%w*):(%d+):?(%d*)')
    end

    -- 6. General fallback for paths with spaces/special characters
    if not file then
      file, lnum, col = line:match('[%s%["\'%(]([^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end
    if not file then
      file, lnum, col = line:match('^%s*([^:\r\n"\'%[%]%(%)]+%.%a%w*):(%d+):?(%d*)')
    end

    if file and lnum then
      -- Skip common falsy URL prefixes like http:// or https://
      if file:match('^https?:') or file:match('^ftp:') then
        return nil
      end
      return {
        file = vim.trim(file),
        line = tonumber(lnum),
        col = tonumber(col) or 1,
        method = '',
      }
    end
    return nil
  end,
}

---@class UnwindResolution
---@field manager? string
---@field ruby_version? string
---@field gem? string
---@field gem_version? string
---@field revision? string
---@field stdlib_module? string

---@class UnwindFrame
---@field path string              -- original trace path
---@field resolved_path string?    -- local navigable path
---@field file string              -- display path or relative path
---@field line integer
---@field col integer?
---@field column integer?
---@field method string?
---@field navigable boolean?
---@field external boolean?
---@field source_kind string?      -- "workspace" | "ruby_gem" | "ruby_bundler_git" | "ruby_stdlib" | etc.
---@field resolution UnwindResolution?
---@field raw_line string?
---@field origin string?

--- Parses a raw plain-text stacktrace into a list of frame objects:
--- { path, file, resolved_path, navigable, line, col, method, raw_line, external, source_kind, resolution }
--- Inverts Python traceback blocks individually so that crash-first navigation starts
--- at the innermost fault frame instead of the outermost frame, without reordering
--- unrelated non-Python stack frames in a mixed trace.
--- For Python traceback blocks exceeding max_frames, retains the innermost (last N)
--- crash frames rather than the outermost using bounded storage.
--- Also avoids misinterpreting indented Python source lines (e.g. value = "file:123")
--- as non-Python frames.
---@param text string
---@param opts? { root?: string, path_mappings?: table<string, string>, max_frames?: number, stat_cache?: table }
---@return table[] frames
---@return integer? exceeded_limit
local function parse(text, opts, detect_truncation)
  opts = opts or {}
  local frames = {}
  if not text or text == '' then
    return frames
  end

  local max_frames = math.floor(opts.max_frames or 1000)
  local truncated = false

  -- State machine for per-block Python traceback parsing
  -- Fixed-capacity ring buffer to avoid O(N) shifting via table.remove(..., 1)
  -- Python traceback is outermost -> innermost; Unwind requires innermost -> outermost.
  -- When capacity is exceeded, the ring buffer overwrites oldest items (the outermost frames),
  -- retaining the innermost max_frames frames in O(1) time.
  local in_python_block = false
  local ring_buffer = {}
  local ring_size = 0
  local ring_head = 0 -- index of oldest item in 0-indexed ring

  local function ring_push(item, capacity)
    if ring_size < capacity then
      local idx = (ring_head + ring_size) % capacity
      ring_buffer[idx] = item
      ring_size = ring_size + 1
    else
      -- Overwrite the oldest frame in favor of a more relevant inner frame.
      truncated = true
      ring_buffer[ring_head] = item
      ring_head = (ring_head + 1) % capacity
    end
  end

  local function ring_clear()
    ring_buffer = {}
    ring_size = 0
    ring_head = 0
  end

  local function flush_python_block()
    if ring_size > 0 then
      local capacity = max_frames - #frames

      -- Ring contains items in input order: oldest (outermost) to newest (innermost).
      -- We want to iterate from newest (innermost) backwards to oldest (outermost).
      -- Last pushed item is at offset (ring_size - 1):
      for offset = ring_size - 1, 0, -1 do
        local idx = (ring_head + offset) % capacity
        table.insert(frames, ring_buffer[idx])
      end
      ring_clear()
    end
    in_python_block = false
  end

  local function is_candidate_line(l)
    if l:find('at ', 1, true) then
      return true
    end
    if l:find('File "', 1, true) then
      return true
    end
    if l:find('-->', 1, true) then
      return true
    end
    if l:find(':in', 1, true) or l:find('from ', 1, true) or l:find('%.rb:%d+') then
      return true
    end
    if l:find('%.%a%w*:%d+') then
      return true
    end
    return false
  end

  for line in text:gmatch('[^\r\n]+') do
    -- For import diagnostics, continue until an extra valid frame proves truncation.
    if #frames >= max_frames and not in_python_block and (not detect_truncation or truncated) then
      break
    end

    if line:find('Traceback', 1, true) and line:find('Traceback %s*%(most recent call last%):') then
      flush_python_block()
      in_python_block = true
    elseif in_python_block or is_candidate_line(line) then
      local trimmed = line:match('^%s*(.-)%s*$')
      if trimmed ~= '' then
        local matched_frame = nil
        local is_python_frame = false

        if in_python_block then
          -- Check Python matcher (matcher #6)
          matched_frame = matchers[6](line)
          if matched_frame then
            is_python_frame = true
          else
            -- If in Python block and line is indented (starts with whitespace) and does NOT
            -- start with "at " or "from " or "--> ", it's source code or error message.
            -- Do not attempt generic or non-Python matchers on indented source lines!
            local is_indented_source = (line:match('^%s') ~= nil)
              and not line:match('^%s*at%s+')
              and not line:match('^%s*from%s+')
              and not line:match('^%s*%-%-%>')
            if not is_indented_source then
              for idx, matcher in ipairs(matchers) do
                if idx ~= 6 then
                  local candidate = matcher(line)
                  if candidate then
                    matched_frame = candidate
                    break
                  end
                end
              end

              if matched_frame then
                -- Non-Python frame encountered; flush python block
                flush_python_block()
              end
            end
          end
        else
          for _, matcher in ipairs(matchers) do
            local candidate = matcher(line)
            if candidate then
              matched_frame = candidate
              break
            end
          end
        end

        if
          matched_frame
          and matched_frame.line >= 1
          and matched_frame.line < math.huge
          and matched_frame.col >= 1
          and matched_frame.col < math.huge
        then
          if #frames >= max_frames then
            truncated = true
            break
          end

          matched_frame.raw_line = line
          matched_frame.path = matched_frame.file
          matched_frame.method = matched_frame.method or ''

          if is_python_frame then
            ring_push(matched_frame, max_frames - #frames)
          else
            table.insert(frames, matched_frame)
          end
        end
      end
    end
  end

  flush_python_block()

  -- Resolve only the frames retained after applying the frame budget.
  local ctx = M.resolution_context(opts.root, opts.path_mappings, opts.stat_cache)
  for _, frame in ipairs(frames) do
    M.resolve_frame(frame, ctx)
    if not frame.origin then
      frame.origin = 'stacktrace'
    end
  end

  return frames, truncated and max_frames or nil
end

--- Keep the parser's existing single-value return.
function M.parse(text, opts)
  local frames = parse(text, opts, false)
  return frames
end

--- Return the frame limit only if a valid frame was dropped within the supplied text.
function M.parse_for_import(text, opts)
  return parse(text, opts, true)
end

return M
