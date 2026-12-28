---@diagnostic disable: undefined-global

local replay_case, unexpected_attempt = ...
local curl_args = replay_case and { '--config', '-' } or { '--disable', '--config', '-' }

describe('PHP translation requests', function()
  local api = vim.api
  local uv = vim.uv or vim.loop
  local query = require('vim.treesitter.query')
  local language_tree = require('vim.treesitter.languagetree')
  local set_regions = language_tree.set_included_regions
  local hover = require('comment-translate.ui.hover')
  local translate = require('comment-translate.translate')
  local get_text, get_lines = vim.treesitter.get_node_text, api.nvim_buf_get_lines
  local get_buf_text = api.nvim_buf_get_text
  local original_query, original_parser = query.get, vim.treesitter.get_parser
  local string_parser = vim.treesitter.get_string_parser
  local original_timer, original_schedule = uv.new_timer, vim.schedule
  local original_notify, original_job = vim.notify, package.loaded['plenary.job']
  local original_show, original_translate = hover.show, translate.translate
  local original_virtualedit = vim.o.virtualedit
  local buf, attempts, requests, failed, timer

  before_each(function()
    attempts, requests, failed, timer = {}, {}, false, nil
    package.loaded['plenary.job'] = {
      new = function(_, opts)
        return {
          result = function()
            return { '[[["ok"]]]' }
          end,
          start = function(job)
            table.insert(requests, opts)
            opts.on_exit(job, 0)
          end,
        }
      end,
    }
    translate.translate = function(body, ...)
      table.insert(attempts, body)
      return original_translate(body, ...)
    end
    vim.notify = function(message, level)
      if level == vim.log.levels.ERROR or message:find('hover error', 1, true) then
        failed = true
      end
    end
    hover.show = function() end
    buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
  end)

  after_each(function()
    vim.o.virtualedit = original_virtualedit
    vim.treesitter.get_node_text, api.nvim_buf_get_lines = get_text, get_lines
    api.nvim_buf_get_text = get_buf_text
    language_tree.set_included_regions = set_regions
    query.get, vim.treesitter.get_parser = original_query, original_parser
    vim.treesitter.get_string_parser = string_parser
    uv.new_timer, vim.schedule = original_timer, original_schedule
    vim.notify, hover.show, translate.translate = original_notify, original_show, original_translate
    require('comment-translate.autocmds').cleanup_all_timers()
    api.nvim_buf_delete(buf, { force = true })
    package.loaded['plenary.job'] = original_job
  end)

  local function invoke(flow)
    vim.schedule = function(callback)
      callback()
    end
    if flow == 'manual' then
      require('comment-translate.commands').hover_translate_on_demand()
    elseif flow == 'command' then
      vim.cmd('CommentTranslateHover')
    elseif flow == 'immersive' then
      require('comment-translate.commands').enable_immersive(buf)
    else
      uv.new_timer = function()
        return {
          start = function(_, _, _, callback)
            timer = callback
          end,
          stop = function() end,
          close = function() end,
        }
      end
      api.nvim_exec_autocmds(flow, { buffer = buf })
      uv.new_timer = original_timer
      assert.is_function(timer)
      timer()
    end
  end

  local function verify(expected)
    assert.is_false(failed)
    local bodies = type(expected) == 'table' and expected or (expected and { expected } or {})
    if #bodies == 0 and #attempts > 0 then
      error(unexpected_attempt or ('Expected 0 translation attempts, got %d'):format(#attempts), 0)
    end
    assert.equals(#bodies, #attempts, 'Translation attempts')
    assert.equals(#bodies, #requests, 'HTTP requests')
    for i, body in ipairs(bodies) do
      -- Boolean comparisons keep both payloads out of failure diagnostics.
      assert.is_true(attempts[i] == body, 'Unexpected translation target')
      local job = requests[i]
      assert.is_true(
        job.command == 'curl' and vim.deep_equal(job.args, curl_args),
        'Unexpected curl arguments'
      )
      local fields = {}
      for line in job.writer:gmatch('[^\n]+') do
        if line:match('^data%-urlencode') then
          table.insert(fields, line)
        end
      end
      local option = require('comment-translate.translate.curl_config').option
      assert.is_true(
        vim.deep_equal(fields, { option('data-urlencode', 'q=' .. body) }),
        'Unexpected HTTP body'
      )
    end
  end

  local function configure(profile)
    if profile == 'missing' then
      vim.treesitter.get_parser = function()
        return nil
      end
    elseif profile == 'standalone' or profile == 'separate' then
      local source = profile == 'standalone' and ''
        or '((text) @injection.content (#set! injection.language "html"))'
      query.get = function(lang, kind)
        if lang == 'php' and kind == 'injections' then
          return query.parse(lang, source)
        end
        return original_query(lang, kind)
      end
    end
  end

  -- Each flow must discover its own injections on first use.
  local function check(name, case)
    local run = replay_case or it
    local flows = case.flows or { 'CursorHold', 'CursorHoldI', 'manual', 'command', 'immersive' }
    for _, profile in ipairs(case.profiles or { 'native' }) do
      for _, flow in ipairs(flows) do
        run(name .. ' / ' .. profile .. ' / ' .. flow, function()
          if profile ~= 'missing' and not vim.env.COMMENT_TRANSLATE_TEST_RTP then
            return pending('Run make test-real-parsers for pinned parsers and queries')
          end
          configure(profile)
          local ft = case.ft or 'php'
          vim.bo[buf].filetype = ft
          vim.bo[buf].commentstring = ft == 'php' and '// %s' or '<!-- %s -->'
          api.nvim_buf_set_lines(buf, 0, -1, false, case.lines)
          local row = case.row or 1
          if case.eol then
            vim.o.virtualedit = 'onemore'
          end
          local col = case.eol and #case.lines[row]
            or assert(case.lines[row]:find(case.at, 1, true)) - 1
          api.nvim_win_set_cursor(0, { row, col })
          assert.same({ row, col }, api.nvim_win_get_cursor(0))
          require('comment-translate').setup({ cache = { enabled = false }, targets = case.targets })
          if profile == 'parse failure' then
            original_parser(buf).parse = function()
              error('forced parse failure')
            end
          end
          invoke(flow)
          local expected = case.hover
          if flow == 'immersive' then
            expected = case.immersive
          end
          if case.template then
            local root = original_parser(buf)
            assert.is_true(next(root:trees()) ~= nil)
            assert.equals(profile ~= 'standalone', root:children().html ~= nil)
          end
          if case.html_trees then
            local html = assert(original_parser(buf):children().html, 'Missing HTML injection')
            assert.equals(case.html_trees[profile], vim.tbl_count(html:trees()))
          end
          verify(expected)
          return #attempts, #requests
        end)
      end
    end
  end

  local function implicit_close(name, line, at, expected)
    check('implicit close ' .. name, {
      profiles = { 'native', 'separate' },
      html_trees = { native = 1, separate = 2 },
      flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command' },
      lines = { line },
      at = at,
      targets = { comment = true, string = false },
      hover = expected,
    })
  end
  local source = '<p<?= "y-script" ?>>print("<div><!-- sample --></div>")</py-script>'
  implicit_close('blocked', source, 'sample', false)
  implicit_close('preceding', '<!-- 隣 -->' .. source, '隣', '隣')
  if replay_case then
    return
  end

  for _, form in ipairs({
    { 'handler', [[<button onclick="`${x}`; // 隣]], '' },
    { 'initial interpolation', [[<button title="${x} // 隣]], '' },
    { 'space control', [[<button onclick="`${x}`; // 隣]], ' ' },
  }) do
    local lines = { '<?php // first', '?>', form[2], form[3] .. '">ok</button>', '<?php // last' }
    for _, enabled in ipairs({ true, false }) do
      for _, row in ipairs({ 1, 5 }) do
        local body = row == 1 and 'first' or 'last'
        check(('multiline %s / row %d / comments %s'):format(form[1], row, tostring(enabled)), {
          profiles = { 'native', 'separate' },
          lines = lines,
          row = row,
          at = body,
          targets = { comment = enabled, string = true },
          hover = enabled and body,
          immersive = enabled and { 'first', 'last' },
        })
      end
    end
  end

  for _, prefix in ipairs({
    { 'clean', '' },
    { 'XML', '<?xml version="1.0"?>' },
    { 'error', '<?php ) ?>' },
  }) do
    local lines = {
      prefix[2],
      [[<button title="${x} // 隣]],
      [[">ok</button>]],
      '<p>// markup</p>',
      [[<?php $s = 'unfinished]],
      '<?php // unverified',
    }
    for _, point in ipairs({ { 2, '隣' }, { 4, 'markup' }, { 6, 'unverified' } }) do
      check(('multiline exclusions / %s / row %d'):format(prefix[1], point[1]), {
        profiles = { 'native', 'separate' },
        lines = lines,
        row = point[1],
        at = point[2],
        targets = { comment = true, string = false },
      })
    end
  end

  local function track_reads()
    local bytes = 0
    local function count(read)
      return function(id, ...)
        local result = read(id, ...)
        if id == buf or (id == 0 and api.nvim_get_current_buf() == buf) then
          for _, line in ipairs(result) do
            bytes = bytes + #line
          end
        end
        return result
      end
    end
    api.nvim_buf_get_lines, api.nvim_buf_get_text = count(get_lines), count(get_buf_text)

    return function()
      return bytes
    end
  end

  local function hover_work(profile, fragments, rescan)
    local front = '<!-- 隣 --><p>x</p><!-- next -->'
    local branches = '<?php if ($flag): ?><p>a</p><?php else: ?><p>b</p><?php endif; ?>'
    local body = front .. branches .. ('<p>x</p><?php ?>\n'):rep(fragments) .. '<!-- end -->'
    local lines = vim.split(body, '\n')
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    require('comment-translate').setup({
      cache = { enabled = false },
      targets = { comment = true, string = false },
    })

    local work, read_bytes = {}, track_reads()

    local function lookup(phase, row, target, expected)
      local col = assert(lines[row]:find(target, 1, true)) - 1
      api.nvim_win_set_cursor(0, { row, col })
      attempts, requests = {}, {}
      local before = read_bytes()
      if rescan then
        for _ = 1, fragments do
          api.nvim_buf_get_lines(buf, 0, -1, false)
        end
      end
      invoke('command')
      work[phase] = read_bytes() - before
      verify(expected)
      assert.is_true(work[phase] > 0, 'No buffer reads during ' .. phase)
    end

    lookup('first', 1, '隣', '隣')
    lookup('same', 1, '隣', '隣')
    lookup('move', 1, 'next', 'next')
    local root = original_parser(buf)
    assert.is_false(root:trees()[1]:root():has_error())
    local html = assert(root:children().html, 'Missing HTML injection')
    local ranges = 0
    for _, region in pairs(html:included_regions()) do
      ranges = ranges + #region
    end
    assert.equals(fragments + 4, ranges)
    assert.equals(profile == 'native' and 1 or ranges, vim.tbl_count(html:trees()))

    lines[1] = lines[1]:gsub('<p>x</p>', '<b>x</b>', 1)
    api.nvim_buf_set_lines(buf, 0, 1, false, { lines[1] })
    lookup('edited', 1, 'next', nil)
    lookup('neighbor', 1, '隣', '隣')
    lookup('tail', #lines, 'end', nil)
    return work
  end

  local function check_growth(profile, rescan)
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    configure(profile)
    local small = hover_work(profile, 16, rescan)
    api.nvim_buf_delete(buf, { force = true })
    buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
    local large = hover_work(profile, 128, rescan)
    for phase, baseline in pairs(small) do
      local bounded = large[phase] <= 16 * baseline
      local message = ('%s bytes (16/128) = %d/%d'):format(phase, baseline, large[phase])
      assert.equals(not rescan, bounded, message)
    end
  end

  for _, profile in ipairs({ 'native', 'separate' }) do
    it('bounds hover reads as markup fragments grow / ' .. profile, function()
      check_growth(profile, false)
    end)
    it('detects a full buffer read per markup fragment / ' .. profile, function()
      check_growth(profile, true)
    end)
  end

  -- Count source reads separately from the request checks. Repeating or
  -- advancing a lookup must not read the entire prefix again.
  local function check_reuse(profile, prefix, suffix, run)
    if profile ~= 'missing' and not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    configure(profile)
    vim.bo[buf].filetype = 'php'
    local lines = {}
    for i = 1, 64 do
      lines[i] = prefix
    end
    vim.list_extend(lines, suffix)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    require('comment-translate').setup({ cache = { enabled = false } })

    local reads = 0
    vim.treesitter.get_node_text = function(...)
      reads = reads + 1
      return get_text(...)
    end
    api.nvim_buf_get_lines = function(...)
      local result = get_lines(...)
      reads = reads + #result
      return result
    end
    api.nvim_buf_get_text = function(...)
      local result = get_buf_text(...)
      reads = reads + #result
      return result
    end
    run(function(row, col, expected, warm)
      api.nvim_win_set_cursor(0, { row, col })
      attempts, requests, reads = {}, {}, 0
      invoke('command')
      verify(expected)
      if warm then
        assert.is_true(reads < 16, 'Repeated lookup reread the prefix')
      end
    end)
  end

  for _, profile in ipairs({ 'native', 'separate' }) do
    it('reuses verified and rejected HTML prefixes / ' .. profile, function()
      check_reuse(profile, '<p>前</p>', {
        '<!-- first -->',
        '<!-- next -->',
        '<b>x</b>',
        '<!-- withheld -->',
      }, function(lookup)
        lookup(65, 5, 'first')
        lookup(65, 6, 'first', true)
        lookup(66, 5, 'next', true)
        lookup(68, 5, nil)
        lookup(68, 6, nil, true)
        lookup(65, 5, 'first', true)
        local config = require('comment-translate.config')
        config.setup({ targets = { comment = false, string = true }, cache = { enabled = false } })
        lookup(65, 5, nil, true)
        config.setup({ cache = { enabled = false } })
        local root = original_parser(buf)
        root:set_included_regions({ { { 64, 0, 65, 0 } } })
        lookup(65, 5, nil)
        root:set_included_regions({ { { 0, 0, 68, 0 } } })
        lookup(65, 5, 'first')
        api.nvim_buf_set_lines(buf, 66, 67, false, { '<p>x</p>' })
        lookup(68, 5, 'withheld')
        api.nvim_buf_set_lines(buf, 0, 1, false, { '<b>前</b>' })
        lookup(65, 5, nil)
      end)
    end)
  end

  for _, profile in ipairs({ 'native', 'missing' }) do
    it('reuses PHP ranges only until the next edit / ' .. profile, function()
      local prefix = profile == 'native' and '?><?php' or "$x = 'a';"
      check_reuse(profile, prefix, { '// note' }, function(lookup)
        api.nvim_buf_set_lines(buf, 0, 1, false, { '<?php' })
        lookup(65, 3, 'note')
        lookup(65, 4, 'note', true)
        api.nvim_buf_set_lines(buf, 63, 64, false, { '?>' })
        lookup(65, 3, nil)
        lookup(65, 4, nil, true)
      end)
    end)
  end

  it('avoids copying the comment prefix into Lua on ordinary PHP code', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    vim.bo[buf].filetype = 'php'
    local prefix = ('// comment\n'):rep(128)
    local lines = vim.split('<?php\n' .. prefix .. '$value = 1;', '\n')
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { #lines, 1 })
    require('comment-translate').setup({ cache = { enabled = false } })
    local read_bytes = track_reads()
    invoke('command')
    verify(nil)
    assert.is_true(read_bytes() < #prefix, 'Hover read the whole prefix')
    api.nvim_win_set_cursor(0, { 2, 3 })
    invoke('command')
    verify('comment')
  end)

  it('bounds source reads for block comments on a single PHP line', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    vim.bo[buf].filetype = 'php'
    local line = '<?php ' .. ('/* comment */ '):rep(512) .. '/* 本文 */'
    api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    api.nvim_win_set_cursor(0, { 1, assert(line:find('本文', 1, true)) - 1 })
    require('comment-translate').setup({ cache = { enabled = false } })
    local read_bytes = track_reads()
    invoke('command')
    verify('本文')
    assert.is_true(read_bytes() < 16 * #line, 'PHP hover reread the full line per block comment')
  end)

  local repeated = ('<?php //a??>'):rep(64)
  for _, case in ipairs({
    { 'shortened hash comments', {}, ('<?php echo $x #??>'):rep(64), '本文' },
    { 'longer hash comments', {}, ('<?php echo $x #????>'):rep(64), '本文' },
    { 'markers inside a hash comment', {}, '<?php echo $x ' .. ('#?? '):rep(64) .. '?>', '本文' },
    {
      'with literal tags',
      {},
      repeated .. '<?php ' .. ('/* x */ $s = "??>"; '):rep(96) .. '//b??>' .. repeated,
      '本文',
    },
    {
      'hidden in the original tree',
      { '<?php //a??><?php $s = "', '"; ?>' },
      repeated,
      '本文";',
    },
  }) do
    it('bounds hover reads across overlapping closing tags / ' .. case[1], function()
      if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
        return pending('Run make test-real-parsers for pinned parsers and queries')
      end
      vim.bo[buf].filetype = 'php'
      local lines, line = case[2], case[3] .. '<?php // ' .. case[4]
      table.insert(lines, line)
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      api.nvim_win_set_cursor(0, { #lines, assert(line:find('本文', 1, true)) - 1 })
      require('comment-translate').setup({ cache = { enabled = false } })
      local read_bytes = track_reads()
      invoke('command')
      verify(case[4])
      assert.is_true(read_bytes() < 16 * #line, 'Hover reread the suffix after each close')
    end)
  end

  local original = {
    '<?php echo "前"; ?>',
    '<main>',
    '<script>',
    'const first = 1;',
    'const second = 2;',
    '</script>',
    '</main>',
    '<?php // 後',
  }
  for _, point in ipairs({
    { 'script identifier', 4, 'first' },
    { 'HTML tag', 2, 'main' },
    { 'PHP string', 1, '前', '前' },
    { 'PHP comment', 8, '後', '後' },
  }) do
    check(point[1], {
      template = true,
      lines = original,
      profiles = { 'standalone', 'native', 'separate' },
      row = point[2],
      at = point[3],
      hover = point[4],
      immersive = '後',
    })
  end

  local php_profiles = { 'standalone', 'native', 'separate' }
  local function later_php(name, prefix, line, expected, immersive, targets)
    check(name, {
      template = not targets or targets.comment ~= false,
      profiles = php_profiles,
      lines = { prefix, '<rss><?php', line, '?></rss>' },
      row = 3,
      at = 'テスト',
      targets = targets,
      hover = expected,
      immersive = immersive,
    })
  end

  local xml = '<?xml version="1.0" encoding="UTF-8"?>'
  local function check_parser_work(lines, expected)
    local bytes = 0
    vim.treesitter.get_string_parser = function(input, lang, ...)
      if lang == 'php' then
        bytes = bytes + #input
      end
      return string_parser(input, lang, ...)
    end
    local function offset(row, col)
      return api.nvim_buf_get_offset(buf, row) + col
    end
    language_tree.set_included_regions = function(parser, regions)
      if parser:lang() == 'php' then
        for _, region in ipairs(regions) do
          for _, range in ipairs(region) do
            local last = #range == 6 and 4 or 3
            bytes = bytes + offset(range[last], range[last + 1]) - offset(range[1], range[2])
          end
        end
      end
      return set_regions(parser, regions)
    end
    local read_bytes = track_reads()
    invoke('command')
    verify(expected)
    local limit = 16 * offset(#lines, 0)
    assert.is_true(bytes > 0 and bytes < limit, 'Repeatedly parsed the remaining PHP blocks')
    assert.is_true(read_bytes() < limit, 'Repeatedly read the remaining PHP blocks')
  end

  local interrupted = '<?php $s = "{$a->f(// test??>'
  local operand = '<?php $s = "{$a->f($x + // test??>'
  local terminator = 'value)}"; ?>'
  for _, enabled in ipairs({ true, false }) do
    check('target inside consecutive interrupted interpolations / ' .. tostring(enabled), {
      lines = {
        xml,
        interrupted,
        '// ' .. interrupted,
        '// <?php $s = "{$sample->f(// 本文??>',
        '// ' .. interrupted,
        terminator,
      },
      row = 4,
      at = enabled and '本文' or 'sample',
      targets = { comment = enabled, string = not enabled },
      hover = enabled and '本文?' or nil,
      immersive = enabled and { 'test?', 'test?', '本文?', 'test?' } or nil,
    })
  end
  for _, case in ipairs({
    { 'individual closures', '\n' .. terminator .. '\n' },
    { 'consecutive comments', '\n// ' },
    { 'one line', '' },
    { 'long argument', '', ('x'):rep(1024) .. terminator },
    {
      'long first statement followed by short statements',
      '',
      ('x'):rep(1024) .. terminator,
      interrupted,
      '<?php $s = "{$a->f(' .. (' '):rep(2048) .. '// test??>',
    },
    { 'required operand', '\n// ', terminator, operand },
    { 'function argument', '\n// ', 'value)}"); ?>', '<?php foo("{$a->f(// test??>' },
    { 'method body', '\n// ', '<hr>', '<?php class C { function f() { return "{$a->f(// test??>' },
    { 'binary interpolation', '\n// ', '<hr>', '<?php function f() { return b"{$a->f(// test??>' },
    {
      'nested binary interpolation',
      '\n// ',
      '<hr>',
      '<?php $s = "{$x->g(B"前 {$y} {$a->f(// test??>',
    },
    {
      'enclosing block and array',
      '\n// ',
      '<hr>',
      '<?php function f() { return ["{$a->f(// test??>',
    },
    {
      'rejected prefix',
      '\n// ',
      '<hr>',
      interrupted,
      '<?php $x = ; $s = "{$a->f(// test??>',
      rejected = true,
    },
    { 'markup after the close', '', '<hr>', operand },
    { 'non-BMP markup after the close', '', '(🤗))}"; ?>', operand },
    { 'nested quote before the close', '', terminator, '<?php $s = "{$a->f("[", // test??>' },
    { 'earlier interpolation', '', '<hr>', '<?php $s = "pre {$x} {$a->f(// test??>' },
    { 'quoted closing tag', '', '<hr>', '<?php $s = "{$a->f("??>", // test??>' },
    {
      'quoted closing tag after a long prefix',
      '\n// ',
      '<hr>',
      interrupted,
      '<?php $s = "{$a->f("' .. ('x'):rep(2048) .. '?>", // test??>',
    },
    {
      'variable named like a compiler stop',
      '',
      '<hr>',
      '<?php $s = "{$a->f($__halt_compiler, // test??>',
    },
    { 'required variable', '', '$' .. terminator, operand },
    { 'operand on a later line', '', '(\n    $long_variable_name_for_rhs\n))}"; ?>', operand },
    { 'space before operand', '', '(' .. (' '):rep(32) .. '$v))}"; ?>', operand },
    { 'empty string operand', '', '(\n/* note */ ""\n))}"; ?>', operand },
    { 'array operand', '', '(array()))}"; ?>', operand },
    { 'long operand', '', ('長'):rep(512) .. terminator, operand },
    { 'block comment before operand', '', '/* note */ ' .. terminator },
  }) do
    it('bounds PHP parsing across interrupted interpolations / ' .. case[1], function()
      if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
        return pending('Run make test-real-parsers for pinned parsers and queries')
      end
      local block = case[4] or interrupted
      local blocks = (case[5] or block) .. (case[2] .. block):rep(63)
      local tail = case[3] or terminator
      local lines = vim.split(xml .. '\n' .. blocks .. '\n' .. tail .. '\n<?php // 本文', '\n')
      vim.bo[buf].filetype = 'php'
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local cursor = case.rejected and { 2, assert(lines[2]:find('test')) - 1 } or { #lines, 9 }
      api.nvim_win_set_cursor(0, cursor)
      require('comment-translate').setup({ cache = { enabled = false } })
      check_parser_work(lines, not case.rejected and '本文' or nil)
    end)
  end
  local incomplete = '<?php $x = ; ?>'
  local comments_only = { comment = true, string = false }
  -- A clean prefix and both recovery paths must agree with PHP on the
  -- same target. Use fixed expectations so a shared parser error fails too.
  local function region(name, lines, row, expected, immersive, targets)
    for _, prefix in ipairs({ { 'clean', '' }, { 'XML', xml }, { 'error', incomplete } }) do
      check('region / ' .. name .. ' / ' .. prefix[1], {
        profiles = php_profiles,
        lines = vim.list_extend({ prefix[2] }, lines),
        row = row + 1,
        at = '本文',
        targets = targets or comments_only,
        hover = expected,
        immersive = immersive,
      })
    end
  end

  for _, header in ipairs({ "b<<<'DOC'", 'B<<<"DOC"' }) do
    region('binary quoted label ' .. header, {
      '<?php $s = ' .. header,
      '// 本文',
      'DOC;',
      '?>',
    }, 2)
  end
  region('first terminator before a concatenated string', {
    '<?php $s = <<<DOC',
    'text',
    "DOC . '",
    'DOC;',
    '// 本文??>',
    "';",
    '?>',
  }, 5)
  region('apparent interpolation in a string concatenated after a heredoc', {
    '<?php $s = <<<DOC',
    'text',
    "DOC . '",
    '{$a // 本文?>',
    "';",
    '?>',
  }, 4)
  for _, quote in ipairs({ '"', '`' }) do
    region('interrupted interpolation after a heredoc / ' .. quote, {
      '<?php $s = <<<DOC',
      'text',
      'DOC . ' .. quote,
      '{$a // 本文?>',
      quote .. ';',
      '?>',
      '<?php // 後',
    }, 4, '本文', { '本文', '後' })
  end
  for _, case in ipairs({ { 'trim("', true }, { '<<<NEXT', true }, { "<<<'NEXT'" } }) do
    check('expression after the first heredoc terminator / ' .. case[1], {
      lines = {
        xml,
        '<?php $s = <<<DOC',
        'text',
        'DOC . ' .. case[1],
        '{$a // 本文?>',
        '<hr>',
        '<?php // 後',
      },
      row = 5,
      at = '本文',
      targets = comments_only,
      hover = case[2] and '本文' or nil,
      immersive = case[2] and { '本文', '後' } or nil,
    })
  end

  for _, tail in ipairs({ { '// 本文', { '先?', '本文' } }, { '$s = "本文";', '先?' } }) do
    region('branch after overlapping close ' .. tail[1], {
      '<?php if ($ok) { // 先??><p>yes</p><?php',
      '} else {',
      tail[1],
      '} ?>',
    }, 3, '本文', tail[2], { comment = true, string = true })
  end

  local branch_with_echo = {
    '<?php if ($ok) { // 先??><p>yes</p><?php echo 1;',
    '} else {',
    '// 本文',
    '} ?>',
  }
  region(
    'statement after a hidden opening tag',
    branch_with_echo,
    3,
    '本文',
    { '先?', '本文' }
  )
  check('comment before the hidden opening tag', {
    profiles = php_profiles,
    lines = branch_with_echo,
    at = '先',
    hover = '先?',
    immersive = { '先?', '本文' },
  })

  check('closing brace hidden by the line comment', {
    lines = {
      xml,
      '<?php if ($ok) { // 先??><p>yes</p><?php echo 1; }',
      'else {',
      '// 本文',
      '} ?>',
    },
    row = 4,
    at = '本文',
    hover = '本文',
    immersive = { '先?', '本文' },
  })
  check('opening tag hidden before hash discovery', {
    lines = {
      '<?php if ($ok) { // 先??><p>yes</p><?php',
      '} else {',
      '// 本文',
      '#',
      '$s = "#?";',
      '} ?>',
    },
    row = 3,
    at = '本文',
    targets = comments_only,
    hover = '本文',
    immersive = { '先?', '本文' },
  })

  it('releases the original tree after an overlapping close in a block', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, branch_with_echo)
    local function parse()
      local parser = language_tree.new(buf, 'php', { injections = { php = '' } })
      local tree = parser:parse(true)[1]
      require('comment-translate.parser.php').ownership(tree, buf)
      return setmetatable({ tree }, { __mode = 'v' })
    end
    local weak = parse()
    local jit_runtime = rawget(_G, 'jit')
    if jit_runtime then
      jit_runtime.flush()
    end
    collectgarbage('collect')
    collectgarbage('collect')
    assert.is_nil(weak[1])
  end)

  region('an unterminated string after an overlapping close', {
    '<?php if ($ok) { // 先??><p>yes</p><?php $s = "',
    '} else {',
    '// 本文',
    '} ?>',
  }, 3, nil, '先?')

  check('leading XML in a continuous PHP fence', {
    ft = 'markdown',
    lines = { '```php', xml, '<?php', '// 本文', '?>', '```' },
    row = 4,
    at = '本文',
    hover = '本文',
    immersive = '本文',
  })
  later_php(
    'XML following a UTF-8 BOM',
    '\239\187\191' .. xml,
    '// テスト',
    'テスト',
    'テスト'
  )
  later_php('XML following leading spaces', '   ' .. xml, '// テスト')

  it('bounds reads for real terminators sharing one editor line', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    local lines = { xml, ('<?php $s=<<<DOC\rhi\rDOC; // ok??>'):rep(128), '<?php // 本文', '?>' }
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { 3, 9 })
    require('comment-translate').setup({ cache = { enabled = false }, targets = comments_only })
    check_parser_work(lines, '本文')
  end)

  for _, label in ipairs({ 'DOC', "'DOC'" }) do
    region('false terminator ' .. label, {
      '<?php $s = <<<' .. label,
      'text',
      '　DOC;',
      '// 本文',
      'DOC;',
      '?>',
    }, 4)
    region('indented terminator ' .. label, {
      '<?php $s = <<<' .. label,
      '  text',
      '  DOC;',
      '// 本文',
      '?>',
    }, 4, '本文', '本文')
  end
  for _, prefix in ipairs({ { 'clean', '' }, { 'XML', xml }, { 'error', incomplete } }) do
    for _, case in ipairs({
      { 'hidden label after a short comment', '<?php echo 1 #?? "', '; $s = <<<DOC', '　DOC;' },
      {
        'visible label after a short comment',
        '<?php echo 1 #?? "abc"',
        '; $s = <<<DOC',
        '　DOC;',
      },
      { 'false labels separated by CR', '<?php', '$s = <<<DOC', '　DOC;\r　DOC;' },
      { 'false labels separated by LF', '<?php', '$s = <<<DOC', '　DOC;\n　DOC;' },
    }) do
      local lines = { prefix[2], case[2], case[3], 'text' }
      vim.list_extend(lines, vim.split(case[4], '\n'))
      vim.list_extend(lines, { 'DOC;', '// MARK', '?>' })
      check(case[1] .. ' / ' .. prefix[1], {
        profiles = php_profiles,
        lines = lines,
        row = #lines - 1,
        at = 'MARK',
        targets = comments_only,
        hover = 'MARK',
        immersive = 'MARK',
      })
    end
    for _, line in ipairs({ { 'prose', 'text\rDOC;' }, { 'label', '　DOC;\rDOC;' } }) do
      for _, code in ipairs({
        { 'string', "$t = '", "// MARK';" },
        { 'stop', '__halt_compiler();', '// MARK' },
      }) do
        check(table.concat({ 'real CR end', prefix[1], line[1], code[1] }, ' / '), {
          profiles = php_profiles,
          lines = {
            prefix[2],
            '<?php $s = <<<DOC',
            'text',
            '　DOC;',
            line[2],
            code[2],
            'DOC;',
            code[3],
            '?>',
          },
          row = 8,
          at = 'MARK',
          targets = comments_only,
        })
      end
    end
    for _, inner in ipairs({ { 'heredoc', 'DOC', '本文' }, { 'nowdoc', "'DOC'", '前 "本文"' } }) do
      for _, body in ipairs({ { 'false label', '　DOC;' }, { 'ordinary line', 'other' } }) do
        for _, outer in ipairs({
          { 'interrupted', '// test??>', '<hr>', '<?php // 後', { 'test?', '後' } },
          { 'complete', '0)}";', '?>' },
        }) do
          check(table.concat({ 'nested', prefix[1], inner[1], body[1], outer[1] }, ' / '), {
            profiles = php_profiles,
            lines = {
              prefix[2],
              '<?php $s = "{$a->f(<<<' .. inner[2],
              'hello',
              body[2],
              inner[3],
              'DOC,',
              outer[2],
              outer[3],
              outer[4],
            },
            row = 5,
            at = '本文',
            hover = '本文',
            immersive = outer[5],
          })
        end
      end
    end
  end

  for _, spaces in ipairs({ 0, 256 }) do
    for _, branch in ipairs({
      { 'direct', '', '?>a<?php } ?>' },
      { 'multiple tags', '', '?>a<?php echo 1; ?>b<?php echo 2; ?>c<?php } ?>' },
      { 'tag in a string', '$s = "?>";', '?>a<?php } ?>' },
    }) do
      check('hidden opener / ' .. branch[1] .. ' / ' .. spaces, {
        profiles = php_profiles,
        lines = {
          xml,
          '<?php ' .. (' '):rep(spaces) .. '$x = ; ?>',
          '<?php // 前??><?php if ($ok) {',
          branch[2],
          '// MARK',
          branch[3],
          '<?php // NEXT',
        },
        row = 5,
        at = 'MARK',
        hover = 'MARK',
        immersive = { '前?', 'MARK', 'NEXT' },
        targets = comments_only,
      })
    end
  end

  for _, name in ipairs({ 'DOC', 'OTHER' }) do
    region('label in a quoted argument after ' .. name, {
      '<?php $s = <<<DOC',
      '{$a->f(',
      name .. ',',
      '"foo',
      '　DOC;"',
      ')}',
      'DOC;',
      'echo 1 #?? "',
      '; // 本文',
      '?>',
    }, 9, '本文', '本文')
    for _, position in ipairs({ 'before', 'after' }) do
      local lines = { '<?php $s = <<<DOC', '{$a->f(', name, ')}', 'DOC;', '// 本文', '?>' }
      table.insert(lines, position == 'before' and 2 or 5, '　DOC;')
      region(
        'false label ' .. position .. ' an interpolated ' .. name,
        lines,
        7,
        '本文',
        '本文'
      )
    end
  end

  region('bare false labels followed by CRLF', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC\r',
    '　DOC\r',
    '// 非対象',
    'DOC;',
    '// 本文',
    '?>',
  }, 7, '本文', '本文')

  it('bounds reads for false labels sharing one editor line', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    local lines =
      { '<?php $s = <<<DOC', 'text', ('　DOC;\r'):rep(128) .. 'DOC;', '// 本文', '?>' }
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { 4, 3 })
    require('comment-translate').setup({ cache = { enabled = false }, targets = comments_only })
    check_parser_work(lines, '本文')
  end)

  region('false restart in heredoc', {
    '<?php $s = <<<"DOC"',
    'text',
    '　DOC;',
    '?>',
    '<?php // 本文',
    'DOC;',
    '?>',
  }, 5)
  region('control block closed inside a scanner comment', {
    '<?php if ($ok) {',
    '// 本文??>a<?php } ?>',
    '<?php // 後',
  }, 2, '本文?', { '本文?', '後' })
  region('error in a later branch', {
    '<?php if ($ok) {',
    '// 本文',
    '?>a<?php $x = ; ?>b<?php } ?>',
  }, 2, '本文', '本文')
  region('repeated false labels', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '　DOC;',
    'DOC;',
    '// 本文',
    '?>',
  }, 6, '本文', '本文')
  region('false labels in separate strings', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'DOC;',
    "$t = <<<'END'",
    'text',
    '　END;',
    'END;',
    '// 本文',
    '?>',
  }, 9, '本文', '本文')
  region('false label before a hidden target', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '$t = "',
    'DOC;',
    '// " . $本文 ;',
    '?>',
  }, 6, '" . $本文 ;', '" . $本文 ;')
  region('false label before a shortened comment', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'DOC;',
    'echo 1 #?? "<?php // 本文"',
    ';',
    '?>',
  }, 5)
  region('short CR comment after a false label', {
    '<?php $s = <<<DOC',
    '　DOC;',
    'DOC;',
    "// a?\r$s = '<?php // 本文';",
    '?>',
  }, 4)
  region('real CR terminator before a disabled string', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '\rDOC;',
    "$t = '",
    'DOC;',
    "// 本文';",
    '?>',
  }, 7)
  region('real CR terminator before a compiler stop', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '\rDOC;',
    '__halt_compiler();',
    'DOC;',
    '// 本文',
    '?>',
  }, 7)
  region('real CR terminator followed by a comment', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '\rDOC;',
    '// 本文',
    'DOC;',
    '?>',
  }, 5, '本文', '本文')
  region('shortened marker in heredoc prose', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'echo 1 #?? "a";',
    'DOC;',
    '// 本文',
    '?>',
  }, 6, '本文', '本文')
  for _, branch in ipairs({
    { 'braces', '<?php if ($ok) {', '?>a<?php $x = ; ?>b<?php } ?>' },
    { 'alternative syntax', '<?php if ($ok):', '?>a<?php $x = ; ?>b<?php endif; ?>' },
    { 'hidden opener', '<?php // 前??><?php if ($ok) {', '?>a<?php } ?>', { '前?', '本文' } },
  }) do
    check('retain a branch after two earlier errors / ' .. branch[1], {
      profiles = php_profiles,
      lines = { xml, incomplete, branch[2], '// 本文', branch[3] },
      row = 4,
      at = '本文',
      targets = comments_only,
      hover = '本文',
      immersive = branch[4] or '本文',
    })
  end
  check('retain a branch after malformed open blocks', {
    profiles = php_profiles,
    lines = {
      xml,
      '<?php if ($ok) { $x = ; ?>',
      '<?php if ($ok) { $x = ; ?>',
      '<?php if ($ok) { $x = ; ?>',
      '<?php if ($ok) {',
      '// 本文',
      '?>a<?php $x = ; ?>b<?php } ?>',
      '<?php // 後',
    },
    row = 6,
    at = '本文',
    targets = comments_only,
    hover = '本文',
    immersive = { '本文', '後' },
  })
  region('disabled string after both repairs', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'DOC;',
    'echo 1 #?? "abc"',
    '; $v = "<?php // 本文";',
    '?>',
  }, 6)
  region('real comment after both repairs', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'DOC;',
    'echo 1 #?? "',
    '; // 本文',
    '?>',
  }, 6, '本文', '本文')
  region('interrupted interpolation after false label', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    'DOC;',
    '$t = "{$v[// 本文??>',
    '<hr>',
    '<?php // 後',
  }, 5, '本文?', { '本文?', '後' })
  region('overlapping close in alternative syntax', {
    '<?php if ($ok):',
    '// 本文??>a<?php endif; ?>',
    '<?php // 後',
  }, 2, '本文?', { '本文?', '後' })
  region('open block', {
    '<?php if ($ok) {',
    '// 本文',
    '?>',
    '<p>hi</p>',
    '<?php } ?>',
  }, 2, '本文', '本文')
  region('alternative syntax across branches', {
    '<?php if ($ok):',
    '$s = "本文";',
    '?>a<?php else: ?>b<?php endif; ?>',
  }, 2, '本文', nil, { comment = false, string = true })
  region('nested control flow', {
    '<?php foreach ($xs as $x) { if ($x) {',
    '// 本文',
    '?>a<?php } ?>b<?php } ?>',
  }, 2, '本文', '本文')
  for _, pair in ipairs({
    { 'two CRs', '// a?', '// b?' },
    { 'hash then slash', '#?? "', '// b?' },
    { 'slash then hash', '// a?', '#?? "' },
    { 'hash then CR', '# a?', '# b?' },
  }) do
    region(pair[1], {
      '<?php ' .. pair[2] .. '\r' .. pair[3] .. '\r?>',
      '<?php // 本文',
    }, 2, '本文', '本文')
  end

  region('real comment beyond false label', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '// 非対象',
    'DOC;',
    '// 本文',
    '?>',
  }, 6, '本文', '本文')
  region('unterminated after false label', {
    '<?php $s = <<<DOC',
    'text',
    '　DOC;',
    '// 非対象',
    '?>',
    '<?php // 本文',
  }, 6)
  region('close on comment inside control flow', {
    '<?php if ($ok) {',
    '// 本文?>a<?php } ?>',
  }, 2, '本文', '本文')
  for _, item in ipairs({
    { 'syntax errors', incomplete },
    { 'invalid statements after static calls', '<?php Foo::bar(); $x = ; ?>' },
    {
      'nested errors with real closing braces',
      '<?php if ($ok) { $x = ; ?>',
      { xml, incomplete },
      ('<?php } ?>'):rep(64),
    },
    {
      'nested errors in later branches',
      '<?php if ($ok) { ?>a<?php $x = ; ?>',
      { xml, incomplete },
      ('<?php } ?>'):rep(64),
    },
    { 'unclosed blocks', '<?php if ($ok) { $x = ; ?>' },
    { 'incomplete conditionals', '<?php $x = $ok ? 1 : ; ?>' },
    { 'errors after a hidden close', incomplete, { '<?php // a??>', '/*' }, '*/ ?>' },
    {
      'errors after two restarts',
      incomplete,
      { xml, incomplete, '<?php // a??>', '/*' },
      '*/ ?>',
    },
    { 'hidden syntax errors', incomplete, { xml, '<?php echo $x #?? /*?>' }, nil, '*/ 本文' },
    { 'short comments', '<?php // a?\r// b?\r?>' },
  }) do
    it('bounds work across repeated ' .. item[1], function()
      if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
        return pending('Run make test-real-parsers for pinned parsers and queries')
      end
      local lines = item[3] or { xml }
      for _ = 1, 64 do
        table.insert(lines, item[2])
      end
      if item[4] then
        table.insert(lines, item[4])
      end
      table.insert(lines, '<?php // ' .. (item[5] or '本文'))
      vim.bo[buf].filetype = 'php'
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      api.nvim_win_set_cursor(0, { #lines, 9 })
      require('comment-translate').setup({ cache = { enabled = false } })
      check_parser_work(lines, item[5] or '本文')
    end)
  end
  it('bounds substring copies across CR-delimited omissions on one editor line', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    local prefix = '<?php echo 1 #?? "' .. ('\r; echo 2 #?? "'):rep(127) .. '\r; $s = <<<DOC'
    local lines = { xml, prefix, '{$a->f(// 本文??>', '<hr>', '<?php // 後' }
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { 3, 10 })
    require('comment-translate').setup({ cache = { enabled = false } })
    local methods = getmetatable('').__index
    local sub, bytes = methods.sub, 0
    methods.sub = function(input, ...)
      local result = sub(input, ...)
      if #input >= #prefix then
        bytes = bytes + #result
      end
      return result
    end
    local ok, err = pcall(invoke, 'command')
    methods.sub = sub
    assert(ok, err)
    verify('本文?')
    assert.is_true(bytes < 16 * #prefix, 'Assemble each masked prefix in a single pass')
  end)

  it('bounds sibling visits for consecutive comments in an interpolation', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    local n = 128
    local lines = { '<?php $s = "{$v ' .. ('/* note */ '):rep(n) .. '}";', '// 本文' }
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { 2, 3 })
    require('comment-translate').setup({ cache = { enabled = false } })
    local root = original_parser(buf):parse()[1]:root()
    local methods = getmetatable(root).__index
    local visits, saved = 0, {}
    for _, key in ipairs({ 'prev_sibling', 'next_sibling', 'child', 'named_child', 'iter_children' }) do
      saved[key] = methods[key]
      methods[key] = function(node, ...)
        visits = visits + (key == 'iter_children' and node:child_count() or 1)
        return saved[key](node, ...)
      end
    end
    local ok, err = pcall(function()
      invoke('command')
      verify('本文')
      assert.is_true(visits < 16 * n, 'Classify interpolation children once per literal')
      api.nvim_win_set_cursor(0, { 1, assert(lines[1]:find('note')) - 1 })
      for _ = 1, 2 do
        visits, attempts, requests = 0, {}, {}
        invoke('command')
        verify('note')
        assert.is_true(visits < n, 'Reuse verified interpolation context on subsequent hover')
      end
    end)
    for key, method in pairs(saved) do
      methods[key] = method
    end
    assert(ok, err)
  end)

  for _, item in ipairs({
    { 'unbraced', '$x[' },
    { 'escaped brace', '\\{$x[' },
    { 'earlier expression', '{$b} $x[' },
    { 'nested literal', '{$b->f("$x[' },
    { 'braced', '{$x[', true },
  }) do
    check('interrupted subscript / ' .. item[1], {
      profiles = php_profiles,
      lines = { '<?php $s = "' .. item[2] .. ' // 本文?>', '<?php // 後' },
      at = '本文',
      targets = comments_only,
      hover = item[3] and '本文' or nil,
      immersive = item[3] and { '本文', '後' } or nil,
    })
  end
  check('apparent restart in an unbraced subscript', {
    lines = { incomplete, '<?php $s = "$x[// 本文??>', '0] <?php // 後', '";' },
    row = 3,
    at = '後',
    targets = comments_only,
  })
  for _, quote in ipairs({ '"', '`' }) do
    for _, braced in ipairs({ true, false }) do
      local expr = '$x[/* 本文 */0]'
      check('subscript after XML / ' .. quote .. tostring(braced), {
        lines = {
          xml,
          '<?php $s = ' .. quote .. (braced and '{' .. expr .. '}' or expr) .. quote .. '; ?>',
          '<?php // 後',
        },
        row = 2,
        at = '本文',
        targets = comments_only,
        hover = braced and '本文' or nil,
        immersive = braced and { '本文', '後' } or '後',
      })
    end
  end

  for _, braced in ipairs({ true, false }) do
    check('interrupted shell subscript / ' .. tostring(braced), {
      lines = { '<?php $s = `' .. (braced and '{' or '') .. '$x[// 本文??>', '<?php // 後' },
      at = '本文',
      targets = comments_only,
      hover = braced and '本文?' or nil,
      immersive = braced and { '本文?', '後' } or nil,
    })
  end

  for _, item in ipairs({
    { 'comment', '; // 先', '// 本文', '本文', { '先', '本文' } },
    { 'string', ';', '$x = "本文";', '本文' },
    { 'compiler stop', '; __halt_compiler();', '// 本文' },
    { 'unfinished string', '; $x = "', '// 本文' },
  }) do
    check('second shortened hash comment / ' .. item[1], {
      profiles = php_profiles,
      lines = { '<?php echo 1 #?? "', '; echo 2 #?? "', item[2], '?>', '<?php ' .. item[3] },
      row = 5,
      at = '本文',
      hover = item[4],
      immersive = item[5],
    })
  end
  check('shortened hash after a same-line restart', {
    lines = { '<?php echo 1 #???><?php echo 2 #?? "', '; // 本文', '?>' },
    row = 2,
    at = '本文',
    hover = '本文',
    immersive = '本文',
  })
  check('a hash in a real string after a shortened comment', {
    lines = { xml, '<?php echo 1 #?? "', '; $s = "前 #?? 本文";', '// 後' },
    row = 3,
    at = '本文',
    hover = '前 #?? 本文',
    immersive = '後',
  })
  check('do not send either shortened body', {
    lines = { incomplete, '<?php echo 1 #?? "', '; echo 2 #?? 本文"', '; // 後', '?>' },
    row = 3,
    at = '本文',
    immersive = '後',
  })
  it('bounds work when each shortened hash comment hides the next one', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    local lines = { xml, '<?php echo $x #?? /*' }
    for _ = 2, 128 do
      table.insert(lines, '; echo $y #?? /*')
    end
    table.insert(lines, '; // */ 本文')
    table.insert(lines, '?>')
    vim.bo[buf].filetype = 'php'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { #lines - 1, 8 })
    require('comment-translate').setup({ cache = { enabled = false } })
    check_parser_work(lines, '*/ 本文')
  end)

  for _, item in ipairs({
    { 'markup', 'DOC', '{$a->f(', '<hr>', true },
    { 'nested statement', 'DOC', '{$a->f(function () { return ', '<hr>', true },
    { 'empty line', '"DOC"', '{$a->f(', '', true },
    { 'emoji', 'DOC', '{$a->f(', '🤗', true },
    { 'nowdoc', "'DOC'", '{$a->f(', '<hr>' },
    { 'heredoc text', 'DOC', '', '<hr>' },
    { 'escaped brace', 'DOC', '\\{$a->f(', '<hr>' },
    { 'unbraced subscript', 'DOC', '$x[', '<hr>' },
  }) do
    check('interrupted heredoc / ' .. item[1], {
      profiles = php_profiles,
      lines = { '<?php $s = <<<' .. item[2], item[3] .. '// 本文??>', item[4], '<?php // 後' },
      row = 4,
      at = '後',
      targets = comments_only,
      hover = item[5] and '後' or nil,
      immersive = item[5] and { '本文?', '後' } or nil,
    })
  end
  check('interrupted heredoc after shortened hashes', {
    profiles = php_profiles,
    lines = {
      xml,
      '<?php echo 1 #?? "',
      '; echo 2 #?? "',
      '; echo 3 #?? "',
      '; $s = <<<DOC',
      '{$a->f(// 本文??>',
      '<hr>',
      '<?php // 後',
    },
    row = 6,
    at = '本文',
    hover = '本文?',
    immersive = { '本文?', '後' },
  })
  for _, at in ipairs({ '非対象', '先' }) do
    check('nested string spanning an omitted hash / ' .. at, {
      profiles = php_profiles,
      lines = {
        '<?php $s = <<<DOC',
        '{$a->f("先", "{$b->g(1 #?? "非対象',
        ')}", // 本文??>',
        '<hr>',
        '<?php // 後',
      },
      row = 2,
      at = at,
      hover = at == '先' and '先' or nil,
      immersive = { '本文?', '後' },
    })
  end
  for _, expr in ipairs({ '{$a->f(', '$a[' }) do
    check('shortened hash closing a heredoc expression / ' .. expr, {
      profiles = php_profiles,
      lines = {
        xml,
        '<?php echo 1 #?? "',
        '; $s = <<<DOC',
        expr .. '#?? "?>',
        '<hr>',
        '<?php // 後',
      },
      row = 6,
      at = '後',
      hover = expr == '{$a->f(' and '後' or nil,
      immersive = expr == '{$a->f(' and '後' or nil,
    })
  end
  for _, at in ipairs({ '先', '本文', '外' }) do
    check('interrupted heredoc after XML / ' .. at, {
      lines = { xml, '<?php $s = <<<DOC', '外 {$a->f("先", // 本文??>', '<hr>', '<?php // 後' },
      row = 3,
      at = at,
      hover = at == '先' and '先' or at == '本文' and '本文?' or nil,
      immersive = { '本文?', '後' },
    })
  end

  it('rechecks the insertion point when editing interpolation and hash boundaries', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    vim.o.virtualedit = 'onemore'
    vim.bo[buf].filetype = 'php'
    require('comment-translate').setup({ cache = { enabled = false }, targets = comments_only })
    local function lookup(lines, expected)
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      api.nvim_win_set_cursor(0, { #lines, #lines[#lines] })
      attempts, requests = {}, {}
      invoke('CursorHoldI')
      verify(expected)
    end
    for _, prefix in ipairs({ '', xml, incomplete, '' }) do
      local following = '<?php // 後'
      lookup({ prefix, '<?php $s = "{$x[// 本文?>', following }, '後')
      lookup({ prefix, '<?php $s = "$x[// 本文?>', following })
      lookup({ prefix, '<?php $s = <<<DOC', '{$x[// 本文??>', '<hr>', following }, '後')
      lookup({ prefix, "<?php $s = <<<'DOC'", '{$x[// 本文??>', '<hr>', following })
      lookup({ prefix, '<?php echo 1 #?? "', '; echo 2 #?? "', '; ?>', following }, '後')
      lookup({ prefix, '<?php echo 1 #?? "', '; echo 2 #?? "', '; $s = "?>', following })
    end
  end)

  local descending = { xml }
  for _, width in ipairs({ 1728, 576, 192, 64 }) do
    local prefix = #descending == 1 and '' or '// '
    table.insert(
      descending,
      prefix .. '<?php $s = "{$a->f("' .. ('x'):rep(width) .. '?>", // test??>'
    )
  end
  table.insert(descending, '<hr>')
  table.insert(descending, '<?php // 本文')
  check('retain shorter blocks after widening past a quoted close', {
    lines = descending,
    row = #descending,
    at = '本文',
    hover = '本文',
    immersive = { 'test?', 'test?', 'test?', 'test?', '本文' },
  })
  for _, marker in ipairs({ '//', '#' }) do
    check('ordinary close at an interrupted comment / ' .. marker, {
      lines = { xml, '<?php $s = "{$a->f($x + ' .. marker .. ' test?>', '<hr>', '<?php // 本文' },
      row = 4,
      at = '本文',
      hover = '本文',
      immersive = { 'test', '本文' },
    })
  end
  check('earlier error in the same interrupted PHP block', {
    lines = { '<?php $x = ;', '$s = "{$a->f(// 本文??>', '<hr>', '<?php // 後' },
    row = 2,
    at = '本文',
  })
  for _, prefix in ipairs({ { 'original', '' }, { 'XML', xml }, { 'error', incomplete } }) do
    for _, tail in ipairs({
      { 'ASCII', '(a))}"; ?>' },
      { 'emoji', '(🤗))}"; ?>' },
      { 'empty', '' },
    }) do
      check('PHP after an interrupted interpolation / ' .. prefix[1] .. ' / ' .. tail[1], {
        profiles = php_profiles,
        lines = { prefix[2], operand, tail[2], '<?php // 本文' },
        row = 4,
        at = '本文',
        hover = '本文',
        immersive = { 'test?', '本文' },
      })
    end
  end
  for _, case in ipairs({
    { 'comment', '/* 本文 */', '本文', { '本文', 'test?', '後' } },
    { 'string', '"本文",', '本文', { 'test?', '後' } },
    { 'disabled string', '"// 本文",', nil, { 'test?', '後' } },
    { 'binary string', 'b"本文",', '本文', { 'test?', '後' } },
    { 'shell string', '`本文`,', '本文', { 'test?', '後' } },
    { 'multiline string', '"本文\n続き",', '本文\n続き', { 'test?', '後' } },
    { 'question mark', '// 本文?', '本文?', { '本文?', 'test?', '後' } },
  }) do
    check('target before the interrupted comment / ' .. case[1], {
      lines = vim.split(
        xml .. '\n<?php $s = "{$a->f(' .. case[2] .. '\n// test??>\n<hr>\n<?php // 後',
        '\n'
      ),
      row = 2,
      at = '本文',
      targets = { comment = true, string = case[1] ~= 'disabled string' },
      hover = case[3],
      immersive = case[4],
    })
  end
  local function heredoc_lines(prefix, body, tail, label)
    return {
      prefix,
      '<?php $s = "{$a->f(<<<' .. (label or 'DOC'),
      'hello',
      body,
      'DOC,',
      '// test??>',
      tail,
      '<?php // 後',
    }
  end
  for _, case in ipairs({
    { 'heredoc', 'DOC', '本文' },
    { 'nowdoc', "'DOC'", '前 "本文"' },
  }) do
    check('complete literal before an interrupted comment / ' .. case[1], {
      lines = heredoc_lines(xml, case[3], '<hr>', case[2]),
      row = 4,
      at = '本文',
      hover = '本文',
      immersive = { 'test?', '後' },
    })
  end
  for _, prefix in ipairs({ { 'original', '' }, { 'recovered', xml } }) do
    check('complete interpolation enclosing literal comment text / ' .. prefix[1], {
      lines = { prefix[2], '<?php $s = "{$a->f(<<<DOC', 'hello', '// 本文', 'DOC,', '42)}";' },
      row = 2,
      at = '$a',
      hover = '{$a->f(<<<DOC\nhello\n// 本文\nDOC,\n42)}',
    })
  end
  for _, case in ipairs({
    { 'line marker', '// 本文' },
    { 'block marker', '/* 本文 */' },
    { 'braced expression', '{$b->g(/* 本文 */)}', '本文' },
  }) do
    check('heredoc before an interrupted comment / ' .. case[1], {
      lines = heredoc_lines(xml, case[2], '<hr>'),
      row = 4,
      at = '本文',
      targets = { comment = true, string = false },
      hover = case[3],
      immersive = case[3] and { '本文', 'test?', '後' } or { 'test?', '後' },
    })
  end
  it('rechecks heredoc ownership after editing the same interrupted expression', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    vim.bo[buf].filetype = 'php'
    require('comment-translate').setup({
      cache = { enabled = false },
      targets = { comment = true, string = false },
    })
    for _, body in ipairs({ '// 本文', '{$b->g(/* 本文 */)}', '/* 本文 */' }) do
      api.nvim_buf_set_lines(buf, 0, -1, false, heredoc_lines('', body, '<hr>'))
      api.nvim_win_set_cursor(0, { 4, assert(body:find('本文', 1, true)) - 1 })
      invoke('command')
      verify(body:sub(1, 1) == '{' and '本文' or nil)
      attempts, requests = {}, {}
    end
  end)
  for _, at in ipairs({ 'key', '本文' }) do
    check('nested string before an interrupted comment / ' .. at, {
      lines = {
        xml,
        '<?php $s = "{$a->f("{$b->g(\'key\')}本文", // test??>',
        '<hr>',
        '<?php // 後',
      },
      row = 2,
      at = at,
      hover = at,
      immersive = { 'test?', '後' },
    })
  end
  for _, enabled in ipairs({ true, false }) do
    check('insertion at the preceding comment before a close / ' .. tostring(enabled), {
      flows = { 'CursorHoldI' },
      lines = { xml, '<?php $s = "{$a->f(// 本文', '// test??>', '<hr>', '<?php // 後' },
      row = 2,
      eol = true,
      targets = { comment = enabled, string = true },
      hover = enabled and '本文' or nil,
    })
  end
  for _, invalid in ipairs({
    { 'literal', '"text // test??>' },
    { 'closed expression', '"{$a} // test??>' },
    { 'escaped brace', '"\\{$a->f(// test??>' },
    { 'open quote', '"{$a->f(\'// test??>' },
    { 'open block comment', '"{$a->f(/* // test??>' },
  }) do
    check('apparent restart in an unfinished string / ' .. invalid[1], {
      lines = { xml, '<?php $s = ' .. invalid[2], '<?php // 本文' },
      row = 3,
      at = '本文',
      targets = { comment = true, string = false },
    })
  end
  local comment, quoted = '// テスト', '$s = "テスト";'
  local standalone = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  for _, value in ipairs({ 'yes', 'no', 'invalid' }) do
    local expected = value ~= 'invalid' and 'sample' or nil
    check('comment after an XML declaration with standalone / ' .. value, {
      profiles = php_profiles,
      lines = { standalone:gsub('yes', value), '<rss><?php echo "a"; // sample', '?></rss>' },
      row = 2,
      at = 'sample',
      hover = expected,
      immersive = expected,
    })
  end
  for _, case in ipairs({
    { 'close', '??>' },
    { 'newline', '?', '{$sample->f(// test?\nvalue)}' },
  }) do
    check('interpolated string with a line comment / ' .. case[1], {
      profiles = php_profiles,
      lines = { xml, '<?php $s = "{$sample->f(// test' .. case[2], 'value)}"; ?>' },
      row = 2,
      at = 'sample',
      targets = { comment = false, string = true },
      hover = case[3],
    })
  end
  check('comment following a question mark and CRLF', {
    lines = { '<?php // why?\r', '// sample', '?>' },
    row = 2,
    at = 'sample',
    hover = 'sample',
    immersive = { 'why?', 'sample' },
  })
  check('literal part of an interpolation crossing a closing tag', {
    lines = { xml, '<?php $s = "sample {$a->f(// test??>', 'value)}"; ?>' },
    row = 2,
    at = 'sample',
    targets = { comment = false, string = true },
  })
  check('string after an ordinary closing tag in a recovered block', {
    lines = { xml, '<?php //a?><?php $s = "sample"; ?>' },
    row = 2,
    at = 'sample',
    targets = { comment = false, string = true },
    hover = 'sample',
  })
  check('comment delimiter in a recovered string', {
    lines = { xml, '<?php //a??><?php $s = "// sample"; ?>' },
    row = 2,
    at = 'sample',
    targets = { comment = false, string = true },
    hover = '// sample',
  })
  check('apparent markup inside a recovered PHP block', {
    lines = { '<?php //a??><?php $s = "?>inside"; $sample = 1;', '?>' },
    at = 'sample',
    targets = { comment = false, string = true },
  })
  for _, case in ipairs({
    { 'real markup', '<?php // why?><!-- sample -->', 'sample', 'why' },
    { 'unfinished string', '<?php // why??><?php $s = "?><!-- sample -->', nil, 'why?' },
    { 'complete string', '<?php // why??><?php $s = "?><!-- sample -->";', nil, 'why?' },
    { 'halted compiler', '<?php // why??><?php __halt_compiler(); ?><!-- sample -->', nil, 'why?' },
  }) do
    check('markup ownership after a PHP line comment / ' .. case[1], {
      profiles = { 'native', 'separate' },
      lines = { case[2] },
      at = 'sample',
      targets = { comment = true, string = false },
      hover = case[3],
      immersive = case[4],
    })
  end
  check('closing tag inside a recovered string', {
    lines = { xml, '<?php //a??><?php $s = "?>sample"; ?>' },
    row = 2,
    at = 'sample',
    targets = { comment = false, string = true },
    hover = '?>sample',
  })
  check('multiline string hidden by a line comment in an error-free tree', {
    lines = { '<?php //a??><?php $s = "', '$sample = 3;', '// ";', '?>' },
    row = 2,
    at = 'sample',
    targets = { comment = false, string = true },
    hover = '$sample = 3;\n//',
  })
  check('comment hidden by a shortened hash comment in an error-free tree', {
    lines = { '<?php echo $x #?? "at', '; // " . $sample ;', '?>' },
    row = 2,
    at = 'sample',
    targets = { comment = true, string = false },
    hover = '" . $sample ;',
    immersive = '" . $sample ;',
  })
  for _, prefix in ipairs({ { 'original', '' }, { 'recovered', xml } }) do
    for _, targets in ipairs({
      { comment = true, string = false },
      { comment = false, string = true },
      { comment = true, string = true },
    }) do
      local name = ('%s / comment=%s / string=%s'):format(
        prefix[1],
        tostring(targets.comment),
        tostring(targets.string)
      )
      check('insert at the end of an interpolation comment / ' .. name, {
        profiles = php_profiles,
        flows = { 'CursorHoldI' },
        lines = { prefix[2], '<?php $s = "{$sample->f(// 本文', 'value)}"; ?>' },
        row = 2,
        eol = true,
        targets = targets,
        hover = targets.comment and '本文' or nil,
      })
    end
  end
  it('keeps the comment category across edits between original and recovered PHP', function()
    if not vim.env.COMMENT_TRANSLATE_TEST_RTP then
      return pending('Run make test-real-parsers for pinned parsers and queries')
    end
    vim.o.virtualedit = 'onemore'
    vim.bo[buf].filetype = 'php'
    require('comment-translate').setup({
      cache = { enabled = false },
      targets = { comment = false, string = true },
    })
    local function lookup(prefix, tail, expected)
      local line = '<?php $s = "{$sample->f(' .. tail
      api.nvim_buf_set_lines(buf, 0, -1, false, { prefix, line, 'value)}"; ?>' })
      api.nvim_win_set_cursor(0, { 2, #line })
      attempts, requests = {}, {}
      invoke('command')
      verify(expected)
    end
    for _, prefix in ipairs({ xml, '', incomplete, '<?php $x = 32; ?>' }) do
      lookup(prefix, '# 本文')
      lookup(prefix, '"key",', '{$sample->f("key",\nvalue)}')
      lookup(prefix, '/* 本文 */')
    end
  end)
  for _, case in ipairs({
    { 'inside', 'sample', 'tail"; ?>', 'sample\ntail' },
    { 'after', 'sample";', '?>' },
  }) do
    check('insert at EOL ' .. case[1] .. ' a recovered string', {
      flows = { 'CursorHoldI' },
      lines = { xml, '<?php //a??><?php $s = "' .. case[2], case[3] },
      row = 2,
      eol = true,
      targets = { comment = false, string = true },
      hover = case[4],
    })
  end
  for _, case in ipairs({
    { 'dynamic variable', '<<<DOC', 'sample' },
    { 'nowdoc', "<<<'DOC'" },
  }) do
    check('comment in a dynamic expression / ' .. case[1], {
      lines = { '<?php $s = ' .. case[2], '${foo(/* sample */)}', 'DOC;', '?>' },
      row = 2,
      at = 'sample',
      targets = { comment = true, string = false },
      hover = case[3],
      immersive = case[3],
    })
  end
  for _, case in ipairs({
    { 'XML declaration', xml },
    { 'blank line', '' },
    { 'incomplete assignment', incomplete },
    { 'a closed string and incomplete assignment', '<?php $a = "ok"; $x = ; ?>' },
    { 'complete assignment', '<?php $x = 32; ?>' },
  }) do
    later_php('comment after ' .. case[1], case[2], comment, 'テスト', 'テスト')
    later_php('string after ' .. case[1], case[2], quoted, 'テスト')
  end

  later_php('disabled comment after XML', xml, comment, nil, nil, { comment = false })
  later_php('disabled string after error', incomplete, quoted, nil, nil, { string = false })
  later_php('tag in unterminated string', '<?php $x = "a ?>', comment)
  later_php('missing quote after XML', xml .. '<?php $x = "; ?>', comment)
  later_php('tag in unterminated block comment', '<?php /* ?>', comment)
  later_php('tag without a closing boundary', '<?php $x = ;', comment)
  later_php('tag after incomplete XML', '<?xml version="1.0?>', comment)
  later_php('invalid PHP opener', '<?phpX ?>', comment)
  later_php('halted compiler', '<?php __halt_compiler(); $x = ; ?>', comment)
  later_php('halted compiler after XML', xml .. '<?php __halt_compiler(); ?>', comment)

  for _, prefix in ipairs({ { 'XML', xml }, { 'error', incomplete }, { 'blank', '' } }) do
    check('PHP on the next line after an overlapping close / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<?php // why??>', '<?php // sample', '?>' },
      row = 3,
      at = 'sample',
      hover = 'sample',
      immersive = { 'why?', 'sample' },
    })
    for _, enabled in ipairs({ true, false }) do
      check('string after an overlapping close / ' .. prefix[1] .. ' / ' .. tostring(enabled), {
        lines = { prefix[2], '<?php //a??><?php $s = "sample"; ?>' },
        row = 2,
        at = 'sample',
        targets = { comment = not enabled, string = enabled },
        hover = enabled and 'sample' or nil,
        immersive = not enabled and 'a?' or nil,
      })
    end
    for _, case in ipairs({
      { 'question mark', '#??><?php' },
      { 'repeated question marks', '#????><?php' },
      { 'block opener', '#?? /*?><?php' },
      { 'single quote before close', "#?? 'a?><?php" },
      { 'spaced question marks', '#? ??><?php' },
      { 'double quote before LF', '#?"', '; $b = "ok"; ' },
      { 'single quote before LF', "#?? 'a", '; $b = "ok"; ' },
    }) do
      check('comment after a shortened hash comment / ' .. case[1] .. ' / ' .. prefix[1], {
        profiles = php_profiles,
        lines = { prefix[2], '<?php echo $x ' .. case[2], (case[3] or '') .. '// sample', '?>' },
        row = 3,
        at = 'sample',
        hover = 'sample',
        immersive = 'sample',
        targets = { comment = true, string = false },
      })
    end
    check('comment in a heredoc interpolation / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<?php $s = <<<DOC', '{$obj->f(/* 本文 */)}', 'DOC;', '?>' },
      row = 3,
      at = '本文',
      hover = '本文',
      immersive = '本文',
      targets = { comment = true, string = false },
    })
    check('literal comment after a heredoc interpolation / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<?php $s = <<<DOC', '{$obj->f()}', '/* 非対象 */', 'DOC;', '?>' },
      row = 4,
      at = '非対象',
      targets = { comment = true, string = false },
    })
    check('comment marker at the end of a heredoc / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<rss><?php $s = <<<DOC', 'hello', '// 本文', 'DOC;', '?></rss>' },
      row = 4,
      at = '本文',
      targets = { comment = true, string = false },
    })
    check('real comment after a heredoc containing a close / ' .. prefix[1], {
      profiles = php_profiles,
      lines = {
        prefix[2],
        '<?php $s = <<<DOC',
        'hello',
        '// 非対象??>',
        'DOC;',
        '// 本文',
        '?>',
      },
      row = 6,
      at = '本文',
      hover = '本文',
      immersive = '本文',
    })
    local open_quote = '<?php echo $x #?? "a'
    check('string after an unmatched quote in a comment / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], open_quote, '; $b = "// 非対象";', '?>' },
      row = 3,
      at = '非対象',
      targets = { comment = true, string = false },
    })
    check('comment after an unmatched quote in a comment / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], open_quote, '; $b = "ok"; // 本文', '?>' },
      row = 3,
      at = '本文',
      hover = '本文',
      immersive = '本文',
      targets = { comment = true, string = false },
    })
    for _, pair in ipairs({
      { 'close before LF', '// 前??>markup?', '// 本文', '前?' },
      { 'LF only', '// 前?', '// 本文', '前?', '本文' },
      { 'halt after CR', '// 前\r__halt_compiler(); ?>', '<?php // 本文', '前' },
      { 'code after CR', '// 前\r$x = 1; ?>', '<?php // 本文', '前', '本文' },
    }) do
      check(pair[1] .. ' / ' .. prefix[1], {
        profiles = php_profiles,
        lines = { prefix[2], '<?php ' .. pair[2], pair[3], '?>' },
        row = 3,
        at = '本文',
        hover = pair[5],
        immersive = { pair[4], pair[5] },
      })
    end
    local hash = '<?php echo $x #?? "非対象"'
    for _, ending in ipairs({ 'close', 'EOL' }) do
      check('quoted text in a hash comment / ' .. prefix[1] .. ' / ' .. ending, {
        profiles = php_profiles,
        lines = ending == 'close' and { prefix[2], hash .. ' ?>' }
          or { prefix[2], hash, ';', '?>' },
        row = 2,
        at = '非対象',
        targets = { comment = false, string = true },
      })
    end
    check('real string after a hash comment / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], hash, ';', '$s = "本文";', '?>' },
      row = 4,
      at = '本文',
      hover = '本文',
      targets = { comment = false, string = true },
    })
    local closed = '<?php echo $x #?? "非対象?>markup";'
    check('markup after a close inside apparent quotes / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], closed, '// 非対象', '<?php echo 3; ?>' },
      row = 3,
      at = '非対象',
    })
    check('real comment after a close inside apparent quotes / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], closed, '<?php // 本文', '?>' },
      row = 3,
      at = '本文',
      hover = '本文',
      immersive = '本文',
    })
    check('function after ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<rss><?php function f() { /* 本文 */ } ?></rss>' },
      row = 2,
      at = '本文',
      hover = '本文',
      immersive = '本文',
    })
    check('compiler halt after overlapping close / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<?php // 前??><?php __halt_compiler(); ?><?php // 非対象' },
      row = 2,
      at = '非対象',
      immersive = '前?',
    })
    check('immediate PHP restart after overlapping close / ' .. prefix[1], {
      profiles = php_profiles,
      lines = { prefix[2], '<?php // 前??><?php', '// 後', '?>' },
      row = 3,
      at = '後',
      hover = '後',
      immersive = { '前?', '後' },
    })
  end

  for _, case in ipairs({
    { 'string', '', '; $b = "// sample";' },
    { 'markup', '?>markup', '// sample' },
    { 'halted compiler', '', '; __halt_compiler(); ?><?php // sample' },
    { 'disabled comment', '?><?php', '// sample', { comment = false, string = true } },
  }) do
    check(case[1] .. ' after a shortened hash comment', {
      lines = { '', "<?php echo $x #?? 'a" .. case[2], case[3], '?>' },
      row = 3,
      at = 'sample',
      targets = case[4] or { comment = true, string = false },
    })
  end

  check('insert at the end of a recovered comment', {
    flows = { 'CursorHoldI' },
    lines = { xml, "<?php echo $x #?? 'a?><?php", '// 本文', '?>' },
    row = 3,
    eol = true,
    hover = '本文',
  })

  check('block comment after a block opener inside a hash comment', {
    lines = { incomplete, '<?php echo $x #?? /*?><?php', '/* 本文 */', '?>' },
    row = 3,
    at = '本文',
    hover = '本文',
    immersive = '本文',
  })

  check('multiple shortened comments before a string', {
    profiles = php_profiles,
    lines = { xml, '<?php echo $x #?? "a"', ';echo $y #?? "b', '; $s = "// 非対象";', '?>' },
    row = 4,
    at = '非対象',
    targets = { comment = true, string = false },
  })
  check('multiple shortened comments before a real comment', {
    profiles = php_profiles,
    lines = { xml, '<?php echo $x #?? "a"', ';echo $y #?? "b"', '; // 本文', '?>' },
    row = 4,
    at = '本文',
    hover = '本文',
    immersive = '本文',
  })

  local nowdoc = { xml, "<rss><?= <<<'TXT'", comment, 'TXT;', '?></rss>' }
  check('comment marker in a complete nowdoc after XML', {
    template = true,
    profiles = php_profiles,
    lines = nowdoc,
    row = 3,
    at = 'テスト',
    targets = { comment = true, string = false },
  })
  check('nowdoc label after XML', {
    template = true,
    profiles = php_profiles,
    lines = nowdoc,
    row = 2,
    at = 'TXT',
  })
  check('real comment following a nowdoc after XML', {
    template = true,
    profiles = php_profiles,
    lines = { xml, "<rss><?php $s = <<<'TXT'", comment, 'TXT;', '// 本文', '?></rss>' },
    row = 5,
    at = '本文',
    hover = '本文',
    immersive = '本文',
    targets = { comment = true, string = false },
  })

  for _, marker in ipairs({ '//', '#' }) do
    local start = '<rss><?php ' .. marker .. ' テスト'
    local tail = '<item>ok</item><?php echo 3; ?></rss>'
    for _, case in ipairs({
      { 'ordinary close', '?>', 'テスト', 'テスト', 'テスト' },
      { 'overlapping close', '??>', 'テスト', 'テスト?', 'テスト?' },
      { 'markup after close', '??>', 'item', nil, 'テスト?' },
      { 'code after close', '??>', 'echo', nil, 'テスト?' },
    }) do
      check('line comment after error ' .. marker .. ' / ' .. case[1], {
        template = true,
        profiles = php_profiles,
        lines = { incomplete, start .. case[2] .. tail },
        row = 2,
        at = case[3],
        hover = case[4],
        immersive = case[5],
        targets = { comment = true, string = false },
      })
    end
  end

  check('markup on the next line after a missed PHP close', {
    template = true,
    profiles = php_profiles,
    lines = { incomplete, '<rss><?php // 本文??>', '"非対象"', '<?php echo 3; ?></rss>' },
    row = 3,
    at = '非対象',
    immersive = '本文?',
  })
  check('another PHP block after an overlapping close', {
    template = true,
    profiles = php_profiles,
    flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command' },
    lines = {
      '<?php $x = 32; ?>',
      '<rss><?php // 本文??><item>ok</item><?php echo 3; ?></rss>',
      '<?php // 次',
      '?>',
    },
    row = 3,
    at = '次',
    hover = '次',
  })
  later_php(
    'close in a block comment',
    incomplete,
    '/* テスト?>中 */',
    'テスト?>中',
    'テスト?>中'
  )
  later_php('close in a preceding string', xml, '$s = "?>"; // テスト', 'テスト', 'テスト')

  check('comment before error recovery', {
    lines = { '<?php $x = ;', '// テスト', '?>' },
    row = 2,
    at = 'テスト',
  })

  -- Embedded JS comments are hover targets only in this template.
  local embedded = { 'native', 'separate' }
  local injected = { '<main><script>const msg = "sample"; // note', '</script></main>' }
  check(
    'injected string',
    { lines = injected, profiles = embedded, at = 'sample', hover = '"sample"' }
  )
  check('injected comment', {
    lines = injected,
    profiles = embedded,
    at = 'note',
    hover = 'note',
  })
  check('PHP close in a JavaScript comment', {
    profiles = embedded,
    lines = { '<main><script>// テスト?>中', '</script></main>' },
    at = 'テスト',
    hover = 'テスト?>中',
  })
  check('HTML text', {
    profiles = embedded,
    lines = { '<p>前 sample</p>' },
    at = 'sample',
    hover = '前 sample',
  })
  local button = '<button>ok</button>'
  local after_button = button .. '<!-- 隣 -->'
  check('HTML comment after button', {
    profiles = embedded,
    lines = { after_button },
    at = '隣',
    targets = comments_only,
    hover = '隣',
  })
  check('disabled comment after button', {
    profiles = embedded,
    lines = { after_button },
    at = '隣',
    targets = { comment = false, string = true },
  })
  check('comment before button', {
    profiles = embedded,
    lines = { '<!-- 前 -->' .. button },
    at = '前',
    targets = comments_only,
    hover = '前',
  })
  for _, name in ipairs({ 'onclick', 'style', 'title' }) do
    local line = '<button ' .. name .. '=/[/*sample*/;/*${}*/]/>ok</button><!-- 隣 -->'
    for _, point in ipairs({ { 'attribute', 'sample' }, { 'neighbor', '隣', '隣' } }) do
      check('button / unquoted ' .. name .. ' / ' .. point[1], {
        profiles = embedded,
        lines = { line },
        at = point[2],
        targets = comments_only,
        hover = point[3],
      })
    end
  end
  local siblings = '<div><BUTTON title="hint"><span>内</span></button><p>外</p></div>'
  for _, point in ipairs({
    { 'tag', 'BUTTON' },
    { 'attribute', 'hint' },
    { 'inside', '内', '内' },
    { 'after', '外', '外' },
  }) do
    for _, enabled in ipairs({ true, false }) do
      check('button / ' .. point[1] .. ' / strings ' .. tostring(enabled), {
        profiles = embedded,
        lines = { siblings },
        at = point[2],
        targets = { comment = true, string = enabled },
        hover = enabled and point[3],
      })
    end
  end
  for _, form in ipairs({
    { 'missing close', '<button>ok' },
    { 'wrong close', '<button>ok</span>' },
    { 'wrong opening name', '<button.foo>ok</button>' },
    { 'space before name', '< button>ok</button>' },
    { 'invalid child name', '<button><span.foo>ok</span></button>' },
    { 'invalid parent name', '<span.foo><button>ok</button></span>' },
    { 'invalid preceding name', '<span.foo></span><button>ok</button>' },
    { 'invalid following name', '<button></button><span.foo>ok</span>' },
    { 'crossed tags', '<button><span>ok</button></span>' },
    { 'nested buttons', '<button><span><button>ok</button></span></button>' },
    { 'split opening tag', '<but<?php ?>ton>ok</button>' },
    { 'split closing tag', '<button>ok</but<?php ?>ton>' },
    { 'after XML', xml .. '<button>ok</button>' },
    { 'after error', incomplete .. '<button>ok</button>' },
  }) do
    for _, point in ipairs({ { 'inside', 'ok' }, { 'after', '隣' } }) do
      check('unverified button / ' .. form[1] .. ' / ' .. point[1], {
        profiles = embedded,
        lines = { form[2] .. '<!-- 隣 -->' },
        at = point[2],
      })
    end
  end
  check('button without an HTML parser or injection', {
    profiles = { 'missing', 'standalone' },
    lines = { after_button },
    at = '隣',
  })
  for _, form in ipairs({
    { 'vertical tab in start tag', '<button a=x\vb=" title=">ok</button><!-- 本文 -->">' },
    { 'tab between attributes', '<button a=x\tb=" title=">ok</button><!-- 本文 -->">', '本文' },
    { 'missed script end', button .. '<script>// <</script>本文<script>foo()</script>' },
    { 'missed style end', button .. '<style>/* <</STYLE >本文<style> */</style>' },
    {
      'missed script end before button',
      '<script>// <</script>本文<script>foo()</script>' .. button,
    },
    { 'missed style end before button', '<style>/* <</STYLE >本文<style> */</style>' .. button },
    {
      'similar script name',
      '<script>const s = "<</scripture>"; // 本文</script>' .. button,
      '本文',
    },
    { 'style comment before button', '<style>/* 本文 */</style>' .. button, '本文' },
    { 'style after button', button .. '<style>/* 本文 */</style>' },
    { 'unquoted CSS URL', button .. '<style>p{background:url(/img/*本文*/a.png)}</style>' },
    { 'script inside button', '<button><script>/* 本文 */</script></button>' },
  }) do
    check('button / ' .. form[1], {
      profiles = embedded,
      lines = { form[2] },
      at = '本文',
      targets = comments_only,
      hover = form[3],
    })
  end
  check('CSS slashes after button', {
    profiles = embedded,
    lines = { button .. '<style>.x{--ratio:1//2;content:"本文";', '}</style>' },
    at = '本文',
    targets = comments_only,
  })
  check('JavaScript comment after CR following button', {
    profiles = embedded,
    lines = { button .. '<script>let x=1; x\r--> "本文"</script>' },
    at = '本文',
    targets = { comment = false, string = true },
  })
  for _, profile in ipairs(embedded) do
    it('keeps embedded hover within its original prefix / ' .. profile, function()
      local style = '<style>/* beside */</style>'
      check_reuse(profile, '<p>前</p>', {
        '<script>/* first */</script>',
        '<div>' .. style .. button .. '</div>',
        '<script>/* later */</script>',
        '<!-- last -->',
      }, function(lookup)
        lookup(68, 5, 'last')
        lookup(67, 11, nil, true)
        lookup(66, 15, nil, true)
        lookup(65, 11, 'first', true)
        api.nvim_buf_set_lines(buf, 65, 66, false, { style })
        lookup(67, 11, 'later')
      end)
    end)
  end
  check('CSS string', {
    profiles = embedded,
    lines = { '<style>p { content: "sample"; }</style>' },
    at = 'sample',
    hover = 'sample',
  })
  check('disabled embedded comment', {
    profiles = embedded,
    lines = injected,
    at = 'note',
    targets = { comment = false, string = true },
  })
  check('missing HTML injection', {
    profiles = { 'standalone' },
    lines = injected,
    at = 'note',
  })
  check('fragmented script', {
    profiles = embedded,
    lines = { '<script>const s = "<?php ?>/* sample */";</script>' },
    at = 'sample',
  })
  check('invalid opening tag', {
    profiles = { 'native', 'missing' },
    lines = { '<?phpX // sample' },
    at = 'sample',
  })
  check('mixed markup without parser', {
    profiles = { 'missing' },
    lines = { '<?php ?>', '<script>const x="off // sample"; code();</script>' },
    row = 2,
    at = 'code',
  })
  check(
    'failed parse',
    { profiles = { 'parse failure' }, lines = { '<?php // note' }, at = 'note' }
  )

  local both = { 'native', 'missing' }
  check('disabled comment containing quotes', {
    profiles = both,
    lines = { '<?php // "sample"' },
    at = 'sample',
    targets = { comment = false, string = true },
  })
  check('disabled string containing slashes', {
    profiles = both,
    lines = { '<?php $s="off // sample";' },
    at = 'sample',
    targets = { comment = true, string = false },
  })
  check(
    'between quoted strings',
    { profiles = both, lines = { [[<?php $x = 'a"'; $code = 1; $y = '"b';]] }, at = 'code' }
  )
  check(
    'simple quoted string',
    { profiles = both, lines = { [[<?php $s = 'sample';]] }, at = 'sample', hover = 'sample' }
  )
  check('multiline string', {
    profiles = both,
    lines = { '<?php $s="a', 'https://sample"; $code = 1;' },
    row = 2,
    at = 'code',
  })
  check('after multiline string', {
    profiles = both,
    lines = { '<?php $s="a', 'text";', '// note' },
    row = 3,
    at = 'note',
    hover = 'note',
    immersive = 'note',
  })
  check('after block terminator', {
    profiles = both,
    lines = { '<?php /* first', 'text// sample */ $code = 1;' },
    row = 2,
    at = 'code',
    immersive = 'first\ntext// sample',
  })
  check('empty trailing comment', {
    profiles = both,
    lines = { '<?php /* note */ //' },
    at = 'note',
    hover = 'note',
    immersive = 'note',
  })
  check('Markdown PHP block', {
    ft = 'markdown',
    lines = { '```php', '<?php /* first', 'second */', '```' },
    row = 3,
    at = 'second',
    hover = 'first\nsecond',
    immersive = 'first\nsecond',
  })
  check(
    'Markdown outside PHP tags',
    { ft = 'markdown', lines = { '```php', '<?php ?>// sample', '```' }, row = 2, at = 'sample' }
  )
end)
