defmodule Alternera.Proxy.Streaming.H2ResponseTrailerStepsTest do
  @moduledoc """
  A pipeline's response steps run on the H2 codec's final response head,
  never on the upstream's trailers: the trailers reach the client as the
  upstream sent them, the recorded `original_response` is the upstream's
  head, and the execution records the head run's outcome.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import Alternera.H2TestClient
  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.TrafficRepo

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    tenant = Alternera.TestHelpers.create_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "set a response header",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      response_transformations: [
        %{"type" => "headers", "set" => %{"x-foo" => "1"}, "remove" => ["x-upstream"]}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    authority =
      start_raw_upstream(fn _request ->
        [
          {:headers,
           [{":status", "200"}, {"content-type", "application/grpc"}, {"x-upstream", "yes"}],
           false},
          {:data, "payload", false},
          {:headers, [{"grpc-status", "0"}], true}
        ]
      end)

    {:ok, tenant: tenant, authority: authority}
  end

  # The head, the body and the trailers of `sid`'s response.
  defp read_with_trailers(conn, sid) do
    {{:headers, ^sid, false, true, block}, conn} = recv_content_frame(conn)
    {:ok, head, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    read_rest(%{conn | hpack: hpack}, sid, head, "")
  end

  defp read_rest(conn, sid, head, body) do
    case recv_content_frame(conn) do
      {{:data, ^sid, false, payload, _}, conn} ->
        read_rest(conn, sid, head, body <> payload)

      {{:headers, ^sid, true, true, block}, conn} ->
        {:ok, trailers, _hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        {head, body, trailers}

      {other, _conn} ->
        flunk("unexpected frame before the trailers: #{inspect(other)}")
    end
  end

  defp await_exchange(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        """
        SELECT response_headers, original_response
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, original]]}} when not is_nil(original) ->
        %{headers: headers, original: original}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange with an original response: #{inspect(other)}")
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

  defp names(headers) when is_map(headers),
    do: headers |> Map.keys() |> Enum.map(&String.downcase/1)

  test "the response steps run on the head, not on the trailers", ctx do
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers(ctx.authority, "/call"))
    {head, body, trailers} = read_with_trailers(conn, 1)

    assert {":status", "200"} in head
    assert {"x-foo", "1"} in head
    refute List.keymember?(head, "x-upstream", 0)
    assert body == "payload"
    assert trailers == [{"grpc-status", "0"}]

    recorded = await_exchange(ctx.tenant.id)
    assert "x-foo" in names(recorded.headers)
    assert %{"headers" => original} = recorded.original
    assert "x-upstream" in names(original)
    assert "content-type" in names(original)
    refute "grpc-status" in names(original)
    refute "x-foo" in names(original)

    # The pivot's outcome (the status that came back), then one step with
    # one response outcome (an entry of its own: the request phase visited
    # no node), and the execution succeeded.
    {%{"steps" => [pivot, step]}, true} = await_execution(ctx.tenant.id)

    assert %{"outcome" => "applied", "phase" => "response", "summary" => %{"status" => 200}} =
             pivot

    assert %{
             "outcome" => "applied",
             "phase" => "response",
             "section" => "flow",
             "side" => "response"
           } = step
  end
end
