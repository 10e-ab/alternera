defmodule ReactiveProxyWeb.XmlFormatterTest do
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.XmlFormatter

  describe "prettify_xml/1" do
    test "prettifies simple XML" do
      xml = "<root><item>value</item></root>"

      assert {:ok, prettified} = XmlFormatter.prettify_xml(xml)
      assert prettified =~ "<?xml version=\"1.0\"?>"
      assert prettified =~ "<root>"
      assert prettified =~ "  <item>value</item>"
      assert prettified =~ "</root>"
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

    test "returns error for invalid XML" do
      assert :error = XmlFormatter.prettify_xml("not xml")
      assert :error = XmlFormatter.prettify_xml("<unclosed>")
      assert :error = XmlFormatter.prettify_xml(nil)
    end
  end

  describe "is_xml_content?/2" do
    test "detects XML by content type" do
      xml = "<root><item>value</item></root>"

      assert XmlFormatter.is_xml_content?("application/xml", xml)
      assert XmlFormatter.is_xml_content?("text/xml", xml)
      assert XmlFormatter.is_xml_content?("application/soap+xml", xml)
      assert XmlFormatter.is_xml_content?("APPLICATION/XML", xml)
    end

    test "detects XML by structure when content type suggests XML" do
      xml = "<root><item>value</item></root>"

      assert XmlFormatter.is_xml_content?("text/plain", xml)
    end

    test "rejects non-XML content" do
      refute XmlFormatter.is_xml_content?("application/json", ~s({"key": "value"}))
      refute XmlFormatter.is_xml_content?("text/plain", "plain text")
      refute XmlFormatter.is_xml_content?("text/plain", "this is not <xml>")
    end

    test "handles edge cases" do
      refute XmlFormatter.is_xml_content?(nil, "<root></root>")
      refute XmlFormatter.is_xml_content?("application/xml", nil)
      refute XmlFormatter.is_xml_content?(nil, nil)
    end
  end
end
