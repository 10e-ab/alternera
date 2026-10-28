defmodule AlterneraProxyWeb.XmlFormatterTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.XmlFormatter

  describe "prettify_xml/1" do
    test "prettifies simple XML" do
      xml = "<root><item>value</item></root>"

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      refute prettified =~ "<?xml"
      assert prettified =~ "<root>"
      assert prettified =~ "  <item>value</item>"
      assert prettified =~ "</root>"
    end

    test "keeps the document's own declaration as written, and adds none" do
      with_declaration = ~s(<?xml version="1.0" encoding="UTF-8"?>\n<root><a/></root>)

      assert {:ok, ~s(<?xml version="1.0" encoding="UTF-8"?>\n<root>) <> _} =
               XmlFormatter.prettify_xml(with_declaration)

      assert {:ok, "<root>" <> _} = XmlFormatter.prettify_xml("<root><a/></root>")
    end

    test "prettifies nested XML" do
      xml = "<root><parent><child>value</child></parent></root>"

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      assert prettified =~ "<root>"
      assert prettified =~ "  <parent>"
      assert prettified =~ "    <child>value</child>"
      assert prettified =~ "  </parent>"
      assert prettified =~ "</root>"
    end

    test "handles XML with attributes" do
      xml = ~s(<root id="123"><item name="test">value</item></root>)

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      assert prettified =~ ~s(<root id="123">)
      assert prettified =~ ~s(<item name="test">value</item>)
    end

    test "handles SOAP XML" do
      xml = """
      <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
        <soap:Body><getUser><userId>123</userId></getUser></soap:Body>
      </soap:Envelope>
      """

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      assert prettified =~ "soap:Envelope"
      assert prettified =~ "soap:Body"
      assert prettified =~ "userId"
    end

    test "prettifies XML containing non-ASCII characters" do
      # xmerl decodes the document's declared encoding itself, so it has to be
      # fed bytes. Handing it codepoints aborted the scan on the first
      # non-ASCII byte — a non-breaking space (U+00A0) in a SOAP response was
      # enough to leave every such body unformatted.
      xml =
        ~s(<?xml version="1.0" encoding="UTF-8"?><root><item name="åäö">non\u00A0breaking – dash</item></root>)

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      assert prettified =~ ~s(name="åäö")
      assert prettified =~ "non\u00A0breaking – dash"
    end

    test "returns error for invalid XML" do
      assert :error = XmlFormatter.prettify_xml("not xml")
      assert :error = XmlFormatter.prettify_xml("<unclosed>")
      assert :error = XmlFormatter.prettify_xml(nil)
    end
  end

  describe "xml_content?/2" do
    test "detects XML by content type" do
      xml = "<root><item>value</item></root>"

      assert XmlFormatter.xml_content?("application/xml", xml)
      assert XmlFormatter.xml_content?("text/xml", xml)
      assert XmlFormatter.xml_content?("application/soap+xml", xml)
      assert XmlFormatter.xml_content?("APPLICATION/XML", xml)
    end

    test "detects XML by structure when content type suggests XML" do
      xml = "<root><item>value</item></root>"

      assert XmlFormatter.xml_content?("text/plain", xml)
    end

    test "detects XML by structure with non-ASCII content" do
      assert XmlFormatter.xml_content?("text/plain", "<root><item>åäö</item></root>")
    end

    test "rejects non-XML content" do
      refute XmlFormatter.xml_content?("application/json", ~s({"key": "value"}))
      refute XmlFormatter.xml_content?("text/plain", "plain text")
      refute XmlFormatter.xml_content?("text/plain", "this is not <xml>")
    end

    test "handles edge cases" do
      refute XmlFormatter.xml_content?(nil, "<root></root>")
      refute XmlFormatter.xml_content?("application/xml", nil)
      refute XmlFormatter.xml_content?(nil, nil)
    end
  end

  describe "untrusted documents" do
    @describetag :tmp_dir

    test "a document with an internal DOCTYPE is not treated as XML" do
      xml = "<!DOCTYPE r [<!ELEMENT r ANY>]><r>text</r>"

      refute XmlFormatter.xml_content?("text/plain", xml)
      assert :error = XmlFormatter.prettify_xml(xml)
    end

    test "a document naming an external DTD is not treated as XML", %{tmp_dir: tmp_dir} do
      dtd = Path.join(tmp_dir, "r.dtd")
      File.write!(dtd, "<!ELEMENT r ANY>")
      xml = ~s(<!DOCTYPE r SYSTEM "#{dtd}"><r>text</r>)

      refute XmlFormatter.xml_content?("text/plain", xml)
      assert :error = XmlFormatter.prettify_xml(xml)
    end

    test "a document of unique tag names leaves no atoms behind" do
      names = for n <- 1..3_000, do: "fmt#{System.unique_integer([:positive])}x#{n}"
      xml = "<root>" <> Enum.map_join(names, &"<#{&1}/>") <> "</root>"

      refute XmlFormatter.xml_content?("text/plain", xml)
      assert :error = XmlFormatter.prettify_xml(xml)

      for name <- [hd(names), List.last(names)] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      end
    end
  end
end
