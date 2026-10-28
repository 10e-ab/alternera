defmodule AlterneraProxy.Proxy.Streaming.TelemetryTestRelay do
  @moduledoc """
  Telemetry handler that relays events to a target PID — typically a
  remote process running in the system test BEAM.

  System tests live in a separate BEAM from the proxy server. Local
  `:telemetry.attach/4` calls in the test BEAM can't observe events
  fired in the proxy's BEAM. This module is invoked via `:rpc.call/4`
  from the test side so the handler attaches inside the proxy node;
  events are forwarded back as `{:telemetry_event, event, measurements,
  metadata}` messages to the test process.

  Module-qualified handler (`&__MODULE__.handler/4`) avoids the
  performance warning telemetry emits for local closures, and keeps the
  handler resolvable across nodes.
  """

  @doc """
  Attach a relay handler for `events`, forwarding each event to
  `target_pid` as `{:telemetry_event, event, measurements, metadata}`.
  """
  @spec attach(:telemetry.handler_id(), [:telemetry.event_name()], pid()) :: :ok | {:error, term}
  def attach(handler_id, events, target_pid) when is_pid(target_pid) do
    :telemetry.attach_many(handler_id, events, &__MODULE__.handler/4, target_pid)
  end

  @doc "Detach the relay handler with the given id."
  @spec detach(:telemetry.handler_id()) :: :ok | {:error, :not_found}
  def detach(handler_id) do
    :telemetry.detach(handler_id)
  end

  @doc false
  def handler(event, measurements, metadata, target_pid) when is_pid(target_pid) do
    send(target_pid, {:telemetry_event, event, measurements, metadata})
    :ok
  end
end
