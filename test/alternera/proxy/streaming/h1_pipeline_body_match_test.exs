defmodule Alternera.Proxy.Streaming.H1PipelineBodyMatchTest do
  # When the H1 codec reads a request body before applying the pipelines.
  #
  # Only for a tenant that turned `body_matching_enabled` on, and only for a
  # request whose head already satisfies a pipeline that has a body condition
  # (`Alternera.Pipelines.BodyMatch`). The body read for the pipelines is
  # the one the test match uses too: it is never read twice.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  setup do
    test_pid = self()
    tenant = create_tenant()
    tenant_id = tenant.id
    handler_id = {:h1_pipeline_body_match, System.unique_integer()}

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
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp body_condition(needle),
    do: %{"type" => "request_body", "operator" => "contains", "value" => needle}

  defp create_pipeline(tenant, conditions, header, opts \\ []) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "mark #{header}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: Keyword.get(opts, :priority, 10),
      continue: Keyword.get(opts, :continue, true),
      conditions: conditions,
      request_transformations: [%{"type" => "headers", "add" => %{header => "yes"}}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp create_mock(tenant, conditions, response) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "mock #{response}",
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

  defp request(tenant, raw, opts \\ []) do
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
        H1PoolForwarder.handle_connection(
          inbound,
          [tenant_id: tenant.id, upstream_scheme: :http] ++ opts
        )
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

  defp post(tenant, path, body) do
    request(
      tenant,
      "POST #{path} HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body
    )
  end

  defp upstream_request do
    assert_receive {:upstream_request, request}, 2_000
    request
  end

  test "two Cookie headers reach the pipelines joined with a semicolon", %{tenant: tenant} do
    cookie = %{
      "type" => "header",
      "field" => "cookie",
      "operator" => "equals",
      "value" => "a=1; b=2"
    }

    create_pipeline(tenant, [path_condition("/orders"), cookie], "x-cookie")

    request(
      tenant,
      "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nCookie: a=1\r\nCookie: b=2\r\n" <>
        "Connection: close\r\n\r\n"
    )

    assert upstream_request() =~ "x-cookie: yes"
  end

  describe "body matching off (the default)" do
    test "a pipeline's body condition does not hold and the body is not read", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")

      assert post(tenant, "/orders", ~s({"kind":"needle"})) == "upstream"

      upstream = upstream_request()
      refute upstream =~ "x-needle"
      assert String.ends_with?(upstream, ~s({"kind":"needle"}))
      refute_receive {:buffered, _}, 100
    end
  end

  describe "body matching on" do
    test "a pipeline whose body condition holds fires, and the body is replayed verbatim", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      tenant = allow_body_matching(tenant)
      body = ~s({"kind":"needle"})

      assert post(tenant, "/orders", body) == "upstream"

      upstream = upstream_request()
      assert upstream =~ "x-needle: yes"
      assert String.ends_with?(upstream, "\r\n\r\n" <> body)
      assert_receive {:buffered, %{tenant_id: tenant_id}}, 500
      assert tenant_id == tenant.id
    end

    test "a pipeline whose body condition fails does not fire", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      tenant = allow_body_matching(tenant)
      body = ~s({"kind":"hay"})

      assert post(tenant, "/orders", body) == "upstream"

      upstream = upstream_request()
      refute upstream =~ "x-needle"
      assert String.ends_with?(upstream, "\r\n\r\n" <> body)
      assert_receive {:buffered, _}, 500
    end

    test "a negated body condition fires on a body without the needle", %{tenant: tenant} do
      negated = Map.put(body_condition("needle"), "negate", true)
      create_pipeline(tenant, [path_condition("/orders"), negated], "x-no-needle")
      tenant = allow_body_matching(tenant)

      assert post(tenant, "/orders", ~s({"kind":"hay"})) == "upstream"
      assert upstream_request() =~ "x-no-needle: yes"
    end

    test "a request no body condition can match is not read", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      tenant = allow_body_matching(tenant)

      assert post(tenant, "/invoices", ~s({"kind":"needle"})) == "upstream"

      refute upstream_request() =~ "x-needle"
      refute_receive {:buffered, _}, 100
    end

    test "pipelines without body conditions do not read the body", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], "x-orders")
      tenant = allow_body_matching(tenant)

      assert post(tenant, "/orders", ~s({"kind":"needle"})) == "upstream"

      assert upstream_request() =~ "x-orders: yes"
      refute_receive {:buffered, _}, 100
    end

    test "a chunked body is read and matched, and replayed with its framing", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      tenant = allow_body_matching(tenant)
      chunked = "8\r\n{\"kind\":\r\n9\r\n\"needle\"}\r\n0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> chunked
             ) == "upstream"

      upstream = upstream_request()
      assert upstream =~ "x-needle: yes"
      assert String.ends_with?(upstream, "\r\n\r\n" <> chunked)
    end

    test "a body over the cap is not read, and body conditions fail", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      tenant = allow_body_matching(tenant, 16)
      body = ~s({"kind":"needle","pad":"#{String.duplicate("x", 64)}"})

      assert post(tenant, "/orders", body) == "upstream"

      upstream = upstream_request()
      refute upstream =~ "x-needle"
      assert String.ends_with?(upstream, "\r\n\r\n" <> body)
      assert_receive {:skipped, %{reason: :over_cap, cap_bytes: 16}}, 500
      refute_receive {:skipped, _}, 50
      refute_receive {:buffered, _}, 10
    end

    test "the body read for the pipelines decides the test match too, read once", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")

      create_mock(
        tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      tenant = allow_body_matching(tenant)

      assert post(tenant, "/orders", ~s({"kind":"needle"})) == "mock"
      assert_receive {:buffered, _}, 500
      refute_receive {:buffered, _}, 100
      refute_receive {:upstream_request, _}, 10
    end

    test "a pipeline that decides on the body can still be followed by a head-only mock", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")

      create_mock(
        tenant,
        %{"1" => %{"type" => "header", "name" => "x-needle", "operator" => "exists"}},
        "marked"
      )

      tenant = allow_body_matching(tenant)

      assert post(tenant, "/orders", ~s({"kind":"needle"})) == "marked"
      assert post(tenant, "/orders", ~s({"kind":"hay"})) == "upstream"
    end
  end

  # INT-5 in docs/PROXY_SECURITY_REVIEW.md: the test-control headers are
  # acted on only for a proxy user that is opted in to them. A request that
  # carries one goes past a matching mock to the upstream, so the header of a
  # client that may not send it must not decide that here either.
  describe "a test-control header and a pipeline with a body condition" do
    @update_headers "Alternera-Test-Id: update-me\r\nAlternera-Test-Update: mock\r\n"

    defp post_update(tenant, path, body, opts \\ []) do
      request(
        tenant,
        "POST #{path} HTTP/1.1\r\nHost: {upstream}\r\n" <>
          @update_headers <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body,
        opts
      )
    end

    defp opted_in(tenant) do
      proxy_user = create_proxy_user(tenant, %{test_control_headers: true})
      [auth_info: %{proxy_user_id: proxy_user.id, tenant_id: tenant.id, method: "basic"}]
    end

    setup %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders"), body_condition("needle")], "x-needle")
      :ok
    end

    test "body read: a client that may not send it is answered by the mock", %{tenant: tenant} do
      create_mock(
        tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      tenant = allow_body_matching(tenant)

      assert post_update(tenant, "/orders", ~s({"kind":"needle"})) == "mock"
      refute_receive {:upstream_request, _}, 50
    end

    test "body read: an opted-in proxy user's request goes to the upstream", %{tenant: tenant} do
      create_mock(
        tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      tenant = allow_body_matching(tenant)

      assert post_update(tenant, "/orders", ~s({"kind":"needle"}), opted_in(tenant)) == "upstream"
    end

    test "body over the cap: a client that may not send it is answered by the mock", %{
      tenant: tenant
    } do
      create_mock(tenant, %{"1" => path_condition("/orders")}, "head-mock")
      tenant = allow_body_matching(tenant, 16)

      assert post_update(tenant, "/orders", String.duplicate("needle ", 10)) == "head-mock"
      refute_receive {:upstream_request, _}, 50
    end

    test "body over the cap: an opted-in proxy user's request goes to the upstream", %{
      tenant: tenant
    } do
      create_mock(tenant, %{"1" => path_condition("/orders")}, "head-mock")
      tenant = allow_body_matching(tenant, 16)

      assert post_update(tenant, "/orders", String.duplicate("needle ", 10), opted_in(tenant)) ==
               "upstream"
    end
  end
end
