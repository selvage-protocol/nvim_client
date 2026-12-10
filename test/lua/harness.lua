-- The harness every suite in this directory shares: one assertion counter, the
-- stub companion, notice capture, and the small readers over what a stub
-- recorded. Loaded by path from the working directory, which is the checkout
-- root in every run (`scripts/test-lua.sh` and the flake checks both run from
-- it). `installed.lua` is the exception: it runs from the built package, where
-- this file is not present, and keeps its own copy of `check`.

local harness = { failures = 0 }

--- Counts one assertion, and the failures down to the exit code at `finish`.
function harness.check(name, got, want)
  if got == want then
    print('ok   ' .. name)
  else
    harness.failures = harness.failures + 1
    print(('FAIL %s\n  got  %s\n  want %s'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

--- Prints the verdict and exits: 0 when nothing failed, 1 otherwise.
function harness.finish()
  print(harness.failures == 0 and 'ALL OK' or (harness.failures .. ' FAILED'))
  os.exit(harness.failures == 0 and 0 or 1)
end

--- Replaces the companion with one that records what it is asked to send and answers
--- nothing, so that a test can say what a session did without a process on the other end
--- of a pipe. Returns the sent messages and a function reading the handlers given.
function harness.stub_companion()
  local sent = {}
  local handlers = nil
  package.loaded['selvage.companion'] = {
    start = function(given)
      handlers = given
      return {
        send = function(_, message)
          sent[#sent + 1] = message
        end,
        stop = function() end,
      }
    end,
  }
  return sent, function()
    return handlers
  end
end

--- Captures every `vim.notify` call as `{ message, level }` in a list, and returns
--- the list and the notify that was replaced, to put back at the end.
function harness.capture_notices()
  local notices = {}
  local notify = vim.notify
  vim.notify = function(message, level)
    notices[#notices + 1] = { message = message, level = level }
  end
  return notices, notify
end

--- The first notice since `from` whose message contains `needle`, or nil.
function harness.said_since(notices, from, needle)
  for index = from + 1, #notices do
    if notices[index].message:find(needle, 1, true) ~= nil then
      return notices[index].message
    end
  end
  return nil
end

--- How many of `sent` carry `type == kind`.
function harness.count_type(sent, kind)
  local count = 0
  for _, message in ipairs(sent) do
    if message.type == kind then
      count = count + 1
    end
  end
  return count
end

--- The last of `sent` carrying `type == kind`, or nil.
function harness.last_of(sent, kind)
  for index = #sent, 1, -1 do
    if sent[index].type == kind then
      return sent[index]
    end
  end
  return nil
end

--- A buffer's whole text, lines joined with newlines.
function harness.buffer_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, true), '\n')
end

return harness
