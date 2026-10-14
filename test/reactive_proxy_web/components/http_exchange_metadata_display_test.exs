defmodule ReactiveProxyWeb.Components.HttpExchangeMetadataDisplayTest do
  @moduledoc """
  The exchange row's recorded facts (`ReactiveProxy.Proxy.ExchangeMetadata`)
  on screen: the expanded row's **Metadata** field, one line per fact that
  was set, and the search view's test badge, which names the kind (mock or
  spy) from the row's metadata without loading the test.
  """
  use ReactiveProxy.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ReactiveProxyWeb.Components.HttpExchangeComponents

  # A live (flat) exchange: no request body keys, a response body.
  defp exchange(extra) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://shop.example/orders",
        status_code: 200,
        response_time_us: 1_000,
        response_text_body: "ok"
      },
      extra
    )
  end

  defp details(exchange) do
    html = render_component(&HttpExchangeComponents.http_exchange_details/1, exchange: exchange)
    LazyHTML.from_fragment(html)
  end

  defp metadata_field(doc, id), do: LazyHTML.query(doc, "#exchange-metadata-#{id}")

  describe "the Metadata field" do
    test "is absent when the metadata is empty" do
      exchange = exchange(%{metadata: %{}})
      doc = details(exchange)

      assert Enum.empty?(metadata_field(doc, exchange.id))
      refute LazyHTML.text(doc) =~ "Metadata"
    end

    test "is absent when the row carries no metadata key" do
      exchange = exchange(%{})
      doc = details(exchange)

      assert Enum.empty?(metadata_field(doc, exchange.id))
      refute LazyHTML.text(doc) =~ "Metadata"
    end

    test "lists each set fact on its own line" do
      exchange =
        exchange(%{
          metadata: %{
            "secrets" => ["request_headers", "url"],
            "body" => ["spooled"],
            "test_kind" => "mock"
          }
        })

      lines =
        exchange
        |> details()
        |> metadata_field(exchange.id)
        |> LazyHTML.query("p")
        |> Enum.map(&LazyHTML.text/1)

      assert lines == [
               "Secrets written to: request headers, URL",
               "Body: spooled to disk",
               "Test: mock"
             ]
    end

    test "names the request headers and the spool" do
      exchange = exchange(%{metadata: %{"secrets" => ["request_headers"], "body" => ["spooled"]}})
      field = exchange |> details() |> metadata_field(exchange.id)

      text = LazyHTML.text(field)
      assert text =~ "request headers"
      assert text =~ "spooled"
      refute text =~ "Test:"
    end
  end

  describe "the search view's test badge" do
    defp badge(extra) do
      exchange_id = Ecto.UUID.generate()

      html =
        render_component(
          &HttpExchangeComponents.test_executed_badge/1,
          Keyword.merge(
            [
              test_executed: true,
              test_id: Ecto.UUID.generate(),
              exchange_id: exchange_id,
              show_details: false
            ],
            extra
          )
        )

      [badge] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#test-badge-#{exchange_id}")
        |> Enum.to_list()

      badge
    end

    defp classes(badge), do: badge |> LazyHTML.attribute("class") |> hd()
    defp icon?(badge, icon), do: not Enum.empty?(LazyHTML.query(badge, "span.#{icon}"))

    test "says Mock for a mock" do
      assert badge(test_kind: :mock) |> LazyHTML.text() |> String.trim() == "Mock"
    end

    test "says Spy for a spy" do
      assert badge(test_kind: :spy) |> LazyHTML.text() |> String.trim() == "Spy"
    end

    test "says Test when the row does not name the kind, purple when nothing failed" do
      badge = badge(test_kind: nil)

      assert badge |> LazyHTML.text() |> String.trim() == "Test"
      assert classes(badge) =~ "bg-purple-100"
    end

    test "a spy with failed assertions gets the solid red failure pill" do
      badge = badge(test_kind: :spy, test_assertion_failed: true)

      assert classes(badge) =~ "bg-red-700"
      refute classes(badge) =~ "bg-orange-100"
      assert icon?(badge, "hero-x-circle")
    end

    test "a mock with failed assertions is orange with the beaker" do
      badge = badge(test_kind: :mock, test_assertion_failed: true)

      assert classes(badge) =~ "bg-orange-100"
      refute classes(badge) =~ "bg-red-700"
      assert icon?(badge, "hero-beaker")
    end

    test "failed assertions without a kind stay neutral orange" do
      badge = badge(test_assertion_failed: true)

      assert badge |> LazyHTML.text() |> String.trim() == "Test"
      assert classes(badge) =~ "bg-orange-100"
      assert icon?(badge, "hero-exclamation-circle")
    end
  end
end
