local path = require("lcloud.path")

describe("lcloud.path", function()
   it("parses URIs", function()
      assert.are.same({ "s3", "bucket", "a/b.txt" },
                      { path.parse("s3://bucket/a/b.txt") })
      assert.are.same({ "az", "container", "" },
                      { path.parse("az://container") })
      assert.are.same({ "gs", "b", "dir/" }, { path.parse("GS://b/dir/") })
      assert.has_error(function() path.parse("/local/file") end,
                       "not a cloud URI: '/local/file'")
      assert.has_error(function() path.parse("s3://") end,
                       "not a cloud URI: 's3://'")
      assert.has_error(function() path.parse(42) end,
                       "cloud URI expected, got number")
      assert.is_true(path.isUri("s3://b"))
      assert.is_false(path.isUri("C:\\data\\x.csv"))
      assert.is_false(path.isUri(nil))
   end)

   it("splits names", function()
      local p = path.new(nil, "s3://bucket/export/2026/archive.tar.gz")
      assert.are.equal("s3", p:scheme())
      assert.are.equal("bucket", p:bucket())
      assert.are.equal("export/2026/archive.tar.gz", p:key())
      assert.are.equal("archive.tar.gz", p:name())
      assert.are.equal("archive.tar", p:stem())
      assert.are.equal(".gz", p:suffix())
      local dot = path.new(nil, "s3://b/.profile")
      assert.are.equal(".profile", dot:stem())
      assert.are.equal("", dot:suffix())
      assert.are.equal("b", path.new(nil, "s3://b"):name())
   end)

   it("normalizes slashes and keeps a trailing one", function()
      local p = path.new(nil, "s3://b/dir//sub/")
      assert.are.equal("s3://b/dir/sub/", p:uri())
      assert.are.equal("s3://b/dir/sub/", tostring(p))
      assert.is_true(p == path.new(nil, "s3://b/dir/sub/"))
      assert.is_false(p == path.new(nil, "s3://b/dir/sub"))
      assert.are.equal("dir/sub/", p:key())
      assert.are.equal("sub", p:name())
      assert.are.equal("s3://b/a/b", path.new(nil, "s3://b//a//b"):uri())
      -- a bucket has one form
      assert.are.equal("s3://b", path.new(nil, "s3://b/"):uri())
      assert.is_true(path.new(nil, "s3://b") == path.new(nil, "s3://b/"))
      assert.are.equal("s3://b", path.new(nil, "s3://b//"):uri())
   end)

   it("walks up to directories", function()
      local p = path.new(nil, "s3://b/x/y/z.txt")
      assert.are.equal("s3://b/x/y/", p:parent():uri())
      assert.are.equal("s3://b/x/", p:parent():parent():uri())
      assert.are.equal("s3://b", p:parent():parent():parent():uri())
      assert.are.equal("s3://b/x/",
                       path.new(nil, "s3://b/x/y/"):parent():uri())
      assert.are.equal("s3://b", path.new(nil, "s3://b/x"):parent():uri())
      assert.are.equal("s3://b", path.new(nil, "s3://b"):parent():uri())
   end)

   it("joins with / and join()", function()
      local base = path.new(nil, "s3://b/export/")
      assert.are.equal("s3://b/export/data/a.zip",
                       (base / "data" / "a.zip"):uri())
      assert.are.equal("s3://b/export/x/y", base:join("x", "y"):uri())
      assert.are.equal("s3://b/export/x/y/", (base / "x/y/"):uri())
      -- with or without a trailing slash on the base
      assert.are.equal("s3://b/export/x",
                       (path.new(nil, "s3://b/export") / "x"):uri())
      assert.are.equal("s3://b/x", (path.new(nil, "s3://b") / "x"):uri())
      assert.has_error(function() return base / "/abs" end,
                       "cannot join an absolute path: '/abs'")
      assert.has_error(function() return base / "s3://c/d" end,
                       "cannot join an absolute path: 's3://c/d'")
      assert.has_error(function() return base:join(1) end,
                       "path component must be a string")
   end)

   it("needs an fs object for I/O", function()
      local p = path.new(nil, "s3://b/x")
      for name, fn in pairs({
            exists = function() p:exists() end,
            stat = function() p:stat() end,
            ls = function() p:ls() end,
            glob = function() p:glob("*") end,
            read = function() p:read() end,
            write = function() p:write("x") end,
            uploadFrom = function() p:uploadFrom("f") end,
            downloadTo = function() p:downloadTo("f") end,
            copyTo = function() p:copyTo("s3://b/y") end,
            rm = function() p:rm() end,
            presign = function() p:presign() end }) do
         assert.has_error(fn, "this path has no fs object", name)
      end
   end)
end)
