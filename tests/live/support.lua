-- tests/live/support.lua
-- The common part of the live tests in tests/live/: arguments, masking
-- of secrets, checks with counters, temporary files, the scenarios and
-- their order, cleanup and the last lines.
--
-- A script makes a run, adds its scenarios in their order and hands
-- over to main, which ends the process:
--
--   local live = require("tests.live.support").new({
--      prog = "s3.lua", title = "Live test of lcloud against AWS S3.",
--      banner = "S3 live test", provider = "s3",
--      secrets = { "AWS_SECRET_ACCESS_KEY" } })
--   live:scenario("basic", "small objects", function() ... end)
--   live:main({ missing = ..., setup = ..., cleanup = ... })
--
-- Every line of output goes through the masker of lcloud, which knows
-- the secrets of the environment and hides signatures. A check prints
-- [OK] or [FAIL], skip prints [SKIP], info prints [INFO]; the counts
-- of all three end the run. A run in which no scenario ran a check
-- is no success.
--
-- Exit code: 0 = all checks passed, 1 = a check failed or no scenario
-- ran a check (or a call that argparse refuses), 2 = an unknown scenario or a
-- missing required variable (a line "set ..." on stderr).

local argparse = require("argparse")
local lcloud = require("lcloud")
local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")

local M = {}

local Run = {}
Run.__index = Run

--- How far a time of the server may be from the clock of this computer,
-- in seconds: a wider window proves nothing more, a narrower one fails
-- on a clock that is a few minutes off.
Run.clockSlack = 900

--- The password of a proxy URL `scheme://user:password@host`, or nil.
function M.proxyPassword(url)
   return url and url:match("^%a[%w+.-]*://[^:/@]*:([^@]+)@")
end

--- A new run.
-- `opts`: `prog` (the name in --help), `title` (the line of --help),
-- `banner` (the first line of the output, after the version),
-- `provider` (the `info.provider` that checkKind expects) and
-- `secrets` (names of variables whose values are masked).
function M.new(opts)
   local self = setmetatable({
         prog = opts.prog, title = opts.title, banner = opts.banner,
         provider = opts.provider, masker = errors.newMasker(),
         scenarios = {}, tmpfiles = {},
         passed = 0, failed = 0, skipped = 0,
         -- all objects of the run go below this prefix
         prefix = "lcloud_live/" .. crypto.hex(crypto.random(6)) .. "/",
   }, Run)
   for _, name in ipairs(opts.secrets or {}) do
      self:secret(util.var(name))
   end
   return self
end

----------------------------------------------------------------------
-- output

--- Mask a value in all later output (nil and short values are ignored).
function Run:secret(s) self.masker:add(s) end

--- A text without secrets, on one line, at most 400 characters.
function Run:mask(text)
   text = self.masker:mask(tostring(text)):gsub("[\r\n]+", " ")
   if #text > 400 then text = text:sub(1, 400) .. "..." end
   return text
end

--- A failure as text: message, kind, code, status and request id.
function Run.describe(_, msg, info)
   if type(info) ~= "table" then return tostring(msg) end
   return string.format("%s [kind %s, code %s, status %s, request %s]",
                        tostring(msg), tostring(info.kind),
                        tostring(info.code), tostring(info.status),
                        tostring(info.requestId))
end

--- One check: [OK] or [FAIL] with the masked detail. Returns `ok`.
function Run:check(label, ok, detail)
   if ok then
      self.passed = self.passed + 1
      print("  [OK] " .. label)
   else
      self.failed = self.failed + 1
      print("  [FAIL] " .. label
            .. (detail ~= nil and (" -> " .. self:mask(detail)) or ""))
   end
   return ok
end

function Run:info(text) print("  [INFO] " .. self:mask(text)) end

function Run:skip(text)
   self.skipped = self.skipped + 1
   print("  [SKIP] " .. self:mask(text))
end

--- Check a result that must succeed; the detail of a failure comes
-- from `msg, info`. Returns `r`.
function Run:checkOk(label, r, msg, info)
   self:check(label, r ~= nil and r ~= false,
              r == nil and self:describe(msg, info) or nil)
   return r
end

--- Check a failure of a kind (or of one of a list of kinds) of the
-- provider of the run. Returns whether it held, and `info`.
function Run:checkKind(label, kinds, r, msg, info)
   if type(kinds) == "string" then kinds = { kinds } end
   local ok = false
   if r == nil and type(info) == "table"
      and info.provider == self.provider then
      for _, kind in ipairs(kinds) do
         if info.kind == kind then ok = true end
      end
   end
   self:check(label, ok, r ~= nil and ("it succeeded: " .. tostring(r))
                 or self:describe(msg, info))
   return ok, info
end

----------------------------------------------------------------------
-- local files

--- A fresh temporary file (from `util.tmpFile`), removed at the end of
-- the run whatever happens.
function Run:tmpFile()
   local path = assert(util.tmpFile())
   self.tmpfiles[#self.tmpfiles + 1] = path
   return path
end

function Run.writeFile(_, path, data)
   local f = assert(io.open(path, "wb"))
   assert(f:write(data))
   assert(f:close())
end

function Run.readFile(_, path)
   local f = io.open(path, "rb")
   if not f then return nil end
   local s = f:read("a")
   f:close()
   return s
end

--- Write `size` bytes of random data into `path`; returns the SHA-256
-- of the file in hex.
function Run.makeFile(_, path, size)
   local f = assert(io.open(path, "wb"))
   local digest = crypto.newDigest("sha256")
   local block = crypto.random(1024 * 1024)
   local written, i = 0, 0
   while written < size do
      -- each MiB another rotation of the block (seven in turn), so
      -- that neighbors differ
      i = i + 1
      local chunk = block:sub(i % 7 + 1) .. block:sub(1, i % 7)
      chunk = chunk:sub(1, size - written)
      digest:update(chunk)
      assert(f:write(chunk))
      written = written + #chunk
   end
   assert(f:close())
   return crypto.hex(digest:final())
end

--- The SHA-256 of a file in hex, or nil when it cannot be read.
function Run.fileSha(_, path)
   local f = io.open(path, "rb")
   if not f then return nil end
   local digest = crypto.newDigest("sha256")
   while true do
      local s = f:read(1024 * 1024)
      if not s then break end
      digest:update(s)
   end
   f:close()
   return crypto.hex(digest:final())
end

----------------------------------------------------------------------
-- scenarios

--- Add a scenario; they run in the order they were added. With
-- `onlyNamed`, it runs only when --scenario names it.
function Run:scenario(name, help, fn, onlyNamed)
   self.scenarios[#self.scenarios + 1] = { name = name, help = help,
                                           fn = fn, onlyNamed = onlyNamed }
end

function Run:help()
   local lines = { "Scenarios (all but those marked * without --scenario):" }
   for _, s in ipairs(self.scenarios) do
      lines[#lines + 1] = string.format("   %-10s %s%s", s.name, s.help,
                                        s.onlyNamed and " *" or "")
   end
   lines[#lines + 1] = "The variables are described in the head of the"
      .. " script."
   return table.concat(lines, "\n")
end

local function positive(s)
   local n = tonumber(s)
   if n and n > 0 then return n end
   return nil, "the size must be a number above 0"
end

-- the arguments; an unknown scenario ends the process with 2
function Run:parse()
   local parser = argparse(self.prog, self.title):epilog(self:help())
   parser:option("--scenario", "Only run the named scenario (repeatable).")
      :count("*")
   parser:option("--size-mb", "Size of the file of the scenario large"
                    .. " in MiB.", "100")
      :convert(positive)
   parser:flag("--keep", "Keep the test objects: no cleanup at the end.")
   local args = parser:parse()
   local known = {}
   for _, s in ipairs(self.scenarios) do known[s.name] = true end
   self.wanted = {}
   for _, name in ipairs(args.scenario) do
      if not known[name] then
         io.stderr:write("unknown scenario '" .. name .. "'\n\n"
                            .. self:help() .. "\n")
         os.exit(2)
      end
      self.wanted[name] = true
   end
   self.selected = #args.scenario > 0
   return args
end

-- setup, the scenarios and cleanup; a failure of setup skips the rest
function Run:runAll(hooks)
   if hooks.setup and hooks.setup() == false then return end
   local before = self.passed + self.failed
   for _, s in ipairs(self.scenarios) do
      local run
      if self.selected then
         run = self.wanted[s.name]
      else
         run = not s.onlyNamed
      end
      if run then
         print("-- " .. s.name)
         local ok, err = pcall(s.fn)
         if not ok then
            self:check(s.name .. " runs to its end", false, err)
         end
      end
   end
   self.ranChecks = self.passed + self.failed > before
   if self.args.keep then
      self:info("--keep: the objects below " .. self.prefix .. " stay")
   end
   if hooks.cleanup then
      print("-- cleanup")
      hooks.cleanup(self.args.keep)
   end
end

--- Parse the arguments, check the variables, run setup, the scenarios
-- and cleanup, remove the temporary files, print the counts and end
-- the process.
-- `hooks`: `missing()` returns a list of lines "set ..." for the
-- required variables that are not set (empty or nil when all are
-- there); `setup()` makes what the scenarios need and returns false
-- after a failed check; `cleanup(keep)` removes the objects of the
-- run, unless `keep` (--keep) is true, and checks what must not stay
-- even then.
function Run:main(hooks)
   self.args = self:parse()
   local missing = hooks.missing and hooks.missing() or {}
   if #missing > 0 then
      io.stderr:write(table.concat(missing, "\n") .. "\n")
      os.exit(2)
   end

   print(tostring(lcloud._VERSION) .. ", " .. self.banner)
   -- whatever escapes the scenarios comes out masked, and the
   -- temporary files go in any case
   local ok, err = pcall(self.runAll, self, hooks)
   if not ok then self:check("the run goes to its end", false, err) end
   for _, p in ipairs(self.tmpfiles) do os.remove(p) end

   print(string.format("\n%d passed, %d failed, %d skipped", self.passed,
                       self.failed, self.skipped))
   if self.failed > 0 then
      print(string.format("Done, %d check(s) failed.", self.failed))
      os.exit(1)
   end
   if not self.ranChecks then
      print("Done, but no scenario ran a check.")
      os.exit(1)
   end
   print("Done, all checks passed.")
   os.exit(0)
end

return M
