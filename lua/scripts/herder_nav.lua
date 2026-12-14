-- vim-herdr-navigation — Neovim side
--
-- Seamless <C-h/j/k/l> and <C-Left/Down/Up/Right> navigation between
-- Neovim splits and the surrounding multiplexer's panes. Inside herdr,
-- at a split edge the key is handed to herdr's navigate binary (same
-- smart-focus as the non-Vim path). Inside Rex, local panes run a socket
-- named after the block so Rex's vim_nav asks Neovim over RPC; on remote
-- Rex sessions (and nested/fallback local panes), Rex forwards the key
-- into Neovim and at a split edge this file asks the pane's Rex server
-- directly to focus the neighbouring pane or cross tabs/sessions on the
-- attached Rex app client. Outside both it falls back to tmux (if any)
-- or plain wincmd.
--
-- Load it so it wins over other <C-h/j/k/l> mappings (e.g.
-- vim-tmux-navigator): drop it in your config's after/plugin dir
--   cp editor/nvim.lua ~/.config/nvim/after/plugin/herdr_nav.lua
-- or source it from your config after plugins load:
--   dofile("/path/to/vim-herdr-navigation/editor/nvim.lua")

local Wincmd = { left = "h", down = "j", up = "k", right = "l" }

-- Move to the neighbouring split in `dir`, from any mode.
--
-- Neovim 0.12 runs a TUI frontend plus an --embed backend; ex commands
-- driven over RPC (`wincmd`) get overridden by the frontend, so the
-- move is computed from window geometry and applied with
-- nvim_set_current_win — reliable from keymaps (input path) and from
-- the Rex launcher's RPC alike.
local function move_split(dir)
  local cur = vim.api.nvim_get_current_win()
  local wins = vim.api.nvim_list_wins()
  if #wins < 2 then return "edge" end
  local pos = vim.api.nvim_win_get_position(cur)
  local col, row = pos[2], pos[1]
  local width, height = vim.api.nvim_win_get_width(cur), vim.api.nvim_win_get_height(cur)
  local horizontal = (dir == "left" or dir == "right")
  local dcol = (dir == "left") and -1 or (dir == "right") and 1 or 0
  local drow = (dir == "up") and -1 or (dir == "down") and 1 or 0
  local best, bestd
  for _, w in ipairs(wins) do
    if w ~= cur and vim.api.nvim_win_get_config(w).relative == "" then
      local p = vim.api.nvim_win_get_position(w)
      local dc, dr = p[2] - col, p[1] - row
      local aligned
      if horizontal then
        aligned = dr < height and dr + vim.api.nvim_win_get_height(w) > 0
      else
        aligned = dc < width and dc + vim.api.nvim_win_get_width(w) > 0
      end
      local dist = horizontal and (dc * dcol) or (dr * drow)
      if dist > 0 and aligned and (not bestd or dist < bestd) then
        best, bestd = w, dist
      end
    end
  end
  if not best then return "edge" end
  vim.api.nvim_set_current_win(best)
  return "moved"
end

-- At a split edge: cross into the surrounding multiplexer.

-- herdr: route through the plugin's `*-edge` action (navigate
-- --no-forward), NOT `herdr pane focus` directly — the edge-cross gets
-- the same smart-focus target selection, cross-tab navigation, and
-- per-tab preferred-coordinate persistence as the non-Vim path.
local function herdr_edge(dir)
  local herdr = vim.env.HERDR_BIN_PATH
  if herdr == nil or herdr == "" then herdr = "herdr" end
  vim.fn.system({ herdr, "plugin", "action", "invoke",
                  "vim-herdr-navigation." .. dir .. "-edge" })
end

-- Rex: at a split edge, ask the pane's Rex server directly to focus the
-- neighbouring pane (same tiled geometry rules as vim_nav), or at the
-- outer window edge cross tabs (left/right, landing on the target tab's
-- edge pane) / sessions (up/down) via `client.perform` on the attached
-- Rex app client. Self-contained so remote Linux/Mac Rex servers need
-- zero ~/.config/rex plugins installed.
local REX_EDGE_SCRIPT = [[
local dir = %q
local bid = os.getenv("REX_BLOCK")
if not bid or bid == "" then return end

local r = rex.call("target.resolve", {
  context = { block_id = bid },
  kinds = { "block" },
  queries = { bid },
})
local target = r and r.results and r.results[1] and r.results[1].target
local sid = (target and target.session_id) or os.getenv("REX_SESSION")
if not sid or sid == "" then return end

pcall(rex.call, "session.attach", { session_id = sid })
local view = rex.session.view({ session_id = sid })
if not view then return end

local win, focus
for _, w in ipairs(view.windows or {}) do
  if w.window_id == view.active_window_id then
    win, focus = w, w.focused_block_id
    break
  end
end
if not win or not focus then return end

if win.zoomed_block_id then
  pcall(rex.call, "session.focus_direction", {
    session_id = sid,
    direction = dir,
    wrap = false,
  })
  return
end

local function leaves(w)
  local out = {}
  for _, layer in ipairs(w.layers or {}) do
    if layer.kind == "tiled" then
      local function walk(node)
        if not node then return end
        if node.split then
          walk(node.split.before)
          walk(node.split.after)
        elseif node.block_id and node.rect then
          out[#out + 1] = {
            id = node.block_id,
            x = node.rect[1],
            y = node.rect[2],
            w = node.rect[3],
            h = node.rect[4],
          }
        end
      end
      walk(layer.layout)
    end
  end
  return out
end

local blocks = leaves(win)
local cur
for _, b in ipairs(blocks) do
  if b.id == focus then
    cur = b
    break
  end
end
-- Focus is in a floating popup layer: don't cross out of it.
if not cur then return end

local function cx(b) return b.x + b.w / 2 end
local function cy(b) return b.y + b.h / 2 end

local horiz = (dir == "left" or dir == "right")
local best, best_score
local px, py = cx(cur), cy(cur)
for _, b in ipairs(blocks) do
  if b.id ~= focus then
    local dist, aligned, off
    if horiz then
      dist = (dir == "right") and (b.x - (cur.x + cur.w)) or (cur.x - (b.x + b.w))
      aligned = (b.y < cur.y + cur.h) and (b.y + b.h > cur.y)
      off = cy(b) - py
    else
      dist = (dir == "down") and (b.y - (cur.y + cur.h)) or (cur.y - (b.y + b.h))
      aligned = (b.x < cur.x + cur.w) and (b.x + b.w > cur.x)
      off = cx(b) - px
    end
    if dist > -0.001 and aligned then
      local d = (dist < 0) and 0 or dist
      local score = math.abs(off) * 1000 + d
      if not best_score or score < best_score then
        best, best_score = b, score
      end
    end
  end
end

if best then
  pcall(rex.call, "session.focus_block", { session_id = sid, block_id = best.id })
  return
end

-- At the outer window edge: cross tabs (left/right) or sessions (up/down)
-- via the attached Rex app client.
local app_cid
local ok_c, cs = pcall(rex.session.list_clients, { session_id = sid })
if ok_c and cs and cs.clients then
  for _, c in ipairs(cs.clients) do
    if c.info and c.info.kind == "app" then
      app_cid = c.client_id
      break
    end
  end
end

if horiz then
  local wins = view.windows or {}
  local idx
  for i, w in ipairs(wins) do
    if w.window_id == win.window_id then
      idx = i
      break
    end
  end
  if idx and #wins > 1 then
    local ni = (dir == "right") and (idx + 1) or (idx - 1)
    if ni > #wins then ni = 1 elseif ni < 1 then ni = #wins end
    local tw = wins[ni]
    local side = (dir == "right") and "left" or "right"
    local land
    for _, b in ipairs(leaves(tw)) do
      local pos = (side == "left") and b.x or (b.x + b.w)
      local off = math.abs(cy(b) - py)
      if not land then
        land = { pos = pos, off = off, id = b.id }
      else
        local better = (side == "left") and (pos < land.pos - 0.001) or (pos > land.pos + 0.001)
        local same = math.abs(pos - land.pos) <= 0.001
        if better or (same and off < land.off) then
          land = { pos = pos, off = off, id = b.id }
        end
      end
    end
    if land then
      pcall(rex.call, "session.focus_block", { session_id = sid, block_id = land.id })
    else
      pcall(rex.call, "session.focus_window", { session_id = sid, window_id = tw.window_id })
    end
    if app_cid then
      pcall(rex.call, "client.perform", {
        client_id = app_cid,
        session_id = sid,
        action = (dir == "right") and "client.tab.next" or "client.tab.previous",
      })
    end
  end
elseif app_cid then
  pcall(rex.call, "client.perform", {
    client_id = app_cid,
    session_id = sid,
    action = (dir == "down") and "session.next" or "session.previous",
  })
end
]]

local function rex_edge(dir)
  local rexbin = vim.env.REX_BIN_DIR
  if rexbin == nil or rexbin == "" then rexbin = "rex" else rexbin = rexbin .. "/rex" end
  local cmd = { rexbin, "do", "-e", string.format(REX_EDGE_SCRIPT, dir) }
  if vim.system then
    vim.system(cmd)
  else
    vim.fn.system(cmd)
  end
end

local in_rex = vim.env.REX_BLOCK and vim.env.REX_BLOCK ~= ""

if in_rex then
  -- ── Rex: socket per block, rex_nav module for the RPC ──────────
  -- The socket is named after REX_BLOCK (inherited by nvim): Neovim
  -- 0.12's TUI frontend and --embed backend have different pIDs, so a
  -- pid-named socket can't be found from the multiplexer's process
  -- info. Nested nvim (:terminal nvim) shares the block; the second
  -- serverstart then fails and that instance stays on the map
  -- fallback below.
  local dir_path = "/tmp/rex-nvim"
  -- 0700 via libuv: vim.fn.mkdir's mode argument mangles bits
  do
    local uv = vim.uv or vim.loop
    local ok, stat = pcall(uv.fs_stat, dir_path)
    if not ok or not stat then
      pcall(uv.fs_mkdir, dir_path, tonumber("700", 8))
    end
  end
  local name = string.gsub(vim.env.REX_BLOCK, "%W", "_")
  local sock = dir_path .. "/" .. name .. ".sock"
  local started = ""
  pcall(function() started = vim.fn.serverstart(sock) end)
  if started == "" then
    -- Stale socket from a crashed nvim, or a nested instance: take
    -- the path over (the newest nvim is the one the user works in).
    os.remove(sock)
    pcall(function() started = vim.fn.serverstart(sock) end)
  end
  if started ~= "" then
    vim.api.nvim_create_autocmd("VimLeavePre", {
      callback = function()
        pcall(vim.fn.serverstop, sock)
        os.remove(sock)
      end,
    })
  end
  -- Preloaded so `v:lua.require'rex_nav'.move('left')` resolves over
  -- RPC (--remote-expr evaluates VimL; the module must not load user
  -- config on the calling side — it doesn't, package.loaded is enough).
  package.loaded["rex_nav"] = { move = move_split }
end

local function nav(dir)
  if move_split(dir) == "moved" then return end
  if vim.env.HERDR_PANE_ID and vim.env.HERDR_PANE_ID ~= "" then
    herdr_edge(dir)
  elseif in_rex then
    rex_edge(dir)
  elseif vim.env.TMUX and vim.env.TMUX ~= "" then
    local tmux = { left = "Left", down = "Down", up = "Up", right = "Right" }
    pcall(vim.cmd, "TmuxNavigate" .. tmux[dir])
  end
end

local function map(lhs, dir, desc)
  vim.keymap.set({ "n", "i" }, lhs, function() nav(dir) end,
    { silent = true, noremap = true, desc = desc })
end

map("<C-h>", "left", "Navigate left (vim/multiplexer)")
map("<C-j>", "down", "Navigate down (vim/multiplexer)")
map("<C-k>", "up", "Navigate up (vim/multiplexer)")
map("<C-l>", "right", "Navigate right (vim/multiplexer)")

map("<C-Left>", "left", "Navigate left (vim/multiplexer)")
map("<C-Down>", "down", "Navigate down (vim/multiplexer)")
map("<C-Up>", "up", "Navigate up (vim/multiplexer)")
map("<C-Right>", "right", "Navigate right (vim/multiplexer)")
