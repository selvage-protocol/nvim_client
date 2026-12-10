-- What one keystroke's offset arithmetic costs at the far end of a large shadow.
--
--   nvim --headless -l scripts/bench-offsets.lua [lines]
--
-- Every shape below is asked at the last row of a 20 000 line document, the end a log file,
-- a generated file or an appended note puts the caret at. The first four are the walks an
-- `on_bytes` report, a caret publish and a remote edit each pay per change: `prefix_pair`
-- for the range of a local edit, `offset` for the caret, and `position` twice for a remote
-- edit (once per end). The last is the guard that the shadow rebuild itself did not get
-- slower while the walks went away.
--
-- Nothing here asserts a time: a millisecond bound is not a test. The figures are `os.clock`
-- CPU time, the cheapest of five runs. Each run repeats its shape 2 000 times, so a single
-- call's clock noise does not decide the figure, and the reported milliseconds are for the
-- whole batch.
--
-- Not run by `scripts/test-lua.sh` or by the flake's `lua` check. The ratio guards in
-- `test/lua/document.lua` are the part that runs everywhere.

vim.opt.runtimepath:prepend(vim.fn.getcwd())

local Document = require('selvage.document')

local count = tonumber(_G.arg and _G.arg[1]) or 20000
if count < 2 then
  error('bench-offsets needs at least 2 lines: it measures the last row and the one before it')
end
local reps = 5
local batch = 2000

local function buffer_of(lines)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, true, lines)
  return bufnr
end

local function lines_of(n, tag)
  local lines = {}
  for index = 1, n do
    lines[index] = tag .. ' ' .. index
  end
  return lines
end

local function cheapest(fn)
  local best = math.huge
  for _ = 1, reps do
    local started = os.clock()
    fn()
    local elapsed = os.clock() - started
    if elapsed < best then
      best = elapsed
    end
  end
  return best
end

local function report(name, seconds)
  print(('%-44s%8.3f ms'):format(name, seconds * 1000))
end

local lines = lines_of(count, 'line')
local shared = Document.new(buffer_of(lines), 'bench.txt', function() end)
local last = #shared.lines - 1
local end_offset = shared.prefix_end - 1
local sink = 0

print(('%d lines, cheapest of %d runs of %d, os.clock'):format(count, reps, batch))

report('prefix(last) batch', cheapest(function()
  for _ = 1, batch do
    sink = sink + shared:prefix(last)
  end
end))

report('prefix_pair(last-1, last) batch', cheapest(function()
  for _ = 1, batch do
    local first_at, last_at = shared:prefix_pair(last - 1, last)
    sink = sink + first_at + last_at
  end
end))

report('offset(last, end of line) batch', cheapest(function()
  local col = #shared.lines[#shared.lines]
  for _ = 1, batch do
    sink = sink + shared:offset(last, col)
  end
end))

report('position(end of text) batch', cheapest(function()
  for _ = 1, batch do
    local row, col = shared:position(end_offset)
    sink = sink + row + col
  end
end))

local rows = { 'replacement' }
report('reshadow(last, last, one row) batch', cheapest(function()
  for _ = 1, batch do
    shared:reshadow(last, last, rows)
  end
end))

print('sink', sink)
