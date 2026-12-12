--- Small helpers of the lcloud core: environment, URI encoding, query
-- strings, time formats and a clock.
--
-- Internal module; backends and the API use it, user scripts do not.
-- @module lcloud.core.util

local M = {}

local okLuv, luv = pcall(require, "luv")
if not okLuv then luv = nil end
local okSocket, socket = pcall(require, "socket")
if not okSocket then socket = nil end

-- -------------------------------------------------------------------
-- environment

--- Read an environment variable.
-- @string name the variable
-- @treturn ?string its value; `nil` when unset or empty
function M.var(name)
   local v = os.getenv(name)
   if v == "" then return nil end
   return v
end

-- -------------------------------------------------------------------
-- URI encoding

--- Percent-encode a string the way AWS and Azure sign it.
-- Everything except the unreserved characters `A-Z a-z 0-9 - . _ ~` is
-- encoded, with upper-case hex digits.
-- @string s the text
-- @bool[opt] keepSlash keep `/` unencoded (for paths)
-- @treturn string
function M.uriEncode(s, keepSlash)
   s = tostring(s)
   -- spelled out: %w follows the locale of the C library and may take
   -- bytes above 127 for letters (e.g. after os.setlocale(""))
   local out = s:gsub("[^A-Za-z0-9%-%._~/]", function(c)
                         return string.format("%%%02X", c:byte())
   end)
   if not keepSlash then out = out:gsub("/", "%%2F") end
   return out
end

--- Decode a percent-encoded string.
-- @string s the encoded text
-- @treturn string
function M.uriDecode(s)
   return (s:gsub("%%(%x%x)", function(h)
                     return string.char(tonumber(h, 16))
   end))
end

--- Build a sorted, encoded query string.
-- A value of `true` or `""` gives `name=` (an empty value), as the
-- canonical requests of SigV4 need it.
-- @tab query `{name = value}`
-- @treturn string the query without a leading `?`
function M.queryString(query)
   local keys = {}
   for k in pairs(query or {}) do keys[#keys + 1] = k end
   table.sort(keys)
   local parts = {}
   for _, k in ipairs(keys) do
      local v = query[k]
      if v == true then v = "" end
      parts[#parts + 1] = M.uriEncode(k) .. "=" .. M.uriEncode(v)
   end
   return table.concat(parts, "&")
end

-- -------------------------------------------------------------------
-- time formats; all times are UTC seconds since the epoch, as
-- os.time() gives them

local months = {
   Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
   Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}

--- Seconds since the epoch for a UTC date.
-- Unlike `os.time`, this does not depend on the local time zone.
-- @int year
-- @int month 1-12
-- @int day 1-31
-- @int[opt=0] hour
-- @int[opt=0] min
-- @int[opt=0] sec
-- @treturn int
function M.timegm(year, month, day, hour, min, sec)
   -- days from civil, after Howard Hinnant
   local y = month <= 2 and year - 1 or year
   local era = (y >= 0 and y or y - 399) // 400
   local yoe = y - era * 400
   local mp = (month + 9) % 12
   local doy = (153 * mp + 2) // 5 + day - 1
   local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
   local days = era * 146097 + doe - 719468
   return days * 86400 + (hour or 0) * 3600 + (min or 0) * 60 + (sec or 0)
end

--- Time in the SigV4 format, e.g. `20130524T000000Z`.
-- @int[opt] t seconds since the epoch; default now
-- @treturn string
function M.amzDate(t)
   return os.date("!%Y%m%dT%H%M%SZ", t or os.time())
end

--- Time in the HTTP format, e.g. `Fri, 05 Dec 2025 12:00:00 GMT`.
-- @int[opt] t seconds since the epoch; default now
-- @treturn string
function M.httpDate(t)
   -- %a and %b follow the C locale only when nobody changed it, so the
   -- names come from fixed tables
   t = t or os.time()
   local d = os.date("!*t", t)
   local wdays = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
   local mnames = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug",
                    "Sep", "Oct", "Nov", "Dec" }
   return string.format("%s, %02d %s %04d %02d:%02d:%02d GMT",
                        wdays[d.wday], d.day, mnames[d.month], d.year,
                        d.hour, d.min, d.sec)
end

--- Time in ISO 8601, e.g. `2025-12-05T12:00:00Z`.
-- @int[opt] t seconds since the epoch; default now
-- @treturn string
function M.isoDate(t)
   return os.date("!%Y-%m-%dT%H:%M:%SZ", t or os.time())
end

--- Parse an HTTP date (`Fri, 05 Dec 2025 12:00:00 GMT`).
-- @string s the date
-- @treturn ?int seconds since the epoch, or `nil` when not a date
function M.parseHttpDate(s)
   if not s then return nil end
   local day, mon, year, h, mi, sec =
      s:match("(%d+)[%s%-](%a%a%a)[%s%-](%d+)%s+(%d+):(%d+):(%d+)")
   if not day or not months[mon] then return nil end
   year = tonumber(year)
   if year < 100 then year = year + (year < 70 and 2000 or 1900) end
   return M.timegm(year, months[mon], tonumber(day), tonumber(h),
                   tonumber(mi), tonumber(sec))
end

--- Parse an ISO 8601 time (`2025-12-05T12:00:00.000Z`, also with an
-- offset like `+01:00`). Fractions of a second are dropped.
-- @string s the time
-- @treturn ?int seconds since the epoch, or `nil` when not a time
function M.parseIsoDate(s)
   if not s then return nil end
   local y, mo, d, h, mi, sec, rest =
      s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
   if not y then return nil end
   local t = M.timegm(tonumber(y), tonumber(mo), tonumber(d), tonumber(h),
                      tonumber(mi), tonumber(sec))
   rest = rest:gsub("^%.%d+", "")
   local sign, oh, om = rest:match("^([%+%-])(%d%d):?(%d%d)$")
   if sign then
      local off = tonumber(oh) * 3600 + tonumber(om) * 60
      t = sign == "+" and t - off or t + off
   elseif rest ~= "" and rest ~= "Z" and rest ~= "z" then
      return nil
   end
   return t
end

--- What the headers of a GET response say about the object, for
-- resuming a broken download.
-- @int status 200 or 206
-- @tab headers with lower-case names
-- @treturn tab `{version, size, first}`: `version` the strong ETag
-- without quotes (`nil` for a weak or missing one), `size` the size of
-- the whole object (from `Content-Range` with 206, else from
-- `Content-Length`; `nil` when unknown), `first` the first byte of the
-- body (from `Content-Range` with 206, else 0; `nil` when unknown)
function M.getMeta(status, headers)
   local function int(v)
      local n = tonumber(v or "")
      return n and math.tointeger(n)
   end
   local etag = headers["etag"]
   local version
   if etag and not etag:find("^W/") then
      version = etag:match('^"(.*)"$') or etag
      if version == "" then version = nil end
   end
   if status == 206 then
      local first, total = (headers["content-range"] or "")
         :match("^bytes%s+(%d+)%-%d+/(%S+)$")
      return { version = version, size = int(total), first = int(first) }
   end
   return { version = version, first = 0,
            size = int(headers["content-length"]) }
end

-- -------------------------------------------------------------------
-- clock

--- A clock in seconds for measuring intervals: monotonic with luv
-- (`hrtime`), else the time of day from LuaSocket or `os.time()`;
-- sub-second resolution with luv or LuaSocket.
-- @treturn number
function M.now()
   if luv then return luv.hrtime() / 1e9 end
   if socket then return socket.gettime() end
   return os.time()
end

--- Wait for some seconds.
-- @number s seconds; fractions are honored when luv or LuaSocket is
-- there
function M.sleep(s)
   if s <= 0 then return end
   if luv then
      luv.sleep(math.floor(s * 1000 + 0.5))
   elseif socket then
      socket.sleep(s)
   else
      local stop = os.time() + math.ceil(s)
      while os.time() < stop do end
   end
end

-- -------------------------------------------------------------------
-- temporary files

local windows = package.config:sub(1, 1) == "\\"

--- Whether lcloud runs on Windows.
M.windows = windows

-- the directory for temporary files, without a trailing separator
local function tmpDir()
   local dir
   if windows then
      dir = M.var("TEMP") or M.var("TMP") or M.var("TMPDIR")
   else
      dir = M.var("TMPDIR") or M.var("TEMP") or M.var("TMP")
   end
   return ((dir or "/tmp"):gsub("[/\\]+$", ""))
end

--- A name for a temporary file, which is not created.
-- `lcloud-<time>-<random>.tmp` in `TEMP`, `TMP` or `TMPDIR` (Windows)
-- or `TMPDIR`, `TEMP` or `TMP` (others), else in `/tmp`. The random
-- part has 64 bits from OpenSSL, not from `math.random`, so processes
-- with the same `math.randomseed` get different names.
-- @treturn string
function M.tmpName()
   local crypto = require("lcloud.core.crypto")
   return string.format("%s/lcloud-%d-%s.tmp", tmpDir(), os.time(),
                        crypto.hex(crypto.random(8)))
end

--- A free name next to a file, for a file of our own.
-- `path .. "." .. <12 hex digits> .. suffix`, with random digits from
-- OpenSSL, so that processes with the same target do not meet. A name
-- that exists already is skipped: the file of someone else is neither
-- used nor removed. The file is not created.
-- @string path
-- @string suffix e.g. `".lcloud-part"`
-- @treturn string
function M.siblingName(path, suffix)
   local crypto = require("lcloud.core.crypto")
   while true do
      local name = path .. "." .. crypto.hex(crypto.random(6)) .. suffix
      local f = io.open(name, "rb")
      if not f then return name end
      f:close()
   end
end

--- Make a temporary file for data of the user.
--
-- Outside Windows, the file is created at once, empty, readable only
-- by its owner, under a name nobody can guess or take first: in
-- `TMPDIR`, `TEMP` or `TMP` (the first that is set, else `/tmp`) with
-- `fs_mkstemp` of luv, or without it in `/tmp` with `os.tmpname`,
-- which uses `mkstemp` there too. The caller may open the file again
-- by its name, but must not delete and make it anew.
--
-- On Windows, where `TEMP` belongs to the user, the file is not
-- created; its name comes from `tmpName`.
-- @treturn ?string the file name
-- @treturn ?string message, when no file could be made
function M.tmpFile()
   if windows then return M.tmpName() end
   -- fs_mkstemp came with libuv 1.34; an older luv takes os.tmpname
   if luv and luv.fs_mkstemp then
      local fd, path = luv.fs_mkstemp(tmpDir() .. "/lcloud-XXXXXX")
      if not fd then return nil, tostring(path) end
      luv.fs_close(fd)
      return path
   end
   -- a Lua built for POSIX (as for Linux and macOS) makes the file
   -- with mkstemp in /tmp
   local ok, path = pcall(os.tmpname)
   if not ok then return nil, tostring(path) end
   return path
end

-- -------------------------------------------------------------------
-- tables

--- Shallow copy of a table.
-- @tab t
-- @treturn tab
function M.copy(t)
   local c = {}
   for k, v in pairs(t or {}) do c[k] = v end
   return c
end

return M
