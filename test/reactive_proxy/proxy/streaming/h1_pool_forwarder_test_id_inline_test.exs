defmodule ReactiveProxy.Proxy.Streaming.H1PoolForwarderTestIdInlineTest do
  # Regression lock: a request carrying a bare `REACTIVE-PROXY-TEST-ID` header
  # (for a tenant that has tests) that matches a mock Test must be served the
  # mock response INLINE by `H1PoolForwarder` — it must NOT be deferred to the
  # legacy parse-reserialize handler via `{:fallback, _}`, and it must reach no
  # upstream.
  #
  # The fix being guarded removed a `loop/1` short-circuit that returned
  # `{:fallback, raw_bytes}` for such requests. With the short-circuit gone the
  # request flows through the normal inline dispatch
  # (`dispatch_after_rules` → `maybe_serve_url_header_mock` →
  # `ReactiveProxy.Testing.TestExecutor.execute/2`) and is answered on the
  # inbound socket directly.
  #
  # `async: false` so the DataCase sandbox runs in SHARED mode (see
  # test/support/data_case.ex) — the forwarder Task spawned below runs in a
  # different process and must reach Repo + TrafficRepo. `:use_traffic_repo`
  # checks out the TrafficRepo sandbox so the `:mock`-tagged recording write
  # has an owner.
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.Testing.{Test, TestMatcher}

  # ── helpers (copied verbatim from h1_pool_forwarder_test.exs) ────────────

  # Spawn the forwarder around a connected inbound pair. Returns the
  # client-side socket the test can drive, plus the forwarder task.
  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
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

  defp recv_response(sock, timeout \\ 2_000) do
    do_recv_response(sock, <<>>, timeout)
  end

  defp do_recv_response(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, bytes} ->
        new_acc = acc <> bytes

        if response_complete?(new_acc) do
          {:ok, new_acc}
        else
          do_recv_response(sock, new_acc, timeout)
        end

      {:error, :closed} ->
        {:ok, acc}

      err ->
        err
    end
  end

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [_head, body] ->
        cond do
          String.contains?(bytes, "Transfer-Encoding: chunked") ->
            String.contains?(body, "0\r\n\r\n")

          true ->
            cl = content_length(bytes)
            byte_size(body) >= cl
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

  # ── test ─────────────────────────────────────────────────────────────────

  describe "bare REACTIVE-PROXY-TEST-ID request that matches a mock" do
    test "is served the mock response inline (no upstream, no fallback)" do
      tenant = create_tenant()

      body = ~s({"served":"inline","by":"h1_pool_forwarder"})

      # A :mock Test matched by method + path conditions. No host/url
      # condition, so `has_tests_for_host?/2` admits any host — the matcher
      # then narrows by method (GET) + path (/mockme).
      {:ok, mock} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET /mockme inline mock",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
            "2" => %{
              "type" => "path",
              "pattern" => "/mockme",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      # The :create action invalidates the test-list cache in an
      # after_transaction hook; invalidate again defensively so the
      # interpreted matcher reloads the fresh list from the DB.
      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)

      {client_sock, task} =
        start_forwarder(
          tenant_id: tenant.id,
          upstream_scheme: :http
        )

      # Bare TEST-ID header (no CREATE/UPDATE/DELETE) → `check_test_header/1`
      # yields `{:test_id, _}`. `Connection: close` so the forwarder returns
      # after one inline response (decision == :close → loop ends, task :ok).
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /mockme HTTP/1.1\r\n" <>
            "Host: mock.test\r\n" <>
            "reactive-proxy-test-id: #{mock.id}\r\n" <>
            "Connection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      # The client received the MOCK response, served inline.
      assert String.starts_with?(response, "HTTP/1.1 200"),
             "expected inline 200 mock, got: #{inspect(response)}"

      assert String.contains?(response, body),
             "expected mock body in response, got: #{inspect(response)}"

      # Inline serve completes the forwarder with `:ok` — NOT `{:fallback, _}`
      # (the removed short-circuit) and not a WS/ws-fallback handoff.
      result = Task.await(task, 3_000)

      refute match?({:fallback, _}, result),
             "request was deferred to the legacy fallback handler: #{inspect(result)}"

      assert result == :ok, "expected inline serve to return :ok, got: #{inspect(result)}"

      _ = :gen_tcp.close(client_sock)
    end
  end
end
