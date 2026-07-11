defmodule ReactiveProxy.Proxy.Http2HandlerDispatchTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Proxy.Streaming.PathSelector

  defp attach(events) do
    parent = self()
    handler_id = {:http2_dispatch_test, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      events,
      fn name, measurements, metadata, _config ->
        send(parent, {:telemetry_event, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "dispatch entry point" do
    test "exposes a public dispatcher that consults PathSelector and branches on the result" do
      # Contract: an internal-or-public function chooses between the streaming
      # forward path and the existing GenServer path. The function name in the
      # contract is `dispatch_streaming_or_handle/3`. Until it lands,
      # function_exported?/3 returns false.
      assert function_exported?(Http2Handler, :dispatch_streaming_or_handle, 3)
    end
  end

  # Two `@tag :pending` flunk-placeholders previously stood here for the
  # byte-faithful and parse-reserialize dispatch scenarios. Both are now
  # covered end-to-end (byte-faithful H2 by the streaming holder + its
  # system tests; parse-reserialize by http2_handler_test), so the TODO
  # markers were removed rather than left as perpetual failures.

  describe "telemetry observability" do
    test "dispatch decision is observable via [:reactive_proxy, :path_selector, :decision]" do
      attach([[:reactive_proxy, :path_selector, :decision]])

      # Even without driving Http2Handler, this confirms the telemetry surface
      # is intact and can be observed once T042+T044 land.
      PathSelector.select(:tls_alpn_h2, nil, allowed_outbound_protocols: [:h2])

      assert_receive {:telemetry_event, [:reactive_proxy, :path_selector, :decision],
                      _measurements, metadata},
                     200

      # T012 already asserts this metadata key. We re-assert here because
      # this test owns the dispatcher's view of it.
      assert metadata[:entry_point] == :h2_alpn
    end
  end
end
