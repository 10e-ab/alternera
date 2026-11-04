defmodule AlterneraProxy.Proxy.Streaming.MockResponseStepsTest do
  # A mock's answer goes through the matched pipelines' response steps, as
  # an upstream's does: request steps, matching, the mock answers, the
  # response steps (headers, then the body under the same gates), the
  # client. The exchange records the mock's own body as the response body,
  # the headers before the steps in `original_response` and the rewritten
  # body in `rewritten_bodies`, and the pipeline execution records the
  # steps' response outcomes. Both doors that serve mocks: the H1 pool
  # forwarder and the H2 holder codec.
  #
  # async: false — the forwarder and the codec read the tenant's settings
  # from the global cache, and the pipeline executions are written from an
  # unlinked Task.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.H2TestClient, only: [connect: 2, send_request: 3, read_response: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher

  setup do
    # A port nothing listens on: a request the mock does not answer fails.
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(l)
    :ok = :gen_tcp.close(l)

    tenant = create_tenant(%{body_transformations_enabled: false})
    {:ok, tenant: tenant, authority: "127.0.0.1:#{port}"}
  end

  defp update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp allow_transformations(tenant),
    do: update_settings(tenant, %{body_transformations_enabled: true})

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp create_pipeline(tenant, attrs) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "steps #{System.unique_integer([:positive])}",
          host_pattern: "127.0.0.1",
          enabled: true,
          priority: 10,
          continue: true,
          conditions: [path_condition("/orders")]
        },
        attrs
      )
    )

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp response_steps(tenant, transformations),
    do: create_pipeline(tenant, %{response_transformations: transformations})

  defp body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  # Transform steps with a source and a target (`Plugin.Location`): a
  # request header into a variable, the variable into a response header,
  # and a field of the mock's body into another response header.
  defp exchange_steps(tenant) do
    transform = fn source, target ->
      %{"plugin" => "transform", "settings" => %{"source" => source, "target" => target}}
    end

    create_pipeline(tenant, %{
      on_receive: [
        transform.(%{"in" => "request_headers", "name" => "x-trace"}, %{
          "in" => "vars",
          "name" => "trace"
        })
      ],
      on_send: [
        transform.(%{"in" => "vars", "name" => "trace"}, %{
          "in" => "response_headers",
          "name" => "X-Trace-Echo"
        }),
        transform.(%{"in" => "response_body", "path" => "a"}, %{
          "in" => "response_headers",
          "name" => "X-A"
        })
      ]
    })
  end

  # A response step that reads the status the mock answered with.
  defp status_steps(tenant) do
    create_pipeline(tenant, %{
      on_send: [
        %{
          "plugin" => "transform",
          "settings" => %{
            "source" => %{"in" => "response_status"},
            "target" => %{"in" => "response_headers", "name" => "X-Status"}
          }
        }
      ]
    })
  end

  defp create_mock(tenant, attrs \\ %{}) do
    {:ok, mock} =
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "mock #{System.unique_integer([:positive])}",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
              "2" => Map.put(path_condition("/orders"), "enabled", true)
            },
            status_code: 200,
            response_text_body: ~s({"a":1}),
            response_headers: %{"content-type" => "application/json", "x-mock" => "1"}
          },
          attrs
        )
      )
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    mock
  end

  ## H1

  defp h1_fetch(tenant, authority, extra_headers \\ "") do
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

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: #{authority}\r\n" <>
          extra_headers <> "Connection: close\r\n\r\n"
      )

    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    [head, body] = :binary.split(response, "\r\n\r\n")
    {head, body}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  ## H2

  defp h2_fetch(ctx, extra_headers \\ []) do
    conn = connect(ctx.tenant.id, auth_info: %{})

    conn =
      send_request(
        conn,
        1,
        AlterneraProxy.H2TestClient.get_headers(ctx.authority, "/orders") ++ extra_headers
      )

    {_conn, status, body, headers} = read_response(conn, 1)
    {status, headers, body}
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  ## Recording

  defp await_exchange(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        """
        SELECT response_headers, original_response, response_text_body, rewritten_bodies
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, original, body, rewritten]]}} ->
        %{headers: headers, original: original, body: body, rewritten: rewritten}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  defp await_execution(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.Repo.query(
        "SELECT summary, success FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[summary, success]]}} ->
        {summary, success}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_execution(tenant_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  defp names(headers), do: headers |> Map.keys() |> Enum.map(&String.downcase/1)

  defp script_steps(tenant, source) do
    create_pipeline(tenant, %{
      on_send: [
        %{"plugin" => "script", "settings" => %{"language" => "lua", "source" => source}}
      ]
    })
  end

  defp content_type_of(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == "content-type", do: v
    end)
  end

  @shout ~s|return string.upper(res.body), "text/x-shout"|

  describe "H1" do
    test "a Script's second value replaces the mock's content type", ctx do
      script_steps(ctx.tenant, @shout)
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert body == ~s({"A":1})
      assert declared_length(head) == byte_size(body)
      assert [_one] = Regex.scan(~r/\r\ncontent-type: /i, head)
      assert head =~ ~r/\r\ncontent-type: text\/x-shout(\r\n|$)/i

      recorded = await_exchange(ctx.tenant.id)
      assert content_type_of(recorded.headers) == "text/x-shout"
      assert %{"headers" => original} = recorded.original
      assert content_type_of(original) == "application/json"
    end

    test "a response header step changes the mock's answer", ctx do
      response_steps(ctx.tenant, [
        %{"type" => "headers", "set" => %{"X-Rewritten" => "yes"}, "remove" => ["X-Mock"]}
      ])

      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/\r\nx-rewritten: yes/i
      refute head =~ ~r/\r\nx-mock:/i
      assert body == ~s({"a":1})

      recorded = await_exchange(ctx.tenant.id)
      assert "x-rewritten" in names(recorded.headers)
      refute "x-mock" in names(recorded.headers)
      assert %{"headers" => original} = recorded.original
      assert "x-mock" in names(original)
      refute "x-rewritten" in names(original)

      # Format 2: the request phase visited no node, so the response
      # phase's outcomes are entries of their own: the flow's pivot first,
      # then the step below it.
      {%{"steps" => [pivot, step]}, success} = await_execution(ctx.tenant.id)
      assert %{"plugin" => "continue", "phase" => "response"} = pivot
      assert %{"outcome" => "applied", "phase" => "response", "section" => "flow"} = step
      assert success
    end

    test "the response steps read the exchange and write the mock's head", ctx do
      exchange_steps(ctx.tenant)
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority, "X-Trace: t-1\r\n")
      assert head =~ ~r/\r\nx-trace-echo: t-1/i
      assert head =~ ~r/\r\nx-a: 1/i
      assert body == ~s({"a":1})
    end

    test "the response steps read the status the mock answered with", ctx do
      status_steps(ctx.tenant)
      create_mock(ctx.tenant, %{status_code: 201})

      {head, _body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/^HTTP\/1\.1 201/
      assert head =~ ~r/\r\nx-status: 201/i
    end

    test "a body step rewrites the mock's body with a new Content-Length", ctx do
      response_steps(ctx.tenant, [body_op("json_set", %{"field" => "b", "value" => "2"})])
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert body == ~s({"a":1,"b":2})
      assert declared_length(head) == byte_size(body)

      # The mock's own body is the exchange's response body; the rewritten
      # one sits beside it, as for an upstream's.
      recorded = await_exchange(ctx.tenant.id)
      assert recorded.body == ~s({"a":1})
      assert %{"response" => %{"text" => ~s({"a":1,"b":2})}} = recorded.rewritten

      {summary, true} = await_execution(ctx.tenant.id)
      assert %{"body" => %{"response" => %{"status" => "applied"}}} = summary
      # A body-only step: no response head outcome, so the body phase's is
      # an entry of its own.
      assert [%{"phase" => "response_body", "outcome" => "applied"}] = summary["steps"]
    end

    test "a mock body over the tenant's cap but under a pipeline's limit is rewritten", ctx do
      create_pipeline(ctx.tenant, %{
        response_transformations: [body_op("json_set", %{"field" => "b", "value" => "2"})],
        body_max_bytes: 64,
        over_limit: "bypass"
      })

      update_settings(ctx.tenant, %{body_transformations_enabled: true, body_inspect_max_bytes: 4})

      create_mock(ctx.tenant)

      {_head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert body == ~s({"a":1,"b":2})
    end

    test "a compressed mock body is decoded, rewritten and compressed again", ctx do
      response_steps(ctx.tenant, [body_op("append", %{"value" => "!"})])
      allow_transformations(ctx.tenant)

      create_mock(ctx.tenant, %{
        response_text_body: "hello",
        response_headers: %{"content-type" => "text/plain"},
        response_content_encoding: "gzip"
      })

      {head, body} = h1_fetch(ctx.tenant, ctx.authority, "Accept-Encoding: gzip\r\n")
      assert head =~ ~r/\r\ncontent-encoding: gzip/i
      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == "hello!"
    end

    test "body transformations off, with Refuse: the mock's response body step fails, 502",
         ctx do
      response_steps(ctx.tenant, [body_op("json_set", %{"field" => "b", "value" => "2"})])
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/^HTTP\/1.1 502/
      assert ~s({"error":{"code":") <> _ = body
    end

    test "body transformations off, with Bypass: the mock's body goes out as stored", ctx do
      create_pipeline(ctx.tenant, %{
        response_transformations: [body_op("json_set", %{"field" => "b", "value" => "2"})],
        over_limit: "bypass"
      })

      create_mock(ctx.tenant)

      assert {_head, ~s({"a":1})} = h1_fetch(ctx.tenant, ctx.authority)

      {summary, _success} = await_execution(ctx.tenant.id)

      assert %{"status" => "skipped", "reason" => "body transformations are off for this tenant"} =
               summary["body"]["response"]
    end

    test "a mock with no response steps is served unchanged", ctx do
      create_pipeline(ctx.tenant, %{
        request_transformations: [%{"type" => "headers", "set" => %{"X-Req" => "1"}}]
      })

      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/\r\nx-mock: 1/i
      assert body == ~s({"a":1})
      assert declared_length(head) == byte_size(body)

      recorded = await_exchange(ctx.tenant.id)
      assert recorded.original == nil
      assert recorded.rewritten == nil
    end
  end

  describe "H2" do
    test "body transformations off, with Refuse: the mock's response body step fails, 502",
         ctx do
      response_steps(ctx.tenant, [body_op("json_set", %{"field" => "b", "value" => "2"})])
      create_mock(ctx.tenant)

      assert {"502", _headers, ~s({"error":{"code":") <> _} = h2_fetch(ctx)
    end

    test "a Script's second value replaces the mock's content type", ctx do
      script_steps(ctx.tenant, @shout)
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {"200", headers, body} = h2_fetch(ctx)
      assert body == ~s({"A":1})
      assert header(headers, "content-type") == "text/x-shout"
      assert Enum.count(headers, fn {k, _v} -> k == "content-type" end) == 1

      recorded = await_exchange(ctx.tenant.id)
      assert content_type_of(recorded.headers) == "text/x-shout"
      assert %{"headers" => original} = recorded.original
      assert content_type_of(original) == "application/json"
    end

    test "a response header step changes the mock's answer", ctx do
      response_steps(ctx.tenant, [
        %{"type" => "headers", "set" => %{"x-rewritten" => "yes"}, "remove" => ["x-mock"]}
      ])

      create_mock(ctx.tenant)

      {"200", headers, body} = h2_fetch(ctx)
      assert header(headers, "x-rewritten") == "yes"
      assert header(headers, "x-mock") == nil
      assert body == ~s({"a":1})

      recorded = await_exchange(ctx.tenant.id)
      assert "x-rewritten" in names(recorded.headers)
      assert %{"headers" => original} = recorded.original
      assert "x-mock" in names(original)

      # The flow's pivot records an outcome first in the response phase.
      {%{"steps" => [pivot, step]}, true} = await_execution(ctx.tenant.id)
      assert %{"plugin" => "continue", "phase" => "response"} = pivot
      assert %{"outcome" => "applied", "phase" => "response"} = step
    end

    test "the response steps read the exchange and write the mock's head", ctx do
      exchange_steps(ctx.tenant)
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {"200", headers, body} = h2_fetch(ctx, [{"x-trace", "t-1"}])
      assert header(headers, "x-trace-echo") == "t-1"
      assert header(headers, "x-a") == "1"
      assert body == ~s({"a":1})
    end

    test "the response steps read the status the mock answered with", ctx do
      status_steps(ctx.tenant)
      create_mock(ctx.tenant, %{status_code: 201})

      {"201", headers, _body} = h2_fetch(ctx)
      assert header(headers, "x-status") == "201"
    end

    test "a body step rewrites the mock's body", ctx do
      response_steps(ctx.tenant, [body_op("json_set", %{"field" => "b", "value" => "2"})])
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {"200", headers, body} = h2_fetch(ctx)
      assert body == ~s({"a":1,"b":2})
      # The head carries the length of the body sent, the rewritten one.
      assert header(headers, "content-length") == Integer.to_string(byte_size(body))

      recorded = await_exchange(ctx.tenant.id)
      assert recorded.body == ~s({"a":1})
      assert %{"response" => %{"text" => ~s({"a":1,"b":2})}} = recorded.rewritten

      {summary, true} = await_execution(ctx.tenant.id)
      assert %{"body" => %{"response" => %{"status" => "applied"}}} = summary
    end

    test "a compressed mock body is decoded, rewritten and compressed again", ctx do
      response_steps(ctx.tenant, [body_op("append", %{"value" => "!"})])
      allow_transformations(ctx.tenant)

      create_mock(ctx.tenant, %{
        response_text_body: "hello",
        response_headers: %{"content-type" => "text/plain"},
        response_content_encoding: "gzip"
      })

      {"200", headers, body} = h2_fetch(ctx, [{"accept-encoding", "gzip"}])
      assert header(headers, "content-encoding") == "gzip"
      assert :zlib.gunzip(body) == "hello!"
    end

    test "a mock with no response steps is served unchanged", ctx do
      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {"200", headers, body} = h2_fetch(ctx)
      assert header(headers, "x-mock") == "1"
      assert body == ~s({"a":1})
    end
  end
end
