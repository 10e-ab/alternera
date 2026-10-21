defmodule ReactiveProxy.Proxy.Streaming.AnyPhaseWithoutBodyTest do
  @moduledoc """
  A Respond or Fail placed after a step that needs the body runs in the
  body phase (`Runner.any_phase_needs/5`). When there is no body to run
  that phase on (a request without one, a 204, body transformations off)
  the phase still runs for them (`BodyRewrite.unheld/5`, `bodiless/5`),
  so the answer or the failure happens instead of the exchange going
  upstream as if the steps had not been there. A Call step counts as
  needing the body (its callee may), which is how a Respond after a call
  was lost on every GET. Both doors: the HTTP/1.1 forwarder and the
  HTTP/2 holder codec.
  """
  # async: false — the forwarder reads tenant settings from the global cache
  # and the recorder needs the shared sandbox (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  import ReactiveProxy.H2TestClient, only: [connect: 2, send_request: 4, read_response: 2]

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.Proxy.Streaming.H2HolderRegistry

  @gate :any_phase_without_body_gate

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()

    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.register(self(), @gate)
    :ok
  end

  defmodule UpstreamPlug do
    @behaviour Plug
    @gate :any_phase_without_body_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%{request_path: "/empty"} = conn, _opts) do
      send(@gate, :upstream_called)
      Plug.Conn.send_resp(conn, 204, "")
    end

    def call(conn, _opts) do
      send(@gate, :upstream_called)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "from upstream")
    end
  end

  defp start_upstream do
    {:ok, sup} =
      Bandit.start_link(
        plug: UpstreamPlug,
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
      end)

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    port
  end

  defp tenant!(transformations?) do
    tenant = ReactiveProxy.TestHelpers.create_tenant()

    if transformations?,
      do:
        ReactiveProxy.TestHelpers.update_tenant_and_sync(tenant, %{
          body_transformations_enabled: true
        }),
      else: tenant
  end

  defp pipeline!(tenant, name, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "127.0.0.1",
          enabled: true
        },
        sections
      )
      |> ReactiveProxy.PipelineFactory.to_flow()
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A pipeline that needs no body, called by the one under test. A called
  # pipeline cannot hold a pivot, so its flow is written without one.
  defp callee!(tenant) do
    pipeline!(tenant, "callee", %{
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/never"}],
      flow: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"X-Called" => "yes"}}]
          }
        }
      ]
    })
  end

  defp call_step(callee), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}

  defp append_step,
    do: %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

  defp respond_step(status, body),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp fail_step,
    do: %{"plugin" => "fail", "settings" => %{"type" => "refused", "message" => "no"}}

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

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound, opts) end)
    {client, task}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  defp h1(tenant, request) do
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, request)
    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    response
  end

  defp get(port, path),
    do: "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"

  defp post(port, path, body),
    do:
      "POST #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Type: text/plain\r\n" <>
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body

  describe "HTTP/1.1, a request without a body" do
    test "a Respond after a Call step answers; the upstream is never contacted" do
      tenant = tenant!(true)
      callee = callee!(tenant)

      pipeline!(tenant, "caller", %{
        on_receive: [call_step(callee), respond_step(200, "answered")]
      })

      port = start_upstream()

      response = h1(tenant, get(port, "/x"))

      assert response =~ "HTTP/1.1 200"
      assert response =~ "answered"
      refute_received :upstream_called
    end

    test "a Respond after a body step answers" do
      tenant = tenant!(true)
      pipeline!(tenant, "answers", %{on_receive: [append_step(), respond_step(201, "made")]})
      port = start_upstream()

      response = h1(tenant, get(port, "/x"))

      assert response =~ "HTTP/1.1 201"
      assert response =~ "made"
      refute_received :upstream_called
    end

    test "a Fail after a body step fails closed" do
      tenant = tenant!(true)
      pipeline!(tenant, "fails", %{on_receive: [append_step(), fail_step()]})
      port = start_upstream()

      response = h1(tenant, get(port, "/x"))

      assert response =~ "HTTP/1.1 502"
      assert response =~ ~s({"error":{"code":")
      refute_received :upstream_called
    end

    test "without a Respond or Fail the request goes upstream as before" do
      tenant = tenant!(true)
      callee = callee!(tenant)
      pipeline!(tenant, "passes", %{on_receive: [call_step(callee), append_step()]})
      port = start_upstream()

      response = h1(tenant, get(port, "/x"))

      assert response =~ "HTTP/1.1 200"
      assert response =~ "from upstream"
      assert_received :upstream_called
    end
  end

  describe "HTTP/1.1, a body not held" do
    test "with body transformations off and Bypass, a Respond after a body step answers" do
      tenant = tenant!(false)

      pipeline!(tenant, "answers", %{
        on_receive: [append_step(), respond_step(200, "answered")],
        over_limit: "bypass"
      })

      port = start_upstream()

      response = h1(tenant, post(port, "/x", "hello"))

      assert response =~ "HTTP/1.1 200"
      assert response =~ "answered"
      refute_received :upstream_called
    end
  end

  describe "HTTP/1.1, a body not held with Refuse" do
    test "with body transformations off, the body step fails before the Respond answers" do
      tenant = tenant!(false)

      pipeline!(tenant, "refuses", %{
        on_receive: [append_step(), respond_step(200, "answered")]
      })

      port = start_upstream()

      response = h1(tenant, post(port, "/x", "hello"))

      assert response =~ "HTTP/1.1 502"
      refute response =~ "answered"
      refute_received :upstream_called
    end
  end

  describe "HTTP/1.1, a response without a body" do
    test "a Respond after a body step in On send replaces a 204" do
      tenant = tenant!(true)
      pipeline!(tenant, "replaces", %{on_send: [append_step(), respond_step(200, "replaced")]})
      port = start_upstream()

      response = h1(tenant, get(port, "/empty"))

      assert response =~ "HTTP/1.1 200"
      assert response =~ "replaced"
      assert_received :upstream_called
    end

    test "a Validate step on a 204 is still skipped: there is no body to check" do
      tenant = tenant!(true)

      pipeline!(tenant, "validates", %{
        on_send: [%{"plugin" => "validate", "settings" => %{"schema" => %{"type" => "object"}}}]
      })

      port = start_upstream()

      response = h1(tenant, get(port, "/empty"))

      assert response =~ "HTTP/1.1 204"
    end
  end

  describe "HTTP/2" do
    test "a Respond after a Call step answers a GET; the upstream is never contacted" do
      tenant = tenant!(true)
      callee = callee!(tenant)

      pipeline!(tenant, "caller", %{
        on_receive: [call_step(callee), respond_step(200, "answered")]
      })

      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/x"}
      ]

      conn = send_request(conn, 1, headers, "")
      {_conn, status, body, _headers} = read_response(conn, 1)

      assert status == "200"
      assert body == "answered"
      refute_received :upstream_called
    end

    test "a Respond after a body step in On send replaces a 204" do
      tenant = tenant!(true)
      pipeline!(tenant, "replaces", %{on_send: [append_step(), respond_step(200, "replaced")]})
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/empty"}
      ]

      conn = send_request(conn, 1, headers, "")
      {_conn, status, body, _headers} = read_response(conn, 1)

      assert status == "200"
      assert body == "replaced"
    end
  end
end
