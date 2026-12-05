defmodule Alternera.MemoryQueueSource do
  @moduledoc """
  The source of `Alternera.MemoryQueuePlugin`: `Plugin.Test.MemorySource`
  with one setting more, `"max_wait_ms"`, the longest an empty receive
  waits (its capability `max_wait_ms`).

  The SDK's `MemorySource` fixes that at 1 000 ms, as a broker's long poll
  is fixed, and a runner's stop waits out the poll in flight, so a consume
  test that stops a runner, or waits for the poll after an empty one, pays
  a second each time. A test that needs neither sets it short here
  (`"max_wait_ms" => 20`); unset, the queue waits the SDK's 1 000 ms. The
  queue itself, and every function a test calls on it (`start_queue/1`,
  `push/3`, `settled/1`, …), is `MemorySource`'s.
  """

  @behaviour Alternera.Plugin.Provisional.Source

  alias Alternera.Plugin.Test.MemorySource

  @default_wait_ms 1_000

  @impl true
  def source_schema do
    MemorySource.source_schema() ++
      [
        %{
          key: "max_wait_ms",
          type: :integer,
          range: {1, @default_wait_ms},
          required: false,
          description: "The longest an empty receive waits, in ms; default #{@default_wait_ms}."
        }
      ]
  end

  @impl true
  def source_init(settings) when is_map(settings) do
    {wait, settings} = Map.pop(settings, "max_wait_ms", @default_wait_ms)

    if is_integer(wait) and wait in 1..@default_wait_ms do
      with {:ok, opts} <- MemorySource.source_init(settings),
           do: {:ok, Map.put(opts, :max_wait_ms, wait)}
    else
      {:error, ["max_wait_ms is a number of ms from 1 to #{@default_wait_ms}"]}
    end
  end

  def source_init(settings), do: MemorySource.source_init(settings)

  @impl true
  def capabilities(opts),
    do: Map.put(MemorySource.capabilities(opts), :max_wait_ms, opts.max_wait_ms)

  @impl true
  defdelegate open(opts, context), to: MemorySource

  @impl true
  defdelegate receive(session, max, wait_ms, hold_ms), to: MemorySource

  @impl true
  defdelegate settle(session, verdicts), to: MemorySource

  @impl true
  defdelegate extend(session, holds), to: MemorySource

  @impl true
  defdelegate close(session, reason), to: MemorySource
end
