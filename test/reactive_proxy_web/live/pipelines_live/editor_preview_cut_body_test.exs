defmodule ReactiveProxyWeb.PipelinesLive.EditorPreviewCutBodyTest do
  @moduledoc """
  The preview's hint under a body the recording kept only in part: Call
  upstream now for the response, and how to have it recorded whole next
  time — a Configuration step's Large bodies where the Configuration
  licence feature is enabled, the tenant's large-payload file domains in
  every case.
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.MaskingFixtures
  alias ReactiveProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Cut #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://cut.example.test/customers",
        status_code: 200,
        request_headers: %{"accept" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"items":[1,2,),
        response_content_type: "application/json",
        response_is_truncated: true,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
    {:ok, conn: conn, tenant: tenant, exchange: exchange}
  end

  defp open(conn, exchange) do
    {:ok, view, _html} =
      live(conn, "/pipelines/new?" <> URI.encode_query(from_exchange: exchange.id))

    view
  end

  defp licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :configuration_plugin, enabled?))
  end

  test "with the Configuration feature it names the step and the domain list", ctx do
    licence(true)
    view = open(ctx.conn, ctx.exchange)

    assert has_element?(view, "#pipeline-preview-body-response-cut")
    assert has_element?(view, "#pipeline-preview-body-response-cut-call")
    assert has_element?(view, "#pipeline-preview-body-response-cut-record", "Configuration step")
    assert has_element?(view, "#pipeline-preview-body-response-cut-record", "cut.example.test")

    assert has_element?(
             view,
             "#pipeline-preview-body-response-cut-settings-link[href='/tenants/#{ctx.tenant.id}?tenants_tab=settings']"
           )

    refute has_element?(view, "#pipeline-preview-body-request-cut")
  end

  test "without it only the domain list", ctx do
    licence(false)
    view = open(ctx.conn, ctx.exchange)

    assert has_element?(view, "#pipeline-preview-body-response-cut-record", "cut.example.test")
    refute has_element?(view, "#pipeline-preview-body-response-cut-record", "Configuration step")
    assert has_element?(view, "#pipeline-preview-body-response-cut-settings-link")
  end
end
