defmodule AlterneraProxy.Proxy.Streaming.H1PoolForwarderOverridesTest do
  @moduledoc """
  Pipeline configuration overrides on the HTTP/1.1 forwarder, end to
  end: a pipeline's `timeout_ms`, `protocol_preference` and `retry_policy`
  change what the forwarder does with the request it matched, and none of
  them does anything when the `configuration_plugin` feature is not licensed.

  Async: the forwarder runs in a `Task`, which carries the test's `$callers`
  to the private sandbox, and the H1 pool and H2 holder it reaches take on
  that chain (`AlterneraProxy.ScopedEnv.adopt_callers/1`). The feature flag is
  a process-scoped `Licensing` override, and the telemetry assertions only
  count this test's tenant.
  """
  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.H2TestClient
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.BridgePolicy
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.TelemetryHelpers

  @bridge_decided [:alternera_proxy, :streaming, :bridge, :decided]

  # ── harness ─────────────────────────────────────────────────────────────

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    AlterneraProxy.TestHelpers.spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    # The test's settings-cache instance goes with the forwarder, so a
    # tenant setting the test changed is the one it reads.
    pdict = AlterneraProxy.SettingsCache.instance_pdict_entries()

    task =
      Task.async(fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        H1PoolForwarder.handle_connection(inbound_sock, opts)
      end)

    {client_sock, task}
  end

  # An HTTP/1.1 upstream whose behaviour per accepted connection is given by
  # `handler.(sock, connection_index)`; the listener runs until the test ends.
  defp start_upstream(handler) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    pid =
      AlterneraProxy.TestHelpers.spawn_link_in_tree(fn -> accept_loop(listener, handler, 1) end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    port
  end

  defp accept_loop(listener, handler, index) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        AlterneraProxy.TestHelpers.spawn_link_in_tree(fn -> handler.(sock, index) end)
        accept_loop(listener, handler, index + 1)

      _ ->
        :ok
    end
  end

  defp read_head(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if String.contains?(acc, "\r\n\r\n"), do: {:ok, acc}, else: read_head(sock, acc)

      err ->
        err
    end
  end

  @ok_response "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

  defp recv_status(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, <<"HTTP/1.1 ", status::binary-size(3), _::binary>>} -> {:ok, status}
      other -> other
    end
  end

  defp catch_all_pipeline(tenant_id, metadata) do
    insert_pipeline(%{
      tenant_id: tenant_id,
      name: "overrides",
      host_pattern: "*",
      enabled: true,
      priority: 10,
      metadata: metadata
    })

    Pipelines.Engine.clear_cache(tenant_id)
  end

  defp with_feature(enabled?, fun) do
    Licensing.put_test_override(:features, %{configuration_plugin: enabled?})

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  defp get_request(port, path \\ "/") do
    "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
  end

  # ── spool_threshold_bytes ───────────────────────────────────────────────

  describe "spool_threshold_bytes" do
    # A response body the pipeline holds spools past the Configuration
    # step's threshold, not the tenant's (1 MiB): the spill event carries the
    # threshold in force. The event is global; only this tenant's count.
    test "a matched pipeline's threshold spools a body under the tenant's" do
      tenant = create_tenant()

      tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)
      |> then(&AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, &1))

      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "spool override",
        host_pattern: "*",
        enabled: true,
        priority: 10,
        body_max_bytes: 1_048_576,
        steps: [
          %{
            "plugin" => "transform",
            "settings" => %{
              "direction" => "response",
              # The no-op regex keeps the body held: an append alone would
              # stream (`Runner.plan_body/4`) and never spool.
              "actions" => [
                %{"action" => "append", "value" => "!"},
                %{"action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
              ]
            }
          },
          %{"plugin" => "configuration", "settings" => %{"spool_threshold_bytes" => 65_536}}
        ]
      })

      Pipelines.Engine.clear_cache(tenant.id)

      tenant_id = tenant.id
      test_pid = self()
      handler = {:spool_override, System.unique_integer()}

      :telemetry.attach(
        handler,
        [:alternera_proxy, :body_spool, :spilled],
        fn _event, measurements, %{tenant_id: ^tenant_id}, _ ->
          send(test_pid, {:spilled, measurements.threshold})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      big = String.duplicate("x", 200_000)

      port =
        start_upstream(fn sock, _i ->
          {:ok, _} = read_head(sock)

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 200000\r\nConnection: close\r\n\r\n" <> big
          )

          :gen_tcp.close(sock)
        end)

      # The Configuration feature on top of the installation's, so the
      # Transform step's own gate stays as configured.
      base =
        case Application.get_env(:alternera_proxy, :features) do
          map when is_map(map) -> map
          list when is_list(list) -> Map.new(list)
          _ -> %{}
        end

      Licensing.put_test_override(:features, Map.put(base, :configuration_plugin, true))
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
      :ok = :gen_tcp.send(client, get_request(port))
      response = recv_all(client)
      assert String.ends_with?(response, big <> "!")
      assert Task.await(task, 3_000) == :ok

      assert_received {:spilled, 65_536}
    end
  end

  # ── large_body_recording ─────────────────────────────────────────────────

  describe "large_body_recording" do
    # A response over the inline threshold from a host the tenant does not
    # list is recorded cut; a Configuration step's `file` records it whole,
    # and only where the feature is licensed.
    defp record_large_response(tenant, licensed?) do
      big = String.duplicate("y", 200_000)

      port =
        start_upstream(fn sock, _i ->
          {:ok, _} = read_head(sock)

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 200000\r\nConnection: close\r\n\r\n" <> big
          )

          :gen_tcp.close(sock)
        end)

      with_feature(licensed?, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port))
        assert String.ends_with?(recv_all(client), big)
        assert Task.await(task, 3_000) == :ok
      end)

      wait_for_recorded(tenant.id)
    end

    defp wait_for_recorded(tenant_id, attempts \\ 100) do
      case AlterneraProxy.TrafficRepo.query(
             """
             SELECT response_body_size, response_is_truncated, response_storage_type
             FROM http_exchanges WHERE tenant_id = $1
             """,
             [Ecto.UUID.dump!(tenant_id)]
           ) do
        {:ok, %{rows: [row]}} ->
          row

        _ when attempts > 0 ->
          Process.sleep(20)
          wait_for_recorded(tenant_id, attempts - 1)

        other ->
          flunk("no recorded exchange: #{inspect(other)}")
      end
    end

    test "file records a large body whole for a host the tenant does not list" do
      tenant = create_tenant()

      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "large bodies",
        host_pattern: "*",
        enabled: true,
        priority: 10,
        steps: [%{"plugin" => "configuration", "settings" => %{"large_body_recording" => "file"}}]
      })

      Pipelines.Engine.clear_cache(tenant.id)

      assert [200_000, false, "file"] = record_large_response(tenant, true)
    end

    test "without the step the tenant's list cuts it" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"timeout_ms" => 30_000})

      assert [200_000, true, _inline] = record_large_response(tenant, true)
    end

    test "unlicensed, the step does nothing" do
      tenant = create_tenant()

      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "large bodies",
        host_pattern: "*",
        enabled: true,
        priority: 10,
        steps: [%{"plugin" => "configuration", "settings" => %{"large_body_recording" => "file"}}]
      })

      Pipelines.Engine.clear_cache(tenant.id)

      assert [200_000, true, _inline] = record_large_response(tenant, false)
    end
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  # ── timeout_ms ──────────────────────────────────────────────────────────

  describe "timeout_ms" do
    test "a matched pipeline's timeout bounds the upstream response head instead of the tenant's" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"timeout_ms" => 1_000})

      # Never answers; the tenant's read timeout (tens of seconds) would keep
      # the client waiting far past this test.
      port =
        start_upstream(fn sock, _i ->
          {:ok, _} = read_head(sock)
          Process.sleep(20_000)
        end)

      with_feature(true, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port))

        started = System.monotonic_time(:millisecond)
        assert {:ok, "504"} = recv_status(client, 4_000)
        assert System.monotonic_time(:millisecond) - started < 3_000

        assert Task.await(task, 3_000) == :ok
        :gen_tcp.close(client)
      end)
    end

    test "is not applied when the feature is not licensed" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"timeout_ms" => 1_000})

      # Answers after the override would have fired: with the override inert
      # the tenant's timeout still applies and the client gets the 200.
      port =
        start_upstream(fn sock, _i ->
          {:ok, _} = read_head(sock)
          Process.sleep(1_600)
          :gen_tcp.send(sock, @ok_response)
        end)

      with_feature(false, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port))

        assert {:ok, "200"} = recv_status(client, 4_000)

        assert Task.await(task, 3_000) == :ok
        :gen_tcp.close(client)
      end)
    end
  end

  # ── retry_policy ────────────────────────────────────────────────────────

  describe "retry_policy" do
    # An upstream that closes the first connection after reading the request
    # and answers on the next one: under the tenant default (`:safe`, and GET
    # is safe) the forwarder re-sends once on a fresh connection and the
    # client sees the 200; under a pipeline's `disabled` it does not and the
    # client sees the 502.
    defp flaky_upstream do
      start_upstream(fn sock, index ->
        {:ok, _} = read_head(sock)

        if index == 1 do
          :gen_tcp.close(sock)
        else
          :gen_tcp.send(sock, @ok_response)
        end
      end)
    end

    test "the tenant policy lets a safe request be re-sent after the upstream closed on it" do
      tenant = create_tenant()
      port = flaky_upstream()

      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
      :ok = :gen_tcp.send(client, get_request(port))

      assert {:ok, "200"} = recv_status(client, 4_000)
      assert Task.await(task, 3_000) == :ok
      :gen_tcp.close(client)
    end

    test "a matched pipeline's `disabled` policy stops the re-send" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"retry_policy" => "disabled"})
      port = flaky_upstream()

      with_feature(true, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port))

        assert {:ok, "502"} = recv_status(client, 4_000)
        # The 502 leg closes the inbound socket and reports the upstream error.
        assert Task.await(task, 3_000) == {:error, :closed}
        :gen_tcp.close(client)
      end)
    end

    test "the pipeline's policy is inert without the feature" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"retry_policy" => "disabled"})
      port = flaky_upstream()

      with_feature(false, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port))

        assert {:ok, "200"} = recv_status(client, 4_000)
        assert Task.await(task, 3_000) == :ok
        :gen_tcp.close(client)
      end)
    end
  end

  # ── protocol_preference ─────────────────────────────────────────────────

  describe "protocol_preference" do
    defmodule EchoPlug do
      @behaviour Plug

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, _opts) do
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.send_resp(200, "echoed")
      end
    end

    # The response is the first through a fresh Bandit upstream, a cold
    # pipeline load and, with `http2`, a new H2 holder and its h2c
    # handshake. 5 s ran out once in a full local suite (36 cases on 4
    # cores); these tests are about which leg is used, not how fast, and a
    # hung bridge still fails at 10 s.
    @first_response_wait 10_000

    # A Bandit upstream speaks both HTTP/1.1 and h2c, so the response alone
    # does not say which leg was used; the bridge-decision telemetry does.
    defp start_h2_capable_upstream do
      H2TestClient.start_bandit(EchoPlug)
    end

    test "a matched pipeline's `http2` engages the H1-to-H2 bridge for a tenant that prefers HTTP/1.1" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"protocol_preference" => "http2"})
      port = start_h2_capable_upstream()
      ref = TelemetryHelpers.attach(@bridge_decided)

      with_feature(true, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port, "/h2"))

        assert {:ok, "200"} = recv_status(client, @first_response_wait)

        {_measurements, meta} =
          TelemetryHelpers.assert_event(ref, @bridge_decided,
            timeout: 2_000,
            only: %{tenant_id: tenant.id}
          )

        assert meta.outcome == :allowed
        assert meta.setting_source == :auto_engage
        assert meta.bridge_key == BridgePolicy.bridge_key("HTTP/1.1", :h2c)

        assert Task.await(task, 3_000) == :ok
        :gen_tcp.close(client)
      end)
    end

    test "without the feature the tenant's HTTP/1.1 preference stands" do
      tenant = create_tenant()
      catch_all_pipeline(tenant.id, %{"protocol_preference" => "http2"})
      port = start_h2_capable_upstream()
      ref = TelemetryHelpers.attach(@bridge_decided)

      with_feature(false, fn ->
        {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
        :ok = :gen_tcp.send(client, get_request(port, "/h1"))

        assert {:ok, "200"} = recv_status(client, @first_response_wait)

        TelemetryHelpers.refute_event(ref, @bridge_decided,
          timeout: 300,
          only: %{tenant_id: tenant.id}
        )

        assert Task.await(task, 3_000) == :ok
        :gen_tcp.close(client)
      end)
    end
  end
end
