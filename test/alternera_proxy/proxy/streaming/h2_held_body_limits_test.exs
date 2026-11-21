defmodule AlterneraProxy.Proxy.Streaming.H2HeldBodyLimitsTest do
  @moduledoc """
  The instance's limits on held bodies at the H2 codec: a body past the
  ceiling on one held body (`HeldDiskBudget.body_max_bytes/0`) is refused
  413 whatever On error answers, and a request whose spool the disk budget
  cannot take (`HeldDiskBudget`) is answered 503 with a `Retry-After` under
  a refusing pipeline, or goes through untouched under a bypassing one.

  `async: false`: the ceiling, the disk budget and the body storage
  directory are global.
  """

  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.BodySpoolHelpers
  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.HeldDiskBudget

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%{request_path: "/download"} = conn, _opts) do
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(~w(a b c d e f g h), conn, fn c, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, :binary.copy(c, 400_000))
        conn
      end)
    end

    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      send(Keyword.fetch!(opts, :parent), {:upstream_hit, body})
      Plug.Conn.send_resp(conn, 200, "upstream")
    end
  end

  # A step that cannot stream (`Runner.plan_body/4`): the body is held.
  @holds %{
    "type" => "body",
    "action" => "regex_replace",
    "pattern" => "(?!)",
    "replacement" => ""
  }

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    port = start_bandit({EchoPlug, parent: self()})
    {:ok, Map.merge(%{tenant: tenant, authority: "127.0.0.1:#{port}"}, spool_storage())}
  end

  defp pipeline(tenant, extra, settings \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "limits #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      request_transformations: [@holds]
    }
    |> Map.merge(extra)
    |> insert_pipeline()

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        Map.merge(%{body_transformations_enabled: true, spool_threshold_bytes: 65_536}, settings),
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp post(tenant, authority, body, opts \\ []) do
    conn = connect(tenant.id)

    conn =
      send_request_streamed(conn, 1, post_headers(authority, "/orders"), body,
        content_length: Keyword.get(opts, :content_length, true),
        frame_size: 16_384
      )

    {_conn, status, resp_body, headers} = read_response(conn, 1)
    {status, resp_body, headers}
  end

  describe "the ceiling on a held body" do
    setup do
      before = Application.get_env(:alternera_proxy, :proxy, [])

      Application.put_env(
        :alternera_proxy,
        :proxy,
        Keyword.put(before, :held_body_max_bytes, 100_000)
      )

      on_exit(fn -> Application.put_env(:alternera_proxy, :proxy, before) end)
    end

    test "a body without a length past it is answered 413, even when On error answers 200",
         ctx do
      on_error = [%{"plugin" => "respond", "settings" => %{"status" => "200", "body" => "ok"}}]
      tenant = pipeline(ctx.tenant, %{body_max_bytes: 0, on_error: on_error})

      assert {"413", _body, _headers} =
               post(tenant, ctx.authority, :binary.copy("x", 150_000), content_length: false)

      refute_receive {:upstream_hit, _}, 100
      assert_no_held_files(ctx.scratch)
    end
  end

  # A body over a limit that lets it go on, held past the spool threshold
  # first: its held start goes on from the spool's file, paced, and the
  # rest follows it in order.
  describe "a body over a bypassing limit, spooled first" do
    test "a request body goes upstream whole and in order", ctx do
      tenant =
        pipeline(ctx.tenant, %{body_max_bytes: 100_000, over_limit: "bypass"}, %{
          body_inspect_max_bytes: 1024
        })

      body = Enum.map_join(~w(a b c d), &:binary.copy(&1, 50_000))

      assert {"200", "upstream", _headers} =
               post(tenant, ctx.authority, body, content_length: false)

      assert_receive {:upstream_hit, ^body}, 2_000
      assert_no_held_files(ctx.scratch)
    end

    # Over 1 MiB held: the held start is read from its file as the client's
    # window opens (`send_body_source/4`), the upstream's DATA queued behind.
    test "a response body reaches the client whole and in order", ctx do
      tenant =
        pipeline(
          ctx.tenant,
          %{
            body_max_bytes: 1_200_000,
            over_limit: "bypass",
            conditions: [%{"type" => "path", "pattern" => "/download", "operator" => "equals"}],
            request_transformations: [],
            response_transformations: [@holds]
          },
          %{body_inspect_max_bytes: 1024}
        )

      conn = connect(tenant.id)

      conn =
        conn
        |> send_request(1, get_headers(ctx.authority, "/download"))
        |> open_receive_windows(1, 4_000_000)

      {_conn, status, resp_body, _headers} = read_response(conn, 1)

      assert status == "200"
      assert resp_body == Enum.map_join(~w(a b c d e f g h), &:binary.copy(&1, 400_000))
      assert_no_held_files(ctx.scratch)
    end

    # The client's window stays at its 65,535-byte default while the
    # upstream sends the rest: the held start cannot be read out of its
    # file, so the live DATA queues behind it, in the source's tail. A
    # source with no tail yet once crashed the connection here.
    test "the upstream's DATA queues behind a held start the client's window holds back",
         ctx do
      tenant =
        pipeline(
          ctx.tenant,
          %{
            body_max_bytes: 1_200_000,
            over_limit: "bypass",
            conditions: [%{"type" => "path", "pattern" => "/download", "operator" => "equals"}],
            request_transformations: [],
            response_transformations: [@holds]
          },
          %{body_inspect_max_bytes: 1024}
        )

      conn = send_request(connect(tenant.id), 1, get_headers(ctx.authority, "/download"))
      Process.sleep(500)
      conn = open_receive_windows(conn, 1, 4_000_000)

      {_conn, status, resp_body, _headers} = read_response(conn, 1)

      assert status == "200"
      assert resp_body == Enum.map_join(~w(a b c d e f g h), &:binary.copy(&1, 400_000))
      assert_no_held_files(ctx.scratch)
    end
  end

  describe "the disk budget for held bodies" do
    setup do
      before = HeldDiskBudget.set_limit(1)
      on_exit(fn -> HeldDiskBudget.set_limit(before) end)
    end

    test "with Refuse, the request is answered 503 with Retry-After", ctx do
      tenant = pipeline(ctx.tenant, %{body_max_bytes: 1_048_576})

      assert {"503", _body, headers} = post(tenant, ctx.authority, :binary.copy("x", 200_000))
      assert {"retry-after", "2"} in headers
      refute_receive {:upstream_hit, _}, 100
      assert_no_held_files(ctx.scratch)
    end

    test "with Bypass, the body goes through untouched", ctx do
      tenant = pipeline(ctx.tenant, %{body_max_bytes: 1_048_576, over_limit: "bypass"})
      body = :binary.copy("x", 200_000)

      assert {"200", "upstream", _headers} = post(tenant, ctx.authority, body)
      assert_receive {:upstream_hit, ^body}, 2_000
      assert_no_held_files(ctx.scratch)
    end
  end
end
