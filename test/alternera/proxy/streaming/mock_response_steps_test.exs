defmodule Alternera.Proxy.Streaming.MockResponseStepsTest do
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
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.H2TestClient, only: [connect: 2, send_request: 3, read_response: 2]
  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.BodySpoolHelpers
  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestMatcher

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

  # The instance's ceiling on a held body (`HeldDiskBudget.body_max_bytes/0`)
  # lowered for one test, with spooling on so a hold can reach it.
  defp lower_ceiling(bytes) do
    before = Application.get_env(:alternera, :proxy, [])

    Application.put_env(
      :alternera,
      :proxy,
      Keyword.put(before, :held_body_max_bytes, bytes)
    )

    on_exit(fn -> Application.put_env(:alternera, :proxy, before) end)
    BodySpoolHelpers.spool_storage()
  end

  # A body limit of 0 holds up to the ceiling; On error answers 200, which
  # a body past the ceiling must not turn into a success.
  defp ceiling_pipeline(tenant) do
    create_pipeline(tenant, %{
      response_transformations: [body_op("append", %{"value" => "!"})],
      body_max_bytes: 0,
      over_limit: "refuse",
      on_error: [%{"plugin" => "respond", "settings" => %{"status" => "200", "body" => "ok"}}]
    })

    update_settings(tenant, %{body_transformations_enabled: true, spool_threshold_bytes: 65_536})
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

  defp dechunk(data, acc \\ []) do
    [size_line, rest] = :binary.split(data, "\r\n")
    {size, _ext} = size_line |> String.split(";") |> hd() |> Integer.parse(16)

    case size do
      0 ->
        IO.iodata_to_binary(Enum.reverse(acc))

      size ->
        <<chunk::binary-size(^size), "\r\n", rest::binary>> = rest
        dechunk(rest, [chunk | acc])
    end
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
        Alternera.H2TestClient.get_headers(ctx.authority, "/orders") ++ extra_headers
      )

    {_conn, status, body, headers} = read_response(conn, 1)
    {status, headers, body}
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  ## Recording

  defp await_exchange(tenant_id, attempts \\ 150) do
    result =
      Alternera.TrafficRepo.query(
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

  defp await_execution(tenant_id) do
    await_exchange_row(tenant_id)
    poll_execution(tenant_id, 150)
  end

  defp poll_execution(tenant_id, attempts) do
    result =
      Alternera.Repo.query(
        "SELECT summary, success FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[summary, success]]}} ->
        {summary, success}

      _ when attempts > 0 ->
        Process.sleep(20)
        poll_execution(tenant_id, attempts - 1)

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

  # The spill of this tenant's decoded mock body: the spill handler hears
  # every spool in the VM, so another test's spill is passed over.
  defp assert_decoded_spill(tenant_id) do
    assert_received {:spilled, %{tenant_id: ^tenant_id, path: path}}
    assert path =~ "-held-response-decoded"
  end

  defp gzip_mock_past_threshold(ctx) do
    response_steps(ctx.tenant, [body_op("append", %{"value" => "!"})])

    update_settings(ctx.tenant, %{
      body_transformations_enabled: true,
      body_inspect_max_bytes: 1_048_576,
      spool_threshold_bytes: 65_536
    })

    text = String.duplicate("a", 200_000)

    create_mock(ctx.tenant, %{
      response_text_body: text,
      response_headers: %{"content-type" => "text/plain"},
      response_content_encoding: "gzip"
    })

    text
  end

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

    # The rewrite holds a mock's body with the spool a codec's hold has: a
    # compressed body that inflates past the threshold decodes into a file,
    # not into memory, and the file is gone once the steps are done.
    test "a compressed mock body that inflates past the threshold decodes into a spool", ctx do
      %{scratch: scratch} = BodySpoolHelpers.spool_storage()
      text = gzip_mock_past_threshold(ctx)

      {_head, body} = h1_fetch(ctx.tenant, ctx.authority, "Accept-Encoding: gzip\r\n")
      assert :zlib.gunzip(body) == text <> "!"

      assert_decoded_spill(ctx.tenant.id)
      BodySpoolHelpers.assert_no_held_files(scratch)
    end

    # A step that changes only the content type hands back the decoded
    # body it was given, which the recording keeps: its file is released
    # all the same.
    test "a content type set on a compressed mock past the threshold leaves no held file",
         ctx do
      %{scratch: scratch} = BodySpoolHelpers.spool_storage()

      update_settings(ctx.tenant, %{
        body_transformations_enabled: true,
        body_inspect_max_bytes: 1_048_576,
        spool_threshold_bytes: 65_536
      })

      script_steps(ctx.tenant, ~s|return res.body, "text/x-same"|)
      text = String.duplicate("a", 200_000)

      create_mock(ctx.tenant, %{
        response_text_body: text,
        response_headers: %{"content-type" => "text/plain"},
        response_content_encoding: "gzip"
      })

      {head, body} = h1_fetch(ctx.tenant, ctx.authority, "Accept-Encoding: gzip\r\n")
      assert head =~ ~r/\r\ncontent-type: text\/x-same/i
      assert :zlib.gunzip(body) == text

      assert_decoded_spill(ctx.tenant.id)
      BodySpoolHelpers.assert_no_held_files(scratch)
    end

    # A pipeline whose body limit is 0 holds up to the instance's ceiling
    # when the hold spools: a mock body past the 16 MiB a hold without a
    # spool keeps in memory is still rewritten.
    test "a mock body past 16 MiB under a body limit of 0 is rewritten", ctx do
      create_pipeline(ctx.tenant, %{
        response_transformations: [body_op("append", %{"value" => "!"})],
        body_max_bytes: 0,
        over_limit: "refuse"
      })

      allow_transformations(ctx.tenant)
      text = String.duplicate("a", 16_777_216 + 1)

      create_mock(ctx.tenant, %{
        response_text_body: text,
        response_headers: %{"content-type" => "text/plain"}
      })

      {head, chunked} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/\AHTTP\/1.1 200/
      assert head =~ ~r/\r\ntransfer-encoding: chunked/i
      assert dechunk(chunked) == text <> "!"
    end

    # Past the instance's ceiling on a held body a mock's body is refused as
    # an upstream's is: 502 whatever On error answers, the body never sent.
    test "a mock body past the ceiling is answered 502, even when On error answers 200", ctx do
      lower_ceiling(100_000)
      ceiling_pipeline(ctx.tenant)
      create_mock(ctx.tenant, %{response_text_body: String.duplicate("a", 150_000)})

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/^HTTP\/1.1 502/
      assert body =~ "body_too_large"
      # A run no request id can hold: the error carries a UUID, whose hex
      # can read "aaaa" by chance.
      refute body =~ String.duplicate("a", 64)
    end

    test "a gzip mock body that decodes past the ceiling is answered 502", ctx do
      lower_ceiling(100_000)
      ceiling_pipeline(ctx.tenant)

      create_mock(ctx.tenant, %{
        response_text_body: String.duplicate("a", 150_000),
        response_headers: %{"content-type" => "text/plain"},
        response_content_encoding: "gzip"
      })

      {head, body} = h1_fetch(ctx.tenant, ctx.authority, "Accept-Encoding: gzip\r\n")
      assert head =~ ~r/^HTTP\/1.1 502/
      assert body =~ "body_too_large"
    end

    test "body transformations off, with Refuse: the mock's response body step fails, 502",
         ctx do
      response_steps(ctx.tenant, [body_op("json_set", %{"field" => "b", "value" => "2"})])
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/^HTTP\/1.1 502/
      assert ~s({"error":{"code":") <> _ = body
    end

    # The mock's hold claims from the held-bytes budget as a codec's does:
    # refused, the body is not held, and a refusing pipeline's step fails.
    test "a full held-bytes budget: the mock's refusing body step fails, 502", ctx do
      before = HeldBytesBudget.set_limit(1)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)

      create_pipeline(ctx.tenant, %{
        response_transformations: [body_op("json_set", %{"field" => "b", "value" => "2"})],
        over_limit: "refuse"
      })

      allow_transformations(ctx.tenant)
      create_mock(ctx.tenant)

      {head, body} = h1_fetch(ctx.tenant, ctx.authority)
      assert head =~ ~r/^HTTP\/1.1 502/
      assert ~s({"error":{"code":") <> _ = body

      {summary, false} = await_execution(ctx.tenant.id)
      assert inspect(summary) =~ "held-bytes budget"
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
    test "a mock body past the ceiling is answered 502, even when On error answers 200", ctx do
      lower_ceiling(100_000)
      ceiling_pipeline(ctx.tenant)
      create_mock(ctx.tenant, %{response_text_body: String.duplicate("a", 150_000)})

      assert {"502", _headers, body} = h2_fetch(ctx)
      assert body =~ "body_too_large"
    end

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

    test "a compressed mock body that inflates past the threshold decodes into a spool", ctx do
      %{scratch: scratch} = BodySpoolHelpers.spool_storage()
      text = gzip_mock_past_threshold(ctx)

      {"200", _headers, body} = h2_fetch(ctx, [{"accept-encoding", "gzip"}])
      assert :zlib.gunzip(body) == text <> "!"

      assert_decoded_spill(ctx.tenant.id)
      BodySpoolHelpers.assert_no_held_files(scratch)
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
