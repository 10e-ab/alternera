defmodule Alternera.Proxy.Streaming.H1PoolForwarderWsDressedRequestTest do
  @moduledoc """
  A request that carries the four WebSocket handshake headers used to leave
  the forwarder before the pipeline engine and the mock matcher ran. Any client
  can add those headers to a plain `GET`, and an upstream that does not
  speak WebSocket answers it as the plain request it also is: the tenant's
  pipelines were not applied to it, its mocks did not answer it, and the body of
  the answer was not recorded.

  The upstreams here decline the upgrade (they answer `200`), which is that
  case. A real upgrade takes the same path up to the handoff.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Testing.{Test, TestMatcher}
  alias Alternera.TrafficRepo

  @upstream_body ~s({"from":"upstream"})

  @plain_answer "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
                  "Content-Length: #{byte_size(@upstream_body)}\r\nConnection: close\r\n\r\n" <>
                  @upstream_body

  # An upstream that hands the request head it received to the test and
  # answers a plain 200, or `answer`.
  defp start_capturing_upstream(answer \\ @plain_answer) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    # The accept waits longer than any test waits for the head: on a busy
    # machine the dial can take seconds, and a timeout here fails the test.
    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 30_000)
      :gen_tcp.close(listener)
      send(parent, {:upstream_head, read_head(sock, <<>>)})

      :gen_tcp.send(sock, answer)
      :gen_tcp.close(sock)
    end)

    port
  end

  defp read_head(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, _rest] ->
        head

      [_] ->
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, bytes} -> read_head(sock, acc <> bytes)
          {:error, _reason} -> acc
        end
    end
  end

  defp dead_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 30_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)

    {client_sock, task}
  end

  # A plain GET with the WebSocket handshake headers added.
  defp ws_dressed_get(host) do
    "GET /data HTTP/1.1\r\nHost: #{host}\r\n" <>
      "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
  end

  defp exchange(tenant, host) do
    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client_sock, ws_dressed_get(host))
    response = recv_response(client_sock, <<>>)
    # A served mock leaves the connection open for the next request.
    _ = :gen_tcp.close(client_sock)
    Task.await(task, 5_000)
    response
  end

  # Until the declared body has arrived, or the connection closes.
  defp recv_response(sock, acc) do
    if complete?(acc) do
      acc
    else
      case :gen_tcp.recv(sock, 0, 3_000) do
        {:ok, bytes} -> recv_response(sock, acc <> bytes)
        {:error, _reason} -> acc
      end
    end
  end

  defp complete?(bytes) do
    with [head, body] <- :binary.split(bytes, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head) do
      byte_size(body) >= String.to_integer(length)
    else
      _ -> false
    end
  end

  # The port is matched by a Port condition; the Host field names the host alone.
  defp rule!(tenant, host, port, transformations) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "ws dressed",
      host_pattern: host,
      conditions: [%{"type" => "port", "operator" => "equals", "value" => port}],
      enabled: true,
      priority: 10,
      request_transformations: transformations
    })

    Pipelines.Engine.clear_cache(tenant.id)
  end

  @tag :capture_log
  test "a pipeline's header transformation is applied" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    rule!(tenant, "127.0.0.1", upstream_port, [
      %{"type" => "headers", "add" => %{"X-Rule" => "applied"}}
    ])

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")

    assert_receive {:upstream_head, head}, 5_000
    assert "X-Rule: applied" in String.split(head, "\r\n")
    assert response =~ "HTTP/1.1 502"
  end

  # The response steps do not run on a handshake. Relayed as received, the
  # answer to any GET reached a client that added four headers around the
  # steps that remove a header or rewrite a body on the way out.
  @tag :capture_log
  test "with a pipeline on the request, a plain answer is not relayed" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    rule!(tenant, "127.0.0.1", upstream_port, [
      %{"type" => "headers", "add" => %{"X-Rule" => "applied"}}
    ])

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")

    assert response =~ "HTTP/1.1 502"
    assert response =~ "the upstream answered 200, not as a WebSocket server"
    refute response =~ @upstream_body

    assert {:ok, [502, body]} = await_recorded(tenant.id)
    assert body =~ "the upstream answered 200"
  end

  @tag :capture_log
  test "with a pipeline on the request, a refusal goes out as its status and what a client acts on" do
    tenant = create_tenant()
    refusal = ~s({"error":"internal detail"})

    upstream_port =
      start_capturing_upstream(
        "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer realm=\"api\"\r\n" <>
          "X-Internal-Node: node-7\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(refusal)}\r\nConnection: close\r\n\r\n" <> refusal
      )

    rule!(tenant, "127.0.0.1", upstream_port, [
      %{"type" => "headers", "add" => %{"X-Rule" => "applied"}}
    ])

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")
    lines = String.split(response, "\r\n")

    assert hd(lines) == "HTTP/1.1 401 Unauthorized"
    assert ~s(WWW-Authenticate: Bearer realm="api") in lines
    assert "Content-Length: 0" in lines
    refute response =~ "X-Internal-Node"
    refute response =~ "internal detail"

    assert {:ok, [401, nil]} = await_recorded(tenant.id)
  end

  @tag :capture_log
  test "with no pipeline on the request, a refusal goes out as the upstream wrote it" do
    tenant = create_tenant()
    refusal = ~s({"error":"detail"})

    upstream_port =
      start_capturing_upstream(
        "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer realm=\"api\"\r\n" <>
          "X-Node: node-7\r\nContent-Length: #{byte_size(refusal)}\r\n" <>
          "Connection: close\r\n\r\n" <> refusal
      )

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")

    assert response =~ "HTTP/1.1 401 Unauthorized"
    assert response =~ "X-Node: node-7"
    assert response =~ refusal
  end

  @tag :capture_log
  test "a pipeline that rewrites the host moves the dial" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    rule!(tenant, "app.test", 8443, [
      %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{upstream_port}"}
    ])

    response = exchange(tenant, "app.test:8443")

    assert_receive {:upstream_head, head}, 15_000
    assert head =~ "GET /data HTTP/1.1"
    # The upstream served it as a plain request: not relayed past the
    # pipeline's response steps.
    assert response =~ "HTTP/1.1 502"
  end

  @tag :capture_log
  test "a mock answers it, and the upstream is not contacted" do
    tenant = create_tenant()
    port = dead_port()
    mock_body = ~s({"from":"mock"})

    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET /data",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "url",
            "pattern" => "http://127.0.0.1:#{port}/data",
            "operator" => "equals_without_query",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: mock_body,
        response_headers: %{"content-type" => "application/json"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    response = exchange(tenant, "127.0.0.1:#{port}")

    assert response =~ "HTTP/1.1 200"
    assert response =~ mock_body
  end

  @tag :capture_log
  test "the body of a declined upgrade is recorded" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")
    assert response =~ @upstream_body

    assert {:ok, [200, @upstream_body]} = await_recorded(tenant.id)
  end

  # H1-4 of docs/PROXY_SECURITY_REVIEW.md, the audit half: a pipeline could act
  # on a handshake and leave no trace of having done so.
  @tag :capture_log
  test "the exchange row says a pipeline was applied" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    rule!(tenant, "127.0.0.1", upstream_port, [
      %{"type" => "headers", "add" => %{"X-Rule" => "applied"}}
    ])

    exchange(tenant, "127.0.0.1:#{upstream_port}")
    assert_receive {:upstream_head, _head}, 5_000

    assert {:ok, [true]} =
             await_row(
               TrafficRepo,
               "SELECT cardinality(applied_pipeline_ids) > 0 FROM http_exchanges",
               tenant.id
             )
  end

  @tag :capture_log
  test "a spy that matches it is evaluated and leaves a test execution" do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    {:ok, _spy} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET /data",
        type: :spy,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/data",
            "operator" => "equals",
            "enabled" => true
          }
        },
        assertions: %{
          "combinator" => "and",
          "groups" => [],
          "assertions" => [
            %{"id" => "s1", "type" => "status_code", "operator" => "equals", "value" => "200"}
          ]
        }
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    response = exchange(tenant, "127.0.0.1:#{upstream_port}")
    assert response =~ "HTTP/1.1 200 OK"

    assert {:ok, ["spy", "success"]} =
             await_row(
               TrafficRepo,
               "SELECT execution_type, execution_result FROM test_executions",
               tenant.id
             )
  end

  # One row of the tenant, once the asynchronous write has landed.
  defp await_row(repo, select, tenant_id, attempts \\ 150) do
    case repo.query(select <> " WHERE tenant_id = $1 LIMIT 1", [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(repo, select, tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # Recording is asynchronous.
  defp await_recorded(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, response_text_body FROM http_exchanges " <>
             "WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded(tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end
end
