-- Backend adapter: llama-server `POST /completion` (raw prompt) through `curl`.
-- Kept deliberately thin so another adapter (vLLM `/v1/completions`) can be added later.
local config = require("local_fim.config")

local M = {}

--- Send a completion request.  Returns a handle with :kill() / .cancelled.
--- @param prompt string
--- @param params table  from builder.build().params
--- @param cb fun(err: string|nil, res: table|nil)  called on the main loop; NOT called if cancelled
function M.complete(prompt, params, cb)
  local opts = config.options
  local body = vim.deepcopy(params)
  body.prompt = prompt
  local json = vim.json.encode(body)
  local handle = { cancelled = false }
  local ok, proc = pcall(vim.system, {
    "curl", "-sS", "-X", "POST", opts.url,
    "-H", "Content-Type: application/json",
    "--max-time", tostring(opts.request_timeout_s),
    "--data-binary", "@-",
  }, { stdin = json, text = true }, function(out)
    if handle.cancelled then
      return
    end
    vim.schedule(function()
      if handle.cancelled then
        return
      end
      if out.code ~= 0 then
        return cb((out.stderr ~= "" and out.stderr or ("curl exit " .. out.code)), nil)
      end
      local dok, res = pcall(vim.json.decode, out.stdout)
      if not dok or type(res) ~= "table" then
        return cb("bad json from server", nil)
      end
      if res.error then
        return cb(vim.inspect(res.error), nil)
      end
      cb(nil, res)
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb("cannot spawn curl: " .. tostring(proc), nil)
    end)
    return handle
  end
  handle.proc = proc
  function handle:kill()
    if self.cancelled then
      return
    end
    self.cancelled = true
    pcall(function()
      self.proc:kill(15) -- SIGTERM: closes the socket -> llama-server releases the slot
    end)
  end
  return handle
end

return M
