local uv = vim.uv or vim.loop
local M = {}

local function percentiles(samples)
  table.sort(samples)
  local count = #samples
  local middle = math.floor(count / 2)
  local median = count % 2 == 0 and (samples[middle] + samples[middle + 1]) / 2 or samples[middle + 1]
  return median, samples[math.ceil(count * 0.95)]
end

-- Time synchronous dispatch and sample scheduled editor-loop delays through
-- completion. Include the gap after the last sample, which can contain apply.
function M.observe(action, complete)
  local start = uv.hrtime()
  local last, largest, finished = start, 0, false
  local function sample()
    if finished then
      return
    end
    local now = uv.hrtime()
    largest = math.max(largest, now - last)
    last = now
    vim.defer_fn(sample, 5)
  end
  vim.defer_fn(sample, 5)
  action()
  local dispatch = uv.hrtime() - start
  local done = complete() or vim.wait(15000, complete, 1)
  finished = true
  assert(done, 'command did not complete')
  return { dispatch_ms = dispatch / 1e6, gap_ms = math.max(largest, uv.hrtime() - last) / 1e6 }
end

--- Measure one operation per sample. Setup, result checks, and cleanup are
--- deliberately outside the timed interval.
function M.measure(name, run, opts)
  opts = opts or {}
  local count, warmup = opts.samples or 20, opts.warmup or 3
  local samples, dispatch, gaps = {}, {}, {}
  local function sample(record)
    local input
    if opts.prepare then
      input = opts.prepare()
    end
    local start = uv.hrtime()
    local result, details = run(input)
    local elapsed = (uv.hrtime() - start) / 1e6
    if opts.check then
      opts.check(result, details, input)
    end
    if opts.cleanup then
      opts.cleanup(result, input)
    end
    if record then
      table.insert(samples, elapsed)
      if opts.observe then
        table.insert(dispatch, details.dispatch_ms)
        table.insert(gaps, details.gap_ms)
      end
    end
  end

  for _ = 1, warmup do
    sample(false)
  end
  collectgarbage('collect')
  for _ = 1, count do
    sample(true)
  end
  local median, p95 = percentiles(samples)
  io.stdout:write(string.format('%-55s n=%2d  median=%8.3f ms  p95=%8.3f ms\n', name, count, median, p95))
  if opts.observe then
    local dispatch_median, dispatch_p95 = percentiles(dispatch)
    local gap_median, gap_p95 = percentiles(gaps)
    io.stdout:write(
      string.format(
        '  dispatch median %.3f ms / p95 %.3f ms, largest loop gap median %.3f ms / p95 %.3f ms\n',
        dispatch_median,
        dispatch_p95,
        gap_median,
        gap_p95
      )
    )
  end
  io.stdout:flush()
  return { name = name, median_ms = median, p95_ms = p95 }
end

return M
