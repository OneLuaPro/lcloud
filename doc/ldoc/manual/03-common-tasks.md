# Common tasks

This topic shows how to use lcloud for everyday work. The reference of
the module `lcloud` lists every argument; here are the parts that do
not show there. The snippets assume an `fs` object with credentials:

```lua
local lcloud = require("lcloud")
local fs = lcloud.new()
assert(fs:auth("s3"))
```

## Upload and download

`fs:upload` sends a local file to the cloud, `fs:download` fetches an
object into a local file. Both stream the data, so the memory use stays
small whatever the size of the file.

```lua
-- the target names the object ...
assert(fs:upload("report.pdf", "s3://bucket/2026/report-final.pdf"))
-- ... or a directory: a target ending in "/" keeps the file name
assert(fs:upload("report.pdf", "s3://bucket/2026/"))

-- the same for a local directory, ending in "/" or "\"
assert(fs:download("s3://bucket/2026/report.pdf", "copy.pdf"))
assert(fs:download("s3://bucket/2026/report.pdf", "downloads/"))
```

`contentType` defaults to a guess from the suffix of the object;
`metadata` adds `{name = value}` pairs to it.

A download writes to a file `<target>.<random>.lcloud-part` next to the
target first and replaces the target only when all data has arrived.
A failed or aborted download removes that file and leaves an existing
target as it was. `<random>` is new for each download, so two
processes can download to the same target without writing into one
file. Only a process that is killed, or a machine that goes down,
leaves such a file behind; it can be deleted.

When the connection breaks in the middle of a download, lcloud goes on
from the next byte as long as the object has not changed, up to
`retries` times (see `lcloud.new`); the details are in
@{04-error-handling.md|Error handling}.

## Read and write

`fs:read` and `fs:write` move Lua strings without a local file. They
suit small objects, such as settings or status files, and parts of
large ones.

```lua
assert(fs:write("s3://bucket/status.json", '{"state":"done"}', {
   contentType = "application/json",
}))
local json = assert(fs:read("s3://bucket/status.json"))

-- the first 512 bytes of a large object
local head = assert(fs:read("s3://bucket/big.bin", { length = 512 }))
```

`fs:read` refuses more than `maxBytes` (default `maxReadBytes` of
`lcloud.new`, 100 MiB) with a failure of kind `Invalid`, so a script
does not load a huge object into memory by mistake. Use `fs:download`
for those.

## List and find

`fs:ls` lists one level of a directory, `fs:glob` finds objects by a
pattern. `fs:exists` and `fs:stat` check a single URI.

```lua
for _, e in ipairs(assert(fs:ls("s3://bucket/2026/"))) do
   print(e.mode, e.size, e.name)          -- "file" or "directory"
end

for uri, e in assert(fs:glob("s3://bucket/logs/**/*.csv")) do
   print(uri, e.size)
end

local st = assert(fs:stat("s3://bucket/2026/report.pdf"))
print(st.size, os.date("!%c", st.modification), st.etag)
```

Each entry of `fs:ls` has `uri`, `key`, `name`, `size`, `modification`,
`etag` and `mode`; the `uri` and `key` of a directory end in `/`.
`recursive = true` lists all objects below instead of one level. In a
glob pattern, `*` and `?` match within one level, `**` across levels,
`[abc]` and `[a-z]` match one character and `[!a]` negates. The
listing starts at the part before the first wildcard, so a wildcard
early in the pattern lists much.

`fs:ls` on a URI that names an object, or on a prefix with nothing
below it, returns an empty list, not a failure: an object store has
no directories that could be missing. Use `fs:exists` or `fs:stat` to
tell an object, a directory and nothing apart.

`modification` is a number as from `os.time()`, in UTC, and the field
names match `lfs.attributes`.

## Directories

Object stores have no real directories, only keys with slashes in
them. lcloud treats a URI that ends in `/`, or names only the bucket,
as a directory: the prefix of the keys below it. A directory exists as
long as an object exists below it; on an Azure account with a
hierarchical namespace, a real folder exists on its own (see
@{05-cloud-services.md|Cloud services}).

- `fs:read`, `fs:write`, `fs:download` and `fs:presign` need an
  object and raise an error for a directory, and so does `fs:copy`
  for its source.
- `fs:upload` and `fs:copy` append the source name to a target
  directory.
- `fs:rm` removes a directory only with `recursive = true`, then with
  everything below it.

## Copy and remove

```lua
-- within one cloud service: a copy on the server
assert(fs:copy("s3://bucket/a.csv", "s3://bucket/backup/"))

-- removing a missing object is not a failure
assert(fs:rm("s3://bucket/a.csv"))
assert(fs:rm("s3://bucket/backup/", { recursive = true }))
```

Within one cloud service, `fs:copy` copies on the server: no data
passes through the script, and S3 and Cloud Storage copy up to 5 GiB
that way. Between two cloud services, the data goes through a
temporary local file, which lcloud removes afterwards, also after a
failure or an abort. Outside Windows, the file is made readable only
by its owner, under a name nobody can take first, in `TMPDIR`, `TEMP`
or `TMP` (the first that is set, else `/tmp`); without luv, or with a
luv that lacks `fs_mkstemp`, it goes to `/tmp`. On Windows it goes to
`TEMP`, `TMP` or `TMPDIR`. Content type and metadata go along either
way. The example `cross_cloud.lua` shows it.

## Progress and abort

An upload larger than `chunkSize` (8 MiB by default, at least the
smallest part of the cloud service) goes up in parts. When a part fails
after its retries, or the transfer is aborted, lcloud removes the
unfinished upload from the cloud service, so no parts are left to be
billed. This needs the script to keep running: a script that is
killed in the middle of an upload leaves its parts behind, see
@{05-cloud-services.md|Cloud services} for how to clean them up.

`fs:upload`, `fs:download`, `fs:copy`, `fs:read` and `fs:write` take a
function `progress(done, total)` in their options. `done` is the number
of bytes moved so far and `total` the size of the whole transfer, over
all parts. lcloud calls it at most every 100 ms, plus once for the last
byte. When it returns `false`, the transfer stops and the call returns
`nil, "aborted", info` with `info.kind == "Aborted"`.

`done` never goes back. A download that resumes after a break goes on
counting from where it stopped. A download that starts over because
the object changed sends no calls until it passes the highest `done`
reported so far, so a progress bar stands still for that time.

In `fs:read` and `fs:download`, the call for the last byte comes when
all data has arrived, so `false` there aborts nothing. When a cloud
service sends a download without its size, they call `progress` only
that once, at the end, and the download cannot be aborted through it.

```lua
-- a bar of 40 characters: [##########..............................]
local function bar(done, total)
   local n = total > 0 and done * 40 // total or 40
   io.write("\r[" .. ("#"):rep(n) .. ("."):rep(40 - n) .. "]")
end
assert(fs:upload("big.iso", "s3://bucket/iso/", { progress = bar }))
print()

-- stop after 100 MB
local ok, err, info = fs:upload("big.iso", "s3://bucket/iso/", {
   progress = function(done) return done < 100e6 end,
})
print(ok, err, info and info.kind)        -- nil  aborted  Aborted
```

The example `progress_bar.lua` draws a complete bar with percent and
size, and `large_upload.lua` shows a multipart upload and an aborted
one.

## Presigned URLs

`fs:presign` returns a URL that anyone can use to read (`GET`) or write
(`PUT`) one object until it expires, without credentials of their own.
No request is sent.

```lua
local url = assert(fs:presign("s3://bucket/2026/report.pdf",
                              { expires = 24 * 3600 }))
print(url)       -- send it to someone who has no account
```

How long a URL can be valid, and which credentials can make one, is in
@{05-cloud-services.md|Cloud services}. The example `presign.lua` uses
both methods.

## CloudPath

`fs:path(uri)` wraps a URI in a `CloudPath`, which builds URIs like
file paths and has the operations of `fs` for its URI:

```lua
local dir = fs:path("s3://bucket/export/")
local file = dir / "2026" / "data.csv"    -- s3://bucket/export/2026/data.csv
print(file:name(), file:stem(), file:suffix())   -- data.csv  data  .csv
print(file:parent():uri())                -- s3://bucket/export/2026/
assert(file:uploadFrom("data.csv"))
print(assert(file:stat()).size)
assert(file:rm())
```

The methods `exists`, `stat`, `ls`, `glob`, `read`, `write`,
`uploadFrom`, `downloadTo`, `copyTo`, `rm` and `presign` call the
method of `fs` with the same name (`uploadFrom` is `fs:upload`,
`downloadTo` is `fs:download`, `copyTo` is `fs:copy`) and return what
it returns.

A path keeps a trailing slash, so `dir` above is a directory and not
the same path as `fs:path("s3://bucket/export")`: `dir:uploadFrom(f)`
appends the file name, as `fs:upload` does, and `dir:read()` raises an
error. `name()` drops the slash, `parent()` returns a directory, and
`/` and `join` work with and without it. Empty segments (`//`) are
dropped; `s3://bucket/` and `s3://bucket` are the same path.

So a key with an empty segment, such as `a//b`, cannot be named by a
`CloudPath`: `fs:path("s3://bucket/a//b")` is the path of `a/b`, a
different object. The methods of `fs` take the URI as it is:
`fs:read("s3://bucket/a//b")` reads the key `a//b`, and
`fs:read("s3://bucket//k")` the key `/k`. `fs:ls` returns such keys
with URIs that work with `fs`, but not with `fs:path`.
