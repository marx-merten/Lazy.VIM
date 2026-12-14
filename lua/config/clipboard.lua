-- Clipboard configuration for local and remote Neovim sessions (Rex, SSH, headless).
--
-- Chosen strategy: Option 1A ("osc52_bidirectional")
--   Use Neovim's built-in OSC 52 support whenever running inside a Rex terminal
--   (local Mac, remote Mac over Tailscale, or remote Linux over Tailscale/SSH tunnel)
--   or on a remote/headless host without a local display clipboard.
--
--   Why Option 1A:
--     - Both yank (`y`, `d`, `"+y`) and paste (`p`, `P`, `"+p`) work directly against
--       the connected client's system clipboard with zero extra daemons or SSH tunnels.
--     - Works consistently across local Mac Rex sessions, remote Mac Rex sessions
--       (targets the connected client instead of the remote Mac's pbcopy), and
--       remote Linux hosts without xclip/wl-copy.
--     - Uses a bounded OSC 52 read timeout (PASTE_TIMEOUT_MS) instead of Neovim's
--       default 10s hang, falling back to the last in-session yank/delete if a client
--       terminal denies or does not answer OSC 52 read queries.
--
--   Prerequisite in Rex.app (for OSC 52 paste / read):
--     Settings -> Terminal -> Clipboard read access -> Allow
--     ("Allow lets programs in the focused pane, including remote programs,
--      read clipboard text without asking.")
--
-- Alternative if you change your mind later: Option 1B ("osc52_copy_only")
--   Flip `MODE` below from `"osc52_bidirectional"` to `"osc52_copy_only"`.
--   Trade-offs of Option 1B:
--     + Lets you keep Rex.app "Clipboard read access" on Deny/Ask (tighter security).
--     + Zero network round-trip on `p`/`P` in remote sessions (instant local paste).
--     + Never blocks or warns in terminals that disallow OSC 52 read queries.
--     - `p`/`"+p` only pastes text yanked inside the same Neovim instance; pasting
--       from Mac apps into remote Neovim uses terminal Cmd+V (bracketed paste).

local MODE = "osc52_bidirectional" -- "osc52_bidirectional" (Option 1A) | "osc52_copy_only" (Option 1B)
local PASTE_TIMEOUT_MS = 500

-- Never override native clipboard in GUI frontends.
if vim.g.neovide or vim.g.vscode or vim.fn.has("gui_running") == 1 then
  return
end

local in_rex = vim.env.REX_BLOCK ~= nil and vim.env.REX_BLOCK ~= ""
local in_ssh = (vim.env.SSH_CONNECTION ~= nil and vim.env.SSH_CONNECTION ~= "")
  or (vim.env.SSH_TTY ~= nil and vim.env.SSH_TTY ~= "")
local headless_non_mac = vim.fn.has("mac") == 0
  and (vim.env.DISPLAY == nil or vim.env.DISPLAY == "")
  and (vim.env.WAYLAND_DISPLAY == nil or vim.env.WAYLAND_DISPLAY == "")

-- Outside Rex on a local Mac terminal (e.g. Ghostty, iTerm2), let Neovim use pbcopy/pbpaste.
if not (in_rex or in_ssh or headless_non_mac) then
  return
end

local ok_osc52, osc52 = pcall(require, "vim.ui.clipboard.osc52")
if not ok_osc52 then
  return
end

-- Local fallback cache per register so Option 1B and Option 1A read timeouts
-- preserve exact lines and regtype (charwise / linewise / blockwise) for yanks & deletes.
local last_copy = {
  ["+"] = { {}, "v" },
  ["*"] = { {}, "v" },
}
local warned_paste_timeout = false

local function make_copy(reg)
  local osc52_copy = osc52.copy(reg)
  return function(lines, regtype)
    last_copy[reg] = { vim.deepcopy(lines), regtype or "v" }
    if #vim.api.nvim_list_uis() > 0 then
      osc52_copy(lines)
    end
  end
end

local function make_paste_local(reg)
  return function()
    return last_copy[reg]
  end
end

local function make_paste_osc52(reg)
  local target = reg == "+" and "c" or "p"
  return function()
    if #vim.api.nvim_list_uis() == 0 then
      return last_copy[reg]
    end

    local contents = nil
    local id = vim.api.nvim_create_autocmd("TermResponse", {
      callback = function(ev)
        local resp = ev.data and ev.data.sequence
        if type(resp) ~= "string" then
          return
        end
        local encoded = resp:match("\027%]52;%w?;([A-Za-z0-9+/=]*)")
        if encoded ~= nil then
          local decoded_ok, decoded = pcall(vim.base64.decode, encoded)
          if decoded_ok then
            contents = decoded
            return true
          end
        end
      end,
    })

    vim.api.nvim_ui_send(string.format("\027]52;%s;?\027\\", target))

    local ok = vim.wait(PASTE_TIMEOUT_MS, function()
      return contents ~= nil
    end, 10)

    pcall(vim.api.nvim_del_autocmd, id)

    if not ok or contents == nil then
      if not warned_paste_timeout then
        warned_paste_timeout = true
        vim.notify(
          "OSC 52 clipboard read timed out; falling back to local register. "
            .. 'In Rex, enable Settings -> Terminal -> "Clipboard read access" -> Allow (or switch MODE to "osc52_copy_only" in lua/config/clipboard.lua).',
          vim.log.levels.WARN
        )
      end
      return last_copy[reg]
    end

    return vim.split(contents, "\n", { plain = true })
  end
end

local make_paste = MODE == "osc52_copy_only" and make_paste_local or make_paste_osc52

vim.g.clipboard = {
  name = "OSC 52 (" .. MODE .. ")",
  copy = {
    ["+"] = make_copy("+"),
    ["*"] = make_copy("*"),
  },
  paste = {
    ["+"] = make_paste("+"),
    ["*"] = make_paste("*"),
  },
  cache_enabled = 0,
}
