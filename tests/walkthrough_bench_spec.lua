-- Baseline encoding and fixture checks require neither a model nor networking.
local result = vim.system({ 'python3', '-B', 'bench/walkthrough_payloads.py' }, { text = true }):wait()
assert(result.code == 0, result.stderr)
local measurements = {}
for _, line in ipairs(vim.split(vim.trim(result.stdout), '\n')) do
  local row = vim.json.decode(line)
  assert(row.phase == 'local' and row.text_bytes > 0 and row.result_bytes >= row.text_bytes)
  measurements[row.fixture] = measurements[row.fixture] or {}
  measurements[row.fixture][row.encoding] = row
end
for _, name in ipairs({ 'small', 'repeated', 'distinct' }) do
  local row = assert(measurements[name])
  assert(vim.tbl_count(row) == 5)
  assert(row.minified.text_bytes < row.text.text_bytes)
  assert(row.rows.text_bytes < row.minified.text_bytes)
  assert(row.objects.result_bytes > row.objects.text_bytes)
end

-- A smaller byte target exercises automatic page breaks with ordinary frame metadata.
local byte_budget = vim
  .system({
    'python3',
    '-B',
    '-c',
    [[
import runpy

bench = runpy.run_path("bench/walkthrough_payloads.py")
server = bench["load_server"]()
server.TARGET_PAGE_BYTES = 1400
attachment = bench["fixture"]("distinct")
cursor = {}
rows = []
pages = 0
while True:
    page = server.read_page(attachment, cursor)
    assert len(server.compact(page).encode("utf-8")) <= server.TARGET_PAGE_BYTES
    assert page["evidence"]
    rows.extend(page["evidence"])
    pages += 1
    assert pages <= 50
    if "next_after" not in page:
        break
    cursor = {"after": page["next_after"], "snapshot": page["snapshot"]}
assert pages > 1 and rows == attachment["evidence"]
]],
  }, { text = true })
  :wait()
assert(byte_budget.code == 0, byte_budget.stderr)
