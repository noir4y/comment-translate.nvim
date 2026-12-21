describe('PHP template ownership at the request boundary', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local profiles = { 'PHP only', 'HTML only', 'native', 'separate' }

  local function template(name, markup, marker, targets, expected)
    check({
      name = name,
      profiles = profiles,
      lines = { '<?php ?>' .. markup .. '<?php echo 1;' },
      at = marker,
      targets = targets,
      flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' },
      expect = function(profile, flow)
        if flow == 'immersive' then
          return false
        end
        if type(expected) == 'function' then
          return expected(profile)
        end
        return expected
      end,
    })
  end

  local comments_only = { comment = true, string = false }

  local split_title = [[<div <?php ?> title="<!-- sample -->">ok</div>]]
  for _, strings in ipairs({ false, true }) do
    check({
      name = 'comment-shaped attribute after PHP, strings=' .. tostring(strings),
      profiles = profiles,
      lines = { split_title },
      at = 'sample',
      targets = { comment = true, string = strings },
      expect = function(profile)
        return strings and (profile == 'native' or profile == 'HTML only') and '<!-- sample -->'
      end,
    })
  end
  check({
    name = 'same category with different text ranges across a PHP gap',
    profiles = profiles,
    lines = { '<div>前<?php ?>sample</div>' },
    at = 'sample',
    expect = false,
  })
  check({
    name = 'independent comment after an attribute split from its tag',
    profiles = profiles,
    lines = { split_title .. '<!-- 隣 -->' },
    at = '隣',
    targets = comments_only,
    expect = function(profile)
      return profile ~= 'PHP only' and '隣'
    end,
  })

  local title = [[<p title="<!-- sample -->">ok</p>]]
  template('comment-shaped title with strings disabled', title, 'sample', comments_only, false)
  for _, comments in ipairs({ true, false }) do
    template(
      'comment-shaped title with comments=' .. tostring(comments),
      title,
      'sample',
      { comment = comments, string = true },
      function(profile)
        return profile ~= 'PHP only' and '<!-- sample -->'
      end
    )
  end
  template(
    'single-quoted title preserves comment markers and inner quotes',
    [[<p title='<!-- "sample" -->'>ok</p>]],
    'sample',
    { comment = false, string = true },
    function(profile)
      return profile ~= 'PHP only' and '<!-- "sample" -->'
    end
  )
  for _, attr in ipairs({ 'onclick', 'style' }) do
    template(
      'HTML comment inside ' .. attr,
      '<p ' .. attr .. '="<!-- sample -->">ok</p>',
      'sample',
      comments_only,
      false
    )
    template(
      'partial injection inside ' .. attr,
      '<p ' .. attr .. '="<!-- 前 --> /* sample */">ok</p>',
      'sample',
      comments_only,
      false
    )
  end
  template(
    'comment-shaped value after a PHP-generated event prefix',
    [[<button <?= "on" ?>click="<!-- sample -->">ok</button>]],
    'sample',
    { comment = true, string = true },
    false
  )
  template(
    'HTML comment beside a comment-shaped title',
    title .. '<!-- 隣 -->',
    '隣',
    comments_only,
    function(profile)
      return profile ~= 'PHP only' and '隣'
    end
  )

  for _, form in ipairs({
    {
      lang = 'JavaScript',
      literal = [[<button onclick="open('https://sample.invalid/path'); tailCall()">click</button>]],
      encoded = [[<button onclick="open(&quot;https://sample.invalid/path&quot;); tailCall()">click</button>]],
      comment = [[<button onclick="copy(1); /* sample */ tailCall()">click</button>]],
    },
    {
      lang = 'CSS',
      literal = [[<p style="font-family: '/* sample */'">text</p>]],
      encoded = [[<p style="font-family: &quot;/* sample */&quot;">text</p>]],
      comment = [[<p style="font-family: sans-serif; /* sample */">text</p>]],
    },
    {
      lang = 'Python',
      literal = [[<py-script>print("a # sample")</py-script>]],
      encoded = [[<py-script>print("a &amp; # sample")</py-script>]],
      comment = [[<py-script>print(1) # sample</py-script>]],
    },
  }) do
    template(form.lang .. ' disabled literal string', form.literal, 'sample', comments_only, false)
    template(
      form.lang .. ' disabled entity-encoded string',
      form.encoded,
      'sample',
      comments_only,
      false
    )
    template(
      form.lang .. ' actual comment',
      form.comment,
      'sample',
      comments_only,
      function(profile)
        return (profile == 'native' or profile == 'separate') and 'sample'
      end
    )
  end

  -- The full matrix above covers the entry points. Exercise equivalent
  -- reference spellings and adjacent eligible targets with inner parsers.
  for _, form in ipairs({
    {
      name = 'decimal quote without semicolon',
      markup = [[<button onclick="open(&#34//sample&#34)">前</button>]],
    },
    {
      name = 'hex quote without semicolon',
      markup = [[<p style="content: &#x22/* sample */&#x22">前</p>]],
    },
    {
      name = 'legacy quote without semicolon',
      markup = [[<button onclick="open(&QUOT//sample&QUOT)">前</button>]],
    },
    {
      name = 'quote split across PHP fragments',
      markup = [[<button onclick='open(&qu<?php ?>ot;//sample")'>前</button>]],
    },
    {
      name = 'Python numeric reference before a string fragment',
      markup = [[<py-repl>print("前 &#38; # sample")</py-repl>]],
    },
    {
      name = 'JavaScript logical and bitwise operators',
      markup = [[<button onclick="if (a && (b & c)) { /* sample */ }">前</button>]],
      expected = 'sample',
    },
    {
      name = 'Python comment with a reference in the opening tag',
      markup = [[<py-script title="前 &amp; 後">print(1) # sample</py-script>]],
      expected = 'sample',
    },
    {
      name = 'ordinary attribute near an encoded handler',
      markup = [[<button title="前 &amp; sample" onclick="open(&quot;hi&quot;)">後</button>]],
      expected = '前 &amp; sample',
      targets = { comment = false, string = true },
    },
  }) do
    check({
      name = form.name,
      profiles = { 'native', 'separate' },
      lines = { '<?php ?>' .. form.markup .. '<?php echo 1;' },
      at = 'sample',
      targets = form.targets or comments_only,
      expect = form.expected or false,
    })
  end

  local early_return = '<script><?php if ($a): ?>f();</script><?php return; endif; ?>'
    .. 'const sample = 1;</script>'
  -- Changing PHP control flow or the position of a gap must not turn
  -- executable source into translatable HTML. Check the next element too.
  local function boundary(name, source)
    for _, marker in ipairs({ 'sample', '隣' }) do
      check({
        name = name .. (marker == '隣' and ' / neighbor' or ' / code'),
        lines = { source .. '<p>隣</p>' },
        profiles = profiles,
        at = marker,
        expect = function(profile)
          return marker == '隣' and profile ~= 'PHP only' and '隣'
        end,
      })
    end
  end

  for _, form in ipairs({
    { 'assignment', 'endif; $x = 1;' },
    { 'non-closing else', 'else: $x = 1; endif;' },
    { 'non-closing elseif', 'elseif ($b): $x = 1; else: ?>g();</script><?php endif;' },
    { 'later fragment', 'endif; ?>g();<?php $x = 1;' },
  }) do
    boundary(form[1], early_return:gsub('endif;', form[2]))
  end
  boundary(
    'switch with non-closing default',
    '<style><?php switch ($a): case 1: ?>a {}</style><?php return; default: break; endswitch; ?>'
      .. 'sample {}</style>'
  )
  for _, form in ipairs({
    { 'Python', '<py-script>', '</py-script>' },
    { 'event', '<button onclick="', '">ok</button>' },
    { 'style', '<p style="', '">ok</p>' },
  }) do
    boundary(
      form[1] .. ' after early return',
      form[2] .. '<?php if ($a): ?>f()' .. form[3] .. '<?php return; endif; ?>sample()' .. form[3]
    )
  end
  boundary('generated event prefix', '<button <?= "on" ?>click="sample()">ok</button>')
  boundary('generated style prefix', '<p <?= "st" ?>yle="color: sample">ok</p>')
  boundary('split Python tag', '<py-<?php ?>script>sample()</py-script>')
  boundary('split Python repl tag', '<py-r<?php ?>epl>sample()</py-repl>')
  boundary('generated Python suffix', '<py<?= "-script" ?>>sample()</py-script>')
  boundary('generated Python prefix', '<<?= "py-" ?>repl>sample()</py-repl>')

  for _, form in ipairs({
    { 'independent script after early return', early_return .. '<script>/* valid */</script>' },
    {
      'independent script after both branches close',
      '<script><?php if ($a) { ?>f();</script><?php } else { ?>g();</script><?php } ?>'
        .. '<script>/* valid */</script>',
    },
    {
      'independent script after switch',
      '<script><?php switch ($a): case 1: ?>f();</script><?php break; default: ?>'
        .. 'g();</script><?php endswitch; ?><script>/* valid */</script>',
    },
    { 'static attribute following PHP', '<p <?php echo $attrs; ?> title="valid">ok</p>' },
  }) do
    check({
      name = form[1],
      profiles = { 'native' },
      lines = { form[2] },
      at = 'valid',
      expect = 'valid',
    })
  end

  local events = '<button <?php if ($a): ?>onclick<?php else: ?>onfocus<?php endif; ?>'
    .. '="sample()">ok</button>'
  for _, form in ipairs({
    { name = 'script after an early return', source = early_return },
    {
      name = 'PHP comment following an early return',
      source = early_return:gsub('endif;', 'endif; /* comment */'),
    },
    {
      name = 'Python after a conditional closing tag',
      source = '<py-script><?php if ($a): ?>f()</py-script><?php else: ?>'
        .. 'sample()</py-script><?php endif; ?>',
    },
    {
      name = 'handler after a conditional closing quote',
      source = '<button onclick="<?php if ($a): ?>f();">foo</button><?php else: ?>'
        .. 'const sample = 1;">bar</button><?php endif; ?>',
    },
    { name = 'conditional event name', source = events },
    {
      name = 'split style name',
      source = '<button st<?php ?>yle="color: sample;">ok</button>',
    },
  }) do
    check({
      name = form.name,
      profiles = profiles,
      lines = { form.source },
      at = 'sample',
      expect = false,
    })
  end
  for _, form in ipairs({
    { name = 'return', source = early_return },
    { name = 'conditional events', source = events },
  }) do
    check({
      name = 'ordinary title after ' .. form.name,
      profiles = profiles,
      lines = { form.source .. '<p title="説明">ok</p>' },
      at = '説明',
      expect = function(profile)
        return profile ~= 'PHP only' and '説明'
      end,
    })
  end

  for _, form in ipairs({
    { name = 'identifier', code = 'const sample = 1; tailCall();', strings = true },
    { name = 'disabled string', code = 'const text = "<!-- sample -->";', strings = false },
  }) do
    for _, layout in ipairs({
      { name = 'shared line', delimiter = '' },
      { name = 'multiple lines', delimiter = '\n' },
    }) do
      local source = '<script><?php if (false): ?>f();</script><?php else: ?>'
        .. layout.delimiter
        .. form.code
        .. layout.delimiter
        .. '<?php echo 1; ?>;</script><?php endif; ?>'
      local lines = vim.split(source, '\n', { plain = true })
      check({
        name = 'conditional script ' .. form.name .. ' / ' .. layout.name,
        profiles = profiles,
        lines = lines,
        row = layout.delimiter == '' and 1 or 2,
        at = 'sample',
        targets = { comment = true, string = form.strings },
        expect = false,
      })
    end
  end

  for _, form in ipairs({
    {
      name = 'ordinary text after both branches close the script',
      source = '<script><?php if ($a): ?>f();</script><?php else: ?>'
        .. 'g();</script><?php endif; ?><p>sample</p>',
      expected = 'sample',
    },
    {
      name = 'script between two PHP outputs',
      source = '<script><?php echo 1; ?>; const sample = 1; <?php echo 2; ?></script>',
    },
    {
      name = 'Python between two PHP outputs',
      source = '<py-script><?php echo 1; ?>; sample(); <?php echo 2; ?></py-script>',
    },
    {
      name = 'event handler between two PHP outputs',
      source = '<button onclick="f(<?php echo 1; ?>); sample(); g(<?php echo 2; ?>)">ok</button>',
    },
    {
      name = 'inline style between two PHP outputs',
      source = '<p style="height:<?php echo 1; ?>px; color: sample; width:<?php echo 2; ?>px">ok</p>',
    },
    {
      name = 'ordinary text between two PHP outputs',
      source = '<p><?php echo 1; ?>sample<?php echo 2; ?></p>',
      expected = 'sample',
    },
    {
      name = 'conditional style split by PHP output',
      source = '<main><style><?php if ($a) { ?>a {}</style><?php } else { ?>'
        .. 'b { content: "<!-- sample -->"; }<?php echo 1; ?></style><?php } ?></main>',
      targets = comments_only,
    },
    {
      name = 'complete script in a conditional branch',
      source = '<?php if ($a): ?><script>f();</script><?php else: ?>'
        .. '<script>g(); /* sample */</script><?php endif; ?>',
      expected = 'sample',
    },
    {
      name = 'ordinary markup after a split script',
      source = '<script><?php echo 1; ?>;</script><?php echo 2; ?><p>sample</p>',
      expected = 'sample',
    },
  }) do
    check({
      name = form.name,
      profiles = { 'native', 'separate' },
      lines = { form.source },
      at = 'sample',
      targets = form.targets,
      expect = form.expected or false,
    })
  end

  template(
    'Python code containing an HTML-shaped comment',
    '<py-script><!-- sample --></py-script>',
    'sample',
    comments_only,
    false
  )
  template(
    'Python code containing a nested HTML element',
    '<py-repl>print("<i>sample</i>")</py-repl>',
    'sample',
    { comment = true, string = true },
    false
  )

  -- HTML-shaped syntax can divide Python into independently parsed fragments.
  -- It can truncate a real comment or turn part of a string into a comment.
  local mixed = [[<py-script title="説明">print("表示"); print(']]
    .. [[<i title="nested" onclick="/* event */"><script>/* scriptBody */</script></i>]]
    .. [[')</py-script><p>隣</p>]]
  local both = { comment = true, string = true }
  template(
    'Python nested code element',
    '<py-script>print("<py-repl># sample</py-repl>")</py-script>',
    'sample',
    comments_only,
    false
  )
  template('Python nested title', mixed, 'nested', both, false)
  template('Python nested event handler', mixed, 'event', both, false)
  template('Python nested script', mixed, 'scriptBody', both, false)
  template('Python prefix in a split body', mixed, '表示', both, false)
  template(
    'Python complete string',
    '<py-repl>print("表示")</py-repl>',
    '表示',
    both,
    function(profile)
      return (profile == 'native' or profile == 'separate') and '表示'
    end
  )
  template(
    'Python string split by an element',
    '<py-script>print("<i>prefix</i> # sample")</py-script>',
    'sample',
    comments_only,
    false
  )
  template(
    'Python string split by an HTML comment',
    '<py-repl>print("<!-- prefix --> # sample")</py-repl>',
    'sample',
    comments_only,
    false
  )
  template(
    'Python comment truncated by an element',
    '<py-repl>print(1) # sample <i>rest</i></py-repl>',
    'sample',
    comments_only,
    false
  )
  template('Python element title', mixed, '説明', both, function(profile)
    return profile ~= 'PHP only' and '説明'
  end)
  template('HTML beside Python', mixed, '隣', both, function(profile)
    return profile ~= 'PHP only' and '隣'
  end)

  template(
    'HTML outside executable regions remains eligible',
    '<main>説明</main>',
    '説明',
    { comment = false, string = true },
    function(profile)
      return profile ~= 'PHP only' and '説明'
    end
  )
  check({
    name = 'HTML inside an ordinary conditional remains eligible',
    profiles = profiles,
    lines = { '<?php if ($a): ?><p>説明</p><?php else: ?><p>別</p><?php endif; ?>' },
    at = '説明',
    expect = function(profile)
      return profile ~= 'PHP only' and '説明'
    end,
  })
end)
