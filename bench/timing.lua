local uv = vim.uv or vim.loop
local M = {}

--- Measure one operation per sample. Setup, result checks, and cleanup are
--- deliberately outside the timed interval.
function M.measure(name, run, opts)
  opts = opts or {}
  local count, warmup = opts.samples or 20, opts.warmup or 3
  local samples = {}
  local function sample(record)
    local input
    if opts.prepare then input = opts.prepare() end
    local start = uv.hrtime()
    local result, details = run(input)
    local elapsed = (uv.hrtime() - start) / 1e6
    if opts.check then opts.check(result, details, input) end
    if opts.cleanup then opts.cleanup(result, input) end
    if record then table.insert(samples, elapsed) end
  end

  for _ = 1, warmup do sample(false) end
  collectgarbage("collect")
  for _ = 1, count do sample(true) end
  table.sort(samples)
  local middle = math.floor(count / 2)
  local median = count % 2 == 0 and (samples[middle] + samples[middle + 1]) / 2 or samples[middle + 1]
  local p95 = samples[math.ceil(count * 0.95)]
  print(string.format("%-55s n=%2d  median=%8.3f ms  p95=%8.3f ms", name, count, median, p95))
  return { name = name, median_ms = median, p95_ms = p95 }
end

return M
