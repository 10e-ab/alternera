defmodule Alternera.Landscape.MatcherTest do
  @moduledoc """
  `Landscape.Matcher`: the most specific endpoint wins (spec 070, FR-007),
  and `Landscape.Links.relation/3`: full and partial matches (FR-010,
  FR-011). Pure: no database.
  """

  use ExUnit.Case, async: true

  alias Alternera.HostPattern
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Matcher

  defp endpoint(system, pattern, opts \\ []) do
    %{
      id: Keyword.get(opts, :id, Ecto.UUID.generate()),
      external_system_id: system,
      host_pattern: pattern,
      environment_id: Keyword.get(opts, :environment_id),
      inserted_at: Keyword.get(opts, :inserted_at)
    }
  end

  defp parsed(text) do
    {:ok, parsed} = HostPattern.parse(text)
    parsed
  end

  describe "parse_endpoint/1" do
    test "takes exact hosts and suffixes, with or without a port" do
      assert {:ok, {:exact, "api.erp.example", nil}} = Matcher.parse_endpoint("API.erp.example.")
      assert {:ok, {:suffix, "erp.example", 8443}} = Matcher.parse_endpoint("*.erp.example:8443")
    end

    test "refuses an endpoint that matches every host" do
      for text <- ["*", "", "*:443", "^.*$"] do
        assert {:error, message} = Matcher.parse_endpoint(text)
        assert message =~ "every host"
      end
    end

    test "refuses globs and regular expressions, saying what to write" do
      assert {:error, message} = Matcher.parse_endpoint("api-*.erp.example")
      assert message =~ "globs and regular expressions"
      assert {:error, _} = Matcher.parse_endpoint("^api\\d+\\.erp\\.example$")
    end

    test "refuses what is not a host" do
      assert {:error, message} = Matcher.parse_endpoint("erp..example")
      assert message =~ "is not a host"
    end
  end

  describe "system_for/4" do
    test "a suffix claims every host below it, never the suffix itself" do
      matcher = Matcher.build([endpoint("erp", "*.erp.example")])
      assert Matcher.system_for(matcher, "api.erp.example") == "erp"
      assert Matcher.system_for(matcher, "a.b.erp.example") == "erp"
      assert Matcher.system_for(matcher, "erp.example") == nil
    end

    test "an exact endpoint beats a suffix" do
      matcher =
        Matcher.build([endpoint("a", "*.example.com"), endpoint("b", "billing.example.com")])

      assert Matcher.system_for(matcher, "billing.example.com") == "b"
      assert Matcher.system_for(matcher, "shop.example.com") == "a"
    end

    test "a longer suffix beats a shorter one" do
      matcher =
        Matcher.build([endpoint("a", "*.example.com"), endpoint("b", "*.billing.example.com")])

      assert Matcher.system_for(matcher, "api.billing.example.com") == "b"
      assert Matcher.system_for(matcher, "api.example.com") == "a"
    end

    test "an endpoint with a port beats one without, on that port only" do
      matcher =
        Matcher.build([endpoint("a", "api.example.com"), endpoint("b", "api.example.com:8443")])

      assert Matcher.system_for(matcher, "api.example.com", 8443) == "b"
      assert Matcher.system_for(matcher, "api.example.com", 443) == "a"
      assert Matcher.system_for(matcher, "api.example.com", nil) == "a"
    end

    test "an endpoint with a port never matches an unknown port" do
      matcher = Matcher.build([endpoint("b", "api.example.com:8443")])
      assert Matcher.system_for(matcher, "api.example.com") == nil
    end

    test "environments: asked for one, its endpoint first; asked for none, the one for every environment" do
      matcher =
        Matcher.build([
          endpoint("staging-system", "*.example.com", environment_id: "staging"),
          endpoint("every", "*.example.com")
        ])

      assert Matcher.system_for(matcher, "api.example.com", nil, "staging") == "staging-system"
      assert Matcher.system_for(matcher, "api.example.com", nil, "production") == "every"
      assert Matcher.system_for(matcher, "api.example.com") == "every"
    end

    test "the host is normalised" do
      matcher = Matcher.build([endpoint("a", "api.example.com")])
      assert Matcher.system_for(matcher, "API.Example.com.") == "a"
    end
  end

  describe "Links.relation/3" do
    setup do
      matcher =
        Matcher.build([
          endpoint("erp", "erp.example.com"),
          endpoint("erp", "*.erp.example.com"),
          endpoint("billing", "*.billing.example.com"),
          endpoint("web", "*.example.com")
        ])

      {:ok, matcher: matcher}
    end

    test "an exact host the system owns is full", %{matcher: m} do
      assert Links.relation(m, "erp", parsed("erp.example.com")) == :full
      assert Links.relation(m, "erp", parsed("api.erp.example.com:443")) == :full
    end

    test "a wider pattern is partial", %{matcher: m} do
      assert Links.relation(m, "erp", parsed("*.example.com")) == :partial
      assert Links.relation(m, "erp", parsed("*.com")) == :partial
    end

    test "a suffix inside the system is full", %{matcher: m} do
      assert Links.relation(m, "erp", parsed("*.erp.example.com")) == :full
      assert Links.relation(m, "erp", parsed("*.eu.erp.example.com")) == :full
    end

    test "a suffix that holds another system's endpoint is partial", %{matcher: m} do
      # *.example.com belongs to web, but billing and erp sit inside it.
      assert Links.relation(m, "web", parsed("*.example.com")) == :partial
    end

    test "a host another system owns more specifically is not the wider system's", %{matcher: m} do
      assert Links.relation(m, "web", parsed("api.billing.example.com")) == nil
      assert Links.relation(m, "billing", parsed("api.billing.example.com")) == :full
    end

    test "a pattern matching every host matches no system", %{matcher: m} do
      assert Links.relation(m, "erp", :any) == nil
    end

    test "a glob is compared with exact endpoints only, and is partial", %{matcher: m} do
      assert Links.relation(m, "erp", parsed("erp.*.com")) == :partial
      assert Links.relation(m, "billing", parsed("api.*.com")) == nil
    end

    test "unrelated hosts do not match", %{matcher: m} do
      assert Links.relation(m, "erp", parsed("crm.other.org")) == nil
    end

    test "ports: an object on another port does not match" do
      m = Matcher.build([endpoint("erp", "erp.example.com:8443")])
      assert Links.relation(m, "erp", parsed("erp.example.com:8443")) == :full
      assert Links.relation(m, "erp", parsed("erp.example.com:443")) == nil
      # Any port is wider than one port.
      assert Links.relation(m, "erp", parsed("erp.example.com")) == :partial
    end
  end
end
