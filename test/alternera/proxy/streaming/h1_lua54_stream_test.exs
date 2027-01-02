defmodule Alternera.Proxy.Streaming.H1Lua54StreamTest do
  @moduledoc """
  A Lua 5.4 step in Stream mode (`alternera_plugin_lua54`, from
  alternera-wasm) on the HTTP/1.1 codec: the elements of a response's array
  reach the client while the upstream still holds the rest, a failure part
  way is recorded as a held step's, and a client that leaves costs the next
  one nothing. What the mode does with a body is tested in the package; this is
  the way through the proxy.
  """
  use Alternera.DataCase, async: true

  import Alternera.H1ResponseBodyTransformHelpers
  import Alternera.PipelineExecutionHelpers, only: [await_body_outcome: 2, await_termination: 1]
  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.H1PoolForwarder

  @moduletag :use_traffic_repo

  @source """
  stream { from = "$.data.rows", as = "lines" }

  function head(h)
    h.source = "orders"
    return h
  end

  function each(r)
    if r.skip then return nil end
    if r.Id == "bad" then error("record bad") end
    return obj("id", r.Id)
  end

  function tail(t, stats)
    t.count = stats.records
    return t
  end
  """

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})

    create_pipeline(tenant, [path_condition("/orders")], [], %{
      steps: [
        %{
          "plugin" => "lua54",
          "settings" => %{"direction" => "response", "mode" => "stream", "source" => @source}
        }
      ]
    })

    {:ok, tenant: allow_transformations(tenant)}
  end

  # An upstream that sends the head and `first`, and `rest` at `:go`.
  defp gated_upstream(first, rest) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    head =
      "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(first <> rest)}\r\nConnection: close\r\n\r\n"

    pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        _ = :gen_tcp.recv(sock, 0, 2_000)
        :ok = :gen_tcp.send(sock, head <> first)

        receive do
          :go -> :gen_tcp.send(sock, rest)
        after
          5_000 -> :ok
        end

        :gen_tcp.close(sock)
      end)

    {port, pid}
  end

  defp open_exchange(tenant, upstream_port) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    request =
      "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"

    :ok = :gen_tcp.send(client, request)
    {client, task}
  end

  defp recv_until(sock, pattern, acc \\ <<>>) do
    if String.contains?(acc, pattern) do
      acc
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> recv_until(sock, pattern, acc <> bytes)
        {:error, reason} -> flunk("#{inspect(pattern)} never arrived (#{reason}): #{acc}")
      end
    end
  end

  test "each element goes out as it arrives, with what head and tail made", %{tenant: tenant} do
    first = ~s({"no":7,"data":{"rows":[{"Id":1},{"skip":true},{"I)
    rest = ~s(d":2}],"currency":"SEK"},"more":1})

    {upstream_port, upstream} = gated_upstream(first, rest)
    {client, task} = open_exchange(tenant, upstream_port)

    early = recv_until(client, ~s({"id":1}))
    send(upstream, :go)
    response = early <> recv_all(client)
    assert Task.await(task, 5_000) == :ok

    [head, body] = :binary.split(response, "\r\n\r\n")
    assert head =~ ~r/transfer-encoding: chunked/i
    refute head =~ ~r/content-length/i

    assert dechunk(body) ==
             ~s({"no":7,"source":"orders","data":{"lines":[{"id":1},{"id":2}],) <>
               ~s("currency":"SEK"},"more":1,"count":3})

    assert {_outcome, %{"steps" => [step]}, true} = await_body_outcome(tenant.id, :response)
    assert %{"plugin" => "lua54", "outcome" => "streamed"} = step
  end

  test "an error part way cuts the response off and blames the pipeline", %{tenant: tenant} do
    {first, rest} = {~s({"data":{"rows":[{"Id":1},), ~s({"Id":"bad"}]}})}
    {upstream_port, upstream} = gated_upstream(first, rest)
    {client, task} = open_exchange(tenant, upstream_port)

    early = recv_until(client, ~s({"id":1}))
    send(upstream, :go)
    response = early <> recv_all(client)
    Task.await(task, 5_000)
    refute String.ends_with?(response, "0\r\n\r\n")

    assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :response)

    assert [%{"outcome" => "failed", "error_type" => "script_error", "error" => error}] =
             summary["steps"]

    assert error =~ "record bad"

    assert %{termination_reason: "pipeline_failed", termination_phase: "response_body"} =
             await_termination(tenant.id)
  end

  test "a body without the array goes on as it came", %{tenant: tenant} do
    body = ~s({"data": {"lines": [1, 2]}})
    {_head, sent} = exchange(tenant, upstream_response(body))
    assert dechunk(sent) == body
  end

  test "a client that leaves part way does not hold the step up", %{tenant: tenant} do
    {first, rest} =
      {~s({"data":{"rows":[{"Id":1},), ~s(#{String.duplicate(~s({"Id":2},), 1_000)}{"Id":3}]}})}

    {upstream_port, upstream} = gated_upstream(first, rest)
    {client, task} = open_exchange(tenant, upstream_port)

    recv_until(client, ~s({"id":1}))
    :ok = :gen_tcp.close(client)
    send(upstream, :go)
    Task.await(task, 5_000)

    # Nothing of the first stream is left in the step's way.
    {_head, sent} = exchange(tenant, upstream_response(~s({"data":{"rows":[{"Id":3}]}})))
    assert dechunk(sent) =~ ~s({"lines":[{"id":3}]})
  end
end
