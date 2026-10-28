defmodule AlterneraProxy.Proxy.Streaming.H1PoolForwarderPipelineRewriteMockTest do
  # Regression lock: mock/spy matching must run against the ORIGINAL
  # client-facing request, not the target a `rewrite_host` pipeline redirected to.
  #
  # The customer setup is `erp.local:443 -> localhost:81xx` rewrite pipelines. Tests
  # are authored (and auto-created) from the recorded exchange, which records
  # the original client URL — commit 9a8baf10 made recording + auto-mock use
  # that identity. Matching was left on the rewritten target, so a mock/spy
  # keyed to `https://erp.local/...` could never fire behind such a pipeline: the
  # matcher was comparing it against `http://localhost:81xx/...`.
  #
  # Async: the forwarder runs in a `Task`, which carries the test's
  # `$callers` to the private sandbox (Repo + TrafficRepo).
  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Testing.{Test, TestMatcher}
  alias AlterneraProxy.TrafficRepo

  # ── helpers ─────────────────────────────────────────────────────────────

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

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound_sock, opts)
      end)

    {client_sock, task}
  end

  defp recv_response(sock, timeout \\ 3_000) do
    do_recv_response(sock, <<>>, timeout)
  end

  defp do_recv_response(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, bytes} ->
        new_acc = acc <> bytes

        if response_complete?(new_acc),
          do: {:ok, new_acc},
          else: do_recv_response(sock, new_acc, timeout)

      {:error, :closed} ->
        {:ok, acc}

      err ->
        err
    end
  end

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [_head, body] ->
        if String.contains?(bytes, "Transfer-Encoding: chunked") do
          String.contains?(body, "0\r\n\r\n")
        else
          byte_size(body) >= content_length(bytes)
        end

      _ ->
        false
    end
  end

  defp content_length(headers_bytes) do
    headers_bytes
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  # A port with nothing listening: if the mock does NOT fire, the forwarder
  # dials the rewritten target and fails, which is exactly the pre-fix symptom.
  defp dead_port do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, p} = :inet.port(l)
    :ok = :gen_tcp.close(l)
    p
  end

  # Poll the persisted http_exchanges for this tenant (recording is async).
  defp await_recorded_url(tenant_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT url FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[url]]}} ->
        {:ok, url}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_url(tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  defp await_recorded_response_headers(tenant_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT response_headers FROM http_exchanges WHERE tenant_id = $1 " <>
             "ORDER BY requested_at DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[headers]]}} when is_map(headers) ->
        {:ok, headers}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_response_headers(tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # ── test ────────────────────────────────────────────────────────────────

  describe "mock behind a rewrite_host pipeline" do
    test "matches the original client URL, not the rewritten upstream target" do
      tenant = create_tenant()
      target_port = dead_port()
      body = ~s({"served":"mock","matched_on":"original_url"})

      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "app.test -> dead local port",
        host_pattern: "app.test",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8443}],
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{target_port}"}
        ]
      })

      Pipelines.Engine.clear_cache(tenant.id)

      # URL condition on the ORIGINAL client-facing target. Post-rewrite the
      # request is `http://127.0.0.1:<dead>/mockme`, which this cannot match.
      {:ok, _mock} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET app.test /mockme",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
            "2" => %{
              "type" => "url",
              "pattern" => "http://app.test:8443/mockme",
              "operator" => "equals_without_query",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

      {client_sock, task} =
        start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /mockme HTTP/1.1\r\n" <>
            "Host: app.test:8443\r\n" <>
            "Connection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 200"),
             "mock did not fire behind the rewrite_host pipeline — the matcher saw " <>
               "the rewritten target. Got: #{inspect(response)}"

      assert String.contains?(response, body)

      assert Task.await(task, 3_000) == :ok

      _ = :gen_tcp.close(client_sock)
    end
  end

  describe "mock + recording behind a path-rewriting pipeline" do
    test "match and recording both use the ORIGINAL path, not the rewritten one" do
      tenant = create_tenant()
      target_port = dead_port()
      body = ~s({"served":"mock","matched_on":"original_path"})

      # Rewrite BOTH the host (to a dead port) and the path (prepend an
      # upstream-routing prefix). Post-pipeline the request is
      # `http://127.0.0.1:<dead>/upstream/mockme`.
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "app.test -> dead port + /upstream prefix",
        host_pattern: "app.test",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8443}],
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{target_port}"},
          %{"type" => "path", "action" => "prefix", "value" => "/upstream"}
        ]
      })

      Pipelines.Engine.clear_cache(tenant.id)

      # URL condition on the ORIGINAL path `/mockme`. If matching saw the
      # rewritten `/upstream/mockme`, this could never fire.
      {:ok, _mock} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET app.test /mockme (original path)",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
            "2" => %{
              "type" => "url",
              "pattern" => "http://app.test:8443/mockme",
              "operator" => "equals_without_query",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

      {client_sock, task} =
        start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /mockme HTTP/1.1\r\n" <>
            "Host: app.test:8443\r\n" <>
            "Connection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      # (1) Matching reverted the path: the original-path mock fired.
      assert String.starts_with?(response, "HTTP/1.1 200"),
             "mock did not fire behind the path-rewrite pipeline — the matcher saw " <>
               "the rewritten path. Got: #{inspect(response)}"

      assert String.contains?(response, body)
      assert Task.await(task, 3_000) == :ok

      # (2) Recording reverted the path too: the exchange shows `/mockme`,
      # the client-facing path — not the rewritten `/upstream/mockme`.
      assert {:ok, recorded_url} = await_recorded_url(tenant.id)

      assert recorded_url =~ "/mockme",
             "recorded URL lost the original path: #{inspect(recorded_url)}"

      # (3) The head is recorded as sent: the mock's own header and the
      # Content-Length the proxy framed the body with, not the mock's list.
      assert {:ok, headers} = await_recorded_response_headers(tenant.id)
      assert headers["content-type"] == "application/json"
      assert headers["Content-Length"] == Integer.to_string(byte_size(body))
      refute Map.has_key?(headers, "content-length")
      # The request said `Connection: close`; so did the answer.
      assert headers["Connection"] == "close"

      refute recorded_url =~ "/upstream/mockme",
             "recorded URL leaked the rewritten upstream path: #{inspect(recorded_url)}"

      _ = :gen_tcp.close(client_sock)
    end
  end
end
