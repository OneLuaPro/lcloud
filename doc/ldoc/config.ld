-- LDoc configuration of the lcloud documentation.
-- Run from the root of the repository:
--   ldoc -c doc/ldoc/config.ld -d <output directory> .
-- Paths below are relative to this directory. CMake does this in the
-- build (option LCLOUD_BUILD_DOC).

project = 'lcloud'
title = 'lcloud reference'
description = 'Cloud storage for Lua'
full_description = [[
lcloud gives Lua scripts one API for AWS S3, Azure Blob Storage and
Google Cloud Storage: list, read, write, upload, download, copy and
remove objects, and make presigned URLs. Start with the
@{01-introduction.md|introduction}.
]]

-- only the public API; the internal modules lcloud.core.* and
-- lcloud.backend.* are documented in their source
file = {
   '../../lua/lcloud/init.lua',
   '../../lua/lcloud/path.lua',
}
topics = {
   'manual/01-introduction.md',
   'manual/02-credentials.md',
   'manual/03-common-tasks.md',
   'manual/04-error-handling.md',
   'manual/05-cloud-services.md',
   'manual/06-testing.md',
   'manual/07-design.md',
}
examples = {
   'examples/basics.lua',
   'examples/transfer.lua',
   'examples/progress_bar.lua',
   'examples/cloudpath.lua',
   'examples/errors.lua',
   'examples/presign.lua',
   'examples/large_upload.lua',
   'examples/cross_cloud.lua',
}

format = 'markdown'
use_markdown_titles = true
backtick_references = false
no_space_before_args = true
sort_modules = false
kind_names = { topic = 'Manual', module = 'Modules' }

style = '!pale'
custom_css = 'lcloud.css'
