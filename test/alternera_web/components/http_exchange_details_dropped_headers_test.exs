defmodule AlterneraWeb.Components.HttpExchangeDetailsDroppedHeadersTest do
  @moduledoc """
  The expanded exchange row lists the forwarding headers a reverse site
  dropped from the client's request (`http_exchanges.dropped_request_headers`)
  apart from the request's headers, says what happened to them, and shows
  nothing for an exchange without any.
  """
  use Alternera.DataCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Components.HttpExchangeComponents

  defp details(tenant, extra) do
    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            method: "GET",
            url: "https://shop.example/orders",
            status_code: 200,
            request_headers: %{"host" => "shop.example"},
            request_text_body: "",
            requested_at: DateTime.utc_now(),
            response_time_us: 1_000,
            client_ip: "127.0.0.1"
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    html =
      render_component(&HttpExchangeComponents.http_exchange_details/1,
        exchange: exchange,
        tenant_id: exchange.tenant_id
      )

    {exchange, LazyHTML.from_fragment(html)}
  end

  defp text(document, selector),
    do: document |> LazyHTML.query(selector) |> LazyHTML.text()

  test "the dropped headers are listed apart, with what happened to them" do
    {exchange, document} =
      details(create_tenant(), %{
        dropped_request_headers: %{
          "x-original-url" => "/admin",
          "x-forwarded-prefix" => "//evil.example"
        }
      })

    note = text(document, "#request-dropped-headers-note-#{exchange.id}")

    assert note =~ "Headers dropped by the site"
    assert note =~ "x-original-url"
    assert note =~ "/admin"
    assert note =~ "x-forwarded-prefix"
    assert note =~ "no step and no upstream saw them"

    # Not among the request's own headers.
    refute text(document, "#request-headers-#{exchange.id}") =~ "x-original-url"
  end

  test "an exchange the site dropped nothing from shows no such list" do
    {exchange, document} = details(create_tenant(), %{})

    assert text(document, "#request-dropped-headers-note-#{exchange.id}") == ""
  end
end
