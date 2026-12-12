# Introduction

lcloud is a cloud storage client for Lua. One API covers AWS S3 (and
S3-compatible services), Azure Blob Storage and Google Cloud Storage:
a script lists, reads, writes, uploads, downloads, copies and removes
objects the same way at every provider, and makes presigned URLs.

lcloud is pure Lua for Lua 5.4 and later, developed on Lua 5.5, on
Lua-cURLv3 and lua-openssl.
Optional are luv or LuaSocket, for a finer clock and short sleeps
between retries, and lua-cjson, for the token response of an Azure
service principal; OneLuaPro brings all of them. It is developed at
[github.com/OneLuaPro/lcloud](https://github.com/OneLuaPro/lcloud) and
released under the MIT license.

## URIs

Every object is named by a URI of the form `scheme://bucket/key`. The
scheme selects the provider:

<table>
<tr><th>Scheme</th><th>Provider</th><th>Example</th></tr>
<tr><td><code>s3://</code></td>
<td>AWS S3 and S3-compatible services</td>
<td><code>s3://bucket/logs/2026/a.csv</code></td></tr>
<tr><td><code>az://</code></td>
<td>Azure Blob Storage; the bucket is the container</td>
<td><code>az://container/export/data.csv</code></td></tr>
<tr><td><code>gs://</code></td>
<td>Google Cloud Storage</td>
<td><code>gs://bucket/in/data.csv</code></td></tr>
</table>

A URI that ends in `/`, or names only the bucket, names a
"directory": the prefix of the keys below it. Object stores have no
real directories, so a directory exists as long as an object exists
below it. Azure accounts with a hierarchical namespace are the
exception, see @{05-cloud-services.md|Cloud services}.

## Objects

lcloud works with two kinds of objects:

<table>
<tr><th>Object</th><th>Created by</th><th>Purpose</th></tr>
<tr><td><code>fs</code></td>
<td><code>lcloud.new(opts)</code></td>
<td>holds the credentials, one account per provider, and the settings
(timeout, retries, proxy, part size); has all operations</td></tr>
<tr><td><code>CloudPath</code></td>
<td><code>fs:path(uri)</code></td>
<td>a URI bound to an <code>fs</code>, with path operations
(<code>/</code>, <code>parent</code>, <code>name</code>, ...) and the
operations of <code>fs</code></td></tr>
</table>

One `fs` object holds one account per provider. Several accounts of
the same provider need one `fs` object each.

## First steps

The usual start: sign in, upload a local file, look at what is there,
download it again and clean up.

```lua
local lcloud = require("lcloud")

-- one fs object; the credentials of S3 come from the environment
local fs = lcloud.new()
assert(fs:auth("s3"))

-- upload a local file; a target ending in "/" keeps the file name,
-- so the object is s3://bucket/demo/data.csv
assert(fs:upload("data.csv", "s3://bucket/demo/"))

-- list the "directory"
for _, e in ipairs(assert(fs:ls("s3://bucket/demo/"))) do
   print(e.mode, e.size, e.uri)
end

-- download the object into another local file
assert(fs:download("s3://bucket/demo/data.csv", "copy.csv"))

-- remove the directory and everything below it
assert(fs:rm("s3://bucket/demo/", { recursive = true }))
```

Every call that talks to the cloud returns `nil, errmsg, info` when it
fails, which is why the calls above are wrapped in `assert`. Misuse of
the API raises an error. See @{04-error-handling.md|Error handling}.

## Options

Many functions take an optional last argument `opts`. It is always a
table with named fields; each field has a default, so a field, or the
whole table, can be left out. A value that is not a table raises an
error, and so does a field the function does not know, so a typo
shows up at once.

```lua
-- defaults: no table at all
assert(fs:upload("data.csv", "s3://bucket/in/"))

-- with options
assert(fs:upload("data.csv", "s3://bucket/in/", {
   contentType = "text/csv",
   metadata = { source = "export" },
   progress = function(done, total) print(done, total) end,
}))
```

The reference lists the fields of each `opts` as `opts.name`.
`lcloud.new(opts)` takes the settings of the `fs` object in the same
way.

## Reference and examples

The reference covers the public API, the modules `lcloud` and
`lcloud.path`. The examples run against a real account and remove
their objects at the end. Each takes a directory URI as its first
argument:

```
lua basics.lua s3://bucket/lcloud_example/
```
