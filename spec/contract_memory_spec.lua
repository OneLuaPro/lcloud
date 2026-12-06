-- The contract run against the in-memory backend: keeps the contract
-- itself honest without network or accounts.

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
