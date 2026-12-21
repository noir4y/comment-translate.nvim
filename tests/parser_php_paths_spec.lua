describe('PHP hover across control flow', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local profiles = { 'PHP only', 'HTML only', 'native', 'separate' }
  local suffix = 'const s = "<!-- sample -->";</script>'
  local function exclude(name, source)
    check({
      name = name,
      lines = { source .. '<p>隣</p>' },
      at = 'sample',
      profiles = profiles,
      targets = { comment = true, string = false },
      expect = false,
    })
    check({
      name = name .. ' / adjacent HTML',
      lines = { source .. '<p>隣</p>' },
      at = '隣',
      profiles = { 'native', 'separate' },
      flows = { 'manual' },
      expect = '隣',
    })
  end

  exclude(
    'template literal across branches',
    '<script>const s = <?php if ($a): ?>`a<?php else: ?>`b<?php endif; ?> text /* sample */`;</script>'
  )
  exclude(
    'valid combined JavaScript and valid individual strings',
    '<script>const s = <?php if ($a): ?>`a<?php else: ?>`<?php endif; ?>; /* sample */ //`;</script>'
  )
  exclude(
    'opener in one arm',
    '<?php if ($a): ?><script><?php else: ?><script>f();</script><?php return; endif; ?>' .. suffix
  )
  exclude(
    'nested opener',
    '<?php if ($a) { if ($b) { ?><script><?php } else { return; } } else { ?>'
      .. '<script>f();</script><?php return; } ?>'
      .. suffix
  )
  exclude(
    'switch opener',
    '<?php switch ($a): case 1: ?><script><?php break; default: ?>'
      .. '<script>f();</script><?php return; endswitch; ?>'
      .. suffix
  )
  for _, loop in ipairs({
    { 'foreach', 'foreach ($items as $i):', 'endforeach;' },
    { 'while', 'while ($a) {', '}' },
    { 'for', 'for ($i=0; $i<$n; $i++):', 'endfor;' },
  }) do
    exclude(
      loop[1] .. ' zero iterations',
      '<script><?php ' .. loop[2] .. ' ?>f();</script><?php return; ' .. loop[3] .. ' ?>' .. suffix
    )
  end
  exclude(
    'CSS string across branches',
    '<style>a { content: <?php if ($a): ?>"a<?php else: ?>"b<?php endif; ?> /* sample */"; }</style>'
  )
  check({
    name = 'same comment on both paths',
    lines = {
      '<script><?php if ($a): ?>f();<?php else: ?>g();<?php endif; ?>/* sample */</script>',
    },
    profiles = { 'native' },
    at = 'sample',
    targets = { comment = true, string = false },
    expect = 'sample',
  })

  for _, scope in ipairs({
    { 'exception', 'try { if ($a) throw new Exception();', 'return; } catch (Exception $e) {}' },
    { 'function declaration', 'function close_script() {', '}' },
  }) do
    check({
      name = scope[1] .. ' can skip a closing tag',
      lines = {
        '<script><?php ' .. scope[2] .. ' ?>f();</script><?php ' .. scope[3] .. ' ?>' .. suffix,
      },
      profiles = { 'native', 'separate', 'HTML only' },
      at = 'sample',
      targets = { comment = true, string = false },
      expect = false,
    })
    check({
      name = scope[1] .. ' without embedded markup',
      lines = { '<?php ' .. scope[2] .. ' ' .. scope[3] .. ' ?><p>sample</p>' },
      profiles = { 'native', 'separate' },
      flows = { 'manual' },
      at = 'sample',
      expect = 'sample',
    })
  end

  for _, gap in ipairs({ '<?= "`" ?>', '<?php echo "`"; ?>' }) do
    exclude(
      'PHP output changes JavaScript quoting ' .. (gap:sub(3, 3) == '=' and 'short' or 'long'),
      '<script>const s = ' .. gap .. '; /* sample */ //`;</script>'
    )
  end
  check({
    name = 'complete script after a PHP output',
    lines = { '<?php echo 1; ?><script>/* sample */</script>' },
    at = 'sample',
    expect = 'sample',
  })

  local optional = '<?php if ($a): ?><b></b><?php endif; ?>'
  for _, case in ipairs({
    {
      name = 'repetition can change an enclosing string',
      source = '<script>const a = `x<?php do { ?>`<?php } while ($a); ?>; /* sample */ //</script>',
      expected = false,
    },
    {
      name = 'complete script inside a loop',
      source = '<?php foreach ($xs as $x): ?><script>/* sample */</script><?php endforeach; ?>',
      expected = 'sample',
    },
    {
      name = 'ordinary HTML after a loop in a script',
      source = '<script><?php while ($x): ?>f();<?php endwhile; ?></script><p>sample</p>',
      expected = 'sample',
    },
    {
      name = 'all sixteen paths agree',
      source = optional:rep(4) .. '<!-- sample -->',
      expected = 'sample',
    },
    {
      name = 'never accept a partial set of paths',
      source = optional:rep(5) .. '<!-- sample -->',
      expected = false,
    },
    {
      name = 'different classifications with both targets enabled',
      source = '<script>const s = <?php if ($a): ?>`a<?php else: ?>`<?php endif; ?>; /* sample */ //`;</script>',
      expected = false,
    },
  }) do
    check({
      name = case.name,
      lines = { case.source },
      at = 'sample',
      targets = { comment = true, string = true },
      flows = { 'manual' },
      expect = case.expected,
    })
  end
end)
