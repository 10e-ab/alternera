defmodule ReactiveProxy.Proxy.Streaming.H1RequestBodyAssertionTest do
  # A mock's request-body assertion must see the body the client actually
  # sent, WITHOUT the tenant-wide body_inspection_required flag: the body is
  # taken off the socket only once a test that asserts on it has matched.
  #
  # The flag is forced off here (via the TenantFlags ETS cache) so the test
  # fails if the assertion is silently relying on tenant-wide inspection.
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.Testing.{Test, TestMatcher}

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

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)

    {client_sock, task}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, :closed} -> acc
      {:error, :timeout} -> acc
    end
  end

  defp create_mock_with_request_assertion(tenant, operator) do
    {:ok, mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "POST /assert-body #{operator}",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/assert-body",
            "operator" => "equals",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: ~s({"mock":true}),
        assertions: %{
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "assert-body",
                "type" => "request_body",
                "operator" => operator,
                "enabled" => true
              }
            ]
          }
        }
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)

    # Pretend the tenant has no body-inspection reason: this path must work
    # on its own.
    TenantFlags.put(tenant.id, %{body_inspection_required: false})

    mock
  end

  defp post_with_body(tenant, body) do
    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client_sock,
        "POST /assert-body HTTP/1.1\r\n" <>
          "Host: assert.test\r\n" <>
          "Content-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n" <>
          "Connection: close\r\n\r\n" <> body
      )

    response = recv_all(client_sock)

    # The forwarder's own result matters as much as the bytes: a crash AFTER
    # the response was written still reaches the client, so asserting only on
    # the response would hide it (it did — a bare keep-alive decision leaking
    # out of the serve path crashed the connection with the mock already sent).
    assert Task.await(task, 3_000) == :ok

    response
  end

  # Tiny upstream that reports the exact request bytes it received, so the
  # test can prove the captured body was replayed verbatim.
  defp start_echo_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      request = read_request(sock)
      send(parent, {:upstream_request, request})

      :gen_tcp.send(
        sock,
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
      )

      :gen_tcp.close(sock)
    end)

    port
  end

  defp read_request(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if request_complete?(acc), do: acc, else: read_request(sock, acc)

      _ ->
        acc
    end
  end

  defp request_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        case Regex.run(~r/content-length:\s*(\d+)/i, head) do
          [_, len] -> byte_size(body) >= String.to_integer(len)
          _ -> true
        end

      _ ->
        false
    end
  end

  describe "a request body that never fully arrives" do
    test "is answered 408 and recorded from the bytes that DID arrive" do
      # The failed prebuffer has already taken bytes off the socket and they
      # are gone from the connection. Re-draining the body for the recording
      # made the client wait out a second read budget for its refusal and
      # spliced the pre- and post-loss halves together as if contiguous; the
      # partial bytes now come back with the error instead.
      #
      # The status is the 408 every other door answers when a request body
      # never completes (`BodyRateFloor.refusal_status/0`): the client went
      # silent on THIS hop, which is neither a malformed request (400) nor an
      # upstream fault. The assertion prebuffer used to fold it into 400.
      tenant = create_tenant()

      # The client keeps the connection open, so the refusal is driven by the
      # inbound read timeout — keep it short.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{read_timeout_ms: 1000})
        |> Ash.update(authorize?: false)

      _mock = create_mock_with_request_assertion(tenant, "not_empty")

      {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
      partial = "partialXY"

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /assert-body HTTP/1.1\r\n" <>
            "Host: assert.test\r\n" <>
            "Content-Type: application/json\r\n" <>
            "Content-Length: 50\r\n" <>
            "Connection: close\r\n\r\n" <> partial
        )

      # The rest of the declared body never comes, and the client does NOT
      # close — the proxy must answer once its own read budget expires.
      started = System.monotonic_time(:millisecond)
      response = recv_all(client_sock)
      elapsed = System.monotonic_time(:millisecond) - started

      assert Task.await(task, 10_000) == :ok

      # Re-draining the body for the recording made the client wait out a
      # second budget (@drain_budget_ms, 1.5s) on top of the read timeout.
      assert elapsed < 2_000,
             "the 408 took #{elapsed}ms — the refusal is draining the body again"

      assert String.starts_with?(response, "HTTP/1.1 408"),
             "expected a 408 for the truncated body, got: #{inspect(response)}"

      assert response =~ "request body not received in time"

      assert wait_for_recorded_request_body(tenant.id, partial),
             "the recorded exchange lost the body bytes the client did send"
    end

    defp wait_for_recorded_request_body(tenant_id, expected, attempts \\ 100) do
      {:ok, %{rows: rows}} =
        ReactiveProxy.TrafficRepo.query(
          "SELECT request_text_body FROM http_exchanges WHERE tenant_id = $1",
          [Ecto.UUID.dump!(tenant_id)]
        )

      cond do
        Enum.any?(rows, fn [body] -> body == expected end) ->
          true

        attempts == 0 ->
          false

        true ->
          Process.sleep(20) && wait_for_recorded_request_body(tenant_id, expected, attempts - 1)
      end
    end
  end

  describe "a spy asserting on the request body" do
    test "sees the payload and still forwards it upstream verbatim" do
      tenant = create_tenant()
      port = start_echo_upstream()
      body = ~s({"spy":"payload"})

      {:ok, _spy} =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "POST /spy-body",
          type: :spy,
          enabled: true,
          priority: 100,
          status_code: 200,
          conditions: %{
            "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
            "2" => %{
              "type" => "path",
              "pattern" => "/spy-body",
              "operator" => "equals",
              "enabled" => true
            }
          },
          assertions: %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "assert-body",
                "type" => "request_body",
                "operator" => "not_empty",
                "enabled" => true
              }
            ]
          }
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      TenantFlags.put(tenant.id, %{body_inspection_required: false})

      {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /spy-body HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{port}\r\n" <>
            "Content-Type: application/json\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body
        )

      response = recv_all(client_sock)
      assert Task.await(task, 3_000) == :ok

      upstream_request =
        receive do
          {:upstream_request, request} -> request
        after
          2_000 -> flunk("upstream never received the request")
        end

      # The body the spy asserted on is the same one upstream got.
      assert String.contains?(upstream_request, body)

      assert String.contains?(String.downcase(response), "reactive-proxy-test-result: success"),
             "expected the spy's request-body assertion to pass, got: #{inspect(response)}"
    end
  end

  describe "a mock asserting on the request body" do
    test "sees the payload the client sent" do
      tenant = create_tenant()
      create_mock_with_request_assertion(tenant, "not_empty")

      response = post_with_body(tenant, ~s({"hello":"world"}))

      assert String.starts_with?(response, "HTTP/1.1 200")

      # Without the per-match capture the assertion reads the empty default
      # and reports a failure here.
      assert String.contains?(String.downcase(response), "reactive-proxy-test-result: success"),
             "expected the request-body assertion to pass, got: #{inspect(response)}"
    end

    test "still fails when the payload contradicts the assertion" do
      tenant = create_tenant()
      create_mock_with_request_assertion(tenant, "is_empty")

      response = post_with_body(tenant, ~s({"hello":"world"}))

      assert String.starts_with?(response, "HTTP/1.1 200")

      assert String.contains?(String.downcase(response), "reactive-proxy-test-result: failure"),
             "expected is_empty to fail against a real payload, got: #{inspect(response)}"
    end

    test "passes for is_empty when the request really has no body" do
      tenant = create_tenant()
      create_mock_with_request_assertion(tenant, "is_empty")

      response = post_with_body(tenant, "")

      assert String.contains?(String.downcase(response), "reactive-proxy-test-result: success"),
             "expected is_empty to pass on a bodyless request, got: #{inspect(response)}"
    end
  end
end
