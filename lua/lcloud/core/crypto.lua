--- Hashes, HMAC and encodings of the lcloud core, on lua-openssl.
--
-- All hash functions return raw bytes; `hex` and `base64` turn them
-- into text. Internal module.
-- @module lcloud.core.crypto

local openssl = require("openssl")

local M = {}

--- Hex encoding with lower-case digits.
-- @string s raw bytes
-- @treturn string
function M.hex(s)
   return (s:gsub(".", function(c)
                     return string.format("%02x", c:byte())
   end))
end

--- Decode hex digits.
-- @string s hex text
-- @treturn string raw bytes
function M.unhex(s)
   return (s:gsub("%x%x", function(h)
                     return string.char(tonumber(h, 16))
   end))
end

--- SHA-256 of a string.
-- @string s
-- @treturn string 32 raw bytes
function M.sha256(s)
   return openssl.digest.digest("sha256", s, true)
end

--- SHA-256 of a string as lower-case hex.
-- @string s
-- @treturn string 64 hex digits
function M.sha256Hex(s)
   return M.hex(M.sha256(s))
end

--- MD5 of a string (for `Content-MD5`).
-- @string s
-- @treturn string 16 raw bytes
function M.md5(s)
   return openssl.digest.digest("md5", s, true)
end

--- HMAC of a message.
-- @string key raw key bytes
-- @string s the message
-- @string[opt="sha256"] alg the digest
-- @treturn string raw bytes
function M.hmac(key, s, alg)
   return openssl.hmac.hmac(alg or "sha256", s, key, true)
end

--- Base64 without line breaks.
-- @string s raw bytes
-- @treturn string
function M.base64(s)
   if s == "" then return "" end
   return (openssl.base64(s, true, true):gsub("%s", ""))
end

--- Decode Base64.
-- @string s Base64 text
-- @treturn ?string raw bytes, or `nil` when `s` is not Base64
function M.unbase64(s)
   if s == "" then return "" end
   local ok, r = pcall(openssl.base64, s, false, true)
   if not ok then return nil end
   return r
end

--- An incremental digest for streams.
-- The object has `update(s)` and `final()`; `final` returns raw bytes
-- and may be called once.
-- @string[opt="sha256"] alg the digest, e.g. `"md5"`
-- @treturn tab
function M.newDigest(alg)
   local ctx = openssl.digest.new(alg or "sha256")
   local d = {}
   function d.update(_, s) ctx:update(s) end
   function d.final() return ctx:final(nil, true) end
   return d
end

--- Random bytes from the OpenSSL generator.
-- @int n how many
-- @treturn string
function M.random(n)
   return openssl.random(n)
end

return M
