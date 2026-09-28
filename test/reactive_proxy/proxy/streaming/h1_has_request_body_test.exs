defmodule ReactiveProxy.Proxy.Streaming.H1HasRequestBodyTest do
  # The `has_request_body` condition on the H1 codec, for routing rules and
  # for mocks. Both are evaluated before the request body has arrived, so the
  # answer comes from what the request head declares: a Content-Length above
  # zero or a chunked transfer coding.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.RoutingRuleFactory, only: [insert_routing_rule: 1]
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.RoutingRules.RuleEvaluator
  alias ReactiveProxy.Testing.{Test, TestMatcher}

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp has_request_body(value),
    do: %{"type" => "boolean", "field" => "has_request_body", "value" => value}

  defp create_mock(tenant, name, conditions, response) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: conditions,
      status_code: 200,
      response_text_body: response
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  defp create_rule(tenant, conditions, header) do
    insert_routing_rule(%{
      tenant_id: tenant.id,
      name: "mark #{header}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      request_transformations: [%{"type" => "headers", "add" => %{header => "yes"}}]
    })

    RoutingRuleEngine.clear_cache(tenant.id)
    RuleEvaluator.invalidate_host_rules_cache(tenant.id)
    RuleEvaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(parent, {:upstream_request, read_request(sock)})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nupstream"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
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
        cond do
          head =~ ~r/transfer-encoding:\s*chunked/i ->
            String.ends_with?(body, "0\r\n\r\n")

          match = Regex.run(~r/content-length:\s*(\d+)/i, head) ->
            byte_size(body) >= String.to_integer(Enum.at(match, 1))

          true ->
            true
        end

      _ ->
        false
    end
  end

  defp request(tenant, raw) do
    upstream_port = start_upstream()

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

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.send(client, String.replace(raw, "{upstream}", "127.0.0.1:#{upstream_port}"))
    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok

    [_head, body] = :binary.split(response, "\r\n\r\n")
    body
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp upstream_request do
    assert_receive {:upstream_request, request}, 2_000
    request
  end

  @post_with_body "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 4\r\n" <>
                    "Connection: close\r\n\r\ndata"
  @post_chunked "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                  "Connection: close\r\n\r\n4\r\ndata\r\n0\r\n\r\n"
  @post_empty "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 0\r\n" <>
                "Connection: close\r\n\r\n"
  @get "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"

  describe "a routing rule" do
    setup %{tenant: tenant} do
      # A rule's condition value is stored as a string.
      create_rule(tenant, [has_request_body("true")], "x-with-body")
      create_rule(tenant, [has_request_body("false")], "x-without-body")
      :ok
    end

    for {name, raw} <- [{"a Content-Length", @post_with_body}, {"a chunked body", @post_chunked}] do
      test "sees a request with #{name} as having a body", %{tenant: tenant} do
        assert request(tenant, unquote(raw)) == "upstream"

        upstream = upstream_request()
        assert upstream =~ "x-with-body: yes"
        refute upstream =~ "x-without-body"
        # The body still reaches the upstream untouched.
        assert upstream =~ "data"
      end
    end

    for {name, raw} <- [{"no body", @get}, {"Content-Length: 0", @post_empty}] do
      test "sees a request with #{name} as having none", %{tenant: tenant} do
        assert request(tenant, unquote(raw)) == "upstream"

        upstream = upstream_request()
        assert upstream =~ "x-without-body: yes"
        refute upstream =~ "x-with-body"
      end
    end
  end

  describe "a mock, with body matching off" do
    setup %{tenant: tenant} do
      create_mock(tenant, "with a body", %{"1" => has_request_body(true)}, "has-body")
      :ok
    end

    test "matches a request with a Content-Length", %{tenant: tenant} do
      assert request(tenant, @post_with_body) == "has-body"
    end

    test "matches a request with a chunked body", %{tenant: tenant} do
      assert request(tenant, @post_chunked) == "has-body"
    end

    test "does not match a request without a body", %{tenant: tenant} do
      assert request(tenant, @get) == "upstream"
    end

    test "does not match a request with Content-Length: 0", %{tenant: tenant} do
      assert request(tenant, @post_empty) == "upstream"
    end
  end

  test "a mock for requests without a body matches only those", %{tenant: tenant} do
    create_mock(tenant, "without a body", %{"1" => has_request_body(false)}, "no-body")

    assert request(tenant, @get) == "no-body"
    assert request(tenant, @post_empty) == "no-body"
    assert request(tenant, @post_with_body) == "upstream"
  end
end
