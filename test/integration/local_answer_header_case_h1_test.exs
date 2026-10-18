defmodule ReactiveProxy.Integration.LocalAnswerHeaderCaseH1Test do
  @moduledoc """
  An answer the proxy makes itself on HTTP/1.1, a pipeline's Respond step
  or a mock, sends each header name as its author wrote it and records it
  that way: the proxy never changes a header's case. The framing headers a
  mock carries are dropped in any case, since the proxy frames the answer.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use ReactiveProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.ReverseProxyTestHelpers
  import ReactiveProxy.TestHelpers, only: [assert_eventually: 1]

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Testing.Test, as: MockTest
  alias ReactiveProxy.Testing.TestMatcher
  alias ReactiveProxy.TrafficRepo

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("hcase")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    %{http_port: listeners.http_port, tenant: tenant, host: host, upstream: upstream}
  end

  # The response head's header names, as they came over the wire.
  defp names(%{raw: raw}) do
    {_status_line, headers} = parse_h1_head(raw)
    Enum.map(headers, fn {name, _value} -> name end)
  end

  defp get(ctx, path, method \\ "GET") do
    {:ok, response} =
      raw_h1_request(
        ctx.http_port,
        "#{method} #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
      )

    response
  end

  defp recorded_headers(tenant_id, path) do
    sql =
      "SELECT response_headers::text FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> path]) do
      {:ok, %{rows: [[headers] | _]}} -> headers
      _none -> nil
    end
  end

  test "a Respond step's header names go out and are recorded as written", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "answers",
      host_pattern: ctx.host,
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/answer"}],
      flow: [
        %{
          "plugin" => "respond",
          "settings" => %{
            "status" => 405,
            "headers" => [
              %{"name" => "Allow", "value" => "GET"},
              %{"name" => "X-Request-Source", "value" => "pipeline"}
            ],
            "body" => "no",
            "content_type" => "text/plain"
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)

    response = get(ctx, "/answer", "DELETE")

    assert response.status == 405
    assert "Allow" in names(response)
    assert "X-Request-Source" in names(response)
    # The content type the step names, under the name the proxy writes.
    assert "Content-Type" in names(response)
    refute "allow" in names(response)

    assert_eventually(fn ->
      recorded = recorded_headers(ctx.tenant.id, "/answer")
      assert is_binary(recorded), "the exchange is not recorded yet"
      assert recorded =~ ~s("Allow")
      assert recorded =~ ~s("X-Request-Source")
    end)
  end

  test "a mock's header names go out as written; its framing headers are dropped in any case",
       ctx do
    {:ok, _mock} =
      MockTest
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "case mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{
            "type" => "host",
            "value" => ctx.host,
            "operator" => "equals",
            "enabled" => true
          },
          "2" => %{
            "type" => "path",
            "pattern" => "/mocked",
            "operator" => "equals",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: "mocked",
        response_headers: %{
          "Content-Type" => "text/plain",
          "X-Mock-Origin" => "case",
          "Content-Length" => "999",
          "Connection" => "upgrade"
        }
      })
      |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)

    response = get(ctx, "/mocked")
    names = names(response)
    {_status_line, headers} = parse_h1_head(response.raw)

    assert response.status == 200
    assert response.body == "mocked"
    assert "X-Mock-Origin" in names
    assert "Content-Type" in names
    # The proxy's own framing and Connection, once each, never the mock's
    # values. Compare the header values, not the raw response: other headers
    # (a timestamp's microseconds) can contain "999".
    assert [{_, "6"}] =
             Enum.filter(headers, fn {n, _} -> String.downcase(n) == "content-length" end)

    assert [{_, connection}] =
             Enum.filter(headers, fn {n, _} -> String.downcase(n) == "connection" end)

    refute connection =~ ~r/upgrade/i
    assert upstream_connection_count(ctx.upstream) == 0
  end
end
