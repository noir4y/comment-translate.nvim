describe('PHP tag boundary ownership', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local function boundary(name, source)
    for _, marker in ipairs({ 'sample', '隣' }) do
      check({
        name = name .. (marker == '隣' and ' preceding' or ' blocked'),
        lines = marker == '隣' and { '<!-- 隣 -->' .. source } or { source },
        profiles = { 'native', 'separate' },
        at = marker,
        targets = { comment = true, string = false },
        expect = marker == '隣' and '隣',
      })
    end
  end

  boundary('implicit close', '<p<?= "y-script" ?>>print("<div><!-- sample --></div>")</py-script>')
  boundary('unrelated close', '<p<?= $suffix ?>><p></p><div></div><!-- sample --></py-script>')
  boundary(
    'gap before end delimiter',
    '<script>const x = "</script <?= "x" ?>><!-- sample -->";</script>'
  )
  boundary(
    'gap after angle bracket',
    '<script>const x = "<<?= "x" ?>/script><!-- sample -->";</script>'
  )
  boundary('wrong explicit close', '<p<?= "y-script" ?>></p><!-- sample --></py-script>')
  check({
    name = 'multiline end gap',
    lines = { '<script>const x = "</script', '<?= "x" ?>><!-- sample -->";</script>' },
    row = 2,
    profiles = { 'native', 'separate' },
    at = 'sample',
    targets = { comment = true, string = false },
    expect = false,
  })
  for _, name in ipairs({ 'script', 'style', 'textarea', 'py-script' }) do
    for _, split in ipairs({ 0, 3, #name }) do
      local ending = '</' .. name:sub(1, split) .. '<?= "x" ?>' .. name:sub(split + 1) .. '>'
      boundary(
        name .. ' end gap ' .. split,
        '<' .. name .. '>const x = "' .. ending .. '<!-- sample -->";</' .. name .. '>'
      )
    end
  end
end)
