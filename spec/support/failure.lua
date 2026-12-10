--- The check of a failure `nil, msg, info`, shared by the specs.
--
--     local failure = require("spec.support.failure")("s3")
--     local info, msg = failure("NotFound", b:head(bucket, "missing"))
--
-- The check wants no result, a message, and an info table with the
-- provider, the kind and the `retryable` of that kind; `status`,
-- `code` and `requestId` must have their types where they are given.
-- @module spec.support.failure

local assert = require("luassert")
local errors = require("lcloud.core.errors")

--- The check for one provider.
-- @string provider
-- @treturn func `function(kind, r, msg, info)`, which returns `info,
-- msg`
return function(provider)
   return function(kind, r, msg, info)
      assert.is_nil(r)
      assert.is_string(msg)
      assert.is_table(info, "a failure needs an info table")
      assert.are.equal(provider, info.provider)
      assert.are.equal(kind, info.kind, msg)
      assert.is_boolean(info.retryable)
      assert.are.equal(errors.kinds[kind], info.retryable)
      if info.status ~= nil then assert.is_number(info.status) end
      if info.code ~= nil then assert.is_string(info.code) end
      if info.requestId ~= nil then assert.is_string(info.requestId) end
      return info, msg
   end
end
