defmodule ReactiveProxy.Proxy.Http2HandlerDispatchTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Proxy.Streaming.PathSelector

  # The one thing `legacy_protocol_for_entry_point/1` logs is its catch-all
  # clause. Both tests below key off this phrase — the "unknown entry point"
  # test proves the catch-all really emits it, and the exhaustiveness test
  # proves nothing else reaches it — so a reworded warning fails loudly here
  # rather than silently disarming the exhaustiveness check.
  @catch_all_marker "unknown entry point"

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

  describe "legacy_protocol_for_entry_point/1" do
    # This is the inverse of PathSelector's own protocol → entry-point mapping,
    # and its result drives `select_streaming/3` (per-stream InspectionBuffer
    # allocation). The two halves live in different modules, so the round-trip
    # is what actually prevents them drifting apart.
    # `:http1_h2c_upgrade` is deliberately absent: PathSelector documents it as
    # "always legacy via :h2c_upgrade_deferred", so `select/3` answers
    # `:parse_reserialize` and there is no entry point to round-trip. Its
    # mapping is covered by the exhaustiveness test below.
    test "round-trips every protocol that selects a streaming entry point" do
      for protocol <- [:http2_prior_knowledge, :tls_alpn_h2, :http1] do
        assert {:streaming_forward, entry_point} =
                 PathSelector.select(protocol, nil,
                   allowed_outbound_protocols: [:h2, :h2c, :http1, :https1]
                 ),
               "expected #{inspect(protocol)} to select a streaming entry point"

        assert Http2Handler.legacy_protocol_for_entry_point(entry_point) == protocol,
               "#{inspect(protocol)} → #{inspect(entry_point)} did not map back"
      end
    end

    test "covers every entry point PathSelector.select/3 can return" do
      # The @spec on select/3 is the authority. Asserting the VALUE is only
      # half of it — the catch-all returns a plausible atom too, so a missing
      # clause would pass a value check. The absence of the catch-all's
      # warning is the real assertion: nothing here may reach the fallback.
      #
      # It has to be the catch-all's OWN phrase, not "the capture came back
      # empty". `capture_log/1` installs a VM-wide handler: it records every
      # log event from every process, not just this one's. Raising the level
      # (the test env pins `config :logger, level: :none`) opens that firehose
      # for the duration — a periodic app worker, or a process leaked by an
      # earlier test emitting a crash report, lands its line in whichever
      # window happens to be open. That made an assertion about a static
      # 4-clause mapping fail on some seeds and not others.
      Logger.put_module_level(ReactiveProxy.Proxy.Http2Handler, :warning)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxy.Proxy.Http2Handler) end)

      mapping = %{
        h1: :http1,
        h2_alpn: :tls_alpn_h2,
        h2_cleartext: :http2_prior_knowledge,
        h2_upgrade: :http1_h2c_upgrade
      }

      for {entry_point, expected} <- mapping do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert Http2Handler.legacy_protocol_for_entry_point(entry_point) == expected
          end)

        refute log =~ @catch_all_marker,
               "#{inspect(entry_point)} fell through to the catch-all instead of " <>
                 "having an explicit clause"
      end
    end

    test "an unknown entry point warns instead of silently defaulting" do
      # The test env pins `config :logger, level: :none`, which filters at the
      # source — a capture handler alone would see nothing. Raised for this
      # module only: the primary level is global.
      Logger.put_module_level(ReactiveProxy.Proxy.Http2Handler, :warning)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxy.Proxy.Http2Handler) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Http2Handler.legacy_protocol_for_entry_point(:h3_quic) ==
                   :http2_prior_knowledge
        end)

      assert log =~ @catch_all_marker
      assert log =~ ":h3_quic"
    end
  end
end
