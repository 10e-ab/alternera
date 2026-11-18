defmodule AlterneraProxy.Proxy.Streaming.ValidateUnheldBodyTest do
  @moduledoc """
  A Validate step requires its body (D3): when the proxy does not hold it
  (here, body transformations are off for the tenant) the
  step fails with `validation` instead of being skipped, with status 502
  on either side: a body the proxy did not hold is its own fault, not the
  client's, so a request does not get the 400 of a body that does not
  match. On
  the request side the upstream is never contacted; on the response side
  the answer replaces the upstream's response. Both doors: the HTTP/1.1
  forwarder and the HTTP/2 holder codec.

  The same holds for a body over the tenant's Body inspection cap with
  body transformations on (D-8): the body goes past the hold while it
  arrives, and the step fails rather than letting it through unchecked.

  The pipelines here say Over the limit Bypass, where a Validate keeps
  failing with `validation` (spec 064, D5). With Refuse, the default, it
  fails as every body step does, `body_unavailable` or `body_too_large`
  (the last test of the first describe).
  """
  # async: false — the forwarder reads tenant settings from the global cache
  # and the recorder needs the shared sandbox (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient,
    only: [
      connect: 2,
      send_request: 3,
      send_request: 4,
      send_request_streamed: 5,
      read_response: 2
    ]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Proxy.Streaming.H2HolderRegistry

  @gate :validate_unheld_gate

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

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

    AlterneraProxy.TestHelpers.register_gate!(@gate)
    :ok
  end

  defmodule JsonPlug do
    @behaviour Plug
    @gate :validate_unheld_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      send(@gate, :upstream_called)

      # `/big` answers with a body over the over-cap tests' cap.
      body =
        if conn.request_path == "/big",
          do: ~s({"ok": true, "pad": "#{String.duplicate("x", 256)}"}),
          else: ~s({"ok": true})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end
  end

  defp start_upstream do
    {:ok, sup} =
      Bandit.start_link(
        plug: JsonPlug,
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

  @schema %{"type" => "object", "required" => ["texts"]}

  defp pipeline!(tenant, section, over_limit \\ "bypass") do
    step = %{"plugin" => "validate", "settings" => %{"schema" => @schema}}

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "validates",
        host_pattern: "127.0.0.1",
        enabled: true,
        over_limit: over_limit
      }
      |> Map.put(section, [step])
      |> AlterneraProxy.PipelineFactory.to_flow()
    )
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

  defp post(port, body) do
    "POST /translate HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Type: application/json\r\n" <>
      "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  describe "HTTP/1.1" do
    test "a request Validate step fails closed (502), the upstream is never contacted" do
      tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: false})
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok = :gen_tcp.send(client, post(port, ~s({"texts": []})))
      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      assert response =~ ~s({"error":{"code":")
      assert response =~ ~r/connection: close/i
      refute_received :upstream_called
    end

    test "On error answers with the error's status: 502, the proxy's, and the reason" do
      tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: false})
      pipeline = pipeline!(tenant, :on_receive)

      pipeline
      |> Ash.Changeset.for_update(:update, %{
        on_error: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => "${error.status}", "body" => "${error.message}"}
          }
        ]
      })
      |> Ash.update!(authorize?: false)

      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok = :gen_tcp.send(client, post(port, ~s({"texts": []})))
      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      assert response =~ "body transformations are off for this tenant"
      refute_received :upstream_called
    end

    test "with Refuse, the Validate step fails body_unavailable, which On error reads" do
      tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: false})
      pipeline = pipeline!(tenant, :on_receive, "refuse")

      pipeline
      |> Ash.Changeset.for_update(:update, %{
        on_error: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => "${error.status}", "body" => "${error.type}"}
          }
        ]
      })
      |> Ash.update!(authorize?: false)

      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok = :gen_tcp.send(client, post(port, ~s({"texts": []})))
      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      assert response =~ "body_unavailable"
      refute_received :upstream_called
    end

    test "a response Validate step: 502 in place of the upstream's response" do
      tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: false})
      pipeline!(tenant, :on_send)
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
        )

      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      refute response =~ ~s("ok")
      assert_received :upstream_called
    end
  end

  describe "HTTP/2" do
    test "a request Validate step fails closed (502), the upstream is never contacted" do
      tenant = AlterneraProxy.TestHelpers.create_tenant(%{body_transformations_enabled: false})
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      headers = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/translate"},
        {"content-type", "application/json"}
      ]

      conn = send_request(conn, 1, headers, ~s({"texts": []}))
      {_conn, status, _body, _headers} = read_response(conn, 1)

      assert status == "502"
      refute_received :upstream_called
    end
  end

  # A cap well under the bodies below; body transformations on, so the
  # body is held for the step and goes past the hold while it arrives.
  @cap 64
  @big_body ~s({"pad": "#{String.duplicate("x", 256)}"})

  defp over_cap_tenant(attrs \\ %{}) do
    AlterneraProxy.TestHelpers.create_tenant(
      Map.merge(%{body_transformations_enabled: true, body_inspect_max_bytes: @cap}, attrs)
    )
  end

  defp answer_with_error!(pipeline) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{
      on_error: [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => "${error.status}", "body" => "${error.message}"}
        }
      ]
    })
    |> Ash.update!(authorize?: false)
  end

  defp h2_post(port, path, body) do
    [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{port}"},
      {":path", path},
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]
  end

  defp h2_get(port, path) do
    [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{port}"},
      {":path", path}
    ]
  end

  describe "a body over the tenant's cap, HTTP/1.1" do
    test "a request Validate step fails closed (502), the upstream is never contacted" do
      tenant = over_cap_tenant()
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok = :gen_tcp.send(client, post(port, @big_body))
      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      refute_received :upstream_called
    end

    test "a response Validate step: 502 in place of the upstream's response" do
      tenant = over_cap_tenant()
      pipeline!(tenant, :on_send)
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client,
          "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
        )

      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      refute response =~ "xxxx"
      assert_received :upstream_called
    end

    test "On error answers a response Validate step with the error's status and reason" do
      tenant = over_cap_tenant()
      tenant |> pipeline!(:on_send) |> answer_with_error!()
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client,
          "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
        )

      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      assert response =~ "body over the cap"
      refute response =~ "xxxx"
    end
  end

  describe "a body over the tenant's cap, HTTP/2" do
    test "a request Validate step fails closed (502), the upstream is never contacted" do
      tenant = over_cap_tenant()
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      conn = send_request(conn, 1, h2_post(port, "/translate", @big_body), @big_body)
      {_conn, status, _body, _headers} = read_response(conn, 1)

      assert status == "502"
      refute_received :upstream_called
    end

    test "On error answers a request Validate step with 502 and the reason" do
      tenant = over_cap_tenant()
      tenant |> pipeline!(:on_receive) |> answer_with_error!()
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      conn = send_request(conn, 1, h2_post(port, "/translate", @big_body), @big_body)
      {_conn, status, body, _headers} = read_response(conn, 1)

      assert status == "502"
      assert body =~ "body over the cap"
      refute_received :upstream_called
    end

    test "a request body without a length fails the step as it crosses the cap" do
      tenant = over_cap_tenant()
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      headers =
        Enum.reject(h2_post(port, "/translate", @big_body), &match?({"content-length", _}, &1))

      conn =
        send_request_streamed(conn, 1, headers, @big_body, content_length: false, frame_size: 32)

      {_conn, status, _body, _headers} = read_response(conn, 1)

      assert status == "502"
      refute_received :upstream_called
    end

    test "a request over an H1-only upstream (the H2→H1 bridge) fails the step too" do
      tenant = over_cap_tenant(%{allowed_outbound_protocols: [:http1]})
      pipeline!(tenant, :on_receive)
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      conn = send_request(conn, 1, h2_post(port, "/translate", @big_body), @big_body)
      {_conn, status, _body, _headers} = read_response(conn, 1)

      assert status == "502"
      refute_received :upstream_called
    end

    test "a response Validate step: 502 in place of the upstream's response" do
      tenant = over_cap_tenant()
      pipeline!(tenant, :on_send)
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      conn = send_request(conn, 1, h2_get(port, "/big"))
      {_conn, status, body, _headers} = read_response(conn, 1)

      assert status == "502"
      refute body =~ "xxxx"
      assert_received :upstream_called
    end

    test "On error answers a response Validate step with the error's status and reason" do
      tenant = over_cap_tenant()
      tenant |> pipeline!(:on_send) |> answer_with_error!()
      port = start_upstream()
      conn = connect(tenant.id, auth_info: %{})

      conn = send_request(conn, 1, h2_get(port, "/big"))
      {_conn, status, body, _headers} = read_response(conn, 1)

      assert status == "502"
      assert body =~ "body over the cap"
    end
  end

  describe "a body over the tenant's cap, HTTP/1.1 to an HTTP/2 upstream" do
    setup do
      Application.put_env(:alternera_proxy, :streaming_bridge_h1_to_h2, true)
      on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h1_to_h2) end)
    end

    test "a response Validate step: 502 in place of the upstream's response" do
      tenant = over_cap_tenant(%{allowed_outbound_protocols: [:h2c, :h2]})
      pipeline!(tenant, :on_send)
      port = start_upstream()
      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client,
          "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
        )

      response = drain(client)
      Task.shutdown(task, :brutal_kill)

      assert response =~ "HTTP/1.1 502"
      refute response =~ "xxxx"
      assert_received :upstream_called
    end
  end
end
