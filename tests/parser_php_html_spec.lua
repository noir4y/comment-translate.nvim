describe('PHP HTML text ownership', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local profiles = { 'PHP only', 'HTML only', 'native', 'separate' }
  local comments = { comment = true, string = false }
  local both = { comment = true, string = true }
  local literal = '<!-- sample -->'

  for _, tag in ipairs({ 'script', 'style', 'py-script', 'py-repl' }) do
    local source = '<<?= "' .. tag .. '" ?>>const a = "' .. literal .. '";</' .. tag .. '>'
    check({
      name = 'generated ' .. tag .. ' name',
      profiles = profiles,
      lines = { source },
      at = 'sample',
      targets = comments,
      expect = false,
    })
  end

  for _, case in ipairs({
    { 'variable', '<<?= $tag ?>>' },
    { 'attributes', '<<?= $tag ?> class="x">' },
    { 'nested markup', '<main><<?= $tag ?>><b>' },
    { 'multiple gaps', '<<?php echo $tag; ?> id="<?= $id ?>">' },
  }) do
    local lines = { '<!-- 隣 -->', case[2], literal, '</script>' }
    for _, allowed in ipairs({ false, true }) do
      check({
        name = case[1] .. (allowed and ' preceding comment' or ' unknown body'),
        profiles = { 'native', 'separate' },
        lines = lines,
        row = allowed and 1 or 3,
        at = allowed and '隣' or 'sample',
        targets = both,
        expect = allowed and '隣' or false,
      })
    end
  end

  for _, case in ipairs({
    { 'script', '<script>const s = "</script-item>', '";</script>' },
    { 'style', '<style>a{content:"</stylesheet>', '"}</style>' },
    { 'detached element', '<script>const s = "</script-item><p>', '</p>";</script>' },
    { 'invalid delimiter', '<script>const s = "</script_>', '";</script>' },
    { 'missing closer', '<style>a{content:"</style-x>', '"}' },
    { 'nested script', '<script>const s = "</script-x><script>', '</script>";</script>' },
    { 'double escaped script', '<script>const s = "<!--<script></script>', '-->";</script>' },
    { 'mixed case escape', '<script>const s = "<!--<ScrIpt >x</SCRIPT>', '";</script>' },
    { 'split escape', '<script>const s = "<!<?php ?>--<script></script>', '-->";</script>' },
    { 'text mode', '<textarea></textarea!>', '</textarea>' },
  }) do
    check({
      name = 'recovered markup in ' .. case[1],
      profiles = { 'HTML only', 'native', 'separate' },
      lines = { case[2] .. literal .. case[3] },
      at = 'sample',
      targets = comments,
      expect = false,
    })
  end
  for i, body in ipairs({
    '<!--<script></script><!-- 前 -->-->',
    '<!-- --> <script>',
    '<!--<script>-->',
  }) do
    check({
      name = 'real comment after escaped script data ' .. i,
      profiles = { 'native', 'separate' },
      lines = { '<script>const s = "' .. body .. '";</script>' .. literal },
      at = 'sample',
      targets = comments,
      expect = 'sample',
    })
  end
  for _, tag in ipairs({ 'script', 'style' }) do
    check({
      name = 'comment after a verified ' .. tag .. ' end tag',
      profiles = { 'HTML only', 'native', 'separate' },
      lines = {
        '<' .. tag .. '>x="</' .. tag .. '-item><!-- 前 -->";</' .. tag .. ' >' .. literal,
      },
      at = 'sample',
      targets = comments,
      expect = 'sample',
    })
  end

  for _, tag in ipairs({ 'textarea', 'title', 'TeXtArEa', 'TITLE' }) do
    local attrs = tag:lower() == tag and '' or ' id="前"'
    local lines = { '<' .. tag .. attrs .. '>' .. literal .. '</' .. tag .. '><!-- 隣 -->' }
    for _, targets in ipairs({ comments, { comment = false, string = true }, both }) do
      check({
        name = tag .. ' c=' .. tostring(targets.comment) .. ' s=' .. tostring(targets.string),
        profiles = profiles,
        lines = lines,
        at = 'sample',
        targets = targets,
        flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
        expect = function(profile, flow)
          return targets.string and profile ~= 'PHP only' and flow ~= 'immersive' and literal
        end,
      })
    end
    check({
      name = 'real comment after ' .. tag,
      profiles = { 'native', 'separate' },
      lines = lines,
      at = '隣',
      targets = comments,
      expect = '隣',
    })
  end

  for _, context in ipairs({
    { 'SVG title', '<svg><title>' .. literal .. '</title></svg>', false },
    {
      'HTML in SVG',
      '<svg><foreignObject><textarea>' .. literal .. '</textarea></foreignObject></svg>',
      true,
    },
  }) do
    for _, strings in ipairs({ true, false }) do
      check({
        name = context[1] .. ' strings=' .. tostring(strings),
        profiles = { 'native', 'separate' },
        lines = { context[2] },
        at = 'sample',
        targets = { comment = not strings, string = strings },
        expect = context[3] == strings and (strings and literal or 'sample'),
      })
    end
  end

  check({
    name = 'an unrelated closing tag cannot prove the end of a generated element',
    lines = { '<<?= $name ?>><b></b><!-- sample --></script>' },
    profiles = { 'native', 'separate' },
    at = 'sample',
    targets = both,
    expect = false,
  })
  check({
    name = 'real comment after a script containing a quoted text element',
    lines = { '<script>const s = "<textarea>";</script>' .. literal },
    profiles = { 'native', 'separate' },
    at = 'sample',
    targets = comments,
    expect = 'sample',
  })

  for _, case in ipairs({
    { 'split body', '<textarea><?php ?>' .. literal .. '</textarea>' },
    { 'nested markup', '<title><b>' .. literal .. '</b></title>' },
    { 'apparent script', '<textarea><script>/* sample */</script></textarea>' },
    { 'unfinished element', '<textarea>' .. literal },
    { 'raw text', '<iframe>' .. literal .. '</iframe>' },
    { 'ambiguous scripting mode', '<noscript>' .. literal .. '</noscript>' },
  }) do
    check({
      name = case[1],
      profiles = { 'native', 'separate' },
      lines = { case[2] },
      at = 'sample',
      targets = comments,
      expect = false,
    })
  end
end)
