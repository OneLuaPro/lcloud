local xml = require("lcloud.core.xml")

describe("core.xml", function()
   it("parses an S3 listing", function()
      local doc = assert(xml.parse([[
<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
  <Name>b</Name>
  <!-- a comment -->
  <Contents><Key>a&amp;b.txt</Key><Size>5</Size></Contents>
  <Contents><Key>c&#x41;&#66;</Key><Size>7</Size></Contents>
  <IsTruncated>false</IsTruncated>
  <Empty/>
</ListBucketResult>]]))
      local root = xml.find(doc, "ListBucketResult")
      assert.are.equal("b", xml.text(doc, "ListBucketResult/Name"))
      local items = xml.all(root, "Contents")
      assert.are.equal(2, #items)
      assert.are.equal("a&b.txt", xml.text(items[1], "Key"))
      assert.are.equal("cAB", xml.text(items[2], "Key"))
      assert.are.equal("", xml.text(root, "Empty"))
      assert.is_nil(xml.find(root, "Missing"))
      assert.is_nil(xml.text(root, "Contents/Missing"))
   end)

   it("strips the BOM of Azure", function()
      local doc = assert(xml.parse("\239\187\191<EnumerationResults>"
                                      .. "<Blobs/></EnumerationResults>"))
      assert.is_table(xml.find(doc, "EnumerationResults/Blobs"))
   end)

   it("reads error documents", function()
      local code, msg = xml.errorOf(
         "<?xml version='1.0'?><Error><Code>NoSuchKey</Code>"
            .. "<Message>The key does not exist.</Message></Error>")
      assert.are.equal("NoSuchKey", code)
      assert.are.equal("The key does not exist.", msg)
      assert.is_nil(xml.errorOf(""))
      assert.is_nil(xml.errorOf("not xml <"))
      assert.is_nil(xml.errorOf(nil))
   end)

   it("decodes references and keeps broken ones as text", function()
      local doc = assert(xml.parse("<a>&lt;&#65;&#x42;&#xe4;&amp;lt;</a>"))
      assert.are.equal("<AB\u{e4}&lt;", doc.kids[1].text)
      for _, ref in ipairs({ "&#zz;", "&x41;", "&#x;", "&#99999999;",
                             "&nope;", "&#-1;" }) do
         local d = assert(xml.parse("<a>" .. ref .. "</a>"))
         assert.are.equal(ref, d.kids[1].text)
      end
   end)

   it("rejects broken documents", function()
      assert.is_nil(xml.parse("<a><b></a>"))
      assert.is_nil(xml.parse("<a>"))
      assert.is_nil(xml.parse("<a><![CDATA[x]]></a>"))
      assert.has_error(function() xml.parse(nil) end,
                       "xml.parse expects a string")
   end)

   it("writes documents", function()
      local doc = xml.node("CompleteMultipartUpload", {
                              xml.node("Part", {
                                          xml.node("PartNumber", 1),
                                          xml.node("ETag", '"a&b"') }) })
      assert.are.equal("<CompleteMultipartUpload><Part>"
                          .. "<PartNumber>1</PartNumber>"
                          .. "<ETag>&quot;a&amp;b&quot;</ETag>"
                          .. "</Part></CompleteMultipartUpload>",
                       xml.write(doc))
      local again = assert(xml.parse(xml.write(doc, true)))
      assert.are.equal('"a&b"',
                       xml.text(again, "CompleteMultipartUpload/Part/ETag"))
      assert.are.equal("a&lt;b", xml.escape("a<b"))
   end)
end)
