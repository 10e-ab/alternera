defmodule AlterneraProxy.Proxy.HttpExchangeRecorderLogMetadataTest do
  @moduledoc """
  Spec 054 FR-017/FR-018: while the recorder works on an exchange, its log
  lines carry `exch_id` and `trace_id` (the exchange's trace as 32 hex, its
  own id when it started one), and both are restored afterwards, so a
  long-lived process (the `ExchangeBuffer`) never keeps them.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HttpExchangeRecorder

  @id "0192f0aa-0000-7000-8000-00000000e1d1"
  @trace "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  test "the exchange and its trace, while the work runs" do
    seen =
      HttpExchangeRecorder.with_exchange_log_metadata(@id, @trace, fn ->
        Map.take(Map.new(Logger.metadata()), [:exch_id, :trace_id])
      end)

    assert seen == %{exch_id: @id, trace_id: "4bf92f3577b34da6a3ce929d0e0e4736"}
  end

  test "an exchange that started its trace: its own id, as 32 hex" do
    seen =
      HttpExchangeRecorder.with_exchange_log_metadata(@id, nil, fn ->
        Logger.metadata()[:trace_id]
      end)

    assert seen == String.replace(@id, "-", "")
  end

  test "both keys are restored afterwards" do
    Logger.metadata(exch_id: "outer", trace_id: "outer-trace")

    HttpExchangeRecorder.with_exchange_log_metadata(@id, @trace, fn -> :ok end)

    assert Logger.metadata()[:exch_id] == "outer"
    assert Logger.metadata()[:trace_id] == "outer-trace"

    Logger.metadata(exch_id: nil, trace_id: nil)
    HttpExchangeRecorder.with_exchange_log_metadata(@id, @trace, fn -> :ok end)
    refute Keyword.has_key?(Logger.metadata(), :exch_id)
    refute Keyword.has_key?(Logger.metadata(), :trace_id)
  end

  test "restored when the work raises" do
    Logger.metadata(exch_id: nil, trace_id: nil)

    assert_raise RuntimeError, fn ->
      HttpExchangeRecorder.with_exchange_log_metadata(@id, @trace, fn -> raise "boom" end)
    end

    refute Keyword.has_key?(Logger.metadata(), :trace_id)
  end

  test "no exchange id: neither key" do
    seen =
      HttpExchangeRecorder.with_exchange_log_metadata(nil, nil, fn ->
        Keyword.take(Logger.metadata(), [:exch_id, :trace_id])
      end)

    assert seen == []
  end
end
