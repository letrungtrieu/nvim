-- Backend adapter: llama-server `POST /completion` (raw prompt) through `curl`.
-- Supports both single-response JSON and SSE streaming (`stream = true`) with client-side early-stop.
local config = require("local_fim.config")

local M = {}

--- Send a completion request. Returns a handle with :kill() / .cancelled.
--- @param prompt string
--- @param params table  from builder.build().params
--- @param cb fun(err: string|nil, res: table|nil)  called on the main loop; NOT called if cancelled
--- @param stream_opts table|nil  { stream = true, on_text = fun(acc: string, delta: string): boolean, string|nil, string|nil }
function M.complete(prompt, params, cb, stream_opts)
  local opts = config.options
  local streaming = stream_opts and stream_opts.stream == true
  local body = vim.deepcopy(params)
  body.prompt = prompt
  if streaming then
    body.stream = true
  end
  local json = vim.json.encode(body)
  local handle = { cancelled = false }

  local done = false
  local function kill_proc()
    if handle.proc then
      pcall(function()
        handle.proc:kill(15) -- SIGTERM: closes the socket -> llama-server releases the slot
      end)
    end
  end
  local function finish(err, res)
    if done or handle.cancelled then
      return
    end
    done = true
    cb(err, res)
  end

  local cmd = { "curl", "-sS" }
  if streaming then
    cmd[#cmd + 1] = "-N" -- disable output buffering so SSE chunks arrive token-by-token
  end
  vim.list_extend(cmd, {
    "-X", "POST", opts.url,
    "-H", "Content-Type: application/json",
    "--max-time", tostring(opts.request_timeout_s),
    "--data-binary", "@-",
  })

  if not streaming then
    local ok, proc = pcall(vim.system, cmd, { stdin = json, text = true }, function(out)
      if handle.cancelled then
        return
      end
      vim.schedule(function()
        if handle.cancelled or done then
          return
        end
        if out.code ~= 0 then
          return finish((out.stderr ~= "" and out.stderr or ("curl exit " .. out.code)), nil)
        end
        local dok, res = pcall(vim.json.decode, out.stdout)
        if not dok or type(res) ~= "table" then
          return finish("bad json from server", nil)
        end
        if res.error then
          return finish(vim.inspect(res.error), nil)
        end
        finish(nil, res)
      end)
    end)
    if not ok then
      vim.schedule(function()
        finish("cannot spawn curl: " .. tostring(proc), nil)
      end)
      return handle
    end
    handle.proc = proc
    function handle:kill()
      if self.cancelled then
        return
      end
      self.cancelled = true
      kill_proc()
    end
    return handle
  end

  -- Streaming SSE mode
  local raw_buf = ""
  local line_buf = ""
  local acc = ""
  local saw_sse = false
  local last_timings = nil
  local last_eval = nil
  local last_pred = nil
  local last_stop_type = nil

  local function fallback_timings(ev_timings)
    if ev_timings then
      return ev_timings
    end
    if last_timings then
      return last_timings
    end
    local t = {}
    if last_eval ~= nil then
      t.prompt_n = last_eval
    end
    if last_pred ~= nil then
      t.predicted_n = last_pred
    end
    return t
  end

  local function handle_sse_line(line)
    line = line:gsub("\r$", "")
    if line:sub(1, 5) ~= "data:" then
      return false
    end
    saw_sse = true
    local payload = line:sub(6):gsub("^%s+", "")
    if payload == "" or payload == "[DONE]" then
      return false
    end
    local dok, ev = pcall(vim.json.decode, payload)
    if not dok or type(ev) ~= "table" then
      return false
    end
    if ev.error then
      finish(vim.inspect(ev.error), nil)
      kill_proc()
      return true
    end
    if ev.timings then
      last_timings = ev.timings
    end
    if ev.tokens_evaluated ~= nil then
      last_eval = ev.tokens_evaluated
    end
    if ev.tokens_predicted ~= nil then
      last_pred = ev.tokens_predicted
    end
    if ev.stop_type then
      last_stop_type = ev.stop_type
    end
    if type(ev.content) == "string" and ev.content ~= "" then
      acc = acc .. ev.content
      if stream_opts.on_text then
        local stop_now, truncated, stop_reason = stream_opts.on_text(acc, ev.content)
        if stop_now then
          finish(nil, {
            content = truncated or acc,
            stop_type = stop_reason or "balanced",
            timings = fallback_timings(nil),
          })
          kill_proc()
          return true
        end
      end
    end
    if ev.stop == true then
      finish(nil, {
        content = acc,
        stop_type = ev.stop_type or last_stop_type or "eos",
        timings = fallback_timings(ev.timings),
      })
      return true
    end
    return false
  end

  local ok, proc = pcall(vim.system, cmd, {
    stdin = json,
    text = true,
    stdout = function(err, data)
      if err or not data or handle.cancelled or done then
        return
      end
      vim.schedule(function()
        if handle.cancelled or done then
          return
        end
        raw_buf = raw_buf .. data
        line_buf = line_buf .. data
        while not done and not handle.cancelled do
          local nl = line_buf:find("\n", 1, true)
          if not nl then
            break
          end
          local line = line_buf:sub(1, nl - 1)
          line_buf = line_buf:sub(nl + 1)
          if handle_sse_line(line) then
            return
          end
        end
      end)
    end,
  }, function(out)
    if handle.cancelled then
      return
    end
    vim.schedule(function()
      if handle.cancelled or done then
        return
      end
      if line_buf ~= "" then
        if handle_sse_line(line_buf) then
          return
        end
      end
      -- Graceful fallback if server responded with plain JSON instead of SSE
      if not saw_sse and raw_buf ~= "" then
        local dok, res = pcall(vim.json.decode, raw_buf)
        if dok and type(res) == "table" then
          if res.error then
            return finish(vim.inspect(res.error), nil)
          end
          return finish(nil, res)
        end
      end
      if out.code ~= 0 then
        return finish((out.stderr ~= "" and out.stderr or ("curl exit " .. out.code)), nil)
      end
      finish(nil, {
        content = acc,
        stop_type = last_stop_type or "eof",
        timings = fallback_timings(nil),
      })
    end)
  end)

  if not ok then
    vim.schedule(function()
      finish("cannot spawn curl: " .. tostring(proc), nil)
    end)
    return handle
  end
  handle.proc = proc
  function handle:kill()
    if self.cancelled then
      return
    end
    self.cancelled = true
    kill_proc()
  end
  return handle
end

return M
