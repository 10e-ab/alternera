defmodule AlterneraProxyWeb.Components.HttpExchangeDetailsForwardedTest do
  @moduledoc """
  The expanded exchange row shows where a pipeline sent the request
  (**Forwarded To**, **Forwarded Host**) under the client's URL, and only
  when the exchange records it.
  """
  use AlterneraProxy.DataCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  defp exchange(tenant, extra) do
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
  end

  defp details(exchange) do
    render_component(&HttpExchangeComponents.http_exchange_details/1,
      exchange: exchange,
      tenant_id: exchange.tenant_id
    )
  end

  test "a moved request shows where it went, without the query" do
    tenant = create_tenant()

    html =
      tenant
      |> exchange(%{
        forwarded_url: "http://10.0.0.5:8080/v2/orders?token=abc",
        forwarded_host: "internal.example"
      })
      |> details()

    assert html =~ "Forwarded To"
    assert html =~ "http://10.0.0.5:8080/v2/orders"
    refute html =~ "token=abc"
    assert html =~ "Forwarded Host"
    assert html =~ "internal.example"
  end

  test "an exchange no pipeline moved shows neither" do
    html = create_tenant() |> exchange(%{}) |> details()

    refute html =~ "Forwarded To"
    refute html =~ "Forwarded Host"
  end
end
