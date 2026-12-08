local M = {}

function M.submit(note)
  local api = vim.api
  local buf = api.nvim_get_current_buf()
  assert(vim.bo[buf].buftype == 'prompt', 'the frame annotation prompt did not open')
  api.nvim_buf_set_lines(buf, 0, -1, false, { '> ' .. note })
  api.nvim_feedkeys(api.nvim_replace_termcodes('A<CR>', true, false, true), 'nx', false)
  assert(not api.nvim_buf_is_valid(buf), 'submitting the note did not close the prompt')
end

return M
