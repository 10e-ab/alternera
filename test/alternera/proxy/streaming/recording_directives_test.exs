defmodule Alternera.Proxy.Streaming.RecordingDirectivesTest do
  @moduledoc """
  What a matched Configuration step's recording and redaction keys do where
  the exchange is recorded (`Streaming.Recording`, the recorder behind it):

    * `record_exchange: false` keeps a served exchange out of the table and
      off the monitor, still counted as served, never counted against the
      rate limit; a terminated exchange is recorded anyway;
    * `record_execution` decides ahead of the compiled set's option;
    * `response_decompression` decides ahead of the tenant's setting;
    * the four redaction lists add to the tenant's, whether its redaction is
      on or not, body patterns by side.

  The directives reach the recording two ways, as the doors pass them: on
  `start_stream/1` (`:directives`, what the pending row and the capture
  decide on) and on the emit ctx's metadata (final once the pipelines ran).
  """
  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.PassthroughStatsCollector
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.SettingsCache
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.TrafficRepo

  @moduletag :use_traffic_repo

  @marker "[REDACTED]"

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: false,
        redact_headers: ["authorization"],
        redact_query_params: [],
        redact_body_patterns: []
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp acc(opts \\ []) do
    Recording.start_stream(
      Keyword.merge(
        [
          record_id: Uniq.UUID.uuid7(),
          request_headers: [
            {":method", "POST"},
            {":scheme", "https"},
            {":authority", "upstream.test"},
            {":path", "/login?sig=s1&page=2"},
            {"authorization", "Bearer a"},
            {"x-api-key", "k1"},
            {"content-type", "application/json"}
          ]
        ],
        opts
      )
    )
  end

  defp ctx(tenant, directives, extra \\ %{}) do
    Map.merge(
      %{
        tenant_id: tenant.id,
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/1.1",
        metadata: %ExchangeMetadata{directives: directives}
      },
      extra
    )
  end

  defp served(acc, body \\ "ok") do
    acc
    |> Recording.capture_response_headers([
      {":status", "200"},
      {"content-type", "application/json"},
      {"x-api-key", "k2"}
    ])
    |> Recording.capture_response_data(body)
  end

  defp row(record_id, attempts \\ 100) do
    case TrafficRepo.query(
           """
           SELECT url, request_headers, query_params, response_headers,
                  request_text_body, response_text_body, response_binary_body,
                  response_body_decompressed
           FROM http_exchanges WHERE id = $1
           """,
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [[url, req_h, query, resp_h, req_b, resp_b, resp_bin, decompressed]]}} ->
        %{
          url: url,
          request_headers: req_h,
          query_params: query,
          response_headers: resp_h,
          request_body: req_b,
          response_body: resp_b,
          response_binary_body: resp_bin,
          decompressed: decompressed
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        row(record_id, attempts - 1)

      other ->
        flunk("no exchange row for #{record_id}: #{inspect(other)}")
    end
  end

  defp attach_total_request(tenant) do
    test_pid = self()
    tenant_id = tenant.id
    handler = {:directives_total, System.unique_integer()}

    # Telemetry is global and a handler that raises is detached for good:
    # another test's event is ignored here, never a clause that does not match.
    :telemetry.attach(
      handler,
      [:alternera, :hot_path, :total_request],
      fn _event, _measurements, metadata, _ ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, :served)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  describe "record_exchange: false" do
    test "a served exchange is not recorded but is counted as served", %{tenant: tenant} do
      attach_total_request(tenant)
      acc = acc() |> served()

      assert :noop = Recording.emit(acc, ctx(tenant, %{record_exchange: false}))
      assert_receive :served

      Process.sleep(100)

      assert {:ok, %{rows: []}} =
               TrafficRepo.query("SELECT id FROM http_exchanges WHERE id = $1", [
                 Ecto.UUID.dump!(acc.record_id)
               ])

      stats = PassthroughStatsCollector.get_current_stats(tenant.id)
      assert (get_in(stats, [:http, :reasons, "rate_limited_http"]) || 0) == 0
    end

    test "a terminated exchange is recorded anyway", %{tenant: tenant} do
      acc = acc()

      assert {:ok, _view} =
               Recording.emit(
                 acc,
                 ctx(tenant, %{record_exchange: false}, %{
                   termination: {:client_aborted, :inbound_closed}
                 })
               )

      assert %{url: _} = row(acc.record_id)
    end

    test "true, or no directive, records as before", %{tenant: tenant} do
      acc = acc() |> served()
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, %{record_exchange: true}))
      assert %{url: _} = row(acc.record_id)
    end
  end

  describe "a draft call that something leaves out" do
    test "keeps its heads and no copy of a body, and gives no view to mock from", ctx do
      %{tenant: tenant} = ctx
      acc = acc() |> served("secret body")

      pipeline = %{
        id: Uniq.UUID.uuid7(),
        name: "Orders",
        execution_data: %{"steps" => [%{"output" => "secret body"}]}
      }

      ctx =
        ctx(tenant, %{record_exchange: false, record_execution: true}, %{
          draft: %{
            ran: "draft",
            request_id: "r",
            reference: "r",
            base: "saved",
            token_id: Uniq.UUID.uuid7(),
            refused: nil
          }
        })

      meta = %{
        ctx.metadata
        | rewritten_bodies: %{response: %{body: "secret body", content_type: "text/plain"}},
          pipelines: [pipeline]
      }

      assert :noop = Recording.emit(acc, %{ctx | metadata: meta})
      assert %{response_body: nil, response_binary_body: nil} = row(acc.record_id)

      assert %{rows: [[json]]} =
               TrafficRepo.query!(
                 "SELECT row_to_json(e)::text FROM http_exchanges e WHERE id = $1",
                 [Ecto.UUID.dump!(acc.record_id)]
               )

      refute json =~ "secret body"

      assert %{rows: []} =
               TrafficRepo.query!(
                 "SELECT id FROM pipeline_executions WHERE exchange_id = $1",
                 [Ecto.UUID.dump!(acc.record_id)]
               )
    end
  end

  describe "the pending row" do
    setup %{tenant: tenant} do
      {:ok, pid} = StreamBuffer.start_test_instance(self())

      on_exit(fn ->
        try do
          if Process.alive?(pid), do: GenServer.stop(pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end
      end)

      stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
      StreamBuffer.subscribe([stream], self())
      %{stream: stream}
    end

    test "is not shown when the head's directives turn recording off", %{
      tenant: tenant,
      stream: stream
    } do
      acc = acc(directives: %{record_exchange: false})
      assert :ok = Recording.emit_pending(acc, ctx(tenant, %{}))
      refute_receive {:stream_batch, ^stream, _batch}, 300
    end

    test "is dropped when the final directives turn recording off", %{
      tenant: tenant,
      stream: stream
    } do
      acc = acc()
      assert :ok = Recording.emit_pending(acc, ctx(tenant, %{}))
      assert_receive {:stream_batch, ^stream, %{messages: pending}}, 2_000
      assert Enum.any?(pending, &match?({:new_request, %{id: id}} when id == acc.record_id, &1))

      assert :noop = acc |> served() |> Recording.emit(ctx(tenant, %{record_exchange: false}))

      id = acc.record_id
      assert_receive {:stream_batch, ^stream, %{messages: messages}}, 2_000
      assert {:drop_pending_exchange, id} in messages
    end

    test "is redacted with the head's directives", %{tenant: tenant, stream: stream} do
      acc = acc(directives: %{redact_headers: ["x-api-key"], redact_query_params: ["sig"]})
      assert :ok = Recording.emit_pending(acc, ctx(tenant, %{}))
      assert_receive {:stream_batch, ^stream, %{messages: messages}}, 2_000

      {:new_request, pending} = Enum.find(messages, &match?({:new_request, _}, &1))
      assert pending.request_headers["x-api-key"] == @marker
      assert pending.request_headers["authorization"] == "Bearer a"
      assert pending.query_params["sig"] == @marker
      assert pending.query_params["page"] == "2"
    end
  end

  describe "record_execution" do
    test "decides ahead of the compiled set's option" do
      off = %ExchangeMetadata{record_execution: true, directives: %{record_execution: false}}
      on = %ExchangeMetadata{record_execution: false, directives: %{record_execution: true}}
      unset = %ExchangeMetadata{record_execution: true, directives: %{}}

      assert Recording.exchange_fields(off).record_execution == false
      assert Recording.exchange_fields(on).record_execution == true
      assert Recording.exchange_fields(unset).record_execution == true
    end
  end

  describe "response_decompression" do
    defp gzip_acc(tenant, directives) do
      plain = ~s({"items":[) <> String.duplicate(~s({"k":"value"},), 400) <> ~s(]})

      acc =
        acc(
          on_overflow: :truncate,
          threshold: 256,
          tenant_id: tenant.id,
          url: "https://upstream.test/login",
          directives: directives
        )
        |> Recording.capture_response_headers([
          {":status", "200"},
          {"content-type", "application/json"},
          {"content-encoding", "gzip"}
        ])
        |> Recording.capture_response_data(:zlib.gzip(plain))

      {acc, plain}
    end

    test "false stores the compressed body although the tenant decompresses", %{tenant: tenant} do
      {acc, _plain} = gzip_acc(tenant, %{response_decompression: false})
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, %{response_decompression: false}))

      row = row(acc.record_id)
      assert row.decompressed == false
      refute is_binary(row.response_body) and row.response_body =~ "items"
    end

    test "true decompresses although the tenant does not", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{enable_response_decompression: false},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)
      |> then(&SettingsCache.update_tenant_settings_sync(tenant.id, &1))

      {acc, _plain} = gzip_acc(tenant, %{response_decompression: true})
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, %{response_decompression: true}))

      row = row(acc.record_id)
      assert row.decompressed == true
      assert row.response_body =~ "items"
    end
  end

  describe "redaction" do
    test "a step's names apply with the tenant's redaction off", %{tenant: tenant} do
      acc = acc() |> served()

      directives = %{redact_headers: ["x-api-key"], redact_query_params: ["sig"]}
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, directives))

      row = row(acc.record_id)
      assert row.request_headers["x-api-key"] == @marker
      assert row.response_headers["x-api-key"] == @marker
      # The tenant's own list stays off.
      assert row.request_headers["authorization"] == "Bearer a"
      assert row.query_params["sig"] == @marker
      assert row.query_params["page"] == "2"
      refute row.url =~ "s1"
    end

    test "and add to the tenant's when it is on", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{redaction_enabled: true}, authorize?: false)
      |> Ash.update!(authorize?: false)
      |> then(&SettingsCache.update_tenant_settings_sync(tenant.id, &1))

      acc = acc() |> served()
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, %{redact_headers: ["x-api-key"]}))

      row = row(acc.record_id)
      assert row.request_headers["x-api-key"] == @marker
      assert row.request_headers["authorization"] == @marker
    end

    # `Recording` redacts them and the recorder does not go through them again.
    test "the tenant's own list applies to the response headers", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{redaction_enabled: true, redact_headers: ["x-api-key"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)
      |> then(&SettingsCache.update_tenant_settings_sync(tenant.id, &1))

      acc = acc() |> served()
      assert {:ok, view} = Recording.emit(acc, ctx(tenant, %{}))

      assert view.response_headers["x-api-key"] == @marker
      assert row(acc.record_id).response_headers["x-api-key"] == @marker
    end

    test "body patterns apply by side", %{tenant: tenant} do
      body = ~s({"user":"u","password":"p1"})
      pattern = ~S("password"\s*:\s*"[^"]*")

      acc =
        acc(on_overflow: :truncate, tenant_id: tenant.id, url: "https://upstream.test/login")
        |> Recording.capture_request_data(body)
        |> served(body)

      assert {:ok, _} = Recording.emit(acc, ctx(tenant, %{redact_request_body: [pattern]}))

      row = row(acc.record_id)
      refute row.request_body =~ "p1"
      assert row.request_body =~ @marker
      assert row.response_body =~ "p1"
    end

    test "both sides when both lists name the pattern", %{tenant: tenant} do
      body = ~s({"password":"p1"})
      pattern = ~S("password"\s*:\s*"[^"]*")

      acc =
        acc(on_overflow: :truncate, tenant_id: tenant.id, url: "https://upstream.test/login")
        |> Recording.capture_request_data(body)
        |> served(body)

      directives = %{redact_request_body: [pattern], redact_response_body: [pattern]}
      assert {:ok, _} = Recording.emit(acc, ctx(tenant, directives))

      row = row(acc.record_id)
      refute row.request_body =~ "p1"
      refute row.response_body =~ "p1"
    end
  end
end
