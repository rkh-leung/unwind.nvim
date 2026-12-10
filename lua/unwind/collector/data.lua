---@module "unwind.collector.data"
--- Pure data logic for file deduplication, frame grouping, and vendor filtering.

local path_util = require('unwind.path')

local M = {}

--- Default ignore patterns (substrings)
M.default_ignore_patterns = {
  'shared/bundle/',
  'vendor/bundle/',
  '/gems/',
  'node_modules/',
  '^/usr/',
}

--- Checks if a file path matches any pattern in the ignore list.
--- Uses fast plain-substring match or pcall pattern matching for safety.
---@param fpath string
---@param patterns string[]
---@return boolean is_ignored
function M.is_ignored_path(fpath, patterns)
  for _, pattern in ipairs(patterns) do
    -- Try direct plain-string find first
    local matched = fpath:find(pattern, 1, true)
    if matched then
      return true
    end
    -- If pattern looks like a Lua regex pattern (e.g. ^/usr/), check with pcall
    if pattern:find('[^%w%s%./_%-]') then
      local ok, pat_matched = pcall(string.find, fpath, pattern)
      if ok and pat_matched then
        return true
      end
    end
  end
  return false
end

--- Checks if a file path is outside the given workspace root.
---@param fpath string
---@param workspace_root string Normalized workspace root
---@param is_windows boolean
---@return boolean is_outside
function M.is_outside_workspace(fpath, workspace_root, is_windows)
  local norm = path_util.canonicalize(fpath)
  if not path_util.is_absolute(norm) then
    norm = path_util.canonicalize(workspace_root .. '/' .. norm)
  end

  local root = path_util.canonicalize(workspace_root)
  if is_windows then
    root, norm = root:lower(), norm:lower()
  end
  return norm ~= root and not path_util.is_in_root(norm, root)
end

local function path_classifier(root, ignore_patterns)
  local workspace_root = path_util.canonicalize(vim.fs.normalize(root or vim.fn.getcwd()))
  local windows_root = path_util.is_windows_path(workspace_root)
  local patterns = ignore_patterns or M.default_ignore_patterns
  local cache = {}
  local real_root
  return function(path)
    if not path then
      return false
    end
    if cache[path] == nil then
      local windows = windows_root or path_util.is_windows_path(path)
      local ignored = M.is_ignored_path(path, patterns)
      local outside = not ignored and M.is_outside_workspace(path, workspace_root, windows)
      if outside and path_util.is_absolute(path) then
        -- Source resolution can return a real path even when the saved root is a symlink.
        real_root = real_root or path_util.real_path(workspace_root)
        if real_root ~= workspace_root then
          outside = M.is_outside_workspace(path, real_root, windows)
        end
      end
      cache[path] = ignored or outside
    end
    return cache[path]
  end
end

--- Check a path for ignore patterns and workspace containment.
function M.is_vendor_or_ignored(path, ignore_patterns, root)
  return path_classifier(root, ignore_patterns)(path)
end

--- Classify frames consistently across filtering, grouping, and session counts.
function M.frame_classifier(root, ignore_patterns)
  local is_vendor = path_classifier(root, ignore_patterns)
  return function(frame)
    if frame.external == true or is_vendor(frame.resolved_path or frame.file) then
      return true
    end
    if frame.external == false or frame.resolved_path then
      return false
    end
    return is_vendor(frame.path)
  end
end

--- Collects and deduplicates parsed frames by file identity.
--- Retains original occurrence order (first file implicated in trace at index 1).
--- Tracks total frame count and primary line for each unique file.
--- Assigns frame.raw_index for fast O(1) mutations.
--- Avoids allocating duplicate frame arrays when filtering is disabled.
--- opts.file_identity can resolve aliases of a navigable absolute path to the same key.
--- NOTE: This function mutates the passed-in frame objects to assign `raw_index` and `file_index`.
---@param frames table[] List of frame objects
---@param opts? table
---@return { files: table[], frames: table[] }
function M.collect(frames, opts)
  opts = opts or {}
  local filter_vendor = opts.filter_vendor or false
  local classify = M.frame_classifier(opts.root, opts.ignore_patterns)
  local active_frames = filter_vendor and {} or frames
  for raw_idx, frame in ipairs(frames) do
    frame.raw_index = raw_idx
    if filter_vendor then
      if classify(frame) then
        frame.file_index = nil
      else
        table.insert(active_frames, frame)
      end
    end
  end

  local files = {}
  local file_map, keys = {}, {}

  for frame_idx, frame in ipairs(active_frames) do
    local raw_key = frame.resolved_path or frame.file
    local canonical_key = keys[raw_key]
    if not canonical_key then
      local identity = opts.file_identity and frame.navigable ~= false and path_util.is_absolute(raw_key)
          and opts.file_identity(raw_key)
        or raw_key
      canonical_key = path_util.comparison_key(identity)
      if raw_key then
        keys[raw_key] = canonical_key
      end
    end

    local existing_idx = file_map[canonical_key]

    if not existing_idx then
      local entry = {
        file = frame.file,
        resolved_path = frame.resolved_path or frame.file,
        navigable = frame.navigable ~= false,
        primary_line = frame.line,
        primary_col = frame.col or 1,
        primary_method = frame.method or '',
        primary_frame_index = frame_idx,
        total_frames = 1,
        frames = { frame },
        is_vendor = not filter_vendor and classify(frame),
        external = frame.external,
        source_kind = frame.source_kind,
        resolution = frame.resolution,
      }
      table.insert(files, entry)
      local new_f_idx = #files
      file_map[canonical_key] = new_f_idx
      frame.file_index = new_f_idx
    else
      local entry = files[existing_idx]
      entry.total_frames = entry.total_frames + 1
      table.insert(entry.frames, frame)
      frame.file_index = existing_idx
    end
  end

  return {
    files = files,
    frames = active_frames,
  }
end

return M
