local M = {}

function M.check()
  vim.health.start('Unwind source extraction')
  local source_extract = require('unwind.source_extract')
  local session = require('unwind.state').current()
  local languages = {}

  if session then
    for _, frame in ipairs(session.frames or {}) do
      local path = frame.resolved_path or frame.path or frame.file
      if path then
        local lang = source_extract.detect_parser_lang(path)
        if lang ~= '' then
          languages[lang] = true
        end
      end
    end
  end

  if next(languages) == nil then
    vim.health.info('Activate a trace containing source frames to check its language parsers.')
    return
  end

  local sorted_languages = vim.tbl_keys(languages)
  table.sort(sorted_languages)
  for _, lang in ipairs(sorted_languages) do
    local called, loaded, err = pcall(vim.treesitter.language.add, lang)
    -- Handle both error returns and exceptions while loading a parser.
    if called and loaded ~= false and err == nil then
      vim.health.ok('Tree-sitter parser available: ' .. lang)
    else
      local detail = called and err or loaded
      vim.health.warn(
        'Could not load Tree-sitter parser for ' .. lang .. (detail and (': ' .. tostring(detail)) or ''),
        {
          'If you use nvim-treesitter, run :TSInstall ' .. lang .. ' and rerun :checkhealth unwind.',
        }
      )
    end
  end
end

return M
