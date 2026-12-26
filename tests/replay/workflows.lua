return function(check)
  local function mixed(name, fixture, string_row, string_body)
    for _, enabled in ipairs({ true, false }) do
      local state = enabled and ' enabled' or ' disabled'
      check(vim.tbl_extend('error', fixture, {
        id = name .. ' comment' .. state,
        row = string_row + 1,
        at = '後',
        targets = { comment = enabled, string = true },
        flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
        expect = function(_, flow)
          return enabled and (flow == 'immersive' and { '前', '後' } or '後')
        end,
      }))
      check(vim.tbl_extend('error', fixture, {
        id = name .. ' string' .. state,
        row = string_row,
        at = '中央',
        targets = { comment = true, string = enabled },
        expect = enabled and string_body,
      }))
    end
  end

  local xml = '<?xml version="1.0" encoding="UTF-8"?>'
  for _, prefix in ipairs({ { 'clean', '' }, { 'xml', xml }, { 'error', '<?php $x = ; ?>' } }) do
    mixed('php ' .. prefix[1], {
      lines = { prefix[2], '<rss><?php', '// 前', '$s = "中央";', '// 後', '?></rss>' },
    }, 4, '中央')
  end
  mixed('embedded js', {
    ft = 'html',
    injected = 'javascript',
    lines = { '<script>', '// 前', 'const s = "中央";', '// 後', '</script>' },
  }, 3, '"中央"')
  mixed('plain', {
    ft = 'plainfixture',
    profiles = { 'fallback' },
    commentstring = '// %s',
    lines = { '// 前', 's = "中央"', '// 後' },
  }, 2, '中央')

  for _, selection in ipairs({
    { 'character', 'vl', '東京' },
    { 'block', '<C-v>jl', '東京\n京都' },
  }) do
    check({
      id = 'visual ' .. selection[1],
      lines = { xml, '<rss><?php', '$s = "a東京z";', '$t = "b京都x";', '?></rss>' },
      row = 3,
      at = '東京',
      targets = { comment = false, string = false },
      flows = { 'replace' },
      keys = selection[2],
      expect = selection[3],
    })
  end
end
