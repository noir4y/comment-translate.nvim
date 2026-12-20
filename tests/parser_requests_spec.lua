describe('first-use translation requests', function()
  local check = dofile('tests/request_matrix.lua')
  local profiles = { 'PHP only', 'HTML only', 'native', 'separate' }
  local function script(statement)
    return {
      '<?php ?>',
      '<main>',
      '<script>',
      statement,
      'const other = 2;',
      '</script>',
      '</main>',
      '<?php',
    }
  end

  check({
    name = 'PHP script identifier',
    profiles = profiles,
    lines = script('const first = 1;'),
    row = 4,
    at = 'first',
    expect = false,
  })
  local long_script = script('const first = 1;')
  long_script[5] = 'const other = "' .. string.rep('x', 5001) .. '";'
  check({
    name = 'PHP script identifier in a region exceeding max_length',
    profiles = profiles,
    lines = long_script,
    row = 4,
    at = 'first',
    expect = false,
  })
  for _, enabled in ipairs({ true, false }) do
    check({
      name = 'PHP script comment enabled=' .. tostring(enabled),
      profiles = profiles,
      lines = script('// 説明'),
      row = 4,
      at = '説明',
      targets = { comment = enabled, string = not enabled },
      expect = function(profile)
        return enabled and (profile == 'native' or profile == 'separate') and '説明'
      end,
    })
  end

  for _, form in ipairs({
    { name = 'PHP markup', ft = 'php', lines = { '<?php ?>前<!-- 説明 -->後<?php' } },
    { name = 'Markdown block', ft = 'markdown', lines = { '<!-- 説明 -->' } },
    {
      name = 'Markdown inline',
      ft = 'markdown',
      lines = { '前 <!-- 説明 --> 後' },
    },
    {
      name = 'Markdown fenced HTML',
      ft = 'markdown',
      lines = { '```html', '<!-- 説明 -->', '```' },
      row = 2,
    },
  }) do
    for _, targets in ipairs({
      { comment = true, string = true },
      { comment = true, string = false },
      { comment = false, string = true },
    }) do
      check({
        name = form.name
          .. ' comment body (comment='
          .. tostring(targets.comment)
          .. ', string='
          .. tostring(targets.string)
          .. ')',
        ft = form.ft,
        lines = form.lines,
        row = form.row,
        at = '説明',
        flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
        targets = targets,
        expect = function(_, flow)
          return targets.comment and (flow ~= 'immersive' or form.ft ~= 'php') and '説明'
        end,
      })
    end
  end
end)
