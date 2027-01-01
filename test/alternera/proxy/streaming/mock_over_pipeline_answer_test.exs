defmodule Alternera.Proxy.Streaming.MockOverPipelineAnswerTest do
  @moduledoc """
  A mock with **Also answer requests a pipeline answers itself**
  (`Testing.Test.answer_over_pipeline`, spec 067 FR-057 to FR-062) answers
  in place of a pipeline's own answer on the request: the request sides of
  the matching pipelines run, the mock's answer replaces the Respond's, and
  the response sides of the pipelines outside the answering one run on it.
  A failure is never replaced, and with the switch off nothing changes.

  Through the HTTP/1.1 and HTTP/2 doors. A pipeline that answers on the
  request does so before any upstream is chosen, so the H1→H2 bridge and
  the H2→H1 translator never see such a request: the doors serve it.

  async: false — the application's recorder writes the rows, reaching the
  sandbox only in shared mode (`checkout_proxy_repos!/0`).
  """
  use ExUnit.Case, async: false

  import Alternera.H2TestClient, only: [connect: 2, send_request: 3, read_response: 2]
  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Testing.{Test, TestExecutionBuffer, TestMatcher}
  alias Alternera.TrafficRepo

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    tenant = Alternera.TestHelpers.create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
    %{tenant: tenant}
  end

  ## ── fixtures ──────────────────────────────────────────────────────────

  # The quickstart's pair: a wrapper whose response side tags the answer,
  # and the pipeline after it that answers the request itself. The
  # answering pipeline's own response side never runs on its answer.
  defp pipelines!(tenant, on_receive, extra \\ %{}) do
    pipeline!(tenant, %{
      name: "wrapper",
      priority: 10,
      continue: true,
      on_send: [set_header("X-E067", "wrapped")]
    })

    pipeline!(
      tenant,
      Map.merge(
        %{
          name: "answers",
          priority: 20,
          on_receive: on_receive,
          on_send: [set_header("X-Inner", "ran")]
        },
        extra
      )
    )
  end

  defp pipeline!(tenant, attrs) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{tenant_id: tenant.id, host_pattern: "127.0.0.1", enabled: true}, attrs)
        |> Alternera.PipelineFactory.to_flow()
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    pipeline
  end

  defp set_header(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp respond(status, body \\ "maintenance"),
    do: %{
      "id" => "respond",
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body}
    }

  defp fail, do: %{"plugin" => "fail", "settings" => %{"type" => "blocked", "message" => "no"}}

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}

  defp mock!(tenant, switch?, attrs \\ %{}) do
    create_test!(
      tenant,
      Map.merge(
        %{
          name: "maintenance mock",
          type: :mock,
          status_code: 200,
          response_text_body: ~s({"ok":1}),
          response_headers: %{"content-type" => "application/json"},
          answer_over_pipeline: switch?
        },
        attrs
      )
    )
  end

  defp spy!(tenant, assertions) do
    create_test!(tenant, %{
      name: "spy",
      type: :spy,
      status_code: 200,
      assertions: %{"combinator" => "and", "groups" => [], "assertions" => assertions}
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
            priority: 100,
            conditions: %{"1" => path_condition("/maintenance")}
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    test
  end

  defp status_is(status),
    do: %{"id" => "s", "type" => "status_code", "operator" => "equals", "value" => "#{status}"}

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  ## ── the doors ─────────────────────────────────────────────────────────

  defp h1(tenant, method \\ "GET") do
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
        "#{method} /maintenance HTTP/1.1\r\nHost: 127.0.0.1:#{unused_port()}\r\n" <>
          "Connection: close\r\n\r\n"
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

  defp h2(tenant) do
    conn = connect(tenant.id, auth_info: %{})

    conn =
      send_request(conn, 1, [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{unused_port()}"},
        {":path", "/maintenance"}
      ])

    {_conn, status, body, headers} = read_response(conn, 1)
    {"HTTP/2 " <> status, headers, body}
  end

  ## ── what was recorded ─────────────────────────────────────────────────

  defp exchange_row(tenant_id, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT id, status_code, answered_by, executed_test_id, upstream " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[id, status, answered_by, executed_test_id, upstream]]}} ->
        %{
          id: Ecto.UUID.cast!(id),
          status: status,
          answered_by: answered_by,
          executed_test_id: executed_test_id && Ecto.UUID.cast!(executed_test_id),
          upstream: upstream
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        exchange_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  # The summaries of the tenant's pipeline executions once `count` exist.
  defp summaries(tenant_id, count) do
    await_exchange_row(tenant_id)
    poll_summaries(tenant_id, count, 150)
  end

  defp poll_summaries(tenant_id, count, attempts) do
    {:ok, %{rows: rows}} =
      Alternera.Repo.query(
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    cond do
      length(rows) >= count -> Enum.map(rows, &hd/1)
      attempts > 0 -> Process.sleep(20) && poll_summaries(tenant_id, count, attempts - 1)
      true -> flunk("#{length(rows)} pipeline executions, expected #{count}")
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

  ## ── at both doors ─────────────────────────────────────────────────────

  for {door, version} <- [{:h1, "HTTP/1.1"}, {:h2, "HTTP/2"}] do
    describe "#{version}" do
      @door door

      test "switch off: the pipeline's answer stands, as today", %{tenant: tenant} do
        pipelines!(tenant, [respond(503)])
        mock!(tenant, false)

        {status_line, headers, body} = request(@door, tenant)

        assert status_line =~ " 503"
        assert body == "maintenance"
        assert header(headers, "x-e067") == "wrapped"
        refute header(headers, "x-inner")
        refute header(headers, "alternera-test-executed")

        assert %{answered_by: "pipeline", executed_test_id: nil, upstream: "not_called"} =
                 exchange_row(tenant.id)
      end

      test "switch on: the mock answers in place of the Respond, the wrapper's response side runs",
           %{tenant: tenant} do
        %{id: answering_id} = pipelines!(tenant, [respond(503)])
        mock = mock!(tenant, true)

        {status_line, headers, body} = request(@door, tenant)

        assert status_line =~ " 200"
        assert body == ~s({"ok":1})
        assert header(headers, "x-e067") == "wrapped"
        refute header(headers, "x-inner")
        assert header(headers, "alternera-test-id") == mock.id

        row = exchange_row(tenant.id)
        assert %{status: 200, answered_by: "mock", upstream: "not_called"} = row
        assert row.executed_test_id == mock.id
        assert %{type: "mock", exchange_id: exchange_id} = execution(mock.id)
        assert exchange_id == row.id

        for summary <- summaries(tenant.id, 2) do
          assert summary["answered_by"] == %{"test_id" => mock.id}

          assert summary["replaced_answer_of"] == %{
                   "pipeline_id" => answering_id,
                   "step_id" => "respond"
                 }
        end
      end

      test "a Fail step is never replaced", %{tenant: tenant} do
        pipelines!(tenant, [fail()])
        mock!(tenant, true)

        {status_line, headers, _body} = request(@door, tenant)

        refute status_line =~ " 200"
        refute header(headers, "alternera-test-executed")
        assert %{answered_by: nil, executed_test_id: nil} = exchange_row(tenant.id)
      end

      test "a request the switched mock does not match keeps the pipeline's answer",
           %{tenant: tenant} do
        pipelines!(tenant, [respond(503)])
        mock!(tenant, true, %{conditions: %{"1" => path_condition("/elsewhere")}})

        {status_line, _headers, body} = request(@door, tenant)

        assert status_line =~ " 503"
        assert body == "maintenance"
        assert %{answered_by: "pipeline"} = exchange_row(tenant.id)
      end

      test "a spy watches the mock's answer", %{tenant: tenant} do
        pipelines!(tenant, [respond(503)])
        _mock = mock!(tenant, true)
        spy = spy!(tenant, [status_is(200)])

        {_status_line, headers, _body} = request(@door, tenant)

        assert header(headers, "alternera-test-result") == "success"
        row = exchange_row(tenant.id)
        assert %{type: "spy", result: "success", exchange_id: exchange_id} = execution(spy.id)
        assert exchange_id == row.id
      end
    end
  end

  describe "HTTP/1.1, the answer's framing" do
    test "a HEAD gets the mock's head without its body", %{tenant: tenant} do
      pipelines!(tenant, [respond(503)])
      mock!(tenant, true)

      {status_line, headers, body} = h1(tenant, "HEAD")

      assert status_line =~ " 200"
      assert body == ""
      assert header(headers, "content-length") == "8"
    end
  end

  defp request(:h1, tenant), do: h1(tenant)
  defp request(:h2, tenant), do: h2(tenant)
end
