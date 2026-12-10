-- The contract run against the in-memory backend: keeps the contract
-- itself honest without network or accounts. These tests check test
-- code; of the product they touch only core.crypto, core.stream and
-- core.errors. Count them apart when reading the number of tests.

local memory = require("spec.support.memory")

require("spec.contract")({
   name = "memory",
   provider = "memory",
   bucket = "bucket",
   new = function() return memory.new({ presign = false }) end,
})

-- like Azure with a hierarchical namespace: real folders, deleteTree
require("spec.contract")({
   name = "memory with folders",
   provider = "memory",
   bucket = "bucket",
   new = function()
      return memory.new({ presign = false, folders = true,
                         deleteTree = true })
   end,
})
