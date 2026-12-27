defmodule Alternera.Integration.ReplayPreparedRequestTest do
  @moduledoc """
  A request a pipeline prepared (`Pipelines.PreparedRequest`) sent by
  Replay's sender: a secret its steps wrote reaches the upstream as its
  value, signs in at a reverse site that asks for it, and is recorded as
  the reference.
  """

  # async: false — shared reverse listeners and named sign-in caches.
  use Alternera.DataCase, async: false

  import Alternera.ReverseProxyTestHelpers
  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers, only: [assert_eventually: 1, create_client: 2]

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PreparedRequest
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.TenantFeatures
  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    {:ok, _} = TenantFeatures.put(tenant, :simulator, true, %{system: true})
    upstream = start_upstream!(body: "upstream-ok")
    host = unique_hostname("prepared")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    %{tenant: tenant, upstream: upstream, host: host, site: site}
  end

  defp prepare!(ctx, header) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Fill in the key",
          host_pattern: ctx.host,
          private: true,
          before: [
            %{
              "id" => "key",
              "plugin" => "set",
              "settings" => %{
                "values" => [
                  %{
                    "to" => %{"in" => "request_headers", "name" => header},
                    "value" => "Bearer {{secret.KEY}}"
                  }
                ]
              }
            }
          ],
          implementation: [%{"id" => "go", "type" => "continue"}]
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.create!()

    stored = %{
      method: "GET",
      url: "http://#{ctx.host}/orders",
      headers: [{"Host", ctx.host}, {header, "[REDACTED]"}],
      body: nil
    }

    {:ok, prepared} =
      PreparedRequest.prepare(stored, pipeline.id,
        tenant_id: ctx.tenant.id,
        actor: %{system: true}
      )

    prepared
  end

  defp send_prepared(ctx, prepared) do
    ReplayExecutor.replay(
      Map.merge(prepared.request, %{
        client_protocol: "HTTP/1.1",
        tenant_id: ctx.tenant.id,
        direction: :reverse,
        in_app: true,
        secret_token: prepared.secret_token
      }),
      timeout: 10_000
    )
  end

  defp recorded_headers(ctx) do
    TrafficRepo.query!(
      "SELECT request_headers::text FROM http_exchanges WHERE tenant_id = $1",
      [Ecto.UUID.dump!(ctx.tenant.id)]
    ).rows
  end

  test "the upstream gets the secret's value and the recording does not", ctx do
    create_variable(ctx.tenant.id, "KEY", "s3cr3t-value", secret: true)
    prepared = prepare!(ctx, "X-Partner-Key")

    assert {:ok, %{status: 200, body: "upstream-ok"}} = send_prepared(ctx, prepared)
    assert [request] = upstream_requests(ctx.upstream)
    assert inspect(request, limit: :infinity, printable_limit: :infinity) =~ "Bearer s3cr3t-value"

    assert_eventually(fn ->
      assert [[headers]] = recorded_headers(ctx)
      refute headers =~ "s3cr3t-value"
      refute headers =~ prepared.secret_token
    end)
  end

  test "a site that requires sign-in takes the key a pipeline filled in", ctx do
    client =
      create_client(ctx.tenant, %{auth_methods: [:api_key], reverse_site_ids: [ctx.site.id]})

    key =
      ClientApiKey
      |> Ash.Changeset.for_create(:create, %{
        client_id: client.id,
        tenant_id: ctx.tenant.id,
        name: "replay"
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    update_reverse_site!(ctx.site, %{sign_in: :required})
    refresh_site_cache()

    create_variable(ctx.tenant.id, "KEY", key.__metadata__.plaintext_key, secret: true)
    prepared = prepare!(ctx, "Authorization")
    assert {:ok, %{status: 200}} = send_prepared(ctx, prepared)

    # The same reference without its token is text, and no key.
    unstamped = %{prepared | secret_token: nil}
    assert {:ok, %{status: 401}} = send_prepared(ctx, unstamped)
  end
end
