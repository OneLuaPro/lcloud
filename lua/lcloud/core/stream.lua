--- Sources, sinks and progress of the lcloud core.
--
-- A **source** is a table `{size, read(n), rewind()}`. `read(n)`
-- returns a string of at most `n` bytes, or `nil` at the end, or
-- `nil, errmsg` on a local failure. `rewind()` starts over and returns
-- `true`, or `nil, errmsg`. A source made here can keep a digest of
-- what it read; `digest()` returns it once the end is reached.
--
-- A **sink** is a function `sink(chunk)`. It returns nothing (or
-- `true`) to go on, or `nil, errmsg[, info]` to stop the transfer.
--
-- Internal module.
-- @module lcloud.core.stream

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")

local M = {}

--- The failure of a local file operation.
-- `msg` is a message of `io.open`, luv or the like; "no such file"
-- gives kind `NotFound`, "permission denied" kind `AccessDenied`
-- (either in any case), the rest kind `Invalid`.
-- @function localFailure
-- @string msg the message
-- @string[opt] code for `info.code`, e.g. `"WriteError"`
-- @return nil
-- @treturn string `msg`
-- @treturn tab info with provider `"local"`
local function localFailure(msg, code)
   local kind = "Invalid"
   local lower = msg:lower()
   if lower:find("no such file", 1, true) then
      kind = "NotFound"
   elseif lower:find("permission denied", 1, true) then
      kind = "AccessDenied"
   end
   return errors.fail(msg, { provider = "local", kind = kind,
                             code = code })
end
M.localFailure = localFailure

--- A source over a string.
-- @string s the data
-- @string[opt] alg keep a digest of this algorithm, e.g. `"md5"`
-- @treturn tab source
function M.stringSource(s, alg)
   local pos = 1
   local digest = alg and crypto.newDigest(alg)
   local result
   local src = { size = #s }

   function src.read(n)
      if pos > #s then
         if digest and not result then result = digest:final() end
         return nil
      end
      local chunk = s:sub(pos, pos + n - 1)
      pos = pos + #chunk
      if digest then digest:update(chunk) end
      return chunk
   end

   function src.rewind()
      pos = 1
      if alg then digest, result = crypto.newDigest(alg), nil end
      return true
   end

   function src.digest() return result end

   return src
end

--- Size of a local file.
-- @string path
-- @treturn ?int size in bytes
-- @treturn ?string message on failure
function M.fileSize(path)
   local f, err = io.open(path, "rb")
   if not f then return nil, err end
   local size, serr = f:seek("end")
   if not size then
      -- e.g. a FIFO or a device
      serr = path .. ": " .. tostring(serr or "cannot get the size")
   else
      -- on Linux and macOS, io.open also opens a directory, and seek
      -- gives a huge number; reading from it fails, while a regular
      -- file just gives data or none
      f:seek("set", 0)
      local _, rerr = f:read(0)
      if rerr then
         size, serr = nil, path .. ": " .. tostring(rerr)
      end
   end
   f:close()
   if not size then return nil, serr end
   return size
end

--- A source over a part of a local file.
-- The file is opened on the first read and closed at the end, so many
-- sources over one file can exist at once. Besides `read`, `rewind`
-- and `digest`, the source has `close()`, which closes the file early,
-- e.g. after a failed transfer.
-- @string path the file
-- @int[opt=0] offset where to start
-- @int[opt] size how many bytes; default up to the end
-- @string[opt] alg keep a digest of this algorithm, e.g. `"sha256"`
-- @treturn ?tab source
-- @treturn ?string message
-- @treturn ?tab info, with provider `"local"`
function M.fileSource(path, offset, size, alg)
   offset = offset or 0
   local total, err = M.fileSize(path)
   if not total then return localFailure(err, "ReadError") end
   if offset > total then
      error("offset beyond the end of " .. path, 2)
   end
   size = size or (total - offset)
   if offset + size > total then
      error("size beyond the end of " .. path, 2)
   end

   local f, left, digest, result
   local src = { size = size }

   local function start()
      if f then f:close(); f = nil end
      left = size
      digest = alg and crypto.newDigest(alg)
      result = nil
   end
   start()

   function src.read(n)
      if left <= 0 then
         if f then f:close(); f = nil end
         if digest and not result then result = digest:final() end
         return nil
      end
      if not f then
         local ferr
         f, ferr = io.open(path, "rb")
         if not f then return nil, ferr end
         f:seek("set", offset + (size - left))
      end
      local s = f:read(math.min(n, left))
      if not s then
         f:close(); f = nil
         return nil, path .. ": file shorter than expected"
      end
      left = left - #s
      if digest then digest:update(s) end
      return s
   end

   function src.rewind()
      start()
      return true
   end

   function src.digest() return result end

   -- close the file early, e.g. after a failed transfer
   function src.close()
      if f then f:close(); f = nil end
   end

   return src
end

--- A sink that collects everything into a string.
-- @int[opt] limit the most bytes accepted; more stops the transfer
-- with kind `Invalid` and code `TooLarge`
-- @treturn function the sink
-- @treturn function returns the collected string
function M.collector(limit)
   local chunks, n = {}, 0
   local function sink(chunk)
      n = n + #chunk
      if limit and n > limit then
         return errors.fail("more than " .. limit .. " bytes",
                            { provider = "local", kind = "Invalid",
                              code = "TooLarge" })
      end
      chunks[#chunks + 1] = chunk
   end
   return sink, function() return table.concat(chunks) end
end

--- A sink that writes into a local file.
-- @string path the file; it is created or truncated
-- @treturn ?function the sink
-- @treturn function closes the file; returns `true` or `nil, errmsg`
-- @treturn ?string message on failure
function M.fileSink(path)
   local f, err = io.open(path, "wb")
   if not f then return localFailure(err, "WriteError") end
   local function sink(chunk)
      local ok, werr = f:write(chunk)
      if not ok then
         return localFailure(path .. ": " .. tostring(werr), "WriteError")
      end
   end
   local function close()
      local ok, cerr = f:close()
      if not ok then return nil, cerr end
      return true
   end
   return sink, close
end

-- -------------------------------------------------------------------
-- progress

--- A progress tracker over a sequence of transfers.
-- It adds up the bytes of all parts of an upload, calls the user's
-- function at most every `interval` seconds (and always for the last
-- byte), and remembers when the user aborted. As long as neither the
-- tracker nor the transfer knows the total (curl reports `(0, 0)`
-- before the headers of a download), the function is not called; the
-- caller then ends with `tracker:at(done)` once the size is known.
--
-- The tracker has two methods: `tracker:part(base)` returns a
-- `function(done, total)` for one transfer that starts at `base`
-- bytes of the sequence, to pass as `progress` to `core.http`;
-- `tracker:at(done)` reports a fixed position, e.g. after a part, and
-- returns `false` once the user aborted. `tracker.aborted` is `true`
-- after an abort. `done` never goes back: after a download starts over,
-- the calls wait until it passes the highest position reported so
-- far. `tracker.total` may be set later, e.g. once a download knows
-- the size of the object.
-- @tparam ?function fn the user's `function(done, total)`; `false` from
-- it aborts
-- @int[opt] total bytes of the whole sequence; without it, the total
-- of each single transfer is passed on
-- @number[opt=0.1] interval seconds between calls
-- @treturn tab tracker
function M.progress(fn, total, interval)
   interval = interval or 0.1
   local t = { total = total, base = 0, aborted = false }
   local last = -math.huge
   local lastDone, lastAll = -1, -1
   local maxDone = -1

   local function report(done, all, force)
      if not fn or t.aborted then return not t.aborted end
      -- never backwards, e.g. after a download started over
      if done < maxDone then return true end
      -- the last byte comes through once, not twice
      if done == lastDone and all == lastAll then return true end
      local now = util.now()
      if force or now - last >= interval then
         if done ~= lastDone or force then
            last, lastDone, lastAll = now, done, all
            maxDone = done
            if fn(done, all) == false then
               t.aborted = true
               return false
            end
         end
      end
      return true
   end

   -- a function for one transfer that starts at `base` bytes
   function t.part(_, base)
      return function(done, ptotal)
         if t.aborted then return false end
         -- nothing to report before the size is known
         if t.total == nil and ptotal == 0 then return true end
         return report(base + done, t.total or (base + ptotal), false)
      end
   end

   -- report a fixed position; false when the user aborted
   function t.at(_, done)
      local all = t.total or done
      return report(done, all, done >= all)
   end

   return t
end

return M
