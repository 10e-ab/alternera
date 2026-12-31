defmodule AlterneraWeb.Assistant.AppLinksTest do
  @moduledoc """
  Which `app:` links the assistant may write become live links in the
  sidebar (spec 058, R3), and how its answer splits into text and links.
  """

  use ExUnit.Case, async: true

  alias Alternera.Search.QueryEncoder
  alias AlterneraWeb.Assistant.AppLinks

  @tenant Ecto.UUID.generate()
  @id Ecto.UUID.generate()

  defp link(href), do: AppLinks.agent_link(href, @tenant)

  describe "agent_link/2 accepts" do
    test "the screens it may open, with their tab and selection parameters" do
      assert {:ok, "/monitor?monitor_tab=http"} = link("app:/monitor?monitor_tab=http")

      assert {:ok, path} =
               link("app:/search?search_type=http&exchange_id=#{@id}&search_expanded=#{@id}")

      assert path == "/search?search_type=http&exchange_id=#{@id}&search_expanded=#{@id}"

      assert {:ok, "/pipelines/#{@id}/flow?step=auth-check"} ==
               link("app:/pipelines/#{@id}/flow?step=auth-check")

      assert {:ok, "/tests/#{@id}/edit"} == link("app:/tests/#{@id}/edit")

      for page <- ~w(migrations specs requests),
          do: assert({:ok, "/#{page}/#{@id}"} == link("app:/#{page}/#{@id}"))

      assert {:ok, "/migrations"} == link("app:/migrations")

      for path <- ["/tests/simulations/#{@id}", "/tests/simulations/#{@id}/runs/#{@id}"],
          do: assert({:ok, path} == link("app:" <> path))

      assert {:ok, "/pipelines?pipelines_row_expanded=#{@id}"} ==
               link("app:/pipelines?pipelines_row_expanded=#{@id}")
    end

    test "its own tenant's page, by id or by the {tenant} placeholder" do
      expected = "/tenants/#{@tenant}?tenants_tab=settings&group=rate_limits"

      assert {:ok, ^expected} =
               link("app:/tenants/{tenant}?tenants_tab=settings&group=rate_limits")

      assert {:ok, ^expected} =
               link("app:/tenants/#{@tenant}?tenants_tab=settings&group=rate_limits")
    end
  end

  describe "viewer modals (spec 066)" do
    test "the monitor with its trace modal open" do
      assert {:ok, "/monitor?monitor_tab=http&trace=#{@id}"} ==
               link("app:/monitor?monitor_tab=http&trace=#{@id}")
    end

    test "a trace value that is not id-like stays text" do
      assert :error == link("app:/monitor?monitor_tab=http&trace=a%2Fb")
      assert :error == link("app:/monitor?monitor_tab=http&trace=#{String.duplicate("a", 81)}")
    end

    test "the trace parameter belongs to the monitor only" do
      assert :error == link("app:/search?search_type=http&trace=#{@id}")
    end

    test "every page's viewer-modal parameters" do
      assert {:ok, "/monitor?monitor_tab=http&pipeline_executions=#{@id}"} ==
               link("app:/monitor?monitor_tab=http&pipeline_executions=#{@id}")

      assert {:ok, "/search?search_type=http&pipeline_executions=#{@id}"} ==
               link("app:/search?search_type=http&pipeline_executions=#{@id}")

      assert {:ok, "/pipelines?pipeline_executions=#{@id}"} ==
               link("app:/pipelines?pipeline_executions=#{@id}")

      assert {:ok, "/tests?execution_id=#{@id}"} == link("app:/tests?execution_id=#{@id}")

      expected = "/tenants/#{@tenant}?tenants_tab=certificates&certificate=#{@id}"

      assert {:ok, ^expected} =
               link("app:/tenants/{tenant}?tenants_tab=certificates&certificate=#{@id}")
    end

    test "the test version history, a route of its own" do
      assert {:ok, "/tests/#{@id}/history"} == link("app:/tests/#{@id}/history")
    end

    test "a parameter on a route it does not belong to stays text" do
      assert :error == link("app:/tests/#{@id}/edit?execution_id=#{@id}")
    end
  end

  describe "user guide links" do
    test "a page, or a page at one of its headings" do
      assert {:ok, "/docs/getting-started"} == link("app:/docs/getting-started")

      assert {:ok, "/docs/getting-started#the-command-palette"} ==
               link("app:/docs/getting-started#the-command-palette")

      # A gated heading, in the edition that shows it.
      assert {:ok, "/docs/getting-started#the-tenant-switcher"} ==
               link("app:/docs/getting-started#the-tenant-switcher")
    end

    test "an unknown page or heading, a query, or a fragment that is not a heading stays text" do
      assert :error == link("app:/docs/no-such-page")
      assert :error == link("app:/docs/getting-started#no-such-heading")
      assert :error == link("app:/docs/getting-started?q=proxy")
      assert :error == link("app:/docs/getting-started#the-command-palette%22onclick")
      assert :error == link("app:/docs/getting-started#%E0%A4")
    end

    test "a percent-encoded heading id is read decoded" do
      assert {:ok, "/docs/getting-started#the-command-palette"} ==
               link("app:/docs/getting-started#the%2Dcommand%2Dpalette")
    end

    test "the Free edition links no gated page or heading" do
      gated = Enum.find(AlterneraWeb.UserDocs.all(), & &1.licensed).slug
      assert {:ok, _} = link("app:/docs/#{gated}")

      Alternera.Licensing.put_test_override(:pro_edition, false)

      assert :error == link("app:/docs/#{gated}")
      assert :error == link("app:/docs/getting-started#signing-in-by-email")
      assert {:ok, _} = link("app:/docs/getting-started#the-command-palette")
    end
  end

  describe "agent_link/2 refuses" do
    test "installation-wide and personal screens" do
      for href <- ~w(app:/admin app:/admin?admin_tab=users app:/settings app:/observatory
                     app:/docs app:/import) do
        assert :error == link(href), "#{href} should stay text"
      end
    end

    test "another tenant's page" do
      assert :error == link("app:/tenants/#{Ecto.UUID.generate()}?tenants_tab=settings")
    end

    test "a parameter the page does not read, or one that is not an id" do
      assert :error == link("app:/monitor?monitor_tab=http&evil=1")
      assert :error == link("app:/monitor?monitor_tab=nope")
      assert :error == link("app:/monitor?id=a%20b")
      assert :error == link("app:/tests/#{@id}/edit?step=x")
      assert :error == link("app:/monitor?id=#{@id}&id=#{@id}")
    end

    test "malformed percent-escapes are refused, never raised" do
      for href <- [
            "app:/monitor?url=%E0%A4",
            "app:/tenants/{tenant}?tenants_tab=settings&group=%E0%A4",
            "app:/monitor?%E0%A4=1",
            "app:/pipelines/%E0%A4/flow",
            "app:/search?search_type=http&url=%FF%FE"
          ] do
        assert :error == link(href), href
      end

      # Escapes that decode to text are read as that text, and stay escaped
      # in the rebuilt path.
      assert {:ok, "/monitor?url=%25zz"} == link("app:/monitor?url=%zz")
      assert {:ok, "/monitor?url=%25"} == link("app:/monitor?url=%")
    end

    test "anything that is not an in-app path" do
      assert :error == link("https://example.com")
      assert :error == link("app:monitor")
      assert :error == link("app://evil.example/monitor")
      assert :error == link("app:/monitor#top")
      assert :error == link("app:/docs#top")
      assert :error == AppLinks.agent_link("app:/monitor", nil)
    end
  end

  describe "list filters on the monitor and Search" do
    test "url, status, methods[] and time_range are accepted with their own values" do
      assert {:ok, path} =
               link(
                 "app:/search?search_type=http&url=/orders&status=4xx|500" <>
                   "&methods[]=GET&methods[]=POST&time_range=10080"
               )

      assert URI.decode_query(URI.parse(path).query) == %{
               "search_type" => "http",
               "url" => "/orders",
               "status" => "4xx|500",
               "methods[]" => "POST",
               "time_range" => "10080"
             }

      assert path =~ "methods%5B%5D=GET&methods%5B%5D=POST"

      for range <- ~w(1 60 1440 10080 43200 today week month) do
        assert {:ok, _} = link("app:/monitor?monitor_tab=http&time_range=#{range}")
      end

      assert {:ok, _} = link("app:/monitor?monitor_tab=http&url=localhost&status=5xx")
    end

    test "a value outside its rule leaves the link as text" do
      for query <- [
            "status=abc",
            "status=600",
            "status=5xx|",
            "methods[]=FETCH",
            "methods[]=get",
            "time_range=custom",
            "time_range=7d",
            "url=a%0Ab",
            "url=" <> String.duplicate("a", 201),
            "url="
          ] do
        assert :error == link("app:/search?search_type=http&" <> query), query
      end
    end

    test "other filters, a repeated single key, or a repeated method stay text" do
      assert :error == link("app:/search?search_type=http&headers=authorization")
      assert :error == link("app:/search?search_type=http&body=secret")
      assert :error == link("app:/monitor?monitor_tab=http&query_params=key")
      assert :error == link("app:/monitor?url=a&url=b")
      assert :error == link("app:/monitor?methods[]=GET&methods[]=GET")
    end

    test "Search takes the advanced query a saved search's search_url carries" do
      query = %{
        "combinator" => "and",
        "not" => false,
        "groups" => [],
        "conditions" => [%{"field" => "url", "operator" => "contains", "value" => "dog"}]
      }

      encoded = QueryEncoder.encode(query)

      assert {:ok, path} = link("app:/search?search_tab=advanced&advanced_query=#{encoded}")
      assert URI.decode_query(URI.parse(path).query)["advanced_query"] == encoded

      assert :error == link("app:/search?advanced_query=not-base64!")
      assert :error == link("app:/search?advanced_query=#{Base.url_encode64("[1]")}")
      assert :error == link("app:/monitor?advanced_query=#{encoded}")
    end

    test "a link with an advanced query may pass 600 characters" do
      conditions =
        for n <- 1..12,
            do: %{"field" => "url", "operator" => "contains", "value" => "segment-#{n}"}

      encoded =
        QueryEncoder.encode(%{
          "combinator" => "or",
          "not" => false,
          "groups" => [],
          "conditions" => conditions
        })

      href = "app:/search?search_tab=advanced&advanced_query=#{encoded}"
      assert byte_size(href) > 600
      assert {:ok, _path} = link(href)
    end

    test "only the monitor and Search take them" do
      assert :error == link("app:/pipelines?url=orders")
      assert :error == link("app:/tests?status=500")
    end
  end
end
