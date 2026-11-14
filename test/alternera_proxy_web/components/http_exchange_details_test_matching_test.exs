defmodule AlterneraProxyWeb.Components.HttpExchangeDetailsTestMatchingTest do
  @moduledoc """
  The expanded exchange row's Timing section shows how long the request's
  test decision took (**Test matching**), with how it was answered in the
  title, and only when the exchange records it.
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
      tenant_id: Map.get(exchange, :tenant_id)
    )
  end

  test "a matched exchange shows the time, with the mode in the title" do
    html =
      create_tenant()
      |> exchange(%{test_matching_time_us: 1_234, test_matching_mode: :compiled})
      |> details()

    assert html =~ "Test matching"
    assert html =~ "1.2 ms"
    assert html =~ ~s(title="Mode: compiled")
  end

  test "a host no test names reads as such" do
    html =
      create_tenant()
      |> exchange(%{test_matching_time_us: 12, test_matching_mode: :no_host_tests})
      |> details()

    assert html =~ "12 µs"
    assert html =~ ~s(title="Mode: no host tests")
  end

  test "an exchange that never reached test matching shows nothing" do
    html =
      create_tenant()
      |> exchange(%{test_matching_mode: :skipped})
      |> details()

    refute html =~ "Test matching"
  end

  # No request body keys: the flat builder; a response body: details loaded.
  test "a live (flat) exchange carries the field too" do
    html =
      details(%{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://shop.example/orders",
        status_code: 200,
        response_time_us: 1_000,
        response_text_body: "ok",
        test_matching_time_us: 450,
        test_matching_mode: :interpreted
      })

    assert html =~ "Test matching"
    assert html =~ "450 µs"
    assert html =~ ~s(title="Mode: interpreted")
  end
end
