defmodule AlterneraProxy.Proxy.Streaming.SpyOnLocalAnswerTest do
  @moduledoc """
  A spy watches the answer the client gets, whoever gave it: the upstream,
  a mock, or a pipeline (a Respond step on the request, a response step that
  replaces the upstream's response). Mocks and spies no longer compete for a
  request: a mock answers whenever one matches, and the spy that matches the
  request is scored on that answer. A pipeline's answer ends the request
  before any test is matched, and the spies are looked up for it there.

  Through the HTTP/1.1 and HTTP/2 doors (the reverse door, which routes by a
  site, is `test/integration/reverse_proxy_spy_on_answer_test.exs`): the
  answer carries the `alternera-proxy-test-*` lines, and the spy leaves a
  test execution linked to the exchange.

  async: false — the application's recorder writes the rows, reaching the
  sandbox only in shared mode (`checkout_proxy_repos!/0`).
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient, only: [connect: 2, send_request: 3, read_response: 2]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Testing.{Test, TestExecutionBuffer, TestMatcher}
  alias AlterneraProxy.TrafficRepo

  defmodule AnswerPlug do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "from upstream")
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)
    %{tenant: tenant}
  end

  ## ── fixtures ──────────────────────────────────────────────────────────

  defp pipeline!(tenant, sections) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{tenant_id: tenant.id, name: "answers", host_pattern: "127.0.0.1", enabled: true},
          sections
        )
        |> AlterneraProxy.PipelineFactory.to_flow()
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    pipeline
  end

  defp respond(status, body \\ "answered"),
    do: %{"plugin" => "respond", "settings" => %{"status" => status, "body" => body}}

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}

  # A spy on `/watched` whose assertions are `assertions`.
  defp spy!(tenant, assertions, priority \\ 100) do
    create_test!(tenant, %{
      name: "spy /watched",
      type: :spy,
      priority: priority,
      status_code: 200,
      assertions: %{"combinator" => "and", "groups" => [], "assertions" => assertions}
    })
  end

  defp mock!(tenant, priority \\ 100) do
    create_test!(tenant, %{
      name: "mock /watched",
      type: :mock,
      priority: priority,
      status_code: 203,
      response_text_body: "mocked",
      response_headers: %{"content-type" => "text/plain"}
    })
  end

  defp create_test!(tenant, attrs) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            enabled: true,
            conditions: %{"1" => path_condition("/watched")}
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    test
  end

  defp status_is(status),
    do: %{"id" => "s", "type" => "status_code", "operator" => "equals", "value" => "#{status}"}

  defp body_contains(text),
    do: %{"id" => "b", "type" => "response_body", "operator" => "contains", "value" => text}

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # An upstream that answers one request with 200 "from upstream".
  defp answering_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)

      :ok =
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nfrom upstream"
        )

      receive do
        :never -> :ok
      end
    end)

    port
  end

  ## ── the doors ─────────────────────────────────────────────────────────

  defp h1(tenant, port) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, listen_port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, listen_port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    opts = [tenant_id: tenant.id, upstream_scheme: :http]
    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound, opts) end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /watched HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
      )

    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    [status_line | header_lines] = String.split(head, "\r\n")

    headers =
      for line <- header_lines,
          [name, value] = String.split(line, ":", parts: 2),
          do: {String.downcase(name), String.trim(value)}

    {status_line, headers, body}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  defp h2(tenant, authority) do
    conn = connect(tenant.id, auth_info: %{})

    conn =
      send_request(conn, 1, [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", authority},
        {":path", "/watched"}
      ])

    {_conn, status, body, headers} = read_response(conn, 1)
    {status, headers, body}
  end

  ## ── what was recorded ─────────────────────────────────────────────────

  defp exchange_row(tenant_id, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT id, status_code, answered_by, executed_test_id, test_assertion_failed " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[id, status, answered_by, executed_test_id, failed]]}} ->
        %{
          id: Ecto.UUID.cast!(id),
          status: status,
          answered_by: answered_by,
          executed_test_id: executed_test_id && Ecto.UUID.cast!(executed_test_id),
          test_assertion_failed: failed
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        exchange_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  defp execution(test_id, attempts \\ 150) do
    {:ok, _flushed} = TestExecutionBuffer.flush()

    case TrafficRepo.query(
           "SELECT execution_type, execution_result, http_exchange_id " <>
             "FROM test_executions WHERE test_id = $1",
           [Ecto.UUID.dump!(test_id)]
         ) do
      {:ok, %{rows: [[type, result, exchange_id]]}} when not is_nil(exchange_id) ->
        %{type: type, result: result, exchange_id: Ecto.UUID.cast!(exchange_id)}

      _ when attempts > 0 ->
        Process.sleep(20)
        execution(test_id, attempts - 1)

      other ->
        flunk("no test execution recorded for #{test_id}: #{inspect(other)}")
    end
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> k == name && v end)
  defp header_values(headers, name), do: for({^name, v} <- headers, do: v)

  ## ── HTTP/1.1 ──────────────────────────────────────────────────────────

  describe "HTTP/1.1, a Respond step on the request" do
    test "the spy is scored on the pipeline's answer and leaves an execution",
         %{tenant: tenant} do
      pipeline!(tenant, %{on_receive: [respond(201)]})
      spy = spy!(tenant, [status_is(201)])

      {status_line, headers, body} = h1(tenant, unused_port())

      assert status_line =~ "HTTP/1.1 201"
      assert body == "answered"
      assert header(headers, "alternera-proxy-test-result") == "success"
      assert header(headers, "alternera-proxy-test-id") == spy.id

      row = exchange_row(tenant.id)
      assert %{answered_by: "pipeline", test_assertion_failed: false} = row
      assert %{type: "spy", result: "success", exchange_id: exchange_id} = execution(spy.id)
      assert exchange_id == row.id
    end

    test "a failing assertion says so on the answer, the execution and the exchange",
         %{tenant: tenant} do
      pipeline!(tenant, %{on_receive: [respond(201)]})
      spy = spy!(tenant, [status_is(200)])

      {_status_line, headers, _body} = h1(tenant, unused_port())

      assert header(headers, "alternera-proxy-test-result") == "failure"
      assert header(headers, "alternera-proxy-test-failure-reason")
      assert %{test_assertion_failed: true} = exchange_row(tenant.id)
      assert %{result: "failure"} = execution(spy.id)
    end

    test "a body assertion reads the pipeline's answer", %{tenant: tenant} do
      pipeline!(tenant, %{on_receive: [respond(201, "from the pipeline")]})
      spy = spy!(tenant, [body_contains("from the pipeline")])

      {_status_line, headers, _body} = h1(tenant, unused_port())

      assert header(headers, "alternera-proxy-test-result") == "success"
      assert %{result: "success"} = execution(spy.id)
    end

    test "a request no spy matches gets no spy lines", %{tenant: tenant} do
      pipeline!(tenant, %{on_receive: [respond(201)]})

      create_test!(tenant, %{
        name: "spy elsewhere",
        type: :spy,
        status_code: 200,
        conditions: %{"1" => path_condition("/elsewhere")},
        assertions: %{"combinator" => "and", "groups" => [], "assertions" => [status_is(201)]}
      })

      {status_line, headers, _body} = h1(tenant, unused_port())

      assert status_line =~ "HTTP/1.1 201"
      refute header(headers, "alternera-proxy-test-executed")
    end
  end

  describe "HTTP/1.1, a mock and a spy on the same request" do
    test "the mock answers whatever the priorities, the spy watches its answer",
         %{tenant: tenant} do
      mock = mock!(tenant, 100)
      spy = spy!(tenant, [status_is(203), body_contains("mocked")], 10)

      {status_line, headers, body} = h1(tenant, unused_port())

      assert status_line =~ "HTTP/1.1 203"
      assert body == "mocked"
      assert header(headers, "alternera-proxy-test-result") == "success"
      # The mock's own lines come first, the spy's after them.
      assert header_values(headers, "alternera-proxy-test-id") == [mock.id, spy.id]
      assert header_values(headers, "alternera-proxy-test-type") == ["mock", "spy"]

      row = exchange_row(tenant.id)
      assert row.executed_test_id == mock.id
      assert %{type: "spy", result: "success", exchange_id: exchange_id} = execution(spy.id)
      assert exchange_id == row.id
    end

    test "a spy that fails on the mock's answer marks the exchange", %{tenant: tenant} do
      _mock = mock!(tenant)
      spy = spy!(tenant, [status_is(200)])

      {_status_line, headers, _body} = h1(tenant, unused_port())

      assert header(headers, "alternera-proxy-test-result") == "failure"
      assert %{test_assertion_failed: true} = exchange_row(tenant.id)
      assert %{result: "failure"} = execution(spy.id)
    end
  end

  describe "HTTP/1.1, a response step that replaces the upstream's response" do
    test "the spy is scored on the answer, not on the upstream's response",
         %{tenant: tenant} do
      pipeline!(tenant, %{on_send: [respond(202)]})
      spy = spy!(tenant, [status_is(202)])

      {status_line, headers, _body} = h1(tenant, answering_upstream())

      assert status_line =~ "HTTP/1.1 202"
      assert header(headers, "alternera-proxy-test-result") == "success"
      assert %{result: "success"} = execution(spy.id)
    end
  end

  ## ── HTTP/2 ────────────────────────────────────────────────────────────

  describe "HTTP/2" do
    test "a Respond step's answer is watched by the spy", %{tenant: tenant} do
      pipeline!(tenant, %{on_receive: [respond(201)]})
      spy = spy!(tenant, [status_is(201), body_contains("answered")])

      {status, headers, body} = h2(tenant, "127.0.0.1:#{unused_port()}")

      assert status == "201"
      assert body == "answered"
      assert header(headers, "alternera-proxy-test-result") == "success"

      row = exchange_row(tenant.id)
      assert %{answered_by: "pipeline"} = row
      assert %{type: "spy", result: "success", exchange_id: exchange_id} = execution(spy.id)
      assert exchange_id == row.id
    end

    test "the mock answers, the spy of higher priority watches", %{tenant: tenant} do
      mock = mock!(tenant, 100)
      spy = spy!(tenant, [status_is(203), body_contains("mocked")], 10)

      {status, headers, body} = h2(tenant, "127.0.0.1:#{unused_port()}")

      assert status == "203"
      assert body == "mocked"
      assert header(headers, "alternera-proxy-test-result") == "success"

      row = exchange_row(tenant.id)
      assert row.executed_test_id == mock.id
      assert %{type: "spy", result: "success", exchange_id: exchange_id} = execution(spy.id)
      assert exchange_id == row.id
    end

    test "a response step's answer replaces the upstream's for the spy", %{tenant: tenant} do
      pipeline!(tenant, %{on_send: [respond(202)]})
      spy = spy!(tenant, [status_is(202)])
      port = AlterneraProxy.H2TestClient.start_bandit({AnswerPlug, []})

      {status, headers, _body} = h2(tenant, "127.0.0.1:#{port}")

      assert status == "202"
      assert header(headers, "alternera-proxy-test-result") == "success"
      assert %{result: "success"} = execution(spy.id)
    end
  end
end
