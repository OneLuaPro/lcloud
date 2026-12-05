-- LDoc configuration of lcloud; run `ldoc .` in the repository root.
project = "lcloud"
title = "lcloud reference"
description = "Cloud storage for Lua: AWS S3, Azure Blob Storage and "
   .. "Google Cloud Storage behind one API"
file = {
   "lua/lcloud/init.lua",
   "lua/lcloud/path.lua",
   "lua/lcloud/core",
   "lua/lcloud/backend",
}
dir = "doc/ldoc"
format = "markdown"
topics = { "README.md", "doc/manual.md", "doc/design.md" }
sort_modules = true
no_space_before_args = true
