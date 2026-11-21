defmodule AlterneraProxy.Proxy.Streaming.H2PipelineBodyMatchTest do
  @moduledoc """
  When the H2 codec holds a stream for its body before applying the routing
  pipelines (`AlterneraProxy.Pipelines.BodyMatch`).

  Only for a tenant that turned `body_matching_enabled` on, and only for a
  stream whose head already satisfies a pipeline with a body condition. The pipelines
  are then applied at END_STREAM, the upstream is dialled after them, and the
  test match reuses the held body.

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers` and its settings-cache entries.
  """

  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers, only: [create_proxy_user: 2, create_tenant: 0]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Testing.{Test, TestMatcher}

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 5_000_000)

      send(
        Keyword.fetch!(opts, :parent),
        {:upstream_hit, %{path: conn.request_path, headers: conn.req_headers, body: body}}
      )

      Plug.Conn.send_resp(conn, 200, "upstream")
    end
  end

  @buffered_event [:alternera_proxy, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera_proxy, :streaming, :body_inspection, :skipped]

  setup do
    tenant = create_tenant()
    test_pid = self()
    tenant_id = tenant.id
    handler_id = {:h2_pipeline_body_match, System.unique_integer()}

    # Telemetry is global and this module is async: only this test's tenant.
    :telemetry.attach_many(
      handler_id,
      [@buffered_event, @skipped_event],
      fn [_, _, _, kind], _measurements, metadata, _config ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, {kind, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    port = start_bandit({EchoPlug, parent: self()})
    {:ok, tenant: tenant, authority: "127.0.0.1:#{port}"}
  end

  defp allow_body_matching(tenant, cap_bytes \\ 1_024) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: cap_bytes},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp body_condition(needle),
    do: %{"type" => "request_body", "operator" => "contains", "value" => needle}

  defp create_pipeline(tenant, conditions, header) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "mark #{header}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      request_transformations: [%{"type" => "headers", "add" => %{header => "yes"}}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp create_mock(tenant, conditions, response) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "mock #{response}",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: conditions,
      status_code: 200,
      response_text_body: response,
      response_headers: %{"content-type" => "text/plain"}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  defp post(tenant, authority, path, body) do
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(authority, path), body)
    {_conn, status, resp_body, _} = read_response(conn, 1)
    {status, resp_body}
  end

  defp upstream_hit do
    assert_receive {:upstream_hit, hit}, 2_000
    hit
  end

  defp marked?(hit, header), do: {header, "yes"} in hit.headers

  test "split cookie fields reach the pipelines joined with a semicolon", ctx do
    cookie = %{
      "type" => "header",
      "field" => "cookie",
      "operator" => "equals",
      "value" => "a=1; b=2"
    }

    create_pipeline(ctx.tenant, [path_condition("/orders"), cookie], "x-cookie")

    conn = connect(ctx.tenant.id)
    headers = post_headers(ctx.authority, "/orders") ++ [{"cookie", "a=1"}, {"cookie", "b=2"}]
    conn = send_request(conn, 1, headers, "{}")
    {_conn, "200", "upstream", _} = read_response(conn, 1)

    assert marked?(upstream_hit(), "x-cookie")
  end

  test "body matching off: a pipeline's body condition does not hold, nothing is held", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"needle"}))

    hit = upstream_hit()
    refute marked?(hit, "x-needle")
    assert hit.body == ~s({"k":"needle"})
    refute_receive {:buffered, _}, 100
  end

  test "a pipeline whose body condition holds fires; the body reaches the upstream", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
    allow_body_matching(ctx.tenant)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"needle"}))

    hit = upstream_hit()
    assert marked?(hit, "x-needle")
    assert hit.body == ~s({"k":"needle"})
    assert_receive {:buffered, _}, 500
  end

  test "a pipeline whose body condition fails does not fire", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
    allow_body_matching(ctx.tenant)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"hay"}))

    hit = upstream_hit()
    refute marked?(hit, "x-needle")
    assert hit.body == ~s({"k":"hay"})
  end

  test "pipelines without body conditions do not hold the stream", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], "x-orders")
    allow_body_matching(ctx.tenant)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"needle"}))

    assert marked?(upstream_hit(), "x-orders")
    refute_receive {:buffered, _}, 100
  end

  test "a body over the cap is not held, and the pipeline's body condition fails", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
    allow_body_matching(ctx.tenant, 16)
    body = ~s({"k":"needle","pad":"#{String.duplicate("x", 64)}"})

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", body)

    hit = upstream_hit()
    refute marked?(hit, "x-needle")
    assert hit.body == body
    assert_receive {:skipped, %{reason: :over_cap, cap_bytes: 16}}, 500
    refute_receive {:skipped, _}, 50
  end

  test "the body held for the pipelines decides the test match too, held once", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")

    create_mock(
      ctx.tenant,
      %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
      "mock"
    )

    allow_body_matching(ctx.tenant)

    assert {"200", "mock"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"needle"}))
    assert_receive {:buffered, _}, 500
    refute_receive {:buffered, _}, 100
    refute_receive {:upstream_hit, _}, 10
  end

  test "a head-only mock sees the header a body pipeline added", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
    create_mock(ctx.tenant, %{"1" => %{"type" => "header", "name" => "x-needle"}}, "marked")
    allow_body_matching(ctx.tenant)

    assert {"200", "marked"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"needle"}))
    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", ~s({"k":"hay"}))
  end

  # INT-5 in docs/PROXY_SECURITY_REVIEW.md: the test-control headers are
  # acted on only for a proxy user that is opted in to them. A request that
  # carries one goes past a matching mock to the upstream, so the header of a
  # client that may not send it must not decide that here either.
  describe "a test-control header and a pipeline with a body condition" do
    @update_headers [
      {"alternera-proxy-test-id", "update-me"},
      {"alternera-proxy-test-update", "mock"}
    ]

    defp post_update(ctx, body, connect_opts \\ []) do
      conn = connect(ctx.tenant.id, connect_opts)
      headers = post_headers(ctx.authority, "/orders") ++ @update_headers
      conn = send_request(conn, 1, headers, body)
      {_conn, status, resp_body, _} = read_response(conn, 1)
      {status, resp_body}
    end

    defp opted_in(tenant) do
      proxy_user = create_proxy_user(tenant, %{test_control_headers: true})

      [
        auth_info: %{
          proxy_user_id: proxy_user.id,
          tenant_id: tenant.id,
          method: "basic",
          record_exchange: false
        }
      ]
    end

    setup ctx do
      create_pipeline(
        ctx.tenant,
        [path_condition("/orders"), body_condition("needle")],
        "x-needle"
      )

      :ok
    end

    test "stream held: a client that may not send it is answered by the mock", ctx do
      create_mock(
        ctx.tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      allow_body_matching(ctx.tenant)

      assert {"200", "mock"} = post_update(ctx, ~s({"k":"needle"}))
      refute_receive {:upstream_hit, _}, 50
    end

    test "stream held: an opted-in proxy user's request goes to the upstream", ctx do
      create_mock(
        ctx.tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      allow_body_matching(ctx.tenant)

      assert {"200", "upstream"} = post_update(ctx, ~s({"k":"needle"}), opted_in(ctx.tenant))
    end

    test "body over the cap: a client that may not send it is answered by the mock", ctx do
      create_mock(ctx.tenant, %{"1" => path_condition("/orders")}, "head-mock")
      allow_body_matching(ctx.tenant, 16)

      assert {"200", "head-mock"} = post_update(ctx, String.duplicate("needle ", 10))
      refute_receive {:upstream_hit, _}, 50
    end

    test "body over the cap: an opted-in proxy user's request goes to the upstream", ctx do
      create_mock(ctx.tenant, %{"1" => path_condition("/orders")}, "head-mock")
      allow_body_matching(ctx.tenant, 16)

      assert {"200", "upstream"} =
               post_update(ctx, String.duplicate("needle ", 10), opted_in(ctx.tenant))
    end
  end
end
