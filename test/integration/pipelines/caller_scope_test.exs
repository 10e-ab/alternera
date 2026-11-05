defmodule AlterneraProxy.Integration.Pipelines.CallerScopeTest do
  @moduledoc """
  A pipeline with a `caller_scope` condition applies to the requests whose
  token, signed in at a reverse site (`Proxy.JwtSignIn`), carries the scope,
  and the next pipeline takes the others: a condition picks, where an access
  block refuses.
  """

  # async: false — sets the global :features application env (client_auth).
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.JwtTestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [create_proxy_user: 2]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub

  setup do
    original = Application.fetch_env(:alternera_proxy, :features)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:alternera_proxy, :features, value)
        :error -> Application.delete_env(:alternera_proxy, :features)
      end

      JwtSignIn.clear()
    end)

    features = Map.new(Application.get_env(:alternera_proxy, :features, %{}))
    Application.put_env(:alternera_proxy, :features, Map.put(features, :client_auth, true))

    Stub.install()
    key = signing_key()
    Stub.stub(fn _req -> {:ok, %{status: 200, headers: [], body: jwks_document([key])}} end)

    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    upstream = start_upstream!(body: "upstream-ok", keep_alive: true)
    host = unique_hostname("scope")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    user = create_proxy_user(tenant, %{auth_methods: [:jwt], reverse_site_ids: [site.id]})
    issuer = create_issuer!(tenant, %{jwks_url: "https://idp.example.com/jwks"})
    map_subject!(user, issuer, "orders-client")

    update_reverse_site!(site, %{
      sign_in: :optional,
      sign_in_methods: [:jwt],
      trusted_issuer_ids: [issuer.id]
    })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "writers",
      host_pattern: host,
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "caller_scope", "value" => "orders:write"}],
      on_receive: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "writer", "content_type" => "text/plain"}
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)

    claims = %{"iss" => issuer.issuer, "aud" => "orders-api", "sub" => "orders-client"}
    %{http_port: listeners.http_port, host: host, key: key, claims: claims}
  end

  defp get(ctx, path, headers) do
    h1_request(ctx.http_port, "GET", path, [{"Host", ctx.host} | headers])
  end

  test "a token carrying the scope takes the pipeline, others go upstream", ctx do
    writer = token(ctx.key, Map.put(ctx.claims, "scope", "orders:read orders:write"))
    reader = token(ctx.key, Map.put(ctx.claims, "scope", "orders:read"))

    assert {:ok, %{status: 200, body: "writer"}} =
             get(ctx, "/w", [{"Authorization", "Bearer " <> writer}])

    assert {:ok, %{status: 200, body: "upstream-ok"}} =
             get(ctx, "/r", [{"Authorization", "Bearer " <> reader}])

    assert {:ok, %{status: 200, body: "upstream-ok"}} = get(ctx, "/anon", [])
  end
end
