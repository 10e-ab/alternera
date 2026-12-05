defmodule Alternera.Proxy.Streaming.Bridge.H1ToH2BridgeOnErrorTest do
  @moduledoc """
  FR-097 on the HTTP/1.1 door with an HTTP/2 upstream (`H1PoolForwarder` +
  `H1ToH2Translator`): an upstream that fails before any response head
  (its connection dies, it sends no head within the read timeout) reaches
  the matched pipeline's On error, whose answer replaces the translator's
  best-effort 502. The row keeps the failure as its termination beside the
  pipeline's answer. Without an On error the client gets the 502 as before.

  Harness: as `H1ToH2BridgeTerminationTest` (raw H1 client socket →
  forwarder → Bandit HTTP/2 upstream that reports back and waits).
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.H2HolderRegistry
  alias Alternera.Testing.{Test, TestMatcher}
  alias Alternera.TrafficRepo

  setup do
    # Private ownership: the forwarder runs in the test's tree, and the
    # translator, holder and recorder writes it starts take on its
    # `$callers`.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # Every tenant id is unique to its test: stop the holders this test's
    # exchanges opened.
    test_pid = self()

    on_exit(fn ->
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
      |> Enum.each(fn pid ->
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end)
    end)

    :ok
  end

  # Holds the request until released, then answers 200. Reports to the
  # test it was started for (`{HeldPlug, self()}`).
  defmodule HeldPlug do
    @behaviour Plug

    @impl Plug
    def init(test), do: test

    @impl Plug
    def call(conn, test) do
      send(test, {:upstream_has_request, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      Plug.Conn.send_resp(conn, 200, "released")
    end
  end

  # H2-only outbound makes the forwarder engage the H1→H2 translator (the
  # tenant's bridge setting is `:auto`).
  defp tenant(attrs \\ %{}),
    do:
      Alternera.TestHelpers.create_tenant(
        Map.merge(%{allowed_outbound_protocols: [:h2c, :h2]}, attrs)
      )

  defp on_error_pipeline!(tenant, on_error \\ nil) do
    on_error =
      on_error ||
        [
          %{
            "plugin" => "respond",
            "settings" => %{
              "status" => "${error.status}",
              "body" => "${error.type}",
              "content_type" => "text/plain"
            }
          }
        ]

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "answers upstream failures",
      host_pattern: "127.0.0.1",
      enabled: true,
      # The Implementation calls the upstream; its failures reach On error.
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      on_error: on_error
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp start_bandit(plug) do
    {:ok, sup} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      if Process.alive?(sup) do
        try do
          Supervisor.stop(sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    listener =
      sup
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {:listener, pid, _, _} -> pid
        _ -> nil
      end) || raise "listener not found"

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    {sup, port}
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

  defp get_request(port, path),
    do: "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"

  defp kill(sup) do
    Process.unlink(sup)
    Process.exit(sup, :kill)
  end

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

  test "the upstream dies before a head: On error answers in place of the 502" do
    tenant = tenant()
    on_error_pipeline!(tenant)
    {sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, _plug}, 5_000
    kill(sup)

    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 502"
    assert response =~ "\r\n\r\nconnection"

    row = fetch_row(tenant.id)
    assert row.status == 502
    assert row.answered_by == "pipeline"
    assert row.termination == "upstream_aborted"
    assert row.upstream == "failed"
    assert row.on_error == "answered"

    # The answer's head is recorded as the bridge sent it, with the length
    # it framed the body with.
    [_, sent_length] = Regex.run(~r/\r\ncontent-length: (\d+)\r\n/i, response)
    assert row.response_headers["content-length"] == sent_length
    assert row.response_headers["connection"] == "close"
  end

  test "no head within the read timeout: On error answers 504 timeout" do
    tenant = tenant(%{read_timeout_ms: 1_000})
    on_error_pipeline!(tenant)
    {_sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/slow"))

    assert_receive {:upstream_has_request, _plug}, 5_000
    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 504"
    assert response =~ "\r\n\r\ntimeout"
    assert fetch_row(tenant.id).answered_by == "pipeline"
  end

  # A response step that changes the headers keeps the upstream's head as
  # `original_response`; the bridge has no wire casing to restore (HTTP/2
  # names are lowercase) and used to crash looking for one, losing the row.
  test "a response header step on a bridged exchange is recorded" do
    tenant = tenant()

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "adds a response header",
      host_pattern: "127.0.0.1",
      enabled: true,
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      after: [
        %{
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Seen" => "1"}}]}
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {_sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, plug}, 5_000
    send(plug, :respond)

    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 200"
    assert response =~ ~r/x-seen: 1/i
    assert %{status: 200, upstream: "called"} = fetch_row(tenant.id)
  end

  test "a response step's answer on a bridged exchange is what its spy is scored on" do
    tenant = tenant()

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "answers after the upstream",
      host_pattern: "127.0.0.1",
      enabled: true,
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      after: [%{"plugin" => "respond", "settings" => %{"status" => 202, "body" => "replaced"}}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "spy /held",
      type: :spy,
      enabled: true,
      priority: 100,
      status_code: 200,
      conditions: %{
        "1" => %{
          "type" => "path",
          "pattern" => "/held",
          "operator" => "equals",
          "enabled" => true
        }
      },
      assertions: %{
        "combinator" => "and",
        "groups" => [],
        "assertions" => [
          %{"id" => "s", "type" => "status_code", "operator" => "equals", "value" => "202"}
        ]
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)

    {_sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, plug}, 5_000
    send(plug, :respond)

    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 202"
    assert response =~ ~r/alternera-test-result: success\r\n/i
  end

  test "with no On error the client gets the translator's 502" do
    tenant = tenant()
    {sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, _plug}, 5_000
    kill(sup)

    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0"
    assert %{answered_by: nil, upstream: "failed", on_error: nil} = fetch_row(tenant.id)
  end

  test "an On error that runs and does not answer: the 502 stands, the row says it ran" do
    tenant = tenant()

    on_error_pipeline!(tenant, [
      %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Seen" => "1"}}]}
      }
    ])

    {sup, port} = start_bandit({HeldPlug, self()})
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, _plug}, 5_000
    kill(sup)

    response = drain(client)
    Task.shutdown(task, :brutal_kill)

    assert response =~ "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0"
    assert %{answered_by: nil, upstream: "failed", on_error: "ran"} = fetch_row(tenant.id)
  end
end
