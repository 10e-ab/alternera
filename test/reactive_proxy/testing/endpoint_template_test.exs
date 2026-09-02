defmodule ReactiveProxy.Testing.EndpointTemplateTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.EndpointTemplate

  defp segments(url), do: EndpointTemplate.derive(url).segments

  describe "derive/1 — variable promotion" do
    test "an all-digits segment becomes a variable" do
      assert segments("https://api.example.com/person/123") ==
               [{:literal, "person"}, :var]
    end

    test "a lowercase UUID segment becomes a variable" do
      assert segments("https://api.example.com/items/550e8400-e29b-41d4-a716-446655440000") ==
               [{:literal, "items"}, :var]
    end

    test "an uppercase UUID segment becomes a variable" do
      assert segments("https://api.example.com/items/550E8400-E29B-41D4-A716-446655440000") ==
               [{:literal, "items"}, :var]
    end

    test "a token of length >= 8 with more than 2 digits becomes a variable" do
      assert segments("https://api.example.com/orders/a1b2c3d45") ==
               [{:literal, "orders"}, :var]
    end

    test "a token of length >= 8 with 2 or fewer digits stays literal" do
      assert segments("https://api.example.com/orders/abcdef12") ==
               [{:literal, "orders"}, {:literal, "abcdef12"}]
    end

    test "a long all-letter segment stays literal" do
      assert segments("https://api.example.com/orders/warehouse") ==
               [{:literal, "orders"}, {:literal, "warehouse"}]
    end

    test "a short non-numeric segment stays literal" do
      assert segments("https://api.example.com/person/me") ==
               [{:literal, "person"}, {:literal, "me"}]
    end

    test "a long digit-heavy segment with structural punctuation stays literal" do
      # Digit-heavy and long, but parentheses/quotes/`=`/commas are not what
      # opaque tokens are made of — this is not a hash.
      assert segments("https://api.example.com/things/(a=1,b=22,c=333)") ==
               [{:literal, "things"}, {:literal, "(a=1,b=22,c=333)"}]
    end

    test "a percent-encoded opaque token still promotes" do
      assert segments("https://api.example.com/orders/a1b2%2Fc3d45") ==
               [{:literal, "orders"}, :var]
    end
  end

  describe "derive/1 — keyed segments (OData entity keys)" do
    test "an entity-set name with a parenthesized key keeps the name and varies the key" do
      assert segments(
               "https://host.example.com/main/svc/v1/PackagePartHandling.svc/SalesPartSet(CatalogNo='ITEM1000A1',Contract='10001')"
             ) ==
               [
                 {:literal, "main"},
                 {:literal, "svc"},
                 {:literal, "v1"},
                 {:literal, "PackagePartHandling.svc"},
                 {:keyed, "SalesPartSet"}
               ]
    end

    test "a single-value key is keyed too" do
      assert segments("https://api.example.com/odata/Orders(1)") ==
               [{:literal, "odata"}, {:keyed, "Orders"}]
    end

    test "an empty key is not a keyed segment" do
      assert segments("https://api.example.com/odata/Orders()") ==
               [{:literal, "odata"}, {:literal, "Orders()"}]
    end

    test "the bare collection stays literal" do
      assert segments("https://api.example.com/odata/SalesPartSet") ==
               [{:literal, "odata"}, {:literal, "SalesPartSet"}]
    end

    test "a keyed segment is recognized in first position" do
      assert segments("https://api.example.com/Orders(1)") == [{:keyed, "Orders"}]
    end

    test "a keyed segment is recognized after a variable (the name anchors it)" do
      assert segments("https://api.example.com/tenants/123/Orders(1)") ==
               [{:literal, "tenants"}, :var, {:keyed, "Orders"}]
    end

    test "a keyed segment does not trigger the adjacency veto for its successor" do
      assert segments("https://api.example.com/odata/Orders(1)/Items(2)") ==
               [{:literal, "odata"}, {:keyed, "Orders"}, {:keyed, "Items"}]
    end

    test "a keyed template reports having variables" do
      template = EndpointTemplate.derive("https://api.example.com/odata/Orders(1)")
      assert EndpointTemplate.has_variables?(template)
    end
  end

  describe "match?/2 — keyed segments" do
    setup do
      template =
        EndpointTemplate.derive(
          "https://api.example.com/odata/SalesPartSet(CatalogNo='ITEM1000A1',Contract='10001')"
        )

      {:ok, template: template}
    end

    test "matches a sibling key", %{template: template} do
      assert EndpointTemplate.match?(
               template,
               "https://api.example.com/odata/SalesPartSet(CatalogNo='000545',Contract='10001')"
             )
    end

    test "matches the original URL", %{template: template} do
      assert EndpointTemplate.match?(
               template,
               "https://api.example.com/odata/SalesPartSet(CatalogNo='ITEM1000A1',Contract='10001')"
             )
    end

    test "matches a percent-encoded sibling key", %{template: template} do
      assert EndpointTemplate.match?(
               template,
               "https://api.example.com/odata/SalesPartSet(CatalogNo=%27X%27,Contract=%2722010%27)"
             )
    end

    test "never matches the bare collection, with or without a query", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/odata/SalesPartSet")

      refute EndpointTemplate.match?(
               template,
               "https://api.example.com/odata/SalesPartSet?$select=Contract,CatalogNo&$filter=x"
             )
    end

    test "never matches a different entity set with a key", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/odata/PurchasePartSet(1)")
    end

    test "never matches an empty key", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/odata/SalesPartSet()")
    end

    test "a bare-collection template never matches keyed URLs" do
      template = EndpointTemplate.derive("https://api.example.com/odata/SalesPartSet")
      refute EndpointTemplate.match?(template, "https://api.example.com/odata/SalesPartSet(1)")
    end
  end

  describe "db_prefix/1 — keyed segments" do
    test "the prefix runs through the entity-set name and opening parenthesis" do
      template = EndpointTemplate.derive("https://api.example.com/odata/Orders(1)")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/odata/Orders("
    end

    test "a keyed segment after a variable does not extend the prefix" do
      template = EndpointTemplate.derive("https://api.example.com/tenants/123/Orders(1)")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/tenants/"
    end
  end

  describe "derive/1 — vetoes" do
    test "the first path segment is always literal, even all digits" do
      assert segments("https://api.example.com/123456/profile") ==
               [{:literal, "123456"}, {:literal, "profile"}]
    end

    test "a segment adjacent to a preceding variable is always literal" do
      assert segments("https://api.example.com/orders/123/456") ==
               [{:literal, "orders"}, :var, {:literal, "456"}]
    end

    test "after a vetoed (literal) segment, promotion resumes" do
      # 123 -> var, 456 vetoed literal (adjacent), 789 has a literal
      # predecessor again so it promotes.
      assert segments("https://api.example.com/orders/123/456/789") ==
               [{:literal, "orders"}, :var, {:literal, "456"}, :var]
    end

    test "'api' stays literal" do
      assert segments("https://api.example.com/base/api/123") ==
               [{:literal, "base"}, {:literal, "api"}, :var]
    end

    test "a version segment stays literal even when its shape qualifies" do
      # "v123456789" is length >= 8 with > 2 digits, but matches ^v\d+$
      assert segments("https://api.example.com/base/v123456789/list") ==
               [{:literal, "base"}, {:literal, "v123456789"}, {:literal, "list"}]
    end

    test "'v2' stays literal" do
      assert segments("https://api.example.com/base/v2/things") ==
               [{:literal, "base"}, {:literal, "v2"}, {:literal, "things"}]
    end

    test "a dotted version number stays literal even when its shape qualifies" do
      # "1.23456789" is length >= 8 with > 2 digits, but matches ^\d+\.\d+$
      assert segments("https://api.example.com/base/1.23456789/x") ==
               [{:literal, "base"}, {:literal, "1.23456789"}, {:literal, "x"}]
    end

    test "'1.2' stays literal" do
      assert segments("https://api.example.com/base/1.2/x") ==
               [{:literal, "base"}, {:literal, "1.2"}, {:literal, "x"}]
    end

    test "an ISO date stays literal even though its shape qualifies" do
      # "2026-08-19" is length 10 with 8 digits, but matches ^20\d\d-\d\d-\d\d$
      assert segments("https://api.example.com/reports/2026-08-19") ==
               [{:literal, "reports"}, {:literal, "2026-08-19"}]
    end
  end

  describe "derive/1 — structure" do
    test "literal-only URLs derive a template without variables" do
      template = EndpointTemplate.derive("https://api.example.com/health/status")

      assert template.segments == [{:literal, "health"}, {:literal, "status"}]
      refute EndpointTemplate.has_variables?(template)
    end

    test "a template with a variable reports having variables" do
      template = EndpointTemplate.derive("https://api.example.com/person/123")
      assert EndpointTemplate.has_variables?(template)
    end

    test "scheme, host and normalized port are captured" do
      template = EndpointTemplate.derive("https://api.example.com/person/123")

      assert template.scheme == "https"
      assert template.host == "api.example.com"
      assert template.port == nil
    end

    test "an explicit default port normalizes away" do
      template = EndpointTemplate.derive("https://api.example.com:443/person/123")
      assert template.port == nil
    end

    test "a non-default port is kept" do
      template = EndpointTemplate.derive("https://api.example.com:8443/person/123")
      assert template.port == 8443
    end

    test "query string and fragment are ignored" do
      assert segments("https://api.example.com/person/123?full=true#top") ==
               [{:literal, "person"}, :var]
    end

    test "a URL without a host derives no template" do
      assert EndpointTemplate.derive("/person/123") == nil
    end
  end

  describe "match?/2" do
    setup do
      {:ok, template: EndpointTemplate.derive("https://api.example.com/person/123")}
    end

    test "matches a sibling id", %{template: template} do
      assert EndpointTemplate.match?(template, "https://api.example.com/person/2")
    end

    test "matches the original URL", %{template: template} do
      assert EndpointTemplate.match?(template, "https://api.example.com/person/123")
    end

    test "a variable segment matches any non-empty segment", %{template: template} do
      assert EndpointTemplate.match?(template, "https://api.example.com/person/abc")
    end

    test "a variable segment does not match an empty segment", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/person/")
    end

    test "segment count is pinned — sub-resources never match", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/person/1/addresses")
      refute EndpointTemplate.match?(template, "https://api.example.com/person")
    end

    test "the reverse also holds — a sub-resource template never matches the parent" do
      template = EndpointTemplate.derive("https://api.example.com/person/1/addresses")
      refute EndpointTemplate.match?(template, "https://api.example.com/person/2")
    end

    test "scheme must be equal", %{template: template} do
      refute EndpointTemplate.match?(template, "http://api.example.com/person/2")
    end

    test "host must be equal", %{template: template} do
      refute EndpointTemplate.match?(template, "https://other.example.com/person/2")
    end

    test "port must be equal after normalization", %{template: template} do
      assert EndpointTemplate.match?(template, "https://api.example.com:443/person/2")
      refute EndpointTemplate.match?(template, "https://api.example.com:8443/person/2")
    end

    test "literal segments must be equal", %{template: template} do
      refute EndpointTemplate.match?(template, "https://api.example.com/companies/2")
    end

    test "a query string on the exchange URL is ignored", %{template: template} do
      assert EndpointTemplate.match?(template, "https://api.example.com/person/2?full=true")
    end
  end

  describe "db_prefix/1" do
    test "constant prefix up to the first variable segment" do
      template = EndpointTemplate.derive("https://api.example.com/person/123")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/person/"
    end

    test "a mid-path variable cuts the prefix there" do
      template = EndpointTemplate.derive("https://api.example.com/person/123/addresses")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/person/"
    end

    test "a template without variables keeps the full URL as prefix" do
      template = EndpointTemplate.derive("https://api.example.com/health/status")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/health/status"
    end

    test "default ports never appear in the prefix" do
      template = EndpointTemplate.derive("https://api.example.com:443/person/123")
      assert EndpointTemplate.db_prefix(template) == "https://api.example.com/person/"
    end
  end
end
