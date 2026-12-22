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
  local function script_gap(start, gap, finish)
    return '<?php '
      .. start
      .. " ?><script>const s = '<?php "
      .. gap
      .. " ?>';</script><?php "
      .. finish
      .. " ?><!-- sample --><!-- '; </script> -->"
  end
  local foreach = 'foreach ($xs as $x) {'
  exclude('break skips a loop close', script_gap(foreach, 'if ($x) break;', '}'))
  exclude('break skips a switch close', script_gap('switch ($x) { case 1:', 'if ($x) break;', '}'))
  exclude(
    'continue skips a loop close',
    script_gap('while ($a):', 'if ($x): continue; endif;', 'endwhile;')
  )
  for _, jump in ipairs({ 'break', 'continue' }) do
    exclude(
      jump .. ' skips two levels',
      script_gap(foreach, 'switch ($x) { case 1: if ($a) ' .. jump .. ' 2; }', '}')
    )
  end
  for _, jump in ipairs({ 'break', 'continue', 'break 1', 'continue 1' }) do
    exclude(
      jump .. ' in a try block skips a loop close',
      script_gap(foreach, 'try { if ($x) ' .. jump .. '; } finally {}', '}')
    )
  end
  for _, jump in ipairs({ 'break', 'continue' }) do
    exclude(
      jump .. ' nested in a declaration',
      script_gap(foreach, 'declare(ticks=1) { if ($x) ' .. jump .. '; }', '}')
    )
  end
  for _, jump in ipairs({ '', 'continue;' }) do
    local loop = "<?php foreach ($xs as $x) { if (!$x) { ?><!-- </textarea><script>const s = ' -->"
      .. '<?php break; } ?><textarea><?php '
      .. jump
      .. " } ?></textarea><!-- sample --><!-- '; </script> -->"
    for _, earlier in ipairs({ true, false }) do
      check({
        name = 'changing text modes on a later iteration ' .. #jump .. ' earlier=' .. tostring(
          earlier
        ),
        lines = { '<!-- 隣 -->' .. loop },
        at = earlier and '隣' or 'sample',
        profiles = { 'native', 'separate' },
        targets = { comment = true, string = false },
        expect = earlier and '隣',
      })
    end
  end
  for i, body in ipairs({
    '<!-- sample -->',
    "<!-- </textarea><script>const s = ' --><!-- sample --><!-- '; </script> -->",
  }) do
    for _, conditional in ipairs({ false, true }) do
      local close = conditional and '<?php if ($reset) { ?></textarea><?php } ?>' or '</textarea>'
      check({
        name = 'previous iteration without the target ' .. i .. ' conditional=' .. tostring(
          conditional
        ),
        lines = {
          '<?php foreach ($xs as $x) { if (!$x) { ?>'
            .. body
            .. '<?php break; } ?><textarea>'
            .. close
            .. '<?php } ?>',
        },
        at = 'sample',
        profiles = { 'native', 'separate' },
        targets = { comment = true, string = false },
        expect = not conditional and 'sample',
      })
    end
  end
  local close_script = "<!-- '; </script> -->"
  local next_iteration = '<!-- sample -->' .. close_script
  for _, jump in ipairs({
    { 'continue', 'if ($x) continue;' },
    { 'continue across a switch', 'switch ($x) { case 1: continue 2; }' },
  }) do
    exclude(
      jump[1] .. ' can leave a script open for the next iteration',
      '<?php '
        .. foreach
        .. ' ?>'
        .. next_iteration
        .. "<script>const s = '<?php "
        .. jump[2]
        .. " ?>';</script><?php } ?>"
        .. close_script
    )
  end
  exclude(
    'another branch can leave a script open for the next iteration',
    '<?php '
      .. foreach
      .. " if ($x) { ?><script>const s = '<?php continue; } ?>"
      .. next_iteration
      .. '<?php } ?>'
      .. close_script
  )
  for _, case in ipairs({
    {
      'repeated PHP-only jumps do not consume distinct markup paths',
      '<?php ' .. ('while ($a) { if ($x) break; } '):rep(5) .. ' ?><!-- sample -->',
    },
    {
      'a leading continue has no markup to carry over',
      '<?php ' .. foreach .. ' if ($x) continue; ?><!-- sample --><?php } ?>',
    },
    {
      'inner switch exits before a loop close',
      script_gap(foreach, 'switch ($x) { case 1: break; }', '}'),
    },
    {
      'a switch in a try block does not exit the outer loop',
      script_gap(foreach, 'try { switch ($x) { case 1: break; } } finally {}', '}'),
    },
    {
      'only the arm without an opener breaks',
      script_gap(foreach .. ' if ($a) {', '} else { break; }', '}'),
    },
    {
      'a target after a conditional break',
      '<?php ' .. foreach .. ' if ($x) break; ?><!-- sample --><?php } ?>',
    },
  }) do
    check({
      name = case[1],
      lines = { case[2] },
      profiles = { 'native', 'separate' },
      flows = { 'manual' },
      at = 'sample',
      targets = { comment = true, string = false },
      expect = 'sample',
    })
  end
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
