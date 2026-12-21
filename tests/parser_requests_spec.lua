describe('first-use translation requests', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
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

  for _, form in ipairs({
    { name = 'comment', line = '前 <!-- 説明 -->', expect = '説明' },
    { name = 'tag', line = '前 <a title="link">', expect = false },
    { name = 'code span', line = '前 `<!-- code -->`', expect = false },
  }) do
    check({
      name = 'Markdown inline ' .. form.name .. ' at insertion EOL',
      ft = 'markdown',
      lines = { form.line },
      eol = true,
      flows = { 'CursorHoldI', 'manual' },
      expect = form.expect,
    })
  end

  local accent = vim.fn.nr2char(0x0301)
  for i, space in ipairs({ ' ', vim.fn.nr2char(0x00a0) }) do
    for j, content in ipairs({ accent, accent .. 'b', 'b' .. accent }) do
      check({
        name = 'Whitespace beside combining mark ' .. i .. '/' .. j,
        ft = 'markdown',
        lines = { '<!--' .. space .. content .. space .. '-->' },
        at = '<!--',
        flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
        expect = content,
      })
    end
  end

  local padding = vim.fn.list2str({ 0x3000, 0x20, 0x00a0, 0x2003, 0x2009 })
  local blank = '<!--' .. padding .. '-->'
  check({
    name = 'PHP whitespace-only HTML comment',
    lines = { '<?php ?>' .. blank .. '<?php' },
    at = '<!--',
    expect = false,
  })
  check({
    name = 'Markdown whitespace-only HTML comment',
    ft = 'markdown',
    lines = { blank },
    at = '<!--',
    flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
    expect = false,
  })
  check({
    name = 'Markdown whitespace-only comment does not replace a preceding comment',
    ft = 'markdown',
    lines = { '<!--' .. padding .. '// 説明' .. padding .. '-->' .. blank },
    at = '説明',
    flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
    expect = '// 説明',
  })
  local body = '説明' .. padding .. '# 続き'
  check({
    name = 'Markdown comment preserves internal Unicode whitespace',
    ft = 'markdown',
    lines = { '<!--' .. padding .. body .. padding .. '-->' },
    at = '説明',
    flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
    expect = body,
  })
end)
