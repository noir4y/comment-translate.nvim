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
