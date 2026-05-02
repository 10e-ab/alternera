defmodule ReactiveProxy.Proxy.Streaming.H2StreamMap do
  @moduledoc """
  Bidirectional mapping between inbound and upstream HTTP/2 stream IDs, plus
  per-stream lifecycle tracking per RFC 7540 §5.1.

  `allocate/2` assigns the next monotonic odd integer (1, 3, 5, …) on the
  upstream side regardless of inbound stream IDs. `prune_closed/1` reaps
  closed pairs. `last_completed_inbound_id/1` returns the highest inbound
  stream ID in `:closed` state — used to set GOAWAY's `last_stream_id` on
  connection-wide fallback (FR-H-013a).

  Used by `Streaming.H2Codec`.

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  defstruct forward: %{}, inverse: %{}, states: %{}, next_upstream_id: 1

  @type lifecycle ::
          :idle
          | :open
          | :half_closed_local
          | :half_closed_remote
          | :closed

  @opaque t :: %__MODULE__{
            forward: %{pos_integer => pos_integer},
            inverse: %{pos_integer => pos_integer},
            states: %{pos_integer => lifecycle()},
            next_upstream_id: pos_integer
          }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec allocate(t(), pos_integer) :: {:ok, pos_integer, t()}
  def allocate(%__MODULE__{} = m, inbound_stream_id)
      when is_integer(inbound_stream_id) and inbound_stream_id > 0 do
    upstream_id = m.next_upstream_id

    new_state = %__MODULE__{
      m
      | forward: Map.put(m.forward, inbound_stream_id, upstream_id),
        inverse: Map.put(m.inverse, upstream_id, inbound_stream_id),
        next_upstream_id: upstream_id + 2
    }

    {:ok, upstream_id, new_state}
  end

  @spec to_upstream(t(), pos_integer) :: {:ok, pos_integer} | :error
  def to_upstream(%__MODULE__{forward: forward}, inbound_stream_id) do
    case Map.fetch(forward, inbound_stream_id) do
      {:ok, upstream_id} -> {:ok, upstream_id}
      :error -> :error
    end
  end

  @spec to_inbound(t(), pos_integer) :: {:ok, pos_integer} | :error
  def to_inbound(%__MODULE__{inverse: inverse}, upstream_stream_id) do
    case Map.fetch(inverse, upstream_stream_id) do
      {:ok, inbound_id} -> {:ok, inbound_id}
      :error -> :error
    end
  end

  @spec mark_state(t(), pos_integer, lifecycle()) :: t()
  def mark_state(%__MODULE__{states: states} = m, inbound_stream_id, new_lifecycle)
      when is_integer(inbound_stream_id) and inbound_stream_id > 0 do
    case Map.get(states, inbound_stream_id) do
      :closed when new_lifecycle != :closed ->
        raise ArgumentError,
              "invalid HTTP/2 stream lifecycle transition: :closed -> #{inspect(new_lifecycle)} for stream #{inbound_stream_id}"

      _ ->
        %__MODULE__{m | states: Map.put(states, inbound_stream_id, new_lifecycle)}
    end
  end

  @spec get_state(t(), pos_integer) :: {:ok, lifecycle()} | :error
  def get_state(%__MODULE__{states: states}, inbound_stream_id) do
    case Map.fetch(states, inbound_stream_id) do
      {:ok, state} -> {:ok, state}
      :error -> :error
    end
  end

  @spec prune_closed(t()) :: t()
  def prune_closed(%__MODULE__{} = m) do
    closed_ids =
      m.states
      |> Enum.filter(fn {_id, state} -> state == :closed end)
      |> Enum.map(&elem(&1, 0))

    Enum.reduce(closed_ids, m, fn inbound_id, %__MODULE__{} = acc ->
      upstream_id = Map.get(acc.forward, inbound_id)

      %__MODULE__{
        acc
        | forward: Map.delete(acc.forward, inbound_id),
          inverse: if(upstream_id, do: Map.delete(acc.inverse, upstream_id), else: acc.inverse),
          states: Map.delete(acc.states, inbound_id)
      }
    end)
  end

  @spec last_completed_inbound_id(t()) :: non_neg_integer
  def last_completed_inbound_id(%__MODULE__{states: states}) do
    states
    |> Enum.filter(fn {_id, state} -> state == :closed end)
    |> Enum.map(&elem(&1, 0))
    |> case do
      [] -> 0
      ids -> Enum.max(ids)
    end
  end
end
