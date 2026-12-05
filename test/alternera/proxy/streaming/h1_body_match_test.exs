defmodule Alternera.Proxy.Streaming.H1BodyMatchTest do
  # When the H1 codec reads a request body before matching a test.
  #
  # Only for a tenant that turned `body_matching_enabled` on, and only for a
  # request whose head already satisfies a test that has a body condition
  # (`Alternera.Testing.BodyMatch`). Every other request is matched on
  # its head and its body streams to the upstream unread.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  setup do
    test_pid = self()
    tenant = create_tenant()
    tenant_id = tenant.id
    handler_id = {:h1_body_match, System.unique_integer()}

    # The handler is global: it passes on only this test's tenant's events,
    # so the async tests running beside it do not reach this one.
    :telemetry.attach_many(
      handler_id,
      [@buffered_event, @skipped_event],
      fn
        [_, _, _, kind], _measurements, %{tenant_id: ^tenant_id} = metadata, _config ->
          send(test_pid, {kind, metadata})

        _event, _measurements, _metadata, _config ->
          :ok
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    {:ok, tenant: tenant}
  end

  defp allow_body_matching(tenant, cap_bytes \\ 1_024) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: cap_bytes},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}

  defp body_condition(needle),
    do: %{
      "type" => "request_body",
      "operator" => "contains",
      "value" => needle,
      "enabled" => true
    }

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

  defp create_body_mock(tenant, path, needle, response) do
    create_mock(
      tenant,
      "POST #{path} containing #{needle}",
      %{"1" => path_condition(path), "2" => body_condition(needle)},
      response
    )
  end

  # An upstream that reports the request bytes it received and answers
  # `upstream`.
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

  defp start_forwarder(tenant) do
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

    {client, task}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp request(tenant, upstream_port, raw) do
    {client, task} = start_forwarder(tenant)
    :ok = :gen_tcp.send(client, String.replace(raw, "{upstream}", "127.0.0.1:#{upstream_port}"))
    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    response
  end

  defp post(tenant, upstream_port, path, body) do
    request(
      tenant,
      upstream_port,
      "POST #{path} HTTP/1.1\r\n" <>
        "Host: {upstream}\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body
    )
  end

  defp served_by(response) do
    [_head, body] = :binary.split(response, "\r\n\r\n")
    body
  end

  describe "body matching off (the default)" do
    test "a body condition does not match and the body is not read", %{tenant: tenant} do
      create_body_mock(tenant, "/orders", "needle", "mock")
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "upstream"

      assert_receive {:upstream_request, upstream}, 2_000
      assert String.ends_with?(upstream, ~s({"kind":"needle"}))
      refute_receive {:buffered, _}, 100
      refute_receive {:skipped, _}, 10
    end

    test "a body condition that matches the empty string does not match either", %{
      tenant: tenant
    } do
      # What the editor creates for a new body condition. Evaluated against
      # the placeholder body of a request whose body was never read, it used
      # to match every request that satisfied the rest of the test.
      create_body_mock(tenant, "/orders", "", "mock")
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "upstream"
    end
  end

  describe "body matching on" do
    test "the body of a request that can match a body test is read and matched", %{
      tenant: tenant
    } do
      create_body_mock(tenant, "/orders", "needle", "mock")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "mock"

      assert_receive {:buffered, %{tenant_id: tenant_id}}, 500
      assert tenant_id == tenant.id
      refute_receive {:upstream_request, _}, 200
    end

    test "a body that does not satisfy the condition is replayed to the upstream verbatim", %{
      tenant: tenant
    } do
      create_body_mock(tenant, "/orders", "needle", "mock")
      tenant = allow_body_matching(tenant)
      port = start_upstream()
      body = ~s({"kind":"something else"})

      assert tenant |> post(port, "/orders", body) |> served_by() == "upstream"

      assert_receive {:buffered, _}, 500
      assert_receive {:upstream_request, upstream}, 2_000
      assert String.ends_with?(upstream, "\r\n\r\n" <> body)
    end

    test "a request no body test can match is not read", %{tenant: tenant} do
      create_body_mock(tenant, "/orders", "needle", "mock")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      # The body holds the needle; the path is what rules the test out.
      assert tenant |> post(port, "/invoices", ~s({"kind":"needle"})) |> served_by() ==
               "upstream"

      assert_receive {:upstream_request, _}, 2_000
      refute_receive {:buffered, _}, 100
    end

    test "a chunked body is read and matched", %{tenant: tenant} do
      create_body_mock(tenant, "/orders", "needle", "mock")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      response =
        request(
          tenant,
          port,
          "POST /orders HTTP/1.1\r\n" <>
            "Host: {upstream}\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <>
            "8\r\n{\"kind\":\r\n9\r\n\"needle\"}\r\n0\r\n\r\n"
        )

      assert served_by(response) == "mock"
    end

    test "a body test ahead of a head-only mock decides first, on the real body", %{
      tenant: tenant
    } do
      # Same priority, so they are tried in the order they were created.
      create_body_mock(tenant, "/orders", "needle", "body")
      create_mock(tenant, "POST /orders", %{"1" => path_condition("/orders")}, "head")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "body"
      assert tenant |> post(port, "/orders", ~s({"kind":"other"})) |> served_by() == "head"
    end

    test "a head-only mock ahead of a body test is served without reading the body", %{
      tenant: tenant
    } do
      create_mock(tenant, "POST /orders", %{"1" => path_condition("/orders")}, "head")
      create_body_mock(tenant, "/orders", "needle", "body")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "head"
      refute_receive {:buffered, _}, 100
    end

    test "a body over the cap is not read, and the request is matched on its head", %{
      tenant: tenant
    } do
      create_body_mock(tenant, "/orders", "needle", "mock")
      tenant = allow_body_matching(tenant, 16)
      port = start_upstream()
      body = ~s({"kind":"needle","pad":"#{String.duplicate("x", 64)}"})

      assert tenant |> post(port, "/orders", body) |> served_by() == "upstream"

      assert_receive {:skipped, %{reason: :over_cap, cap_bytes: 16}}, 500
      assert_receive {:upstream_request, upstream}, 2_000
      assert String.ends_with?(upstream, "\r\n\r\n" <> body)
      refute_receive {:buffered, _}, 50
    end

    test "has_request_body holds next to a body condition", %{tenant: tenant} do
      create_mock(
        tenant,
        "POST /orders with a body containing needle",
        %{
          "1" => path_condition("/orders"),
          "2" => body_condition("needle"),
          "3" => %{"type" => "boolean", "field" => "has_request_body", "value" => true}
        },
        "mock"
      )

      tenant = allow_body_matching(tenant)
      port = start_upstream()

      assert tenant |> post(port, "/orders", ~s({"kind":"needle"})) |> served_by() == "mock"
    end

    test "a request without a body is matched against the empty body", %{tenant: tenant} do
      create_body_mock(tenant, "/orders", "", "mock")
      tenant = allow_body_matching(tenant)
      port = start_upstream()

      response =
        request(
          tenant,
          port,
          "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
        )

      assert served_by(response) == "mock"
    end
  end
end
