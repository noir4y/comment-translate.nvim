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
end)
