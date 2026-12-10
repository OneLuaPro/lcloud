--- Start and stop the test server of spec/support/server.lua.
--
-- The server runs in a Lua interpreter of its own. `luv.exepath()` is
-- that interpreter under `lua`, but under the `busted.exe` launcher of
-- OneLuaPro it is the launcher, which would run server.lua as a second
-- busted run. So a program whose name does not start with `lua` is
-- replaced by `lua.exe` (Windows) or `lua` next to it. The variable
-- `LCLOUD_TEST_LUA` names the interpreter instead.
-- @module spec.support.testserver

local luv = require("luv")

local M = {}

local windows = package.config:sub(1, 1) == "\\"

-- the directory of this file, so that the tests may start anywhere
local here = debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or "."

-- reads the environment; the tests replace it
M.var = os.getenv

local function exists(path)
   local f = io.open(path, "rb")
   if f then f:close() end
   return f ~= nil
end

--- The Lua interpreter for the server.
-- @treturn string the path
function M.interpreter()
   local set = M.var("LCLOUD_TEST_LUA")
   if set and set ~= "" then return set end
   local exe = assert(luv.exepath())
   local dir, name = exe:match("^(.-)([^/\\]+)$")
   if name:lower():find("^lua") then return exe end
   local lua = dir .. (windows and "lua.exe" or "lua")
   if not exists(lua) then
      error("no Lua interpreter for the test server next to " .. exe
               .. "; set LCLOUD_TEST_LUA", 2)
   end
   return lua
end

--- Start the server.
-- @treturn file the pipe to the server, for `stop`
-- @treturn string its base URL, e.g. `http://127.0.0.1:50123`
function M.start()
   local cmd = string.format('"%s" "%s/server.lua"', M.interpreter(), here)
   -- cmd.exe drops the outer quotes of a command that starts with one
   if windows then cmd = '"' .. cmd .. '"' end
   local proc = assert(io.popen(cmd, "r"))
   local line = proc:read("l")
   local port = tonumber(line)
   if not port then
      proc:close()
      error("the test server did not start (" .. cmd .. "): "
               .. tostring(line), 2)
   end
   return proc, "http://127.0.0.1:" .. port
end

--- Stop the server.
-- @tparam file proc from `start`
-- @string base from `start`
function M.stop(proc, base)
   require("lcloud.core.http").new():request({ url = base .. "/quit" })
   proc:close()
end

return M
