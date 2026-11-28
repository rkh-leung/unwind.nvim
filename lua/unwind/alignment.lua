---@module "unwind.alignment"
--- Ordered alignment using the bidirectional Myers shortest edit path.

local M = {}

-- When each left frame has one candidate, the ordered alignment reduces
-- to a longest strictly increasing subsequence of right-side positions.
function M.increasing(candidates)
  local tail, previous = {}, {}
  for i, pair in ipairs(candidates) do
    local first, last = 1, #tail + 1
    while first < last do
      local middle = math.floor((first + last) / 2)
      if candidates[tail[middle]][2] < pair[2] then
        first = middle + 1
      else
        last = middle
      end
    end
    if not tail[first] or candidates[tail[first]][2] ~= pair[2] then
      previous[i] = tail[first - 1]
      tail[first] = i
    end
  end
  local result, index = {}, tail[#tail]
  for position = #tail, 1, -1 do
    result[position] = candidates[index]
    index = previous[index]
  end
  return result
end

-- A whole run can be aligned at once when its key appears in only one run
-- on each side. Weight each candidate by the number of frames it matches.
function M.weighted_increasing(candidates, size)
  local best, span = {}, {}
  for position = 1, size do
    span[position] = position % 2 == 1 and 1 or span[position / 2] * 2
  end
  local winner
  for _, candidate in ipairs(candidates) do
    local position = candidate.right - 1
    local previous
    while position > 0 do
      local node = best[position]
      if node and (not previous or node.total > previous.total) then
        previous = node
      end
      position = position - span[position]
    end
    candidate.previous = previous
    candidate.total = candidate.weight + (previous and previous.total or 0)
    position = candidate.right
    while position <= size do
      if not best[position] or best[position].total < candidate.total then
        best[position] = candidate
      end
      position = position + span[position]
    end
    if not winner or candidate.total > winner.total then
      winner = candidate
    end
  end
  local reversed, result = {}, {}
  while winner do
    table.insert(reversed, winner)
    winner = winner.previous
  end
  for i = #reversed, 1, -1 do
    table.insert(result, reversed[i])
  end
  return result
end

-- Find a point where the forward and reverse edit paths overlap. Indices
-- inside the search are counts from each end of the range.
local function split(first, last, other_first, other_last, matches, checkpoint)
  local width, height = last - first + 1, other_last - other_first + 1
  local delta = width - height
  local odd = delta % 2 ~= 0
  local forward, reverse = { [1] = 0 }, { [1] = 0 }

  local function step(front, k, d)
    if d == 0 then
      return 0
    end
    local left, right = front[k - 1], front[k + 1]
    local x = left and left + 1 or -1
    if x > width or x - k > height then
      x = -1
    end
    if right and right - k <= height then
      x = math.max(x, right)
    end
    return x
  end

  for d = 0, math.ceil((width + height) / 2) do
    if checkpoint then
      checkpoint()
    end
    for k = -d, d, 2 do
      local x = step(forward, k, d)
      local y = x - k
      if x >= 0 and x <= width and y >= 0 and y <= height then
        while x < width and y < height and matches(first + x, other_first + y) do
          x, y = x + 1, y + 1
        end
        forward[k] = x
        local opposite = delta - k
        if odd and math.abs(opposite) < d and reverse[opposite] and x + reverse[opposite] >= width then
          return first + x, other_first + y
        end
      else
        forward[k] = nil
      end
    end
    for k = -d, d, 2 do
      local x = step(reverse, k, d)
      local y = x - k
      if x >= 0 and x <= width and y >= 0 and y <= height then
        while x < width and y < height and matches(last - x, other_last - y) do
          x, y = x + 1, y + 1
        end
        reverse[k] = x
        local opposite = delta - k
        local from_start = forward[opposite]
        if not odd and math.abs(opposite) <= d and from_start and x + from_start >= width then
          return first + from_start, other_first + from_start - opposite
        end
      else
        reverse[k] = nil
      end
    end
  end
end

--- Return ordered pairs of matching indices. The search keeps two frontiers
--- per split instead of storing a matrix or a history of every edit.
function M.align(count, other_count, matches, checkpoint)
  local pairs = {}
  local function visit(first, last, other_first, other_last)
    while first <= last and other_first <= other_last and matches(first, other_first) do
      table.insert(pairs, { first, other_first })
      first, other_first = first + 1, other_first + 1
    end

    local suffix = 0
    while
      first <= last - suffix
      and other_first <= other_last - suffix
      and matches(last - suffix, other_last - suffix)
    do
      suffix = suffix + 1
    end
    last, other_last = last - suffix, other_last - suffix

    if first <= last and other_first <= other_last then
      local x, y = split(first, last, other_first, other_last, matches, checkpoint)
      if x and (x > first or y > other_first) and (x <= last or y <= other_last) then
        visit(first, x - 1, other_first, y - 1)
        visit(x, last, y, other_last)
      end
    end
    for offset = 1, suffix do
      table.insert(pairs, { last + offset, other_last + offset })
    end
  end
  visit(1, count, 1, other_count)
  return pairs
end

return M
