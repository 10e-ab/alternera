defmodule Alternera.Integration.SpyExecutionRedactionTest do
  @moduledoc """
  A matched spy or mock leaves a `test_executions` row beside the
  exchange's. What the exchange's row lost to redaction, by the tenant's
  lists or by those of a Configuration step, is not in the test's row
  either, while the upstream gets the request and the test judges it as they
  were sent.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Pipeline
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.SecureIngressTestHelpers
  alias Alternera.Testing.{Test, TestExecutionBuffer, TestMatcher}
  alias Alternera.TrafficRepo

  @redacted Alternera.DataRedactor.redacted_value()

  setup do
    tenant =
      RP.create_reverse_tenant!(%{name: "Spy redaction #{System.unique_integer([:positive])}"})

    upstream = RP.start_upstream!()
    host = RP.unique_hostname("spyredact")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    %{http_port: http_port, tls_port: tls_port} = RP.start_reverse_listeners!()
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)

    %{tenant: tenant, host: host, http_port: http_port, tls_port: tls_port, upstream: upstream}
  end

  test "by the tenant's lists", ctx do
    SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{
      redaction_enabled: true,
      redact_headers: ["x-api-key"],
      redact_query_params: ["token"]
    })

    assert_spy_stored_redacted(ctx)
  end

  test "by a Configuration step's lists while the tenant's redaction is off", ctx do
    create_redacting_pipeline(ctx)
    assert_spy_stored_redacted(ctx)
  end

  describe "a mock's row, by a Configuration step's lists" do
    setup ctx do
      create_redacting_pipeline(ctx)
      :ok
    end

    test "of an HTTP/1.1 request, without and with assertions", ctx do
      for assertions <- [[], [query("token", "token", "query-secret"), key_absent()]] do
        mock = create_test(ctx.tenant, :mock, assertions)

        request =
          "GET /watched?token=query-secret&room=1 HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
            "X-Api-Key: header-secret\r\nConnection: close\r\n\r\n"

        assert {:ok, %{status: 200}} = RP.raw_h1_request(ctx.http_port, request)
        assert_mock_stored_redacted(mock, assertions)
        delete_test(ctx.tenant, mock)
      end

      assert RP.upstream_requests(ctx.upstream) == []
    end

    # A body the mock asserts on is read before it executes: the held stream
    # takes another way to its mock than one answered on its head.
    test "of an HTTP/2 stream, on its head and with its body", ctx do
      for {method, body, assertions} <- [
            {"GET", nil, []},
            {"POST", ~s({"pin":"body-secret"}), [body_present(), key_absent()]}
          ] do
        mock = create_test(ctx.tenant, :mock, assertions)

        assert h2_status(ctx, method, "/watched?token=query-secret&room=1", body) == 200
        assert_mock_stored_redacted(mock, assertions)
        delete_test(ctx.tenant, mock)
      end

      assert RP.upstream_requests(ctx.upstream) == []
    end
  end

  defp create_redacting_pipeline(ctx) do
    SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{redaction_enabled: false})

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Alternera.PipelineFactory.to_flow(%{
        tenant_id: ctx.tenant.id,
        name: "redacts",
        host_pattern: ctx.host,
        enabled: true,
        on_receive: [
          %{
            "plugin" => "configuration",
            "settings" => %{
              "redact_headers" => ["x-api-key"],
              "redact_query_params" => ["token"],
              "redact_request_body" => [~s("pin":"[^"]+")]
            }
          }
        ]
      })
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)
  end

  defp assert_mock_stored_redacted(mock, assertions) do
    assert_eventually(
      fn ->
        {:ok, _flushed} = TestExecutionBuffer.flush()

        assert {:ok, %{rows: [[snapshot, results, conditions]]}} = stored_execution(mock)

        assert snapshot["query_string"] == "token=#{@redacted}&room=1"
        # A mock keeps the results that failed, and the row it writes with
        # them is another than the one it writes without assertions.
        if assertions != [] do
          assert [%{"assertion_id" => "key", "passed" => false}] = results["assertions"]
        end

        refute inspect([snapshot, results, conditions], limit: :infinity) =~ "-secret"
      end,
      timeout: 10_000
    )
  end

  defp stored_execution(test) do
    TrafficRepo.query(
      "SELECT request_snapshot, assertion_results, matched_conditions " <>
        "FROM test_executions WHERE test_id = $1",
      [Ecto.UUID.dump!(test.id)]
    )
  end

  defp h2_status(ctx, method, path, body) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", ctx.tls_port,
        hostname: ctx.host,
        protocols: [:http2],
        transport_opts: [verify: :verify_none]
      )

    headers = [{"x-api-key", "header-secret"}, {"content-type", "application/json"}]
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    status = await_status(conn, ref)
    Mint.HTTP.close(conn)
    status
  end

  defp await_status(conn, ref) do
    receive do
      message ->
        {:ok, conn, responses} = Mint.HTTP.stream(conn, message)

        Enum.find_value(responses, fn
          {:status, ^ref, status} -> status
          _other -> nil
        end) || await_status(conn, ref)
    after
      5_000 -> flunk("no answer on the HTTP/2 stream")
    end
  end

  defp assert_spy_stored_redacted(ctx) do
    spy = create_spy(ctx.tenant)

    request =
      "GET /watched?token=query-secret&room=1 HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
        "X-Api-Key: header-secret\r\nConnection: close\r\n\r\n"

    assert {:ok, %{status: 200, raw: raw}} = RP.raw_h1_request(ctx.http_port, request)
    # Judged on the real values: the first two assertions hold only on them.
    assert raw =~ ~r/alternera-test-result: failure\r\n/i
    assert [sent] = RP.upstream_requests(ctx.upstream)
    assert inspect(sent) =~ "token=query-secret"

    assert_eventually(
      fn ->
        {:ok, _flushed} = TestExecutionBuffer.flush()

        assert {:ok, %{rows: [[snapshot, results, conditions]]}} = stored_execution(spy)

        assert snapshot["query_string"] == "token=#{@redacted}&room=1"

        assert %{"token" => true, "key" => true, "wrong" => false, "room" => false} =
                 Map.new(results["assertions"], &{&1["assertion_id"], &1["passed"]})

        room = Enum.find(results["assertions"], &(&1["assertion_id"] == "room"))
        assert room["reason"] =~ "has value '1'"

        refute inspect([snapshot, results, conditions], limit: :infinity) =~ "-secret"
      end,
      timeout: 10_000
    )
  end

  defp create_spy(tenant) do
    create_test(tenant, :spy, [
      query("token", "token", "query-secret"),
      %{
        "id" => "key",
        "type" => "request_header",
        "header_name" => "X-Api-Key",
        "operator" => "equals",
        "value" => "header-secret"
      },
      query("wrong", "token", "another"),
      query("room", "room", "2")
    ])
  end

  defp create_test(tenant, type, assertions) do
    test =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "#{type} /watched",
        type: type,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{
          "1" => %{
            "type" => "path",
            "pattern" => "/watched",
            "operator" => "equals",
            "enabled" => true
          }
        },
        assertions: typed_assertions(type, assertions)
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    invalidate_tests(tenant)
    test
  end

  # A mock parks the assertions on its request under "request".
  defp typed_assertions(:spy, assertions), do: group(assertions)
  defp typed_assertions(:mock, []), do: %{}
  defp typed_assertions(:mock, assertions), do: %{"request" => group(assertions)}

  defp group(assertions),
    do: %{"combinator" => "and", "groups" => [], "assertions" => assertions}

  defp delete_test(tenant, test) do
    Ash.destroy!(test, authorize?: false, tenant: tenant.id)
    invalidate_tests(tenant)
  end

  defp invalidate_tests(tenant) do
    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  # Fails on the request, and its reason quotes the header.
  defp key_absent do
    %{
      "id" => "key",
      "type" => "request_header",
      "header_name" => "X-Api-Key",
      "operator" => "absent"
    }
  end

  defp body_present do
    %{"id" => "body", "type" => "request_body", "operator" => "contains", "value" => "pin"}
  end

  defp query(id, name, value) do
    %{
      "id" => id,
      "type" => "request_query",
      "param_name" => name,
      "operator" => "equals",
      "value" => value
    }
  end
end
