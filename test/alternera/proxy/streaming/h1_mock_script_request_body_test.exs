defmodule Alternera.Proxy.Streaming.H1MockScriptRequestBodyTest do
  # A mock whose response script reads `req.body` has the request body read
  # off the socket before it is served (`MockScript.reads_request_body?/1`),
  # though no condition of it needs the body and the tenant leaves body
  # matching off. Read up to `body_match_max_bytes` and decoded as a body
  # read for matching is; over that the script gets nil.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  @echo ~s|if req.body == nil then return "unread" end return "got:" .. req.body|

  setup do
    test_pid = self()
    tenant = create_tenant()
    tenant_id = tenant.id
    handler_id = {:h1_mock_script_body, System.unique_integer()}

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

  defp create_mock(tenant, script) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "POST /echo",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: %{
        "1" => %{
          "type" => "path",
          "pattern" => "/echo",
          "operator" => "equals",
          "enabled" => true
        }
      },
      status_code: 200,
      response_text_body: "stored",
      response_script: script
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  defp cap_body_match(tenant, cap_bytes) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_match_max_bytes: cap_bytes}, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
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

  # No upstream listens: a request that got past the mock would answer 502.
  defp post(tenant, head, body) do
    {client, task} = start_forwarder(tenant)

    :ok =
      :gen_tcp.send(
        client,
        "POST /echo HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
          head <> "Connection: close\r\n\r\n" <> body
      )

    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    [_head, served] = :binary.split(response, "\r\n\r\n")
    served
  end

  defp post_length(tenant, body),
    do: post(tenant, "Content-Length: #{byte_size(body)}\r\n", body)

  test "a script that reads req.body gets the body the client sent", %{tenant: tenant} do
    create_mock(tenant, @echo)

    assert post_length(tenant, ~s({"order":7})) == ~s(got:{"order":7})
    assert_receive {:buffered, _}, 500
  end

  test "a chunked body is read and de-chunked", %{tenant: tenant} do
    create_mock(tenant, @echo)

    served =
      post(tenant, "Transfer-Encoding: chunked\r\n", "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")

    assert served == "got:hello world"
  end

  test "a gzip body reaches the script decoded", %{tenant: tenant} do
    create_mock(tenant, @echo)
    gzipped = :zlib.gzip("plain text")

    served =
      post(
        tenant,
        "Content-Encoding: gzip\r\nContent-Length: #{byte_size(gzipped)}\r\n",
        gzipped
      )

    assert served == "got:plain text"
  end

  test "a body over body_match_max_bytes is not read: req.body is nil", %{tenant: tenant} do
    create_mock(tenant, @echo)
    tenant = cap_body_match(tenant, 16)

    assert post_length(tenant, String.duplicate("x", 64)) == "unread"
    assert_receive {:skipped, %{reason: :over_cap, cap_bytes: 16}}, 500
  end

  test "a request without a body has the empty string", %{tenant: tenant} do
    create_mock(tenant, @echo)
    assert post_length(tenant, "") == "got:"
  end

  test "a script that does not read req.body leaves the body unread", %{tenant: tenant} do
    create_mock(tenant, "return req.method")

    assert post_length(tenant, ~s({"order":7})) == "POST"
    refute_receive {:buffered, _}, 100
  end
end
