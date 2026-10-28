defmodule AlterneraProxyWeb.SearchBodyPrettifyTest do
  @moduledoc """
  The Prettify control on the search page pushes the reformatted body back to
  the BodyDisplay hook. It used to look the body up through the flattened
  single-body map built for downloads (`%{text_body: …, storage_type: …}`) while
  asking DataMasker for body type `nil` — but DataMasker resolves that to the
  exchange's own `response_storage_type` / `response_text_body` columns, which
  that map does not have. Every lookup came back `{:ok, :empty, ""}`, the
  handler pushed no event, and the button did nothing for any content type.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-prettify-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "prettifies a compact JSON response body", %{conn: conn, user: user, tenant: tenant} do
    exchange =
      create_exchange(tenant,
        response_content_type: "application/json",
        response_text_body: ~s({"a":1,"b":[2,3]}),
        response_storage_type: :inline_text
      )

    view = open_search(conn, user, exchange)

    render_click(view, "prettify_body", %{
      "body_id" => "body-response-#{exchange.id}",
      "record_id" => exchange.id,
      "record_type" => "response"
    })

    assert_push_event(view, "update_body_display", %{"content" => content} = payload)
    assert payload["is_prettified"] == true
    assert content =~ ~s("a": 1)
    assert String.contains?(content, "\n")
  end

  test "prettifies an XML response body", %{conn: conn, user: user, tenant: tenant} do
    exchange =
      create_exchange(tenant,
        response_content_type: "text/xml; charset=utf-8",
        response_text_body: ~s(<?xml version="1.0"?><a><b>hi</b><c>there</c></a>),
        response_storage_type: :inline_text
      )

    view = open_search(conn, user, exchange)

    render_click(view, "prettify_body", %{
      "body_id" => "body-response-#{exchange.id}",
      "record_id" => exchange.id,
      "record_type" => "response"
    })

    assert_push_event(view, "update_body_display", %{"content" => content})
    assert content =~ "\n  <b>hi</b>"
  end

  test "reads the request body, not the response, for a probe body id", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    exchange =
      create_exchange(tenant,
        request_content_type: "application/json",
        request_text_body: ~s({"from":"request"}),
        request_storage_type: :inline_text,
        response_content_type: "application/json",
        response_text_body: ~s({"from":"response"}),
        response_storage_type: :inline_text
      )

    view = open_search(conn, user, exchange)

    render_click(view, "prettify_body", %{
      "body_id" => "body-probe-#{exchange.id}",
      "record_id" => exchange.id,
      "record_type" => "probe"
    })

    assert_push_event(view, "update_body_display", %{"content" => content})
    assert content =~ "request"
    refute content =~ "response"
  end

  defp open_search(conn, user, exchange) do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
    view
  end

  defp create_exchange(tenant, attrs) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Enum.into(attrs, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://example.com/api",
        status_code: 200,
        request_headers: %{"host" => "example.com"},
        response_headers: %{},
        response_time_us: 50_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
