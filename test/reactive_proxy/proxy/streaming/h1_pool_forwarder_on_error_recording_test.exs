defmodule ReactiveProxy.Proxy.Streaming.H1PoolForwarderOnErrorRecordingTest do
  @moduledoc """
  On the HTTP/1.1 door, an On error that answers an upstream failure (here
  a refused dial, and an upstream that sends no head within the read
  timeout) records the pipeline's answer AND the failure as the row's
  termination, as the HTTP/2 door does; without an answer the row is the
  proxy's own failure row, as before.
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.TrafficRepo

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()
    :ok
  end

  defp on_error_pipeline!(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "answers upstream failures",
      host_pattern: "^127\\.0\\.0\\.1.*$",
      enabled: true,
      # The Implementation calls the upstream; its failures reach On error.
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
      on_error: [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => "${error.status}", "body" => "${error.type}"}
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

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
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  defp holding_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)

      receive do
        :never -> :ok
      end
    end)

    port
  end

  defp request(port, path),
    do: "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_reason, answered_by, upstream, on_error, " <>
             "response_headers FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, termination, reason, answered_by, upstream, on_error, headers]]}} ->
        %{
          status: status,
          termination: termination,
          reason: reason,
          answered_by: answered_by,
          upstream: upstream,
          on_error: on_error,
          response_headers: headers
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  test "a refused dial answered by On error keeps the unreachable upstream" do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    on_error_pipeline!(tenant)
    port = unused_port()
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, request(port, "/nobody"))

    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    assert response =~ "HTTP/1.1 502"
    assert response =~ "connection"

    row = fetch_row(tenant.id)
    assert row.status == 502
    assert row.answered_by == "pipeline"
    assert row.termination == "upstream_aborted"
    assert row.reason == "upstream_unreachable"
    assert row.upstream == "failed"
    assert row.on_error == "answered"

    # The answer's head is recorded as sent, with the Content-Length the
    # proxy framed the body with.
    [_, sent_length] = Regex.run(~r/\r\nContent-Length: (\d+)\r\n/, response)
    assert row.response_headers["Content-Length"] == sent_length
    assert response =~ "\r\nConnection: close\r\n"
    assert row.response_headers["Connection"] == "close"
  end

  test "no head within the read timeout, answered by On error, keeps the timeout" do
    tenant = ReactiveProxy.TestHelpers.create_tenant(%{read_timeout_ms: 1_000})
    on_error_pipeline!(tenant)
    port = holding_upstream()
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, request(port, "/slow"))

    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    assert response =~ "HTTP/1.1 504"

    row = fetch_row(tenant.id)
    assert row.answered_by == "pipeline"
    assert row.termination == "upstream_aborted"
    assert row.reason == "upstream_timeout"
    assert row.upstream == "failed"
    assert row.on_error == "answered"
  end
end
