--- A small XML reader and writer, enough for the listings, errors and
-- request bodies of S3 and Azure.
--
-- A node is a table `{name, kids, text}`: `kids` is the list of child
-- elements and `text` the concatenated character data. There is no
-- support for DTDs or CDATA; attributes are skipped; namespace prefixes
-- are kept as part of the name and `xmlns` is ignored.
--
-- Internal module.
-- @module lcloud.core.xml

local M = {}

local entities = {
   amp = "&", lt = "<", gt = ">", quot = "\"", apos = "'",
}

-- the character of a numeric reference, or nil when it is not one
local function charRef(digits, base)
   local n = tonumber(digits, base)
   if n and n <= 0x10FFFF then return utf8.char(n) end
end

-- replace entity and character references; anything else that looks
-- like one (a broken response) stays as it is
local function decode(s)
   return (s:gsub("&([#%w]+);", function(ref)
                     local dec = ref:match("^#(%d+)$")
                     if dec then return charRef(dec, 10) end
                     local hex = ref:match("^#x(%x+)$")
                     if hex then return charRef(hex, 16) end
                     return entities[ref]
   end))
end

--- Parse a document.
-- @string s the XML text
-- @treturn ?tab the root node, named `#root`; its kids are the
-- top-level elements
-- @treturn ?string message when `s` is not well-formed
function M.parse(s)
   if type(s) ~= "string" then
      error("xml.parse expects a string", 2)
   end
   s = s:gsub("^\239\187\191", "")              -- UTF-8 BOM (Azure)
   s = s:gsub("<%?.-%?>", ""):gsub("<!%-%-.-%-%->", "")
   if s:find("<!", 1, true) then
      return nil, "DTD and CDATA are not supported"
   end
   local root = { name = "#root", kids = {}, text = "" }
   local stack = { root }
   local pos = 1
   while true do
      local a, b, close, name, _, selfClose =
         s:find("<(/?)([%w:_%.%-]+)([^>]-)(/?)>", pos)
      local top = stack[#stack]
      local textEnd = (a or #s + 1) - 1
      if textEnd >= pos then
         local text = s:sub(pos, textEnd)
         if text:find("<", 1, true) then
            return nil, "malformed tag near position " .. pos
         end
         top.text = top.text .. decode(text)
      end
      if not a then break end
      if close == "/" then
         if top.name ~= name then
            return nil, "mismatched </" .. name .. ">"
         end
         stack[#stack] = nil
      else
         local node = { name = name, kids = {}, text = "" }
         top.kids[#top.kids + 1] = node
         if selfClose ~= "/" then stack[#stack + 1] = node end
      end
      pos = b + 1
   end
   if #stack ~= 1 then
      return nil, "unclosed <" .. stack[#stack].name .. ">"
   end
   return root
end

--- Find the first node along a path.
-- @tab node where to start
-- @string path child names separated by `/`, e.g. `"Error/Code"`
-- @treturn ?tab the node
function M.find(node, path)
   for name in path:gmatch("[^/]+") do
      local found
      for _, k in ipairs(node and node.kids or {}) do
         if k.name == name then found = k; break end
      end
      node = found
      if not node then return nil end
   end
   return node
end

--- The text of the first node along a path.
-- @tab node where to start
-- @string path as for `find`
-- @treturn ?string
function M.text(node, path)
   local n = M.find(node, path)
   return n and n.text or nil
end

--- All direct children with a name.
-- @tab node the parent
-- @string name
-- @treturn tab list of nodes, maybe empty
function M.all(node, name)
   local out = {}
   for _, k in ipairs(node and node.kids or {}) do
      if k.name == name then out[#out + 1] = k end
   end
   return out
end

--- Code and message of an error document.
-- S3, GCS and Azure all answer `<Error><Code>..</Code><Message>..`.
-- @string body the response body
-- @treturn ?string code
-- @treturn ?string message
function M.errorOf(body)
   if type(body) ~= "string" or body == "" then return nil end
   local doc = M.parse(body)
   if not doc then return nil end
   return M.text(doc, "Error/Code"), M.text(doc, "Error/Message")
end

--- Escape text for XML.
-- @string s
-- @treturn string
function M.escape(s)
   return (tostring(s):gsub("[&<>\"']", {
                               ["&"] = "&amp;", ["<"] = "&lt;",
                               [">"] = "&gt;", ["\""] = "&quot;",
                               ["'"] = "&apos;" }))
end

--- Make a node.
-- @string name
-- @param[opt] content a string (the text) or a list of nodes
-- @treturn tab node
function M.node(name, content)
   if type(content) == "table" then
      return { name = name, kids = content, text = "" }
   end
   return { name = name, kids = {}, text = content and tostring(content)
               or "" }
end

local function write(node, out)
   if node.name == "#root" then
      for _, k in ipairs(node.kids) do write(k, out) end
      return
   end
   out[#out + 1] = "<" .. node.name .. ">"
   if node.text and node.text ~= "" then
      out[#out + 1] = M.escape(node.text)
   end
   for _, k in ipairs(node.kids or {}) do write(k, out) end
   out[#out + 1] = "</" .. node.name .. ">"
end

--- Serialize a node and its children.
-- @tab node the top node
-- @bool[opt] declaration prepend `<?xml version="1.0" encoding="UTF-8"?>`
-- @treturn string
function M.write(node, declaration)
   local out = {}
   if declaration then
      out[1] = '<?xml version="1.0" encoding="UTF-8"?>'
   end
   write(node, out)
   return table.concat(out)
end

return M
