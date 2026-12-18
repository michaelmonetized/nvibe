-- Busted unit tests for Nvibe plugin
-- Run with: busted tests/ (or use tests/run_headless.lua with headless Neovim)

local busted = require("busted")
local assert = require("luassert")
local spy = require("luassert.spy")

local describe = busted.describe
local it = busted.it
local before_each = busted.before_each

local mock_wins = {}
local mock_bufs = {}
local current_win = 1000
local next_win = 1001

local function reset_window_state()
  current_win = 1000
  next_win = 1001
  mock_wins = {
    [1000] = { valid = true, pos = { 0, 20 }, buf = 1, width = 100, height = 30, floating = false },
  }
  mock_bufs = {
    [1] = { valid = true, buftype = "normal", filetype = "lua" },
  }
end

reset_window_state()

local mock_vim = {
  api = {
    nvim_create_augroup = spy.new(function(name)
      return name
    end),
    nvim_create_autocmd = spy.new(function() end),
    nvim_get_current_win = function()
      return current_win
    end,
    nvim_set_current_win = function(w)
      current_win = w
    end,
    nvim_get_current_buf = function()
      return mock_wins[current_win].buf
    end,
    nvim_list_wins = function()
      local ids = {}
      for id, w in pairs(mock_wins) do
        if w.valid then
          table.insert(ids, id)
        end
      end
      return ids
    end,
    nvim_win_is_valid = function(w)
      return mock_wins[w] ~= nil and mock_wins[w].valid
    end,
    nvim_win_close = function(w)
      if mock_wins[w] then
        mock_wins[w].valid = false
      end
    end,
    nvim_win_get_position = function(w)
      return mock_wins[w].pos
    end,
    nvim_win_get_buf = function(w)
      return mock_wins[w].buf
    end,
    nvim_win_get_height = function(w)
      return mock_wins[w].height
    end,
    nvim_win_set_width = spy.new(function(w, width)
      mock_wins[w].width = width
    end),
    nvim_win_set_height = spy.new(function(w, height)
      mock_wins[w].height = height
    end),
    nvim_win_get_config = function(w)
      return { relative = mock_wins[w].floating and "editor" or "" }
    end,
    nvim_buf_is_valid = function(b)
      return mock_bufs[b] ~= nil and mock_bufs[b].valid
    end,
  },
  cmd = spy.new(function(c)
    if c == "leftabove vnew" or c == "belowright split" or c == "belowright vnew" then
      local w = next_win
      next_win = next_win + 1
      mock_wins[w] = { valid = true, pos = { 0, 0 }, buf = 1, width = 40, height = 10, floating = false }
      current_win = w
    end
  end),
  notify = spy.new(function() end),
  defer_fn = spy.new(function() end),
  log = { levels = { ERROR = 4, WARN = 3, INFO = 2 } },
  fn = {
    executable = function()
      return 1
    end,
  },
  bo = setmetatable({}, {
    __index = function(_, key)
      if type(key) == "number" then
        return mock_bufs[key]
      end
      return mock_bufs[mock_wins[current_win].buf][key]
    end,
  }),
  o = {
    columns = 120,
    lines = 40,
    shell = "/bin/bash",
  },
  tbl_deep_extend = function(_behavior, target, ...)
    local sources = { ... }
    for _, source in ipairs(sources) do
      for k, v in pairs(source) do
        target[k] = v
      end
    end
    return target
  end,
}

local mock_nvchad_term = {
  new = spy.new(function() end),
}

local env_cols = "160"
local mock_os = {
  getenv = spy.new(function(name)
    if name == "COLS" then
      return env_cols
    end
    return nil
  end),
}

_G.vim = mock_vim
_G.os = mock_os
package.loaded["nvchad.term"] = mock_nvchad_term

local nvibe = require("nvibe")

describe("Nvibe Plugin", function()
  before_each(function()
    reset_window_state()
    env_cols = "160"
    mock_vim.cmd:clear()
    mock_vim.notify:clear()
    mock_vim.api.nvim_create_autocmd:clear()
    mock_nvchad_term.new:clear()
    nvibe.setup()
  end)

  describe("get_terminal_width", function()
    it("should calculate width based on COLS environment variable", function()
      nvibe.create_terminal_split()
      -- 160 * 0.2 = 32
      assert.spy(mock_vim.cmd).was_called_with("vertical resize 32")
    end)

    it("should fallback to vim.o.columns when COLS is not set", function()
      env_cols = nil
      nvibe.create_terminal_split()
      -- 120 * 0.2 = 24
      assert.spy(mock_vim.cmd).was_called_with("vertical resize 24")
    end)
  end)

  describe("create_terminal_split", function()
    it("should create vertical split, terminals, and stopinsert", function()
      nvibe.create_terminal_split()

      assert.spy(mock_vim.cmd).was_called_with("leftabove vnew")
      assert.spy(mock_vim.cmd).was_called_with("vertical resize 32")
      assert.spy(mock_nvchad_term.new).was_called_with({
        pos = "sp",
        cmd = "cursor-agent",
        size = 0.5,
      })
      assert.spy(mock_nvchad_term.new).was_called_with({
        pos = "sp",
        cmd = "coderabbit",
        size = 0.5,
      })
      assert.spy(mock_vim.cmd).was_called_with("stopinsert")
    end)
  end)

  describe("setup", function()
    it("should register VimEnter and NvimTree autocmds", function()
      mock_vim.api.nvim_create_autocmd:clear()
      nvibe.setup({ width_percent = 30 })
      assert.spy(mock_vim.api.nvim_create_autocmd).was_called(3)
    end)
  end)
end)
