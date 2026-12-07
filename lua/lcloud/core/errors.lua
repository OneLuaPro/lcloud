--- The error model of lcloud.
--
-- Misuse of the API raises `error()`. A failure of the service, the
-- network or a local file returns `nil, errmsg, info`, where `info` is
-- a table:
--
-- * `provider`: `"s3"`, `"azure"`, `"gcs"`, or `"local"` for files
-- * `kind`: a provider-neutral category, one of `errors.kinds`
-- * `code`: the provider's code, unchanged (`NoSuchKey`, ...)
-- * `status`: the HTTP status, when there was a response
-- * `retryable`: whether a new attempt makes sense
-- * `requestId`: the provider's request id, for support
--
-- Backends map codes and statuses to a kind; the core does it for
-- `Timeout`, `Transport`, `Certificate` and `Aborted` from the curl
-- errors.
-- @module lcloud.core.errors

local M = {}

--- The kinds, each with its default for `retryable`.
-- @table kinds
M.kinds = {
   NotFound = false,     -- object or bucket missing
   AccessDenied = false, -- rights missing
   Auth = false,         -- key or signature wrong, token expired
   Conflict = false,     -- condition or state does not fit
   Invalid = false,      -- request rejected by the service
   Throttled = true,     -- too many requests
   Server = true,        -- failure at the provider (5xx)
   Timeout = true,       -- time limit hit
   Transport = true,     -- connection, DNS, TLS, proxy
   Certificate = false,  -- TLS certificate not trusted, CA bundle bad
   Aborted = false,      -- aborted by a progress function
   NotSupported = false, -- the provider cannot do this
}

--- Make an info table.
-- Raises an error for an unknown kind, because that is a bug in the
-- caller. `retryable` defaults to the kind's default.
-- @tab t the fields; `kind` and `provider` are required
-- @treturn tab
function M.info(t)
   if M.kinds[t.kind] == nil then
      error("unknown error kind '" .. tostring(t.kind) .. "'", 2)
   end
   if type(t.provider) ~= "string" then
      error("error info needs a provider", 2)
   end
   local info = {}
   for k, v in pairs(t) do info[k] = v end
   if info.retryable == nil then info.retryable = M.kinds[t.kind] end
   return info
end

--- Return a failure: `nil, msg, info`.
-- @string msg the message
-- @tab t the fields of the info table, as for `info`
-- @return nil
-- @treturn string msg
-- @treturn tab info
function M.fail(msg, t)
   return nil, msg, M.info(t)
end

--- The failure of an aborted transfer.
-- @string provider
-- @return nil
-- @treturn string `"aborted"`
-- @treturn tab info with kind `Aborted`
function M.aborted(provider)
   return M.fail("aborted", { provider = provider, kind = "Aborted" })
end

--- A generic kind for an HTTP status.
-- Backends refine this with the provider's codes.
-- @int status
-- @treturn string kind
function M.kindOfStatus(status)
   if status == 404 then return "NotFound" end
   if status == 401 then return "Auth" end
   if status == 403 then return "AccessDenied" end
   if status == 409 or status == 412 then return "Conflict" end
   if status == 429 or status == 503 then return "Throttled" end
   if status == 408 or status == 504 then return "Timeout" end
   if status >= 500 then return "Server" end
   return "Invalid"
end

--- Whether the core repeats a request that got this status.
-- @int status
-- @treturn bool
function M.isRetryableStatus(status)
   return status == 408 or status == 429 or status == 500
      or status == 502 or status == 503 or status == 504
end

-- curl errors by name; the rest is a Transport error
local curlKinds = {
   OPERATION_TIMEDOUT = { "Timeout", true },
   ABORTED_BY_CALLBACK = { "Aborted", false },
   PEER_FAILED_VERIFICATION = { "Certificate", false },
   SSL_CACERT = { "Certificate", false },
   SSL_CACERT_BADFILE = { "Certificate", false },
   SSL_CERTPROBLEM = { "Certificate", false },
   SSL_ISSUER_ERROR = { "Certificate", false },
   SSL_CRL_BADFILE = { "Certificate", false },
   URL_MALFORMAT = { "Invalid", false },
   UNSUPPORTED_PROTOCOL = { "Invalid", false },
   WRITE_ERROR = { "Transport", false },
   READ_ERROR = { "Transport", false },
}

--- Map a curl error to a failure.
-- @param err the error object of Lua-cURLv3, or a message
-- @string provider
-- @return nil
-- @treturn string msg
-- @treturn tab info, with `code` set to the curl error name
function M.fromCurl(err, provider)
   local name, msg
   if type(err) == "userdata" or type(err) == "table" then
      name, msg = err:name(), err:msg()
   else
      msg = tostring(err)
      name = msg:match("%[CURL%-EASY%]%[([%u_]+)%]")
   end
   local k = curlKinds[name] or { "Transport", true }
   if k[1] == "Aborted" then return M.aborted(provider) end
   return M.fail(msg, { provider = provider, kind = k[1],
                        retryable = k[2], code = name })
end

-- -------------------------------------------------------------------
-- masking of secrets

--- A masker hides secrets in messages.
-- Backends add every key, token and secret they hold; `mask` replaces
-- them, and also anything that looks like a signature in a URL or
-- header, by `***`.
-- @treturn tab with `add(secret)` and `mask(text)`
function M.newMasker()
   local secrets = {}
   local m = {}

   function m.add(_, s)
      if type(s) == "string" and #s >= 4 then
         secrets[#secrets + 1] = s
         table.sort(secrets, function(a, b) return #a > #b end)
      end
   end

   function m.mask(_, text)
      text = tostring(text)
      for _, s in ipairs(secrets) do
         local out, pos = {}, 1
         while true do
            local a, b = text:find(s, pos, true)
            if not a then break end
            out[#out + 1] = text:sub(pos, a - 1)
            out[#out + 1] = "***"
            pos = b + 1
         end
         out[#out + 1] = text:sub(pos)
         text = table.concat(out)
      end
      text = text:gsub("([Ss]ig[%w%-]*=)[%w%%/+=]+", "%1***")
      text = text:gsub("(SharedKey%s+[^:%s]+:)[%w+/=]+", "%1***")
      text = text:gsub("([Bb]earer%s+)[%w%-%._~+/=]+", "%1***")
      return text
   end

   return m
end

return M
