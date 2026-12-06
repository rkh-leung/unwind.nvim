---@module "unwind.frames"
--- Runtime frame identity, raw/visible lookup, and selection.
local M = {}
local next_uid = 0

function M.alloc_uid()
  next_uid = next_uid + 1
  return next_uid
end

--- A UID identifies one occurrence, including repeated source coordinates.
function M.key(frame)
  return frame and (frame.uid ~= 0 and frame.uid or frame)
end

function M.ensure_uids(frames)
  for _, frame in ipairs(frames or {}) do
    if not frame.uid or frame.uid == 0 then
      frame.uid = M.alloc_uid()
    end
  end
end

function M.find(frames, key)
  if key ~= nil then
    for index, frame in ipairs(frames or {}) do
      if M.key(frame) == key then
        return index, frame
      end
    end
  end
end

function M.positions(frames)
  local positions = {}
  for index, frame in ipairs(frames or {}) do
    positions[M.key(frame)] = index
  end
  return positions
end

function M.raw_index(session, frame)
  if not frame then
    return
  end
  local raw = session.raw_frames or {}
  local key = M.key(frame)
  if frame.raw_index and M.key(raw[frame.raw_index]) == key then
    return frame.raw_index
  end
  return M.find(raw, key)
end

function M.active(session)
  return session and (session.frames or {})[session.active_index]
end

--- Set both visible position and file group. Zero represents an empty projection.
function M.select(session, index)
  local visible = session.frames or {}
  index = #visible == 0 and 0 or math.max(1, math.min(index or 1, #visible))
  local frame = visible[index]
  local files = session.files or {}
  local file_index = frame and frame.file_index
  if frame and not (file_index and files[file_index]) then
    for candidate, file in ipairs(files) do
      if (file.resolved_path and file.resolved_path == frame.resolved_path) or file.file == frame.file then
        file_index = candidate
        break
      end
    end
  end
  session.active_index = index
  session.active_file_index = file_index or 0
  return frame, index
end

function M.restore_selection(session, key, opts, previous)
  opts = opts or {}
  local selected = M.find(session.frames, key)
  if not selected and opts.match_coordinates and previous then
    for index, frame in ipairs(session.frames) do
      if
        frame.resolved_path == previous.resolved_path
        and frame.line == previous.line
        and frame.col == previous.col
        and frame.method == previous.method
      then
        selected = index
        break
      end
    end
  end
  return M.select(session, selected or (opts.fallback_to_end and #session.frames) or session.active_index)
end

--- Retain hidden occurrences in their positions as visible rows are edited.
function M.merge_visible(raw, previous, edited)
  local visible = M.positions(previous)
  local merged, next_visible = {}, 1
  for _, frame in ipairs(raw) do
    if visible[M.key(frame)] then
      merged[#merged + 1] = edited[next_visible]
      next_visible = next_visible + 1
    else
      merged[#merged + 1] = frame
    end
  end
  for index = next_visible, #edited do
    merged[#merged + 1] = edited[index]
  end
  return merged
end

return M
