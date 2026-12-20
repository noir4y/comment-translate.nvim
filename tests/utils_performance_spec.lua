describe('whitespace processing cost', function()
  it('does not backtrack across a long run of interior spaces', function()
    local utils = require('comment-translate.utils')
    local body = '前' .. string.rep(' ', 40000) .. '後'
    local input = '  ' .. body .. '  '

    local started = os.clock()
    local trimmed = utils.trim(input)
    local empty = utils.is_empty(input)
    local elapsed = os.clock() - started

    assert.is_true(trimmed == body)
    assert.is_false(empty)
    -- CPU time avoids depending on scheduling latency on shared CI runners.
    -- Allow ample headroom for a linear scan of a 40 KB synthetic input.
    assert.is_true(
      elapsed < 0.5,
      'Whitespace processing exceeded 500 ms of CPU time; avoid backtracking over interior spaces'
    )
  end)
end)
