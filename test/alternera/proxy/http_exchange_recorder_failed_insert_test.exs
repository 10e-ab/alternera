defmodule Alternera.Proxy.HttpExchangeRecorderFailedInsertTest do
  @moduledoc """
  Never-drop (docs/design/WS_RECORDER_DROP_RETHINK.md) for the FAILURE recording path.

  `record_failed_exchange_async/6` used to end in a bare `insert_all` with only
  a `{1, _}` clause: a pool `queue_timeout` raised, a `{0, _}` was a
  CaseClauseError, and either way the row died in the function's rescue with
  one log line. Its callers are on the CONNECT path (cert generation for a
  mocked host, upstream dial), and dial failures do not trickle — an upstream
  going down fails every CONNECT to that host at once, so the rows documenting
  an outage arrive as a burst while the pool is at its most contended.

  The retry ladder itself is covered in `RecordingRetryTest`; these tests pin
  the recorder's use of it — which route it takes, and that a row never
  disappears quietly on either.
  """
  use Alternera.DataCase, async: false

  # The recorder writes through TrafficRepo from a Task it spawns; the shared
  # sandbox lets that Task use this test's connection, and lets us read the
  # rows back through the same one.
  @moduletag :use_traffic_repo

  import ExUnit.CaptureLog
  import Ecto.Query
  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.StreamBuffer
  alias Alternera.TrafficRepo

  setup do
    # The test env runs at `level: :none`, so nothing would reach capture_log.
    # Module-scoped so other files keep their own level.
    # RecordingRetry too: the lost-row lines are emitted from there now, not
    # from the recorder that called it.
    for mod <- [HttpExchangeRecorder, RecordingRetry] do
      Logger.put_module_level(mod, :warning)
    end

    on_exit(fn ->
      for mod <- [HttpExchangeRecorder, RecordingRetry] do
        Logger.delete_module_level(mod)
      end
    end)

    # Restore whatever the suite runs with (test.exs pins it off) rather than
    # assuming — a test that flips it must not leak the flip into the next one.
    buffer_enabled = Application.get_env(:alternera, :exchange_buffer_enabled, true)

    on_exit(fn ->
      Application.put_env(:alternera, :exchange_buffer_enabled, buffer_enabled)
    end)

    %{tenant: create_tenant(%{})}
  end

  describe "direct insert (ExchangeBuffer off)" do
    test "a failed exchange is recorded", %{tenant: tenant} do
      record_id = record_failure!(tenant)

      row = exchange_row(record_id)
      assert row.status_code == 502
      assert row.method == "GET"
      assert row.url == "https://api.example.com:443"
      assert row.response_text_body =~ "Failed to connect to upstream"
    end

    test "replaying the same record_id is a no-op, not a crash", %{tenant: tenant} do
      record_id = Uniq.UUID.uuid7()

      log =
        capture_log(fn ->
          record_failure!(tenant, record_id: record_id)
          record_failure!(tenant, record_id: record_id)
        end)

      # The regression: `{0, _}` from the second insert was not a clause of the
      # old `case`, so it raised CaseClauseError into the rescue below. The row
      # is idempotent now (on_conflict: :nothing), and nothing is rescued.
      refute log =~ "Failed to record failed HTTP exchange"
      assert exchange_count(record_id) == 1

      # A replay is a no-op, and a no-op must not be reported as data loss:
      # `(tenant_id, id)` is the only unique index, so the second insert's zero
      # count means the row is already there — not that it went missing.
      refute log =~ "not recorded"
      refute log =~ "no rows inserted"
    end

    test "a poison row is reported as lost instead of retried forever", %{tenant: tenant} do
      record_id = Uniq.UUID.uuid7()

      log =
        capture_log(fn ->
          # A text column that is not valid UTF-8: the server refuses it, no
          # retry could change the outcome, and nothing repairs a top-level
          # value (a bytea column holds any byte).
          record_failure!(tenant, record_id: record_id, method: "GE\x85")
        end)

      assert log =~ "direct failed-exchange insert was permanently rejected"
      assert log =~ "not recorded"
      assert exchange_count(record_id) == 0
    end

    test "bytes a jsonb column cannot hold are recorded escaped, not lost", %{tenant: tenant} do
      # A request must not be able to keep itself out of the record: F8's
      # header name, a value that ends inside a UTF-8 sequence, and a NUL in
      # a query parameter each cost the row before.
      for {field, value, stored} <- [
            {:headers, %{"x-broken\x85" => "v"}, %{"x-broken\\x85" => "v"}},
            {:headers, %{"x-a" => "caf\xE9"}, %{"x-a" => "caf\\xE9"}},
            {:query_params, %{"q" => <<"a", 0, "b">>}, %{"q" => "a\\x00b"}}
          ] do
        record_id = Uniq.UUID.uuid7()

        log =
          capture_log(fn ->
            record_failure!(tenant, [{:record_id, record_id}, {field, value}])
          end)

        assert log =~ "escaped as \\xHH"
        refute log =~ "not recorded"
        assert stored == exchange_jsonb(record_id, field)
      end
    end

    test "the recorded exchange reaches the live stream", %{tenant: tenant} do
      stream_type = Alternera.StreamTypes.http_exchanges(tenant.id)
      StreamBuffer.subscribe([stream_type], self(), [])
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      record_id = record_failure!(tenant)

      assert_receive {:stream_batch, ^stream_type, batch}, 3_000

      assert Enum.any?(batch.messages, fn
               {:new_exchange, exchange} -> exchange.id == record_id
               _ -> false
             end)
    end

    test "matching pipelines are persisted against the recorded exchange", %{tenant: tenant} do
      pipeline = Alternera.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id})

      record_id =
        record_failure!(tenant,
          record_execution: true,
          matching_pipelines: [
            %{
              id: pipeline.id,
              execution_data: %{
                pipeline_id: pipeline.id,
                request_id: "req-#{System.unique_integer([:positive])}",
                method: "GET",
                original_url: "https://api.example.com:443",
                transformed_url: "https://api.example.com:443",
                conditions_matched: true,
                summary: %{},
                execution_time_us: 12,
                success: true,
                error_message: nil
              }
            }
          ]
        )

      # save_pipeline_executions/3 spawns its own Task, so the row lands after the
      # recording task has already exited.
      assert_eventually(fn -> assert pipeline_execution_count(record_id) == 1 end, timeout: 5_000)
    end
  end

  describe "buffered insert (ExchangeBuffer on)" do
    test "the row is parked for the flusher, not inserted inline", %{tenant: tenant} do
      Application.put_env(:alternera, :exchange_buffer_enabled, true)

      # The flusher has to be ALIVE before the recorder will route to the
      # buffer — a row parked in a table nobody drains is a lost row, so the
      # recorder falls back to a direct insert when it is not. Suspending it
      # keeps the parking assertion below deterministic: the process exists,
      # but its :flush_tick stays queued until we resume it.
      start_supervised!(ExchangeBuffer)
      :sys.suspend(ExchangeBuffer)

      record_id = record_failure!(tenant)
      raw_id = Ecto.UUID.dump!(record_id)

      # Ingest writes straight to ETS with no GenServer hop.
      assert [{^raw_id, _}] = :ets.lookup(:exchange_buffer, raw_id)
      assert exchange_count(record_id) == 0

      :sys.resume(ExchangeBuffer)
      {:ok, _flushed} = ExchangeBuffer.flush()

      assert exchange_count(record_id) == 1
      assert :ets.lookup(:exchange_buffer, raw_id) == []
    end

    test "an enabled-but-absent buffer falls back to the direct insert", %{tenant: tenant} do
      # The flag alone is not a promise that the row can become durable: the
      # buffer table is owned outside the recorder's supervision island, and
      # the flusher's child spec is decided once at supervisor init. With the
      # flag on and no flusher, the row must still land — never be parked for
      # a drain that will not come.
      Application.put_env(:alternera, :exchange_buffer_enabled, true)
      refute ExchangeBuffer.available?()

      record_id = record_failure!(tenant)

      assert exchange_count(record_id) == 1
      assert :ets.lookup(:exchange_buffer, Ecto.UUID.dump!(record_id)) == []
    end

    test "the buffered exchange still reaches the live stream, with body previews", %{
      tenant: tenant
    } do
      Application.put_env(:alternera, :exchange_buffer_enabled, true)
      stream_type = Alternera.StreamTypes.http_exchanges(tenant.id)
      StreamBuffer.subscribe([stream_type], self(), [])
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      # Before the recording, so the row actually takes the buffered route
      # rather than the recorder's absent-buffer fallback.
      start_supervised!(ExchangeBuffer)

      record_id = record_failure!(tenant)
      {:ok, _flushed} = ExchangeBuffer.flush()

      assert_receive {:stream_batch, ^stream_type, batch}, 3_000

      assert {:new_exchange, exchange} =
               Enum.find(batch.messages, fn
                 {:new_exchange, e} -> e.id == record_id
                 _ -> false
               end)

      # The buffer broadcasts from the map the recorder hands it. Handing it
      # the raw exchange left every preview nil, so the monitor's live body
      # filter had nothing to match on for buffered rows.
      assert exchange.response_body_preview =~ "Failed to connect to upstream"
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  # Drive the failure recorder the way the CONNECT path does and wait for the
  # Task it spawns. Returns the exchange id.
  defp record_failure!(tenant, opts \\ []) do
    record_id = Keyword.get_lazy(opts, :record_id, &Uniq.UUID.uuid7/0)
    error = "Failed to connect to upstream api.example.com:443: :econnrefused"

    prepared_request =
      tenant
      |> prepared_request(record_id)
      |> Map.merge(Map.new(Keyword.delete(opts, :record_id)))

    prepared_request
    |> HttpExchangeRecorder.record_failed_exchange_async(error, 1_500, 502, error, "text/plain")
    |> await_recording()

    record_id
  end

  # record_failed_exchange_async/6 returns Task.start/1's `{:ok, pid}`, so the
  # recording is awaited rather than polled for.
  defp await_recording({:ok, pid}) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    # :noproc when the task finished before the monitor was set up.
    assert reason in [:normal, :noproc]
    :ok
  end

  defp prepared_request(tenant, record_id) do
    %{
      record_id: record_id,
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com:443",
      headers: %{"user-agent" => "recorder-test"},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "recorder-test",
      requested_at: DateTime.utc_now(),
      auth_method: nil,
      auth_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      client_id: nil,
      inbound_connection_id: nil,
      body: nil,
      original_body_size: nil
    }
  end

  defp exchange_row(record_id) do
    TrafficRepo.one(
      from(e in "http_exchanges",
        where: e.id == type(^record_id, :binary_id),
        select: %{
          method: e.method,
          url: e.url,
          status_code: e.status_code,
          response_text_body: e.response_text_body
        }
      )
    )
  end

  defp exchange_jsonb(record_id, field) do
    column = if field == :headers, do: :request_headers, else: field

    TrafficRepo.one(
      from(e in "http_exchanges",
        where: e.id == type(^record_id, :binary_id),
        select: field(e, ^column)
      )
    )
  end

  defp exchange_count(record_id) do
    TrafficRepo.one(
      from(e in "http_exchanges", where: e.id == type(^record_id, :binary_id), select: count())
    )
  end

  # Pipeline executions are written by Pipelines.Engine through the `:traffic_repo`
  # indirection, which the test env points at the main Repo so its spawned Task
  # writes on a sandboxed connection. That is a different pool from the
  # TrafficRepo the exchange itself rides, so the row has to be read back from
  # where it was actually written.
  defp pipeline_execution_count(exchange_id) do
    repo = Application.get_env(:alternera, :traffic_repo, TrafficRepo)

    repo.one(
      from(r in "pipeline_executions",
        where: r.exchange_id == type(^exchange_id, :binary_id),
        select: count()
      )
    )
  end
end
