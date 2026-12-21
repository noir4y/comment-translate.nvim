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
end)
