defmodule AlterneraProxy.SystemTest.RemoteTelemetry do
  @moduledoc """
  Test-side wrapper around `AlterneraProxy.Streaming.TelemetryTestRelay`.
  Attaches telemetry handlers in the running proxy node via RPC and
  collects events delivered back as messages to the calling process.

  System tests run in a BEAM separate from the proxy. Local
  `:telemetry.attach/4` cannot observe events fired in the proxy's BEAM.
  This helper bridges that gap.
  """

  alias AlterneraProxy.SystemTest.Bootstrap

  @relay AlterneraProxy.Proxy.Streaming.TelemetryTestRelay

  # Proxy OTP node — env-overridable so the 024 worktree (rp024@127.0.0.1)
  # can be targeted alongside the main checkout (alternera_proxy@127.0.0.1).
  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera_proxy@127.0.0.1"
      val -> String.to_atom(val)
    end
  end

  @doc """
  Attach a relay handler on the proxy node for the given event names.
  Events fire back to `self()` as `{:telemetry_event, event,
  measurements, metadata}`. `events` may be a single event name or a
  list of event names.
  """
  def attach(handler_id, events) do
    ensure_distributed!()
    target = self()
    events = List.wrap(events)
    :rpc.call(proxy_node(), @relay, :attach, [handler_id, events, target])
  end

  @doc "Detach the relay handler on the proxy node."
  def detach(handler_id) do
    case :rpc.call(proxy_node(), @relay, :detach, [handler_id]) do
      :ok -> :ok
      # Detach on a missing id is benign in test teardown.
      {:error, :not_found} -> :ok
      other -> other
    end
  end

  @doc """
  Drain queued telemetry events from the calling process mailbox.
  Returns a list of `{event, measurements, metadata}` tuples in
  arrival order. Waits up to `timeout` ms (default 100) per event;
  returns when no further event arrives within that window.
  """
  def drain(timeout \\ 100) do
    do_drain([], timeout)
  end

  defp do_drain(acc, timeout) do
    receive do
      {:telemetry_event, event, meas, md} ->
        do_drain([{event, meas, md} | acc], timeout)
    after
      timeout -> Enum.reverse(acc)
    end
  end

  defp ensure_distributed! do
    Bootstrap.start_distributed()

    case Node.ping(proxy_node()) do
      :pong ->
        :ok

      :pang ->
        raise """
        Cannot reach proxy node #{inspect(proxy_node())}. Start the proxy with:

            iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server
        """
    end
  end
end
