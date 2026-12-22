describe('PHP hover projection reuse', function()
  if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
    pending('Requires the pinned queries from make test-real-parsers')
    return
  end
  local check = dofile('tests/request_matrix.lua')
  local trees = require('vim.treesitter.languagetree')
  local query = require('vim.treesitter.query')
  local parser = require('comment-translate.parser')
  local commands = require('comment-translate.commands')
  local new, created = trees.new, 0
  local stopped_gc

  before_each(function()
    created = 0
    -- 0.10 can drop the query.get memoization entry on any GC cycle. Exercise
    -- repeated calls with stable queries, then explicitly collect below.
    stopped_gc = vim.fn.has('nvim-0.11') == 0 and collectgarbage('isrunning')
    if stopped_gc then
      collectgarbage('stop')
    end
    trees.new = function(bufnr, lang, ...)
      if lang == 'html' then
        created = created + 1
      end
      return new(bufnr, lang, ...)
    end
  end)

  after_each(function()
    trees.new = new
    if stopped_gc then
      collectgarbage('restart')
    end
  end)

  local branch = '<?php if ($a): ?><b>a</b><?php else: ?><i>b</i><?php endif; ?>'
  local profiles = { 'native', 'separate' }
  local targets = { comment = true, string = false }
  check({
    name = 'rechecks eligible and disabled targets across sixteen warm paths',
    lines = { branch:rep(4), '<!-- sample --><!-- 隣 -->' },
    row = 2,
    at = 'sample',
    profiles = profiles,
    flows = { 'manual' },
    targets = targets,
    expect = function()
      assert.is_true(created > 0)
      created = 0
      vim.api.nvim_win_set_cursor(0, { 2, 6 })
      assert.is_true(parser.get_text_at_cursor() == 'sample')
      vim.api.nvim_win_set_cursor(0, { 2, #'<!-- sample --><!-- ' })
      assert.is_true(parser.get_text_at_cursor() == '隣')
      require('comment-translate.config').config.targets.comment = false
      commands.hover_translate()
      assert.equals(0, created, 'Unexpected HTML reparses on cursor movement')
      return 'sample'
    end,
  })

  check({
    name = 'switches ownership when the cursor moves to a different branch',
    lines = { '<?php if ($a): ?><!-- sample --><?php else: ?>', '<!-- other --><?php endif; ?>' },
    at = 'sample',
    profiles = profiles,
    flows = { 'manual' },
    targets = targets,
    expect = function()
      vim.api.nvim_win_set_cursor(0, { 2, 5 })
      assert.is_true(parser.get_text_at_cursor() == 'other')
      return 'sample'
    end,
  })

  check({
    name = 'rechecks paths after an equal-width edit changes one arm to literal text',
    lines = { '<?php if ($a): ?><label><?php else: ?></label><?php endif; ?>', '<!-- sample -->' },
    row = 2,
    at = 'sample',
    profiles = profiles,
    flows = { 'manual' },
    targets = targets,
    expect = function()
      vim.api.nvim_buf_set_lines(0, 0, 1, false, {
        '<?php if ($a): ?><title><?php else: ?></title><?php endif; ?>',
      })
      collectgarbage('collect')
      commands.hover_translate()
      created = 0
      vim.api.nvim_win_set_cursor(0, { 2, 6 })
      commands.hover_translate()
      assert.equals(0, created, 'Unexpected HTML reparses on withheld text')
      return 'sample'
    end,
  })

  for _, profile in ipairs(profiles) do
    check({
      name = 'withholds a previously verified JavaScript comment after removing injections',
      lines = {
        profile == 'native' and branch or '<p>text</p><?php ?>',
        '<script>/* sample */</script>',
      },
      row = 2,
      at = 'sample',
      profiles = { profile },
      flows = { 'manual' },
      targets = targets,
      expect = function()
        local get = query.get
        query.get = function(lang, name)
          if lang == 'javascript' and name == 'injections' then
            error('Unavailable nested query')
          end
          return get(lang, name)
        end
        commands.hover_translate()
        query.get = get
        assert.is_true(parser.get_text_at_cursor() == 'sample')
        query.get = function(lang, name)
          if lang == 'html' and name == 'injections' then
            return query.parse('html', '')
          end
          return get(lang, name)
        end
        commands.hover_translate()
        return 'sample'
      end,
    })
  end
end)
