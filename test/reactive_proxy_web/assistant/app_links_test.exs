defmodule ReactiveProxyWeb.Assistant.AppLinksTest do
  @moduledoc """
  Which `app:` links the assistant may write become live links in the
  sidebar (spec 058, R3), and how its answer splits into text and links.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.Assistant.AppLinks

  @tenant Ecto.UUID.generate()
  @id Ecto.UUID.generate()

  defp link(href), do: AppLinks.agent_link(href, @tenant)

  describe "agent_link/2 accepts" do
    test "the screens it may open, with their tab and selection parameters" do
      assert {:ok, "/monitor?monitor_tab=http"} = link("app:/monitor?monitor_tab=http")

      assert {:ok, path} =
               link("app:/search?search_type=http&exchange_id=#{@id}&search_expanded=#{@id}")

      assert path == "/search?search_type=http&exchange_id=#{@id}&search_expanded=#{@id}"

      assert {:ok, "/pipelines/#{@id}/edit?step=auth-check"} ==
               link("app:/pipelines/#{@id}/edit?step=auth-check")

      assert {:ok, "/tests/#{@id}/edit"} == link("app:/tests/#{@id}/edit")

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

    test "anything that is not an in-app path" do
      assert :error == link("https://example.com")
      assert :error == link("app:monitor")
      assert :error == link("app://evil.example/monitor")
      assert :error == link("app:/monitor#top")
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

    test "only the monitor and Search take them" do
      assert :error == link("app:/pipelines?url=orders")
      assert :error == link("app:/tests?status=500")
    end
  end

  test "segments/2 makes accepted links live and leaves every other link as written" do
    text =
      "See [the monitor](app:/monitor?monitor_tab=http), not [admin](app:/admin) " <>
        "or [a site](https://example.com)."

    assert [
             {:text, "See "},
             {:link, "the monitor", "/monitor?monitor_tab=http"},
             {:text, ", not "},
             {:text, "[admin](app:/admin)"},
             {:text, " or [a site](https://example.com)."}
           ] == AppLinks.segments(text, @tenant)
  end

  test "segments/2 of text without links is the text" do
    assert [{:text, "plain\nlines"}] == AppLinks.segments("plain\nlines", @tenant)
    assert [] == AppLinks.segments(nil, @tenant)
  end
end
