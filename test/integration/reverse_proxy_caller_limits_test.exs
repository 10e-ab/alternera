defmodule AlterneraProxy.Integration.ReverseProxyCallerLimitsTest do
  @moduledoc """
  Usage plans at a reverse site over HTTP/1.1 (`Proxy.CallerLimits`,
  `H1PoolForwarder.limited_request/3`): a caller over its rate or quota is
  answered 429 with `Retry-After` and the RateLimit fields before the
  upstream is dialled, recorded as `proxy_refused` / `rate_limited` or
  `quota_exceeded`; one under them carries the fields on the upstream's
  response when the site asks, in place of the upstream's own; anonymous
  callers at an optional site share their address's anonymous plan; an
  open site limits no one. The HTTP/2 door's twin is in `ReverseProxyH2Test`.
  """

  # async: false — shared reverse listeners, the global :features env and the named plan table.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1, create_proxy_user: 2]

  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Proxy.CallerLimits.Plans
  alias AlterneraProxy.TrafficRepo

  setup do
    put_client_auth_feature()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()

    upstream =
      start_upstream!(
        body: "upstream-ok",
        keep_alive: true,
        response_headers: [{"RateLimit", ~s("upstream";r=1;t=1)}]
      )

    host = unique_hostname("limits")
    site = create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)
    user = create_proxy_user(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site.id]})

    on_exit(fn ->
      :ets.match_delete(Plans.table(), {{tenant.id, :_}, :_})
      :ets.match_delete(Plans.table(), {{tenant.id, :_, :_}, :_})
    end)

    %{
      http_port: listeners.http_port,
      tenant: tenant,
      upstream: upstream,
      host: host,
      site: site,
      user: user,
      key: mint_key!(user, tenant)
    }
  end

  defp plan!(ctx, attrs) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{tenant_id: ctx.tenant.id, name: "p#{System.unique_integer([:positive])}"},
        attrs
      ),
      tenant: ctx.tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp assign!(record, ctx, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)
  end

  @caller_columns "caller_key, caller_name, usage_plan_id::text"

  defp get(ctx, path, headers \\ []),
    do: h1_request(ctx.http_port, "GET", path, [{"Host", ctx.host} | headers])

  defp signed_in(ctx), do: [{"Authorization", "Bearer " <> ctx.key}]

  test "over the rate: 429 with Retry-After and the fields, recorded, never dialled", ctx do
    plan = plan!(ctx, %{rate_requests: 2, rate_per_seconds: 60})
    assign!(ctx.user, ctx, %{usage_plan_id: plan.id})
    update_reverse_site!(ctx.site, %{sign_in: :required, rate_limit_fields: true})
    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    assert {:ok, %{status: 200, headers: headers}} = get(ctx, "/rate-1", signed_in(ctx))
    assert header_value(headers, "ratelimit-policy") == ~s("rate";q=2;w=60)
    assert header_value(headers, "ratelimit") == ~s("rate";r=1;t=30)
    assert {:ok, %{status: 200}} = get(ctx, "/rate-2", signed_in(ctx))

    assert {:ok, %{status: 429, body: "Too Many Requests", headers: headers}} =
             get(ctx, "/rate-3", signed_in(ctx))

    assert header_value(headers, "retry-after") == "30"
    assert header_value(headers, "ratelimit") == ~s("rate";r=0;t=60)
    assert upstream_request_count(ctx.upstream) == 2

    assert_eventually(fn ->
      assert [[429, "proxy_refused", "rate_limited", "not_called"]] =
               exchange_rows(
                 ctx.tenant.id,
                 "/rate-3",
                 "status_code, termination, termination_reason, upstream"
               )
    end)

    # Who the caller was and the plan it was counted against
    # (`Proxy.RecordedCaller`), on the passing and the refused request alike.
    caller = [
      "user:" <> ctx.user.id,
      ctx.user.display_name,
      plan.id
    ]

    for path <- ["/rate-1", "/rate-3"] do
      assert_eventually(fn ->
        assert [^caller] = exchange_rows(ctx.tenant.id, path, @caller_columns)
      end)
    end
  end

  test "an answer the proxy writes itself carries the fields too", ctx do
    plan = plan!(ctx, %{rate_requests: 2, rate_per_seconds: 60})
    host = unique_hostname("limits-answer-only")
    site = create_reverse_site!(ctx.tenant, hostname: host, answer_only: true)

    update_reverse_site!(site, %{
      sign_in: :optional,
      anonymous_usage_plan_id: plan.id,
      rate_limit_fields: true
    })

    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    # No pipeline answers: the proxy's own 404.
    assert {:ok, %{status: 404, headers: headers}} =
             h1_request(ctx.http_port, "GET", "/nothing", [{"Host", host}])

    assert header_value(headers, "ratelimit-policy") == ~s("rate";q=2;w=60)
    assert header_value(headers, "ratelimit") == ~s("rate";r=1;t=30)
  end

  test "a used quota is refused as quota_exceeded; no fields unless the site asks", ctx do
    plan = plan!(ctx, %{quota_requests: 1, quota_period: :day})
    update_reverse_site!(ctx.site, %{sign_in: :required, default_usage_plan_id: plan.id})
    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    assert {:ok, %{status: 200, headers: headers}} = get(ctx, "/quota-1", signed_in(ctx))
    # The upstream's own field goes through: the site does not ask for ours.
    assert header_value(headers, "ratelimit") == ~s("upstream";r=1;t=1)
    assert header_value(headers, "ratelimit-policy") == nil

    assert {:ok, %{status: 429, headers: headers}} = get(ctx, "/quota-2", signed_in(ctx))
    assert String.to_integer(header_value(headers, "retry-after")) in 1..86_400

    assert_eventually(fn ->
      assert [["quota_exceeded"]] =
               exchange_rows(ctx.tenant.id, "/quota-2", "termination_reason")
    end)
  end

  test "anonymous callers at an optional site are counted per address; open sites never",
       ctx do
    plan = plan!(ctx, %{rate_requests: 1, rate_per_seconds: 60})

    site =
      update_reverse_site!(ctx.site, %{
        sign_in: :optional,
        anonymous_usage_plan_id: plan.id,
        rate_limit_fields: true
      })

    :ok = Plans.load(Plans.table(), ctx.tenant.id)

    assert {:ok, %{status: 200, headers: headers}} = get(ctx, "/anon-1")
    # Ours replace the upstream's.
    assert header_value(headers, "ratelimit") == ~s("rate";r=0;t=60)
    assert {:ok, %{status: 429}} = get(ctx, "/anon-2")
    # The signed-in caller is on no plan.
    assert {:ok, %{status: 200}} = get(ctx, "/anon-signed-in", signed_in(ctx))

    # The anonymous caller is recorded with its plan and no caller (its
    # address is `client_ip`); the signed-in one with no plan.
    assert_eventually(fn ->
      assert [[nil, nil, plan_id]] = exchange_rows(ctx.tenant.id, "/anon-2", @caller_columns)
      assert plan_id == plan.id
    end)

    user_key = "user:" <> ctx.user.id

    assert_eventually(fn ->
      assert [[^user_key, _name, nil]] =
               exchange_rows(ctx.tenant.id, "/anon-signed-in", @caller_columns)
    end)

    # An open site is never counted, even with a default plan for callers
    # that sign in: it signs no one in.
    site =
      update_reverse_site!(site, %{anonymous_usage_plan_id: nil, default_usage_plan_id: plan.id})

    update_reverse_site!(site, %{sign_in: :open})
    :ok = Plans.load(Plans.table(), ctx.tenant.id)
    assert_eventually(fn -> assert {:ok, %{status: 200}} = get(ctx, "/open") end)
    assert {:ok, %{status: 200, headers: headers}} = get(ctx, "/open-again", signed_in(ctx))
    assert header_value(headers, "ratelimit") == ~s("upstream";r=1;t=1)
  end

  defp put_client_auth_feature do
    original = Application.fetch_env(:alternera_proxy, :features)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:alternera_proxy, :features, value)
        :error -> Application.delete_env(:alternera_proxy, :features)
      end
    end)

    features = Map.new(Application.get_env(:alternera_proxy, :features, %{}))
    Application.put_env(:alternera_proxy, :features, Map.put(features, :client_auth, true))
  end

  defp mint_key!(user, tenant) do
    key =
      ProxyUserApiKey
      |> Ash.Changeset.for_create(:create, %{
        proxy_user_id: user.id,
        tenant_id: tenant.id,
        name: "test key"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key.__metadata__.plaintext_key
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
