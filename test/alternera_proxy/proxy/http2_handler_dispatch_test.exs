defmodule AlterneraProxy.Proxy.Http2HandlerDispatchTest do
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.PathSelector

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

  # Two `@tag :pending` flunk-placeholders previously stood here for the
  # byte-faithful and parse-reserialize dispatch scenarios. Both are now
  # covered end-to-end (byte-faithful H2 by the streaming holder + its
  # system tests; parse-reserialize by http2_handler_test), so the TODO
  # markers were removed rather than left as perpetual failures.

  describe "telemetry observability" do
    test "dispatch decision is observable via [:alternera_proxy, :path_selector, :decision]" do
      attach([[:alternera_proxy, :path_selector, :decision]])

      # Even without driving Http2Handler, this confirms the telemetry surface
      # is intact and can be observed once T042+T044 land.
      PathSelector.select(:tls_alpn_h2, nil, allowed_outbound_protocols: [:h2])

      assert_receive {:telemetry_event, [:alternera_proxy, :path_selector, :decision],
                      _measurements, metadata},
                     200

      # T012 already asserts this metadata key. We re-assert here because
      # this test owns the dispatcher's view of it.
      assert metadata[:entry_point] == :h2_alpn
    end
  end
end
