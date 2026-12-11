--- Unfinished multipart uploads of S3 and GCS below a prefix.
--
-- Both services keep the parts of an upload that was neither completed
-- nor aborted, and bill them. The contract and the live scripts use
-- this module to find what a test left open, through the internal
-- `call` of the backend (ListMultipartUploads, first page only, which
-- is plenty for a test prefix).
-- @module spec.support.uploads

local xml = require("lcloud.core.xml")

local M = {}

--- The open uploads below `prefix`.
-- @tab b a backend of the module `s3` or `gcs`
-- @string bucket
-- @string prefix
-- @treturn tab a list of `{ key = ..., id = ... }`, or `nil, msg, info`
function M.list(b, bucket, prefix)
   local status, h, body = b:call({ method = "GET", bucket = bucket,
                                    query = { uploads = true,
                                              prefix = prefix },
                                    idempotent = true })
   if not status then return nil, h, body end
   local doc = xml.parse(body or "")
   local res = doc and xml.find(doc, "ListMultipartUploadsResult")
   if not res then return nil, "no ListMultipartUploadsResult" end
   local out = {}
   for _, u in ipairs(xml.all(res, "Upload")) do
      out[#out + 1] = { key = xml.text(u, "Key"),
                        id = xml.text(u, "UploadId") }
   end
   return out
end

--- Abort every open upload below `prefix`, then look again.
-- @treturn int how many were open, or `nil, msg, info`
-- @treturn int how many are still open after the aborts (0 when none
-- was found), or `nil` when the second listing failed
function M.abortAll(b, bucket, prefix)
   local list, msg, info = M.list(b, bucket, prefix)
   if not list then return nil, msg, info end
   if #list == 0 then return 0, 0 end
   for _, u in ipairs(list) do
      b:mpAbort({ bucket = bucket, key = u.key, id = u.id, etags = {} })
   end
   local left = M.list(b, bucket, prefix)
   return #list, left and #left
end

return M
