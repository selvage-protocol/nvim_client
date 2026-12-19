-- A shared buffer: the translation between Neovim's byte positions and the companion's
-- UTF-16 offsets, in both directions.
--
-- The document's text is the buffer's lines joined by `\n`, byte for byte what the room
-- holds: one newline between lines and none after the last, so a buffer whose last line is
-- empty ends in a newline and a buffer of one empty line is the empty string. A shadow of the
-- lines is kept because
-- `on_bytes` reports what was removed as a range, not as text: the removed text is already gone
-- from the buffer by the time the callback runs, and its length in UTF-16 units cannot be
-- recovered from a buffer that no longer has it.

local utf16 = require('selvage.utf16')
local mirror = require('selvage.mirror')

local api = vim.api

local Document = {}
Document.__index = Document

-- The shadow's rows partitioned in order into blocks of about 256 rows each. Each block
-- records its row count and the sum of `len16 + 1` over its rows, so a prefix sum walks
-- whole blocks and then the rows of one block, and a position search does the same by
-- weight. A reshape rebuilds only the blocks its span covers, from the rows the span then
-- holds, because the blocks before and after the span keep their rows, their counts and
-- their weights.
local BLOCK_ROWS = 256
local BLOCK_HALF = math.floor(BLOCK_ROWS / 2)

local function build_blocks(len16)
  local sizes, weights = {}, {}
  local weight_sum = 0
  local count = #len16
  local first = 1
  while first <= count do
    local last = first + BLOCK_ROWS - 1
    if last >= count or count - last < BLOCK_HALF then
      last = count
    end
    local weight = 0
    for index = first, last do
      weight = weight + len16[index] + 1
    end
    sizes[#sizes + 1] = last - first + 1
    weights[#weights + 1] = weight
    weight_sum = weight_sum + weight
    first = last + 1
  end
  return sizes, weights, weight_sum
end

--- The block holding the 1-based row `pos`, and how many rows sit in blocks before it.
local function block_at(sizes, pos)
  local before = 0
  for block = 1, #sizes do
    if pos <= before + sizes[block] then
      return block, before
    end
    before = before + sizes[block]
  end
  return #sizes + 1, before
end

--- @param path string the room path this buffer is shared under
--- @param send fun(message: table)
function Document.new(bufnr, path, send)
  local self = setmetatable({
    bufnr = bufnr,
    path = path,
    send = send,
    lines = api.nvim_buf_get_lines(bufnr, 0, -1, true),
    len16 = {},
    -- The offset one past the last row, kept current so a long document's end is O(1).
    prefix_end = 0,
    -- Counted the same way the companion counts it: one for a local change, one for an applied
    -- remote edit. An `applyEdit` carrying any other number was computed against a buffer this
    -- one has moved on from.
    version = 0,
    -- A remote edit changes the buffer too, and that change is not news for the room.
    applying = false,
    detached = false,
    -- Whether the person has typed changes no write has saved yet. Set when a local change is
    -- reported, cleared when the buffer is written (by the person or by `save`). A room edit
    -- never clears it: applying one sets the buffer's `modified` flag too, and this flag is
    -- what tells the session the buffer holds unsaved work of the person's own.
    dirty = vim.bo[bufnr].modified,
    -- Set once the buffer's text stops being valid UTF-8: the document is not shared from
    -- then on, and the shadow is kept equal to the buffer so offsets stay honest.
    unshareable = false,
    -- `modifiable` as the session took it, or nil while the flag is the person's own. See
    -- `set_read_only`: a `viewer`'s buffer has to refuse a keystroke and still take the room's
    -- text, and one flag cannot do both without knowing which of the two a write is.
    held_modifiable = nil,
  }, Document)
  self.len16 = utf16.lengths(self.lines)
  self.blk_size, self.blk_wt, self.prefix_end = build_blocks(self.len16)
  return self
end

--- The document's whole text, as the companion counts it: the buffer's lines joined by
--- `\n`, byte for byte what the room holds.
function Document:text()
  return table.concat(self.lines, '\n')
end

--- The line at a 0-based row. `on_bytes` addresses the row after the last one — the end of
--- the document — and there is no line there.
function Document:line(row)
  return self.lines[row + 1] or ''
end

--- The UTF-16 offset the row `row` (0-based) starts at.
function Document:prefix(row)
  if row >= #self.lines then
    return self.prefix_end
  end
  local sizes, weights, len16 = self.blk_size, self.blk_wt, self.len16
  local offset = 0
  local remaining = row
  for block = 1, #sizes do
    local size = sizes[block]
    if remaining < size then
      local before = row - remaining
      for index = before + 1, row do
        offset = offset + len16[index] + 1
      end
      return offset
    end
    offset = offset + weights[block]
    remaining = remaining - size
  end
  return offset
end

--- The offsets at two rows in one traversal. `on_bytes` needs both ends of a change on every
--- keystroke, and the second end is the first plus the rows between them, which a change
--- in one row makes empty.
function Document:prefix_pair(first, last)
  if first == last then
    local offset = self:prefix(first)
    return offset, offset
  end
  local first_at = self:prefix(first)
  if last >= #self.lines then
    return first_at, self.prefix_end
  end
  local offset = first_at
  for index = first + 1, last do
    offset = offset + self.len16[index] + 1
  end
  return first_at, offset
end

--- The (0-based row, byte column) a UTF-16 offset lands on.
function Document:position(offset)
  local sizes, weights, len16, lines = self.blk_size, self.blk_wt, self.len16, self.lines
  local seen = 0
  local before = 0
  for block = 1, #sizes do
    local size = sizes[block]
    if offset < seen + weights[block] then
      for index = before + 1, before + size do
        local length = len16[index]
        if offset <= seen + length then
          return index - 1, utf16.to_byte(lines[index], offset - seen)
        end
        seen = seen + length + 1
      end
      -- Reached only by an offset between two integers at a block boundary, which no
      -- caller produces. The walk continues at the next block as the row walk would.
    else
      seen = seen + weights[block]
    end
    before = before + size
  end
  -- Past the end of the text. A buffer holds lines, so there is no position after the last one
  -- to address; the end of the last line is the closest thing that exists.
  local last = #lines
  if last == 0 then
    return 0, 0
  end
  return last - 1, #lines[last]
end

--- The UTF-16 offset of a (0-based row, byte column). The inverse of `position`, and where the
--- caret is turned into what the room's offsets count.
function Document:offset(row, col)
  return self:prefix(row) + utf16.of_byte(self:line(row), col)
end

--- Replaces the shadow's rows `[first, last]` (0-based, inclusive) with `replacement`.
function Document:reshadow(first, last, replacement)
  local lines, len16 = self.lines, self.len16
  local sizes, weights = self.blk_size, self.blk_wt
  local count = #lines
  local added = #replacement
  local replacement_lengths = utf16.lengths(replacement)
  local removed = math.max(0, math.min(last + 1, count) - first)
  local shift = added - removed

  -- The blocks the splice spans, in the rows before it lands. After the splice the span is
  -- rebuilt from the rows it then holds. Blocks outside it keep their rows and their
  -- weights, wherever the splice shifted them.
  local span_first, span_last, region_first, region_last
  if count == 0 then
    span_first, span_last, region_first, region_last = 1, 0, 1, 0
  else
    local before_first
    span_first, before_first = block_at(sizes, math.min(first + 1, count))
    region_first = before_first + 1
    if removed > 0 then
      local before_last
      span_last, before_last = block_at(sizes, first + removed)
      region_last = before_last + sizes[span_last]
    else
      span_last = span_first
      region_last = before_first + sizes[span_first]
    end
  end

  local removed_units = 0
  for index = first + 1, first + removed do
    removed_units = removed_units + len16[index]
  end
  -- Only the rows after the replacement move. A same-size edit moves none of them.
  if shift ~= 0 then
    local tail = last + 2
    if tail <= count then
      table.move(lines, tail, count, tail + shift, lines)
      table.move(len16, tail, count, tail + shift, len16)
    end
    if shift < 0 then
      for index = count + shift + 1, count do
        lines[index] = nil
        len16[index] = nil
      end
    end
  end

  local added_units = 0
  for index = 1, added do
    lines[first + index] = replacement[index]
    len16[first + index] = replacement_lengths[index]
    added_units = added_units + replacement_lengths[index]
  end
  self.prefix_end = self.prefix_end - removed_units - removed + added_units + added

  if removed > 0 or added > 0 then
    local span_count = span_last - span_first + 1
    if span_count > 0 then
      table.move(sizes, span_last + 1, #sizes, span_first, sizes)
      table.move(weights, span_last + 1, #weights, span_first, weights)
      for index = #sizes - span_count + 1, #sizes do
        sizes[index] = nil
        weights[index] = nil
      end
    end
    local region_end = region_first + (region_last - region_first + 1) + shift - 1
    local chunk_sizes, chunk_weights = {}, {}
    local row = region_first
    while row <= region_end do
      local chunk_last = row + BLOCK_ROWS - 1
      if chunk_last >= region_end or region_end - chunk_last < BLOCK_HALF then
        chunk_last = region_end
      end
      local weight = 0
      for index = row, chunk_last do
        weight = weight + len16[index] + 1
      end
      chunk_sizes[#chunk_sizes + 1] = chunk_last - row + 1
      chunk_weights[#chunk_weights + 1] = weight
      row = chunk_last + 1
    end
    local chunks = #chunk_sizes
    if chunks > 0 then
      table.move(sizes, span_first, #sizes, span_first + chunks, sizes)
      table.move(weights, span_first, #weights, span_first + chunks, weights)
      for index = 1, chunks do
        sizes[span_first + index - 1] = chunk_sizes[index]
        weights[span_first + index - 1] = chunk_weights[index]
      end
    end
  end
    -- A splice can leave the rebuilt span as a small block beside full ones, and repeated
    -- split-and-shrink edits would grow the block count while the row count stays put, so
    -- every walk would step over more blocks than the rows justify. Past a small margin
    -- over the count a fresh partitioning would have, partition the shadow again.
    local ideal = math.floor((#lines + BLOCK_ROWS - 1) / BLOCK_ROWS)
    if #sizes > ideal + 8 then
      self.blk_size, self.blk_wt = build_blocks(len16)
    end
end

--- Makes this document the room's to write and not the person's, or gives it back.
---
--- `§13.9`: a `viewer` may read the room's documents and publishes none of its own content, so a
--- buffer that accepted a keystroke would hold text the room never received — worse than a
--- refusal. `modifiable` is that refusal, made by the editor rather than by a plugin hook. The same
--- section says what a viewer *receives* is not refused, so `apply` writes through this flag: the
--- two are one mechanism here, and this is what tells `apply` that the flag is the session's.
---
--- What the buffer had is remembered, because the option is not this plugin's: a session that set it
--- back to `true` would hand a person a buffer they had deliberately made uneditable.
--- @param held boolean
function Document:set_read_only(held)
  if self.detached or not api.nvim_buf_is_valid(self.bufnr) then
    return
  end
  if held then
    if self.held_modifiable == nil then
      self.held_modifiable = vim.bo[self.bufnr].modifiable
    end
    vim.bo[self.bufnr].modifiable = false
  elseif self.held_modifiable ~= nil then
    local was = self.held_modifiable
    self.held_modifiable = nil
    vim.bo[self.bufnr].modifiable = was
  end
end

--- Applies a remote edit. Returns whether the buffer now holds it.
function Document:apply(edit)
  if self.detached or not api.nvim_buf_is_valid(self.bufnr) then
    return false
  end
  -- An unshareable document's buffer no longer holds the room's text: the room's offsets
  -- would land shifted by the bytes it never received. Refused, so the companion re-derives
  -- instead of being told an edit landed where it did not.
  if self.unshareable then
    return false
  end
  -- The range was computed against a version of this document; a local change has reached the
  -- companion since, and applying the range now would land it on text it was not computed from.
  if edit.version ~= self.version then
    return false
  end
  -- A malformed range is refused: a negative start or an end before the start cannot have
  -- been computed against this text. An end past the text clamps in `position` below, as it
  -- has always done for a buffer whose last newline the room counts differently.
  if edit.start < 0 or edit['end'] < edit.start then
    return false
  end
  -- The range counts the document's text, whose lines are the buffer's: a text ending in a
  -- newline ends in an empty last line, and one without ends in its last line of content.
  -- Either way the range lands on rows the lines API addresses, so it is mapped and written
  -- as it stands.
  local first, first_col = self:position(edit.start)
  local last, last_col = self:position(edit['end'])
  local replacement = vim.split(edit.text, '\n', { plain = true })
  -- The room's own text is not a keystroke: where this session took `modifiable` away for a
  -- viewer, the write goes through it and the flag is set again straight after. A buffer whose flag
  -- is the person's own is left as it is, and a write it refuses is reported below.
  local held = self.held_modifiable
  if held ~= nil then
    vim.bo[self.bufnr].modifiable = true
  end
  -- An undo boundary first, so one `u` by the person reverts this room edit alone. Without
  -- it, consecutive `nvim_buf_set_text` calls (theirs and the person's typing) share one undo
  -- block, and a single undo reverts a peer's edit together with the person's own keystrokes,
  -- publishing both reverts to the room as if the person had typed them.
  local undolevels = vim.bo[self.bufnr].undolevels
  vim.bo[self.bufnr].undolevels = undolevels
  self.applying = true
  local ok, err = pcall(
    api.nvim_buf_set_text,
    self.bufnr,
    first,
    first_col,
    last,
    last_col,
    replacement
  )
  self.applying = false
  if held ~= nil then
    vim.bo[self.bufnr].modifiable = false
  end
  if not ok then
    vim.notify('selvage: could not apply an edit to ' .. self.path .. ': ' .. tostring(err), vim.log.levels.WARN)
    return false
  end
  self:reshadow(first, last, api.nvim_buf_get_lines(self.bufnr, first, first + #replacement, true))
  self.version = self.version + 1
  return true
end

--- Writes a buffer into the mirror at the room's exact text bytes.
---
--- The buffer's lines are the room's text joined by newlines, so a text ending in a newline
--- has an empty last line. `:write` would normally add a newline after that empty line as
--- well, so the write runs without an end-of-line and with Unix line endings and UTF-8,
--- writing the buffer's lines exactly as the text holds them. The buffer's own options are
--- put back after the write, including on failure. Forcing the encoding and format through
--- the write command covers the buffer's current options without changing them.
---
--- @param bufnr integer
local function write_mirror(bufnr)
  local options = { endofline = false, fixendofline = false, bomb = false }
  local previous = {}
  for option in pairs(options) do
    previous[option] = api.nvim_get_option_value(option, { buf = bufnr })
  end
  local ok, err = pcall(function()
    for option, value in pairs(options) do
      api.nvim_set_option_value(option, value, { buf = bufnr })
    end
    api.nvim_buf_call(bufnr, function()
      vim.cmd('silent noautocmd write ++ff=unix ++enc=utf-8')
    end)
  end)
  for option, value in pairs(previous) do
    pcall(api.nvim_set_option_value, option, value, { buf = bufnr })
  end
  if not ok then
    error(err)
  end
end

--- Writes the buffer, if it is one that has somewhere to be written.
---
--- A guest's document has a file when the room's grant named its path — the mirror — and the save
--- is what writes the buffer into it, which is also what makes the file fetched for anything that
--- reads the filesystem rather than this editor. What it writes is the buffer's text, which is
--- the room's text once the room's edits have been applied to it. A `selvage://` document has
--- nowhere to be written; the call is still made, because that is what the companion's save
--- policy asks for.
---
--- A directory removed under the file is put back first: the text is the room's already, the file
--- is only a cache of it, and a `:w` that answered `E212` would leave the person with an error and
--- a modified buffer.
--- @param settled boolean|nil the buffer holds the room's text, so writing it counts as fetched
function Document:save(settled)
  if self.detached or not api.nvim_buf_is_valid(self.bufnr) then
    return false
  end
  if vim.bo[self.bufnr].buftype ~= '' then
    return true
  end
  local name = api.nvim_buf_get_name(self.bufnr)
  mirror.ensure_parent(name)
  local mirrored = mirror.room_path(name) ~= nil
  local ok = pcall(function()
    if mirrored then
      write_mirror(self.bufnr)
    else
      api.nvim_buf_call(self.bufnr, function()
        vim.cmd('silent noautocmd write')
      end)
    end
  end)
  if ok then
    self.dirty = false
    -- A write of an empty buffer over an empty placeholder proves nothing about the room:
    -- an empty placeholder and an empty room document look exactly alike, so a `:w` before
    -- the room's text arrives must not mark the path fetched, or the fetch claims files the
    -- filesystem sees as empty. The save the room settles on marks regardless: the room's
    -- text is in the buffer because the room put it there, even when it is empty.
    local text = table.concat(api.nvim_buf_get_lines(self.bufnr, 0, -1, true), '\n')
    if settled or text ~= '' or mirror.written(self.path) then
      mirror.wrote(self.path)
    end
  end
  return ok
end

--- Starts reporting this buffer's changes.
function Document:attach()
  -- The person's own `:w` on this buffer puts a file behind the path, which the room's autosave
  -- must not later recreate after a delete. The room's own writes go through `Document:save` with
  -- `noautocmd`, so they never reach this: what fires here is the person's write alone.
  self.write_group = api.nvim_create_augroup('SelvageWrite' .. self.bufnr, { clear = true })
  -- The file this buffer was registered under, as a full path, read once: a name read back at
  -- each write would be one a rename had since moved, and this is the registration.
  self.file = vim.fn.fnamemodify(api.nvim_buf_get_name(self.bufnr), ':p')
  api.nvim_create_autocmd('BufWritePost', {
    group = self.write_group,
    buffer = self.bufnr,
    callback = function(event)
      -- `:write other-name` writes this buffer to a file that is not the one the path was
      -- registered at and leaves the buffer's own name as it was: the destination the write
      -- names, not the buffer, is what says whether the folder now holds the shared file. The
      -- comparison is lexical; it reads no file and follows no link.
      if vim.fn.fnamemodify(event.file, ':p') ~= self.file then
        return
      end
      self.dirty = false
      self.send({ type = 'wrote', path = self.path })
    end,
  })
  local ok = api.nvim_buf_attach(self.bufnr, false, {
    on_bytes = function(...)
      return self:on_bytes(...)
    end,
    on_detach = function()
      self.detached = true
    end,
    on_reload = function()
      -- The file changed underneath the buffer. The shadow is no longer the buffer's text and
      -- the next range would be computed from the wrong one; re-reading it is what keeps the
      -- offsets meaning what they say, and the companion's own comparison publishes whatever
      -- the reload changed.
      self:resync()
    end,
  })
  return ok
end

--- Stops reporting this buffer's changes. A session that has ended must not leave an
--- `on_bytes` behind: the buffer outlives the companion, and the callback it would keep
--- calling has nothing left to send to.
---
--- What ends this document's callbacks is Neovim's own `api-lua-detach`: `on_bytes` returning
--- `true` detaches every callback the one `nvim_buf_attach` call it made registered, and leaves
--- a formatter's or a diagnostics plugin's own attach alone. It lands on the buffer change that
--- returns it, so until then the flag is what keeps this document quiet. There is nothing to
--- call in its place: `nvim_buf_detach` is RPC-only, acts on a channel's buffer updates, and
--- is not in the Lua API at all.
function Document:detach()
  if self.detached then
    return
  end
  self.detached = true
  if self.write_group ~= nil then
    pcall(api.nvim_del_augroup_by_id, self.write_group)
    self.write_group = nil
  end
end

--- Says, once when a document stops being shareable, that its text is not valid UTF-8.
--- Scheduled: an ERROR notify inside `on_bytes` raises into the editing call that triggered
--- it, reporting the person's own paste as failed.
local function say_unshareable(document)
  vim.schedule(function()
    vim.notify(
      'selvage: ' .. document.path .. ' is not valid UTF-8, so it is not shared.',
      vim.log.levels.ERROR
    )
  end)
end
--- Re-reads the buffer into the shadow and publishes the whole document as one change.
function Document:resync()
  if self.detached or not api.nvim_buf_is_valid(self.bufnr) then
    return
  end
  local previous_end = self.prefix_end == 0 and 0 or self.prefix_end - 1
  self.lines = api.nvim_buf_get_lines(self.bufnr, 0, -1, true)
  self.len16 = utf16.lengths(self.lines)
  self.blk_size, self.blk_wt, self.prefix_end = build_blocks(self.len16)
  -- The whole-buffer publish carries the same gate as a keystroke: invalid UTF-8 would reach
  -- the room as U+FFFD here too. The shadow is already re-read; nothing is sent.
  if not utf16.valid(self:text()) then
    if not self.unshareable then
      self.unshareable = true
      say_unshareable(self)
    end
    return
  end
  self.version = self.version + 1
  self.send({
    type = 'change',
    path = self.path,
    start = 0,
    ['end'] = previous_end,
    text = self:text(),
  })
end

--- Publishes a local change as a range of the text's own offsets.
---
--- The buffer's positions count a newline after every row, its last one included, and the text's
--- do not: a change that reaches the row past the last line ends at the end of the text, and the
--- newline a buffer keeps after its last line is the buffer's rather than the room's.
function Document:on_bytes(
  _,
  _,
  _,
  start_row,
  start_col,
  _,
  old_row_count,
  old_end_col,
  _,
  new_row_count,
  new_end_col,
  new_byte_count
)
  if self.detached then
    return true
  end
  if self.applying then
    return
  end
  -- The end columns are relative to the start when the change stayed on one row, and absolute
  -- when it did not.
  local old_end_row = start_row + old_row_count
  local old_end = old_row_count == 0 and start_col + old_end_col or old_end_col
  local new_end_row = start_row + new_row_count
  local new_end = new_row_count == 0 and start_col + new_end_col or new_end_col

  local count = #self.lines
  local new_count = api.nvim_buf_line_count(self.bufnr)

  -- The rows the change now spans. The last of them can be the row past the buffer's end —
  -- an edit that appended a line ends there — which holds no line but does bound the text.
  local rows = api.nvim_buf_get_lines(self.bufnr, start_row, new_end_row + 1, false)
  local spanned = vim.list_slice(rows)
  for _ = #spanned, new_end_row - start_row do
    spanned[#spanned + 1] = ''
  end

  local text
  if #spanned == 1 then
    text = spanned[1]:sub(start_col + 1, new_end)
  else
    local parts = { spanned[1]:sub(start_col + 1) }
    for index = 2, #spanned - 1 do
      parts[#parts + 1] = spanned[index]
    end
    parts[#parts + 1] = spanned[#spanned]:sub(1, new_end)
    text = table.concat(parts, '\n')
  end

  -- A change ending at column 0 of the row past the last one ends after a newline the text does
  -- not have. A buffer keeps one after its last line; the text, which is the lines joined, has
  -- none there, and the join above put that newline at the back rather than between two rows.
  if new_end_col == 0 and new_end_row >= new_count then
    if text:byte(-1) == 10 then text = text:sub(1, -2) end
  end

  -- The change's range in the offsets the text counts. A buffer counts a newline after every
  -- row, its last one included, and the text has none after its last: the row past the last is
  -- one unit past the end of the text, and every position at or past it is that end.
  local past_end = self:prefix(count) - 1
  local start_prefix, end_prefix = self:prefix_pair(start_row, old_end_row)
  local start_at = start_row >= count and past_end + 1
    or start_prefix + utf16.of_byte(self:line(start_row), start_col)
  local end_at = old_end_row >= count and past_end + 1
    or end_prefix + utf16.of_byte(self:line(old_end_row), old_end)

  local from = math.min(start_at, past_end)
  local to = math.min(end_at, past_end)

  -- A change that reaches past the end of the text and brings nothing took the row past the
  -- last line with it, and the newline before that row is the text's own last unit: the text
  -- the change produces ends one unit earlier than the row the range names.
  if end_at > past_end and new_byte_count == 0 then
    from = math.max(from - 1, 0)
  end

  -- A change starting past the last line starts a new one: the newline it starts after is not
  -- in the text, so the change brings it, in front.
  if start_at > past_end then
    text = '\n' .. text
  end

  -- Text that is not valid UTF-8 is not shared: the companion reads its input as UTF-8, so
  -- the byte would reach the room as U+FFFD while the buffer keeps the original, and the two
  -- texts would differ forever at matching versions. Once this document holds such a byte it
  -- stops being shared: the shadow is re-read whole so offsets stay honest, nothing is sent
  -- and the version does not move.
  if self.unshareable or not utf16.valid(text) then
    local whole = table.concat(api.nvim_buf_get_lines(self.bufnr, 0, -1, true), '\n')
    if utf16.valid(whole) then
      -- Valid again (the offending byte was deleted): leave the latch by publishing the
      -- whole text, since the deltas made while latched were never sent.
      self.unshareable = false
      self.dirty = true
      self:resync()
      return
    end
    if not self.unshareable then
      self.unshareable = true
      say_unshareable(self)
    end
    self.lines = api.nvim_buf_get_lines(self.bufnr, 0, -1, true)
    self.len16 = utf16.lengths(self.lines)
    self.blk_size, self.blk_wt, self.prefix_end = build_blocks(self.len16)
    self.dirty = true
    return
  end
  self:reshadow(start_row, old_end_row, rows)
  self.dirty = true
  self.version = self.version + 1
  self.send({ type = 'change', path = self.path, start = from, ['end'] = to, text = text })
end

return Document
