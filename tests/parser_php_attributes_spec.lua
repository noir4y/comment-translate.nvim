describe('PHP executable attributes at the request boundary', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local profiles = { 'native', 'separate' }
  local comments_only = { comment = true, string = false }

  for _, name in ipairs({ 'onclick', 'style', 'title' }) do
    for _, allowed in ipairs({ false, true }) do
      check({
        name = 'unquoted ' .. name .. (allowed and ' neighbor' or ' partial injection'),
        profiles = profiles,
        lines = { '<button ' .. name .. '=/[/*sample*/;/*${}*/]/>ok</button><!-- 隣 -->' },
        at = allowed and '隣' or 'sample',
        targets = comments_only,
        expect = allowed and '隣',
      })
    end
  end

  -- The HTML queries inject JavaScript twice when an event handler contains
  -- interpolation. The shorter injection omits the opening backtick.
  local handler = [[<button onclick="`${x} /* sample */`; /* 隣 */">ok</button>]]
  check({
    name = 'disabled template string in an event handler',
    profiles = profiles,
    lines = { handler },
    at = 'sample',
    targets = comments_only,
    expect = false,
  })
  check({
    name = 'enabled template string in an event handler',
    profiles = profiles,
    lines = { handler },
    at = 'sample',
    targets = { comment = false, string = true },
    expect = '${x} /* sample */',
  })
  check({
    name = 'actual comment following a template string',
    profiles = profiles,
    lines = { handler },
    at = '隣',
    targets = comments_only,
    expect = '隣',
  })
  check({
    name = 'template string at insertion EOL',
    profiles = profiles,
    lines = { [[<button onclick="`${x} /* sample */]], [[`;">ok</button>]] },
    eol = true,
    flows = { 'CursorHoldI' },
    targets = comments_only,
    expect = false,
  })
  check({
    name = 'actual line comment at insertion EOL',
    profiles = profiles,
    lines = { [[<button onclick="`${x}`; // 隣]], [[">ok</button>]] },
    eol = true,
    flows = { 'CursorHoldI' },
    targets = comments_only,
    expect = '隣',
  })

  for _, form in ipairs({
    { 'space before a regex', [[<button onclick="return&nbsp/[/* sample */]/;">ok</button>]] },
    { 'uppercase reference', [[<button onclick="f(&COPY); /* sample */">ok</button>]] },
    { 'reference containing digits', [[<p style="content: '&frac12'; /* sample */">ok</p>]] },
  }) do
    check({
      name = 'semicolonless ' .. form[1],
      profiles = profiles,
      lines = { form[2] },
      at = 'sample',
      targets = comments_only,
      expect = false,
    })
  end
  check({
    name = 'adjacent JavaScript operators and identifiers',
    profiles = profiles,
    lines = {
      [[<button onclick="if(a&&b&&(a&mask)&&(a&notReady)&&copy===1){ /* 隣 */ }">ok</button>]],
    },
    at = '隣',
    targets = comments_only,
    expect = '隣',
  })
end)
