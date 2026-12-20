-- NOTE: See https://github.com/neovim/neovim/discussions/41997
_G.MultiCursor = {}

MultiCursor.last_pattern = nil

local ns_anchor = vim.api.nvim_create_namespace("nvim.multicursor")
local ns_cursor = vim.api.nvim_create_namespace("nvim.multicursor.cursor")
local ns_visual = vim.api.nvim_create_namespace("nvim.multicursor.visual")
local ns_last = vim.api.nvim_create_namespace("nvim.multicursor.last")

MultiCursor.is_cascading = function()
  return vim.v.cascading
end

---@param buf integer
MultiCursor.is_active = function(buf)
  return #vim.api.nvim_buf_get_extmarks(buf, ns_anchor, 0, -1, { limit = 1 }) > 0
end

---@param buf integer
MultiCursor.is_follow = function(buf)
  return vim.bo[buf].follow
end

---@param buf integer
---@param enable? boolean
MultiCursor.toggle_follow = function(buf, enable)
  enable = vim.nonnil(enable, not MultiCursor.is_follow(buf))
  vim.bo[buf].follow = enable
end

---@return { n: integer, [integer]: any }
local pack_len = function(...)
  return { n = select("#", ...), ... }
end

-- NOTE: `vim._with` doesn't support yielding in an async context
---@param buf integer
---@param fn function
---@return any ...
MultiCursor.call_nofollow = function(buf, fn)
  local is_follow = MultiCursor.is_follow(buf)
  MultiCursor.toggle_follow(buf, false)
  local res = pack_len(fn())
  MultiCursor.toggle_follow(buf, is_follow)
  return unpack(res, 1, res.n)
end

---@alias OperatorMode "char"|"line"|"block"

---@param mode OperatorMode
local get_regtype = function(mode)
  return ({ char = "v", line = "V", block = "\22" })[mode] or "v"
end

-- BUG: See https://github.com/neovim/neovim/issues/42228
---@param mode OperatorMode
local get_operator = function(mode)
  local lpos, rpos = vim.fn.getpos("'["), vim.fn.getpos("']")
  local regtype = get_regtype(mode)
  local lines = vim.fn.getregion(lpos, rpos, {
    type = regtype,
    exclusive = false,
  })
  local bounds = vim.fn.getregionpos(lpos, rpos, {
    type = regtype,
    exclusive = false,
    eol = false,
    bounds = true,
  })
  local s, e = bounds[1][1], bounds[1][2]
  local rg = vim.range.extmark(0, s[2] - 1, math.max(0, s[3] - 1), e[2] - 1, e[3])
  return lines, rg
end

local is_visual = function()
  return string.match(vim.api.nvim_get_mode().mode, "[vV\22]") ~= nil
end

local get_visual = function()
  ---@type string?
  local regtype = string.match(vim.api.nvim_get_mode().mode, "[vV\22]")
  if not regtype then
    return
  end
  local vpos, cpos = vim.fn.getpos("v"), vim.fn.getpos(".")
  local lines = vim.fn.getregion(vpos, cpos, {
    type = regtype,
    exclusive = false,
  })
  local bounds = vim.fn.getregionpos(vpos, cpos, {
    type = regtype,
    exclusive = false,
    eol = false,
    bounds = true,
  })
  local s, e = bounds[1][1], bounds[#bounds][2]
  local rg = vim.range.extmark(0, s[2] - 1, math.max(0, s[3] - 1), e[2] - 1, e[3])
  return lines, rg
end

local stop_visual = function()
  local vis, vis_rg = get_visual()
  if vis then
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  return vis, vis_rg
end

---@class MultiCursor.Primary : vim.Range
---@field cursor vim.Pos
---@field visual vim.Pos
---@field is_primary boolean

---@class MultiCursor.Secondary : MultiCursor.Primary
---@field anchor_id integer  -- id:nvim.multicursor
---@field cursor_id? integer -- id:nvim.multicursor.cursor
---@field visual_id? integer -- id:nvim.multicursor.visual

---@class MultiCursor.Last : MultiCursor.Primary
---@field last_id integer -- id:nvim.multicursor.last

---@alias MultiCursor.Entry MultiCursor.Primary|MultiCursor.Secondary|MultiCursor.Last

---@param rg vim.Range
local clamp_range = function(rg)
  local buf, sr, sc, er, ec = rg.buf, rg:to_extmark()
  local end_line = vim.api.nvim_buf_get_lines(buf, er, er + 1, false)[1] or ""
  return vim.range.extmark(buf, sr, sc, er, math.min(ec, #end_line))
end

---@param rg vim.Range
local last_char_start = function(rg)
  local buf, _, _, er, ec = rg.buf, rg:to_extmark()
  local end_line = vim.api.nvim_buf_get_lines(buf, er, er + 1, false)[1] or ""
  ec = math.min(ec, #end_line)
  local col = ec > 0 and (ec - 1 + vim.str_utf_start(end_line, ec)) or 0
  return vim.pos.extmark(buf, er, col)
end

---@param buf integer
---@return MultiCursor.Primary
MultiCursor.get_primary = function(buf)
  return vim.api.nvim_buf_call(buf, function()
    local cursor = vim.pos.cursor()
    ---@type vim.Range
    local rg = vim.range(cursor, cursor) -- Collapsed
    local visual = cursor
    local _, vis_rg = get_visual()
    if vis_rg then
      rg = clamp_range(vis_rg)
      local vp = vim.fn.getpos("v")
      visual = vim.pos.mark(0, vp[2], vp[3] - 1)
    end
    local primary = rg --[[@as MultiCursor.Primary]]
    primary.cursor = cursor
    primary.visual = visual
    primary.is_primary = true
    return primary
  end)
end

---@param buf integer
---@return MultiCursor.Secondary[], MultiCursor.Primary
MultiCursor.get = function(buf)
  local extms_anchor = vim.api.nvim_buf_get_extmarks(buf, ns_anchor, 0, -1)
  local extms_cursor = vim.api.nvim_buf_get_extmarks(buf, ns_cursor, 0, -1)
  local extms_visual = vim.api.nvim_buf_get_extmarks(buf, ns_visual, 0, -1, { details = true })
  local mcursors = {}
  for i = 1, #extms_anchor do
    local a, c, v = extms_anchor[i], extms_cursor[i], extms_visual[i]
    local anchor = vim.pos.extmark(buf, a[2], a[3])
    ---@type vim.Range
    local rg = vim.range(anchor, anchor)
    local cursor, visual = anchor, anchor
    if v and c then -- Visual
      local sr, sc, er, ec = v[2], v[3], assert(v[4].end_row), assert(v[4].end_col)
      rg = clamp_range(vim.range.extmark(buf, sr, sc, er, ec))
      local visual_start = vim.pos.extmark(buf, sr, sc)
      local visual_end = last_char_start(rg)
      cursor = vim.pos.extmark(buf, c[2], c[3])
      visual = cursor == visual_start and visual_end or visual_start
    end
    local mc = rg --[[@as MultiCursor.Secondary]]
    mc.cursor = cursor
    mc.visual = visual
    mc.is_primary = false
    mc.anchor_id = a[1]
    mc.cursor_id = c and c[1]
    mc.visual_id = v and v[1]
    table.insert(mcursors, mc)
  end
  local primary = MultiCursor.get_primary(buf)
  return mcursors, primary
end

MultiCursor.util = {}

---@param ranges vim.Range[]
MultiCursor.util.sort = function(ranges)
  table.sort(ranges, function(a, b)
    -- BUG: https://github.com/neovim/neovim/issues/43170
    return a ~= b and a < b
  end)
end

---@param ranges vim.Range[]
MultiCursor.util.unique = function(ranges)
  vim.list.unique(ranges, function(rg)
    return table.concat({ rg:to_extmark() }, ":")
  end)
end

---@param is_primary boolean
---@param pos vim.Pos
MultiCursor.util.set_or_jump = function(is_primary, pos)
  if is_primary then
    vim.api.nvim_win_set_cursor(0, pos:to_cursor())
  else
    MultiCursor.set_at(pos)
  end
end

---@param buf integer
---@param unique? boolean
---@return (MultiCursor.Primary|MultiCursor.Secondary)[]
MultiCursor.get_all = function(buf, unique)
  local mcursors, primary = MultiCursor.get(buf)
  table.insert(mcursors, primary)
  if unique ~= false then
    MultiCursor.util.unique(mcursors)
  end
  MultiCursor.util.sort(mcursors)
  return mcursors
end

-- [Not used]
---@param buf integer
---@return MultiCursor.Last[]
MultiCursor.get_last = function(buf)
  local extms_last = vim.api.nvim_buf_get_extmarks(buf, ns_last, 0, -1)
  local mcursors = {}
  for i = 1, #extms_last do
    local l = extms_last[i]
    local last = vim.pos.extmark(buf, l[2], l[3])
    local mc = vim.range(last, last) --[[@as MultiCursor.Last]]
    mc.cursor = last
    mc.visual = last
    mc.is_primary = false
    mc.last_id = l[1] -- anchor_id
    table.insert(mcursors, mc)
  end
  return mcursors
end

---@param pos vim.Pos
MultiCursor.set_at = function(pos)
  local sr, sc = pos:to_extmark()
  vim.api.nvim_buf_set_extmark(pos.buf, ns_anchor, sr, sc, {})
end

---@param pos_rg vim.Pos|vim.Range
---@return vim.Range
local as_rg = function(pos_rg)
  if pos_rg.row and pos_rg.col then
    ---@cast pos_rg vim.Pos
    return vim.range(pos_rg, pos_rg)
  end
  ---@cast pos_rg vim.Range
  return pos_rg
end

---@param mc MultiCursor.Entry
MultiCursor.del_entry = function(mc)
  if mc.anchor_id then
    vim.api.nvim_buf_del_extmark(mc.buf, ns_anchor, mc.anchor_id)
  end
  if mc.cursor_id then
    vim.api.nvim_buf_del_extmark(mc.buf, ns_cursor, mc.cursor_id)
  end
  if mc.visual_id then
    vim.api.nvim_buf_del_extmark(mc.buf, ns_visual, mc.visual_id)
  end
end

---@param pos_rg vim.Pos|vim.Range
MultiCursor.del_at = function(pos_rg)
  local rg = as_rg(pos_rg)
  local mcursors = MultiCursor.get(rg.buf)
  for _, mc in ipairs(mcursors) do
    if rg == mc or rg:has(mc) then
      MultiCursor.del_entry(mc)
    end
  end
end

---@param buf integer
MultiCursor.clear = function(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns_anchor, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, ns_cursor, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, ns_visual, 0, -1)
end

---@class MultiCursor.JumpOpts
---@field count? integer
---@field pos? vim.Pos
---@field wrap? boolean
---@field last? boolean

---@param dir -1|1
---@param opts? MultiCursor.JumpOpts
MultiCursor.jump = function(dir, opts)
  opts = vim.tbl_extend("keep", opts or {}, {
    count = vim.v.count1,
    pos = vim.pos.cursor(),
    wrap = true,
    last = true,
  })
  local buf = opts.pos.buf
  if not (opts.last or MultiCursor.is_active(buf)) then
    return
  end
  MultiCursor.call_nofollow(buf, function()
    vim.api.nvim_buf_call(buf, function()
      vim.api.nvim_win_set_cursor(0, opts.pos:to_cursor())
      if opts.wrap then
        vim.cmd("norm! " .. opts.count .. (dir > 0 and "]C" or "[C"))
      else
        for _ = 1, opts.count do
          local before = vim.pos.cursor()
          vim.cmd("norm! " .. (dir > 0 and "]C" or "[C"))
          local after = vim.pos.cursor()
          if after == before then
            break
          end
          if (dir > 0 and after < before) or (dir < 0 and after > before) then
            vim.api.nvim_win_set_cursor(0, before:to_cursor())
            break
          end
        end
      end
    end)
  end)
end

MultiCursor.actions = {}

---@param val? integer|boolean
local next_follow = function(val)
  if val == 1 or val == true then
    return true
  end
  if val == 2 or val == false then
    return false
  end
  return not MultiCursor.is_follow(0)
end

---@param enable? boolean|integer
MultiCursor.actions.toggle_follow = function(enable)
  enable = next_follow(vim.nonnil(enable, vim.v.count))
  MultiCursor.toggle_follow(0, enable)
  if enable then
    MultiCursor.del_at(vim.pos.cursor())
  end
end

-- [Not mapped]
---@param count? integer
MultiCursor.actions.follow_once = function(count)
  if is_visual() then
    -- NOTE: Visual mode forces follow mode
    return
  end
  count = count or vim.v.count
  local enable = next_follow(count)
  local init_follow = MultiCursor.is_follow(0)
  local follow_once = function()
    MultiCursor.toggle_follow(0, enable)
    local guicursor = vim.o.guicursor
    vim.o.guicursor = "a:hor20"
    -- WARN: In Visual mode, `CmdAtom` fires only on exit
    vim.api.nvim_create_autocmd("CmdAtom", {
      once = true,
      callback = function()
        vim.o.guicursor = guicursor
        MultiCursor.toggle_follow(0, init_follow)
      end,
    })
  end
  vim.api.nvim_create_autocmd("SafeState", { once = true, callback = follow_once })
end

MultiCursor.actions.restore = function()
  local view = vim.fn.winsaveview()
  vim.cmd("norm! gQ")
  vim.fn.winrestview(view)
  MultiCursor.del_at(vim.pos.cursor())
end

local async = vim.async

---@param fn async fun()
local async_run = function(fn)
  -- NOTE: Don't use `:wait()`
  return async.run(fn):raise_on_error()
end

---@async
---@param reset_cursors? boolean
---@return vim.event.cmdatom.data|false, string
local await_visual = function(reset_cursors)
  if MultiCursor.is_cascading() then
    return false, ""
  end
  reset_cursors = vim.nonnil(reset_cursors, false)
  local mcursors_all = MultiCursor.get_all(0)
  local init_vis = stop_visual() ~= nil
  if not init_vis then
    return false, ""
  end
  ---@type vim.event.cmdatom.data
  local atom = async.await(function(done) ---@diagnostic disable-line
    vim.api.nvim_create_autocmd("CmdAtom", {
      once = true,
      callback = function(e)
        done(e.data)
      end,
    })
  end)
  if atom.type ~= "visual" then
    return false, ""
  end
  if reset_cursors then
    MultiCursor.clear(0)
    for _, mc in ipairs(mcursors_all) do
      MultiCursor.util.set_or_jump(mc.is_primary, mc.visual)
    end
  end
  ---@param a vim.event.cmdatom.data
  local keys = vim.iter(atom.atoms or {}):fold("", function(acc, a)
    return acc .. (a.keys or "")
  end)
  return atom, keys
end

---@param dir -1|1
---@param opts? MultiCursor.JumpOpts
MultiCursor.actions.jump_next = function(dir, opts)
  if MultiCursor.is_cascading() then
    return
  end
  async_run(function()
    local _, vis_keys = await_visual(true)
    local is_vis = vis_keys and vis_keys ~= ""
    local swap = is_vis or MultiCursor.is_follow(0)
    if swap then
      MultiCursor.set_at(vim.pos.cursor())
    end
    MultiCursor.jump(dir, opts)
    if swap then
      MultiCursor.del_at(vim.pos.cursor())
    end
    if is_vis then
      vim.api.nvim_feedkeys(vis_keys, "nx", false)
    end
  end)
end

---@param dir -1|1
---@param opts? { count?: integer }
MultiCursor.actions.line_add = function(dir, opts)
  if MultiCursor.is_cascading() then
    return
  end
  opts = vim.tbl_extend("keep", opts or {}, { count = vim.v.count1 })
  local mcursors, primary = MultiCursor.get(0)
  local not_active = vim.tbl_isempty(mcursors)
  local is_leading = not_active
    or (dir < 0 and primary <= mcursors[1])
    or (dir > 0 and primary >= mcursors[#mcursors])
  if not is_leading and MultiCursor.is_follow(0) then
    for _ = 1, opts.count do
      local before = vim.pos.cursor()
      MultiCursor.jump(dir, { count = 1, wrap = false })
      local after = vim.pos.cursor()
      if after == before then
        break
      end
      MultiCursor.del_at(after)
    end
    return
  end
  local count, row = opts.count, vim.pos.cursor().row + dir
  local vcol = vim.fn.virtcol(".") --[[@as integer]]
  local row_max = vim.api.nvim_buf_line_count(0)
  while count > 0 and row >= 0 and row < row_max do
    local vcol_max = vim.fn.virtcol({ row + 1, "$" }) --[[@as integer]]
    if vcol < vcol_max or (vcol == 1 and vcol_max == 1) then
      local col = vim.fn.virtcol2col(0, row + 1, vcol)
      MultiCursor.set_at(vim.pos.cursor())
      vim.api.nvim_win_set_cursor(0, { row + 1, math.max(col - 1, 0) })
      count = count - 1
    end
    row = row + dir
  end
  if not_active then
    MultiCursor.actions.toggle_follow(true)
  end
end

---@param str string|string[]
---@return string
local esc_search = function(str)
  str = type(str) == "string" and { str } or str
  ---@cast str string[]
  local esc = function(s)
    s, _ = vim.fn.escape(s, [[\/]]):gsub("\n", [[\n]])
    return s
  end
  return table.concat(vim.tbl_map(esc, str), [[\n]])
end

---@param force boolean
---@return string
local expand_search = function(force)
  if not force then
    local reg = vim.fn.getreg("/")
    if vim.v.hlsearch == 1 and reg ~= "" then
      return reg
    end
    local stored = MultiCursor.last_pattern
    if stored and stored ~= "" then
      return stored
    end
  end
  local vis = get_visual()
  if vis then
    return [[\C\V]] .. esc_search(vis) -- esc_search(vis[1])
  end
  local cpos = vim.fn.getpos(".")
  local char = vim.fn.getregion(cpos, cpos)[1]
  if vim.fn.matchstr(char, [[\k]]) ~= "" then
    return [[\C\V\<]] .. esc_search(vim.fn.expand("<cword>")) .. [[\>]]
  end
  return [[\C\V]] .. esc_search(char)
end

---@param pattern string
local set_search = function(pattern)
  MultiCursor.last_pattern = pattern
  vim.fn.setreg("/", pattern)
  -- vim.fn.histadd("search", pattern)
end

---@param pattern string
---@param pos vim.Pos?
---@return vim.Range?
local search_current = function(pattern, pos)
  local init_view = vim.fn.winsaveview()
  pos = pos or vim.pos.mark(0, init_view.lnum, init_view.col)
  vim.api.nvim_win_set_cursor(0, pos:to_cursor())
  local sr, sc = unpack(vim.fn.searchpos(pattern, "cbW"))
  local er, ec = unpack(vim.fn.searchpos(pattern, "cenW"))
  vim.fn.winrestview(init_view)
  if sr == 0 or er == 0 then
    return
  end
  ---@type vim.Pos
  local end_pos = vim.pos.mark(0, er, ec)
  if pos > end_pos then
    return
  end
  return vim.range(vim.pos.mark(0, sr, sc - 1), end_pos)
end

---@param dir -1|1
---@param count integer
---@param set boolean
---@param _force? boolean
local function match_next(dir, count, set, _force)
  if MultiCursor.is_cascading() then
    return
  end
  local primary = MultiCursor.get_primary(0)
  local pattern = expand_search(vim.nonnil(_force, false))
  local current = search_current(pattern, vim.pos(0, primary.start_row, primary.start_col))
  if not current then
    match_next(dir, count, set, true)
    return
  end
  local init_vis = is_visual()
  async_run(function()
    if init_vis then
      -- BUG: See https://github.com/neovim/neovim/issues/43127
      await_visual(true) -- stop Visual and reset all cursors
    else
      local current_start = vim.pos(0, current.start_row, current.start_col)
      vim.api.nvim_win_set_cursor(0, current_start:to_cursor())
    end
    local len = current.end_row - current.start_row + 1
    local search = function(flags)
      local lnum = vim.fn.line(".")
      return vim.fn.search(pattern, flags, nil, nil, function()
        return math.abs(lnum - vim.fn.line(".")) < len
      end)
    end
    local vis_forw = primary.cursor >= primary.visual
    local flags = "W" .. (dir > 0 and "" or "b") .. (vis_forw and "" or "e")
    for _ = 1, count do
      local cursor = vim.pos.cursor()
      if search(flags) < 1 then
        break
      end
      if set then
        MultiCursor.set_at(cursor)
      end
    end
    set_search(pattern)
    if init_vis then
      vim.api.nvim_feedkeys(vis_forw and "gn" or "gN", "nx", true)
    end
    MultiCursor.actions.toggle_follow(true)
  end)
end

MultiCursor.actions.search_current = function()
  local pattern = expand_search(true)
  local current = search_current(pattern)
  if not current then
    return
  end
  stop_visual()
  vim.v.hlsearch = 1
  if not MultiCursor.is_cascading() then
    set_search(pattern)
  end
  local start_pos = vim.pos(0, current.start_row, current.start_col)
  vim.api.nvim_win_set_cursor(0, start_pos:to_cursor())
end

---@param dir -1|1
MultiCursor.actions.match_add = function(dir)
  match_next(dir, vim.v.count1, true)
end
---@param dir -1|1
MultiCursor.actions.match_skip = function(dir)
  match_next(dir, vim.v.count1, false)
end

-- NOTE: See https://github.com/neovim/neovim/issues/42069
---@async
---@param fn fun()
local await_set_repeat = function(fn)
  async.await(function(done)
    vim.api.nvim_create_autocmd("SafeState", { once = true, callback = done })
    vim.o.operatorfunc = function() end
    vim.api.nvim_feedkeys("g@l", "n", true)
  end)
  vim.o.operatorfunc = function()
    if MultiCursor.is_cascading() then
      return
    end
    fn()
  end
end

---@param atom vim.event.cmdatom.data
local is_textobject = function(atom)
  if atom.type == "visual" then
    return true
  end
  if atom.type == "operator" then
    -- BUG: operator `<Cmd>` subatoms have identical `lhs` and `keys`,
    -- so `lhs` cannot be used to identify textobjects
    if atom.cmd == "<Cmd>" then
      for _, cmd in ipairs({ "MiniIndentscope.textobject" }) do
        if string.find(atom.keys, cmd, 1, true) then
          return true
        end
      end
      return false
    end
    return string.match(atom.cmd, "^[ia].")
  end
  return false
end

-- NOTE: Match <what> in <where> <n> times
--
-- The smaller selection sets the pattern and the larger one sets the scope.
-- Only the first operator moves the cursor.
-- With a count, a textobject selects the first <n> matches,
-- while a motion selects the next <n> matches in the given direction.
--
-- NOTE: Multi-line patterns are not supported.
--
-- If the smaller selection is a `/pattern` motion, the text matched by the
-- pattern is used instead of the motion's range.
--
-- ```lua
-- vim.keymap.set("n", "gm", function() MultiCursor.multi_operator() end, { desc = "Match operator" })
-- ```
--
-- Examples:
--   gm<iw><10j>  - match <inner word> in the next <10 lines> (line-wise by default)
--   gm<iw><v10j> - the same as above, but with forced character-wise motion
--   gm<iw><gg>   - match all <inner word> up to the <first line>
--   1gm<iw><gg>  - match the next <1> <inner word> up to the <first line>
--   2gm<iw><al>  - match the first <2> <inner word> in <around lines> (whole buffer)
--   3gm<al></pattern> - match the first <3> <pattern> in <around lines> (whole buffer)
--   val3gm</pattern>  - the same as above
--   ...
--
---@async
---@param opts? { op1?: string, op2?: string, count?: integer, cascade?: boolean }
---@param _atom1? vim.event.cmdatom.data
---@param _atom2? vim.event.cmdatom.data
MultiCursor.multi_operator = function(opts, _atom1, _atom2)
  if MultiCursor.is_cascading() then
    return
  end
  opts = vim.tbl_extend("keep", opts or {}, { count = vim.v.count, cascade = false })
  local mcursors, primary = MultiCursor.get(0)
  local init_view = vim.fn.winsaveview()
  local init_vis = is_visual()
  ---@param atom? vim.event.cmdatom.data
  local is_search_atom = function(atom)
    return atom and (atom.cmd == "/" or atom.cmd == "?")
  end
  ---@param success boolean
  ---@param atom1? vim.event.cmdatom.data
  ---@param atom2? vim.event.cmdatom.data
  local finish = function(success, atom1, atom2)
    if not success then
      vim.fn.winrestview(init_view)
    end
    if is_search_atom(atom1) or is_search_atom(atom2) then
      async.await(1, vim.schedule)
      vim.v.hlsearch = 0
    end
    await_set_repeat(function()
      MultiCursor.multi_operator(opts, atom1, atom2)
    end)
  end
  async_run(function()
    -- NOTE: Stage 1. Get atoms
    ---@param done function
    ---@type vim.event.cmdatom.data?, vim.event.cmdatom.data?
    local atom1, atom2 = async.await(function(done) ---@diagnostic disable-line: assign-type-mismatch
      local called = 0
      vim.api.nvim_create_autocmd("CmdAtom", {
        once = true,
        callback = function(e)
          local atoms = e.data.atoms or {}
          done(unpack(atoms, 1, called))
        end,
      })
      local feed_operator = function(_atom, op, fn)
        fn = fn or function() end
        vim.o.operatorfunc = function(mode)
          if MultiCursor.is_cascading() then
            return
          end
          if is_search_atom(_atom) then
            -- Nohls when repeating
            vim.v.hlsearch = 0
          end
          fn(mode)
        end
        if _atom then
          vim.api.nvim_feedkeys(_atom.keys or _atom.lhs, _atom.keys and "ni" or "mi", false)
          return
        end
        if op and not is_visual() then
          vim.api.nvim_feedkeys(vim.keycode(op), "mi", false)
        end
        vim.api.nvim_feedkeys("g@", "ni", true)
      end
      feed_operator(_atom1, opts.op1, function(_) -- mode
        called = 1
        -- if mode == "line" then
        --   vim.api.nvim_win_set_cursor(0, { vim.fn.line("."), 0 })
        -- end
        local view = vim.fn.winsaveview()
        feed_operator(_atom2, opts.op2, function()
          called = 2
          vim.fn.winrestview(view)
        end)
      end)
    end)
    if not atom1 then
      finish(false)
      return
    end
    if not atom2 then
      finish(false, atom1)
      return
    end
    -- NOTE: Stage 2. Replay to data
    ---@class MultiCursor.multi_operator.Selection
    ---@field atom vim.event.cmdatom.data
    ---@field mode OperatorMode
    ---@field dir -1|1
    ---@field hist? string
    ---@field text string
    ---@field ln_count integer
    ---@field rg vim.Range
    ---@field virt_cols [integer,integer] -- [l, r)
    ---@param atom vim.event.cmdatom.data
    ---@return MultiCursor.multi_operator.Selection?
    local replay_atom = function(atom)
      local sel ---@type MultiCursor.multi_operator.Selection
      local init_hls = vim.v.hlsearch
      local init_pos = vim.pos.cursor()
      vim.o.operatorfunc = function(mode)
        if MultiCursor.is_cascading() then
          return
        end
        vim.v.hlsearch = init_hls
        local lpos, rpos = vim.fn.getpos("'["), vim.fn.getpos("']")
        local regtype = get_regtype(mode)
        local lines = vim.fn.getregion(lpos, rpos, {
          type = regtype,
          exclusive = false,
        })
        local bounds = vim.fn.getregionpos(lpos, rpos, {
          type = regtype,
          exclusive = false,
          eol = true,
          bounds = true,
        })
        local s, e = bounds[1][1], bounds[1][2]
        local end_line = vim.api.nvim_buf_get_lines(0, e[2] - 1, e[2], true)[1]
        local sr, sc, er, ec = s[2] - 1, math.max(s[3] - 1, 0), e[2] - 1, math.min(e[3], #end_line)
        local lv = vim.fn.virtcol({ s[2], s[3] }, true)
        local rv = vim.fn.virtcol({ e[2], e[3] }, true)
        sel = {
          atom = atom,
          mode = mode,
          dir = vim.pos.cursor() < init_pos and -1 or 1,
          hist = is_search_atom(atom) and vim.fn.histget("search") or nil,
          text = table.concat(lines, "\n"),
          ln_count = #lines,
          rg = vim.range.extmark(0, sr, sc, er, ec),
          virt_cols = {
            lv[1] + s[4],
            e[4] == 0 and rv[2] + 1 or rv[1] + e[4],
          },
        }
      end
      vim.api.nvim_feedkeys(atom.keys, "nx", false)
      return sel
    end
    ---@param lg MultiCursor.multi_operator.Selection
    ---@param sm MultiCursor.multi_operator.Selection
    ---@return MultiCursor.multi_operator.Selection
    local join = function(lg, sm)
      local ls = vim.pos(0, lg.rg.start_row, lg.rg.start_col)
      local le = vim.pos(0, lg.rg.end_row, lg.rg.end_col)
      local ss = vim.pos(0, sm.rg.start_row, sm.rg.start_col)
      local se = vim.pos(0, sm.rg.end_row, sm.rg.end_col)
      if se < ls or le < ss then
        -- Disjoint
        return lg
      end
      local merged = vim.tbl_extend("force", lg, {
        rg = vim.range(ss < ls and ss or ls, se > le and se or le),
      })
      if lg.mode == "block" then
        local c1, c2 = unpack(sm.virt_cols)
        merged.virt_cols = {
          math.min(lg.virt_cols[1], c1, c2),
          math.max(lg.virt_cols[2], c1, c2),
        }
      end
      return merged
    end
    ---@class MultiCursor.multi_operator.ReplayData
    ---@field mc MultiCursor.Entry
    ---@field dir -1|1
    ---@field is_textobj boolean
    ---@field pattern string
    ---@field sel MultiCursor.multi_operator.Selection
    ---@param mc MultiCursor.Entry
    ---@return MultiCursor.multi_operator.ReplayData?
    local replay = function(mc)
      vim.api.nvim_win_set_cursor(0, mc.visual:to_cursor())
      local a1 = replay_atom(atom1)
      local view = vim.fn.winsaveview()
      local a2 = replay_atom(atom2)
      vim.fn.winrestview(view)
      if not a1 or not a2 then
        return
      end
      local sm, lg = a1, a2
      if sm.ln_count > lg.ln_count or (sm.ln_count == lg.ln_count and #sm.text > #lg.text) then
        ---@type MultiCursor.multi_operator.Selection, MultiCursor.multi_operator.Selection
        sm, lg = lg, sm
      end
      local pattern
      if sm.hist then
        -- BUG: No `sm.text`. See https://github.com/neovim/neovim/issues/43168
        pattern = sm.hist --[[@as string]]
      else
        lg = join(lg, sm)
        local search = esc_search(sm.text)
        if init_vis then
          pattern = [[\C\V]] .. search
        else
          pattern = [[\C\V\<]] .. search .. [[\>]]
        end
      end
      ---@type MultiCursor.multi_operator.ReplayData
      return {
        mc = mc,
        dir = lg.dir,
        is_textobj = is_textobject(lg.atom),
        pattern = pattern,
        sel = lg,
      }
    end
    ---@type MultiCursor.multi_operator.ReplayData[]
    local replay_data = { replay(primary) }
    if opts.cascade then
      local view = vim.fn.winsaveview()
      for _, mc in ipairs(mcursors) do
        local rd = replay(mc)
        if rd then
          table.insert(replay_data, rd)
        end
      end
      vim.fn.winrestview(view)
    end
    ---@param rd MultiCursor.multi_operator.ReplayData
    replay_data = vim.list.unique(replay_data, function(rd)
      return vim.inspect({
        rd.pattern,
        rd.sel.rg:to_extmark(),
      })
    end)
    -- NOTE: Stage 3. Find and set cursors
    ---@alias MatchBuflineEntry { lnum: integer, byteidx: integer, text: string }
    ---@param sel MultiCursor.multi_operator.Selection
    ---@param m MatchBuflineEntry
    local in_scope = function(sel, m)
      local rg = vim.range.extmark(0, m.lnum - 1, m.byteidx, m.lnum - 1, m.byteidx + #m.text)
      if rg:is_empty() then
        return false
      end
      if sel.mode ~= "block" then
        return sel.rg:has(rg)
      end
      -- Block
      local row = rg.start_row
      if row < sel.rg.start_row or row > sel.rg.end_row then
        return false
      end
      local l, r = unpack(sel.virt_cols)
      local s = vim.fn.virtcol({ row + 1, rg.start_col + 1 }, true)[1]
      local e = vim.fn.virtcol({ row + 1, rg.end_col + 1 }, true)[1]
      return s >= l and e <= r
    end
    ---@param rd MultiCursor.multi_operator.ReplayData
    ---@return vim.Pos[]
    local find_matches = function(rd)
      local mc, dir, is_textobj, pattern, sel = rd.mc, rd.dir, rd.is_textobj, rd.pattern, rd.sel
      local scoped, current = {}, 1
      ---@type MatchBuflineEntry
      local line_matches = vim.fn.matchbufline("%", pattern, sel.rg.start_row + 1, sel.rg.end_row + 1)
      for _, m in ipairs(line_matches) do
        if in_scope(sel, m) then
          local start_pos = vim.pos.mark(0, m.lnum, m.byteidx)
          table.insert(scoped, start_pos)
          if start_pos <= mc.cursor then
            current = #scoped
          end
        end
      end
      local from, to, step = 1, #scoped, 1
      if opts.count > 0 then
        if is_textobj then
          to = math.min(opts.count, #scoped)
          current = to
        else
          from, step = current, dir
          to = math.max(1, math.min(current + step * opts.count, #scoped))
        end
      end
      local selected = {} ---@type vim.Pos[]
      for i = from, to, step do
        table.insert(selected, scoped[i])
      end
      return selected
    end
    local cursor = vim.pos.cursor()
    local has_matches, new_cursor = false, nil
    for _, rd in ipairs(replay_data) do
      local mc = rd.mc
      for _, pos in ipairs(find_matches(rd)) do
        has_matches = true
        MultiCursor.del_entry(mc)
        MultiCursor.set_at(pos)
        if mc.is_primary then
          new_cursor = (pos <= cursor or not new_cursor) and pos or new_cursor
        end
      end
    end
    if has_matches then
      if new_cursor then
        vim.api.nvim_win_set_cursor(0, new_cursor:to_cursor())
        MultiCursor.del_at(new_cursor)
      end
      MultiCursor.actions.toggle_follow(true)
    end
    finish(has_matches, atom1, atom2)
  end)
end

-- NOTE: Match cword in <where> (subcase of `multi_operator`)
--
-- Examples:
--   <key><al> - match cword in <around lines> (whole buffer)
--
MultiCursor.actions.cword_operator = function()
  MultiCursor.multi_operator({ op1 = "iw", op2 = nil })
end

---@async
---@param op? string
---@param reset_cursors? boolean|fun(mode)
---@return vim.event.cmdatom.data?
local await_operator = function(op, reset_cursors)
  reset_cursors = vim.nonnil(reset_cursors, false)
  local ref_opfunc = vim.o.operatorfunc
  local init_follow = MultiCursor.is_follow(0)
  local init_vis = is_visual()
  local mcursors, primary = MultiCursor.get(0)
  local changedtick = vim.b.changedtick
  MultiCursor.toggle_follow(0, true)
  ---@param done function
  ---@type string?, boolean, vim.event.cmdatom.data
  local err, called, atom = async.await(function(done) ---@diagnostic disable-line
    local err, called = nil, false
    vim.api.nvim_create_autocmd("CmdAtom", {
      once = true,
      callback = function(e)
        done(err, called, e.data)
      end,
    })
    vim.api.nvim_create_autocmd("SafeState", {
      once = true,
      callback = function()
        vim.o.operatorfunc = ref_opfunc
        MultiCursor.toggle_follow(0, init_follow)
      end,
    })
    local opfunc = function(fn)
      return function(mode)
        if err then
          return
        end
        local ok, res = xpcall(fn, debug.traceback, mode)
        if not ok then
          err = res
        end
      end
    end
    vim.o.operatorfunc = opfunc(function(mode)
      called = true
      if MultiCursor.is_cascading() then
        return
      end
      if vim.is_callable(reset_cursors) then
        reset_cursors(mode)
      elseif reset_cursors == true then
        vim.api.nvim_win_set_cursor(0, primary.visual:to_cursor())
        MultiCursor.clear(0)
        for _, mc in ipairs(mcursors) do
          MultiCursor.set_at(mc.visual)
        end
      end
    end)
    if op and not init_vis then
      vim.api.nvim_feedkeys(vim.keycode(op), "mi", false)
    end
    vim.api.nvim_feedkeys("g@", "ni", true)
  end)
  if err then
    error(err, 0) -- Raise
  end
  if not called or changedtick ~= vim.b.changedtick then
    return -- Cancel
  end
  return atom
end

-- NOTE: Repeat Q<motion> <n> times
--
-- When <motion> is a textobject, place cursors at each selection's start;
-- otherwise, at the position of each repeated motion.
--
-- ```lua
-- vim.keymap.set("n", "Q", function()
--   return vim.v.count > 0 and MultiCursor.actions.motion_add() or "Q"
-- end, { expr = true })
-- ```
--
-- Examples:
--   2<key>3iw - place <2> cursors at the start of every 3rd <inner word> (3rd and 6th)
--   3<key>j   - the same as `QjQjQj`
--   3<key>2w  - the same as `Q2wQ2wQ2w`
--
---@param opts? { op?: string, count?: integer }
---@param _atom? vim.event.cmdatom.data
MultiCursor.actions.motion_add = function(opts, _atom)
  opts = vim.tbl_extend("keep", opts or {}, { count = vim.v.count1 })
  local view = vim.fn.winsaveview()
  async_run(function()
    local atom = _atom or await_operator(opts.op, true)
    if not atom then
      return
    end
    -- Counts: <n1>Q<n2>w
    local n1, n2 = opts.count, (atom.count or opts.count) / opts.count
    local feedkeys = function(keys, n)
      n = n or 1
      vim.api.nvim_feedkeys(string.rep(keys, n), "nx", false)
    end
    if not atom.keys then
      return
    end
    local atom_keys = atom.keys:gsub("^%d+", n2)
    if is_textobject(atom) then
      local rgs = {}
      local ww = vim.o.whichwrap
      vim.o.whichwrap = ww .. "l"
      vim.o.operatorfunc = function(mode)
        if MultiCursor.is_cascading() then
          return
        end
        local _, rg = get_operator(mode)
        table.insert(rgs, rg)
      end
      feedkeys(atom_keys:gsub("^%d+", "") .. "`]l", n1 * n2)
      vim.o.whichwrap = ww
      vim.fn.winrestview(view)
      for i, rg in ipairs(rgs) do
        if i % n2 == 0 then
          MultiCursor.set_at(vim.pos(0, rg.start_row, rg.start_col))
        end
      end
      MultiCursor.actions.toggle_follow(false)
    else
      local is_follow = MultiCursor.is_follow(0)
      feedkeys("1Q" .. atom_keys:gsub("g@", "", 1), n1)
      MultiCursor.actions.toggle_follow(is_follow)
    end
    await_set_repeat(function()
      MultiCursor.actions.motion_add(opts, atom)
    end)
  end)
end

-- NOTE: Rotate <motion> selections across cursors <n> times
--
-- ```lua
-- vim.keymap.set({ "n", "x" }, "<Leader>t", function() MultiCursor.actions.rotate_operator(1) end)
-- vim.keymap.set({ "n", "x" }, "<Leader>T", function() MultiCursor.actions.rotate_operator(-1) end)
-- ```
--
-- Examples:
--   2<key>iw  - rotate <inner word> selections <2> times
--   viw2<key> - the same as `2<key>iw`
--
---@param dir -1|1
---@param opts? { op?: string, count?: integer }
---@param _atom? vim.event.cmdatom.data
MultiCursor.actions.rotate_operator = function(dir, opts, _atom)
  if MultiCursor.is_cascading() then
    return
  end
  dir = dir or 1
  opts = vim.tbl_extend("keep", opts or {}, { count = vim.v.count1 })
  local shift_count = dir * opts.count
  local mcursors_all = MultiCursor.get_all(0, false)
  local init_vis = is_visual()
  ---@param r1 vim.Range
  ---@param r2 vim.Range
  local merge = function(r1, r2)
    if not r1:intersect(r2) then
      return nil
    end
    local s1, e1 = vim.pos(0, r1.start_row, r1.start_col), vim.pos(0, r1.end_row, r1.end_col)
    local s2, e2 = vim.pos(0, r2.start_row, r2.start_col), vim.pos(0, r2.end_row, r2.end_col)
    ---@type vim.Range
    return vim.range(s1 < s2 and s1 or s2, e1 > e2 and e1 or e2)
  end
  async_run(function()
    local atom = _atom or await_operator(opts.op, true)
    if not atom then
      return
    end
    local rgs = {}
    vim.o.operatorfunc = function(mode)
      if MultiCursor.is_cascading() then
        return
      end
      local _, rg = get_operator(mode)
      table.insert(rgs, rg)
    end
    local view = vim.fn.winsaveview()
    for _, mc in ipairs(mcursors_all) do
      vim.api.nvim_win_set_cursor(0, mc.visual:to_cursor())
      vim.api.nvim_feedkeys(atom.keys, "nx", false)
    end
    vim.fn.winrestview(view)
    ---@type { rg: vim.Range, mcs: MultiCursor.Entry[] }[]
    local selections = {}
    for i, mc in ipairs(mcursors_all) do
      local sel = { rg = rgs[i], mcs = { mc } }
      for j = #selections, 1, -1 do
        local top = selections[j]
        local rg = merge(sel.rg, top.rg)
        if rg then
          sel.rg = rg
          sel.mcs = vim.list_extend(sel.mcs, top.mcs)
          table.remove(selections, j)
        end
      end
      table.insert(selections, sel)
    end
    ---@class MultiCursor.rotate.Placement
    ---@field rg vim.Range
    ---@field buf_text string[]
    ---@field byte_len integer
    ---@field start_off integer
    ---@field cursors { rel_off: integer, is_primary: boolean }[]
    ---@type MultiCursor.rotate.Placement[]
    local placements = vim.tbl_map(function(sel)
      local sr, sc, er, ec = sel.rg:to_extmark()
      local buf_text = vim.api.nvim_buf_get_text(0, sr, sc, er, ec, {})
      local len = #table.concat(buf_text, "\n")
      local start_off = vim.pos.extmark(0, sr, sc):to_offset()
      ---@type MultiCursor.rotate.Placement
      return {
        rg = sel.rg,
        buf_text = buf_text,
        byte_len = len,
        start_off = start_off,
        cursors = vim.tbl_map(function(mc)
          local pos = init_vis and mc.visual or mc.cursor
          local off = pos:to_offset() - start_off
          return {
            is_primary = mc.is_primary,
            rel_off = off >= 0 and off <= len and off or 0,
          }
        end, sel.mcs),
      }
    end, selections)
    local n = #placements
    local src_i = function(i)
      return ((i - shift_count - 1) % n) + 1
    end
    for i = n, 1, -1 do
      local dst, src = placements[i], placements[src_i(i)]
      local sr, sc, er, ec = dst.rg:to_extmark()
      vim.api.nvim_buf_set_text(0, sr, sc, er, ec, src.buf_text)
    end
    MultiCursor.clear(0)
    local delta = 0
    for i, dst in ipairs(placements) do
      local src = placements[src_i(i)]
      for _, cs in ipairs(src.cursors) do
        local pos = vim.pos.offset(0, dst.start_off + cs.rel_off + delta)
        MultiCursor.util.set_or_jump(cs.is_primary, pos)
      end
      delta = delta + src.byte_len - dst.byte_len
    end
    MultiCursor.actions.toggle_follow(true)
    await_set_repeat(function()
      MultiCursor.actions.rotate_operator(dir, opts, atom)
    end)
  end)
end

MultiCursor.actions.align = function()
  if MultiCursor.is_cascading() then
    return
  end
  local mcursors_all = MultiCursor.get_all(0)
  local virt_cols, rightmost = {}, 0
  for i, mc in ipairs(mcursors_all) do
    local vcol = vim.fn.virtcol({ mc.start_row + 1, mc.start_col + 1 }, true)[1] --[[@as integer]]
    table.insert(virt_cols, vcol)
    rightmost = math.max(rightmost, virt_cols[i])
  end
  for i = #mcursors_all, 1, -1 do
    local mc, vcol = mcursors_all[i], virt_cols[i]
    local pad = rightmost - vcol
    if pad > 0 then
      local buf_text = { string.rep(" ", rightmost - vcol) }
      vim.api.nvim_buf_set_text(0, mc.start_row, mc.start_col, mc.start_row, mc.start_col, buf_text)
    end
  end
  MultiCursor.actions.toggle_follow(true)
end

-- [Not implemented]
-- NOTE: See https://github.com/neovim/neovim/issues/42258
MultiCursor.actions.split_visual = function()
  --
end

vim.keymap.set("n", "<Esc>", function()
  if vim.v.hlsearch == 1 then
    vim.v.hlsearch = 0
  else
    MultiCursor.clear(0)
    return "<Esc>"
  end
end, { expr = true, desc = "Clear on <Esc>" })

-- stylua: ignore start
vim.keymap.set("n", "q=", function() MultiCursor.actions.toggle_follow() end, { desc = "Cursors: toggle follow" })
vim.keymap.set({ "n", "x" }, "gQ", function() MultiCursor.actions.restore() end, { desc = "Cursors: restore" })
vim.keymap.set({ "n", "x", "o" }, "<S-Right>", function() MultiCursor.actions.jump_next(1) end, { desc = "Cursors: jump next" })
vim.keymap.set({ "n", "x", "o" }, "<S-Left>", function() MultiCursor.actions.jump_next(-1) end, { desc = "Cursors: jump previous" })
vim.keymap.set("n", { "<S-Down>", "<C-S-j>" }, function() MultiCursor.actions.line_add(1) end, { desc = "Cursors: add below" })
vim.keymap.set("n", { "<S-Up>", "<C-S-k>" }, function() MultiCursor.actions.line_add(-1) end, { desc = "Cursors: add above" })
vim.keymap.set({ "n", "x" }, "<C-8>", function() MultiCursor.actions.search_current() end, { desc = "Cursors: expand search" }) -- <C-*>
vim.keymap.set({ "n", "x", "o" }, "<C-n>", function() MultiCursor.actions.match_add(1) end, { desc = "Cursors: add next match" })
vim.keymap.set({ "n", "x", "o" }, "<C-p>", function() MultiCursor.actions.match_add(-1) end, { desc = "Cursors: add previous match" })
vim.keymap.set({ "n", "x", "o" }, "<C-S-n>", function() MultiCursor.actions.match_skip(1) end, { desc = "Cursors: skip next match" })
vim.keymap.set({ "n", "x", "o" }, "<C-S-p>", function() MultiCursor.actions.match_skip(-1) end, { desc = "Cursors: skip previous match" })
vim.keymap.set({ "n", "x" }, "gm", function() MultiCursor.multi_operator({ op1 = "iw", op2 = nil }) end, { desc = "Cursors: match word (op)" })
vim.keymap.set("n", "<Leader>|", function() MultiCursor.actions.align() end, { desc = "Cursors: align" })
--
-- -- NOTE: (Optional) Use `q` as the prefix for `MultiCursor.actions`
-- vim.keymap.set({ "n", "x" }, "q", "<Nop>")
-- vim.keymap.set({ "n", "x" }, "+", "q", { remap = false, desc = "Record macro" })
-- -- vim.keymap.set({ "n", "x" }, "-", "@", { remap = false, desc = "Replay macro" })
-- -- vim.keymap.set({ "n", "x" }, "g/", "q/", { remap = false, desc = "Cmdline: search" })
-- -- vim.keymap.set({ "n", "x" }, "g?", "q?", { remap = false, desc = "Cmdline: search backward" })
-- -- vim.keymap.set({ "n", "x" }, "g:", "q:", { remap = false, desc = "Cmdline: command" })
-- vim.keymap.set({ "n", "x" }, "qq", "Q", { remap = false, desc = "Cursors: place" })
-- -- vim.keymap.set({ "n", "x" }, "Q", "<Nop>")
-- vim.keymap.set("n", "qf", function() MultiCursor.actions.toggle_follow() end, { desc = "Cursors: toggle follow" })
-- vim.keymap.set({ "n", "x" }, "qu", function() MultiCursor.actions.restore() end, { desc = "Cursors: restore" })
-- -- vim.keymap.set({ "n", "x" }, "gQ", "<Nop>")
-- vim.keymap.set({ "n", "x", "o" }, "ql", function() MultiCursor.actions.jump_next(1) end, { desc = "Cursors: jump next" })
-- vim.keymap.set({ "n", "x", "o" }, "qh", function() MultiCursor.actions.jump_next(-1) end, { desc = "Cursors: jump previous" })
-- vim.keymap.set("n", "qj", function() MultiCursor.actions.line_add(1) end, { desc = "Cursors: add below" })
-- vim.keymap.set("n", "qk", function() MultiCursor.actions.line_add(-1) end, { desc = "Cursors: add above" })
-- vim.keymap.set({ "n", "x" }, "q*", function() MultiCursor.actions.search_current() end, { desc = "Cursors: expand search" })
-- vim.keymap.set({ "n", "x" }, "qn", function() MultiCursor.actions.match_add(1) end, { desc = "Cursors: add next match" })
-- vim.keymap.set({ "n", "x" }, "qp", function() MultiCursor.actions.match_add(-1) end, { desc = "Cursors: add previous match" })
-- vim.keymap.set({ "n", "x" }, "qN", function() MultiCursor.actions.match_skip(1) end, { desc = "Cursors: skip next match" })
-- vim.keymap.set({ "n", "x" }, "qP", function() MultiCursor.actions.match_skip(-1) end, { desc = "Cursors: skip previous match" })
-- vim.keymap.set({ "n", "x" }, "qm", function() MultiCursor.multi_operator() end, { desc = "Cursors: match in range (op)(op)" })
-- vim.keymap.set({ "n", "x" }, "qM", function() MultiCursor.multi_operator({ op1 = nil, op2 = "_" }) end, { desc = "Cursors: match in line (op)" })
-- vim.keymap.set({ "n", "x" }, "qw", function() MultiCursor.multi_operator({ op1 = "iw", op2 = nil }) end, { desc = "Cursors: match word (op)" })
-- vim.keymap.set({ "n", "x" }, "qW", function() MultiCursor.multi_operator({ op1 = "iw", op2 = "_" }) end, { desc = "Cursors: match word in line" })
-- vim.keymap.set("n", { "qa", "q@" }, function() MultiCursor.actions.motion_add() end, { desc = "Cursors: add by motion (op)" })
-- vim.keymap.set({ "n", "x" }, "q]", function() MultiCursor.actions.rotate_operator(1) end, { desc = "Cursors: rotate next (op)" })
-- vim.keymap.set({ "n", "x" }, "q[", function() MultiCursor.actions.rotate_operator(-1) end, { desc = "Cursors: rotate previous (op)" })
-- vim.keymap.set("n", "q]]", function() MultiCursor.actions.rotate_operator(1, { op = "_" }) end, { desc = "Cursors: rotate next line" })
-- vim.keymap.set("n", "q[[", function() MultiCursor.actions.rotate_operator(-1, { op = "_" }) end, { desc = "Cursors: rotate previous line" })
-- vim.keymap.set("n", "q|", function() MultiCursor.actions.align() end, { desc = "Cursors: align" })
