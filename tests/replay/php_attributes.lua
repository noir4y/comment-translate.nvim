return function(check)
  local profiles = { 'native', 'separate' }
  local comments_only = { comment = true, string = false }

  for _, name in ipairs({ 'onclick', 'style', 'title' }) do
    for _, allowed in ipairs({ false, true }) do
      check({
        id = 'unquoted ' .. name .. (allowed and ' neighbor' or ' partial injection'),
        location = allowed and 'neighbor' or 'attribute',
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
    id = 'disabled template string in an event handler',
    location = 'attribute',
    profiles = profiles,
    lines = { handler },
    at = 'sample',
    targets = comments_only,
    expect = false,
  })
  check({
    id = 'enabled template string in an event handler',
    location = 'attribute',
    profiles = profiles,
    lines = { handler },
    at = 'sample',
    targets = { comment = false, string = true },
    expect = '${x} /* sample */',
  })
  check({
    id = 'actual comment following a template string',
    location = 'attribute',
    profiles = profiles,
    lines = { handler },
    at = '隣',
    targets = comments_only,
    expect = '隣',
  })
  check({
    id = 'template string at insertion EOL',
    location = 'attribute',
    profiles = profiles,
    lines = { [[<button onclick="`${x} /* sample */]], [[`;">ok</button>]] },
    eol = true,
    flows = { 'CursorHoldI' },
    targets = comments_only,
    expect = false,
  })
  check({
    id = 'actual line comment at insertion EOL',
    location = 'attribute',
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
      id = 'semicolonless ' .. form[1],
      location = 'attribute',
      profiles = profiles,
      lines = { form[2] },
      at = 'sample',
      targets = comments_only,
      expect = false,
    })
  end
  check({
    id = 'adjacent JavaScript operators and identifiers',
    location = 'attribute',
    profiles = profiles,
    lines = {
      [[<button onclick="if(a&&b&&(a&mask)&&(a&notReady)&&copy===1){ /* 隣 */ }">ok</button>]],
    },
    at = '隣',
    targets = comments_only,
    expect = '隣',
  })
end
