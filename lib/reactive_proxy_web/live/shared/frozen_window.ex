defmodule ReactiveProxyWeb.Live.Shared.FrozenWindow do
  @moduledoc """
  Pause state for live pages that render broadcasted data.

  Pause is expressed by a single URL parameter, `paused_at`, holding the unix
  millisecond timestamp of the moment the user hit pause. Its presence *is* the
  pause: there is no separate boolean, so a paused view can never disagree with
  the instant it is frozen at.

  The parameter does two jobs:

    * it gates live delivery — while it is set, StreamBuffer delivery is paused
      for every tenant stream and no broadcast row is inserted;

    * it anchors the query window — every list re-reads the database on remount
      (tab switch, reconnect, navigate-back), so suppressing broadcasts alone
      would still let rows recorded during the pause appear. Lists build their
      date range against `now/1` instead of `DateTime.utc_now/0`, which pins
      both ends of the window and makes the frozen view reproducible: the same
      URL yields the same rows, and pagination stops shifting under the reader.

  Every instant here reads `UUIDv7.now/0`, the clock row ids are minted from,
  not `DateTime.utc_now/0`: the windows become UUIDv7 id bounds, and a bound
  on the other clock can sit below a row recorded a moment earlier.

  Only pages whose data arrives by broadcast honour it. Search is query-driven
  and ignores the parameter entirely.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7

  @param "paused_at"

  @doc "The URL parameter key carrying the pause anchor."
  def param_key, do: @param

  @doc """
  Reads the pause anchor from URL params (or from an already-extracted value).

  Returns `nil` when absent or unparseable — an unreadable anchor means live,
  never a silently different freeze point.
  """
  def parse(%DateTime{} = at), do: at

  def parse(params) when is_map(params), do: params |> Map.get(@param) |> parse()

  def parse(value) when is_binary(value) do
    case Integer.parse(value) do
      {ms, ""} -> from_unix_ms(ms)
      _ -> nil
    end
  end

  def parse(value) when is_integer(value), do: from_unix_ms(value)
  def parse(_), do: nil

  @doc """
  Stamps a new pause anchor.

  Truncated to milliseconds because that is all the URL carries: an anchor kept
  at microsecond precision would not equal the one parsed back out of the param
  it just produced, and the resulting "changed" anchor triggers work — a reload,
  a re-render — on a pause where conceptually nothing moved.
  """
  def anchor_now, do: UUIDv7.now() |> DateTime.truncate(:millisecond)

  @doc "Serializes a pause anchor for the URL."
  def to_param(%DateTime{} = at), do: at |> DateTime.to_unix(:millisecond) |> Integer.to_string()

  @doc """
  Writes the anchor into a URL params map, or removes it to resume.
  """
  def put_param(params, nil), do: Map.delete(params, @param)
  def put_param(params, %DateTime{} = at), do: Map.put(params, @param, to_param(at))

  @doc "True when the given anchor (or params map) represents a paused view."
  def paused?(%DateTime{}), do: true
  def paused?(nil), do: false
  def paused?(params) when is_map(params), do: params |> parse() |> paused?()

  @doc """
  The reference instant a list should treat as "now".

  Passing the anchor through here is the whole of the freeze for relative
  ranges: `now - 60min .. now` becomes `paused_at - 60min .. paused_at`, so the
  window stops sliding at both ends rather than only stopping at the top.
  """
  def now(%DateTime{} = paused_at), do: paused_at
  def now(_), do: UUIDv7.now()

  @doc """
  A relative lookback as a `{from, to}` range ending at the reference instant.

  This is the shape most lists want: "the last N minutes", ending now, or
  ending at the anchor while frozen — which pins both ends in one step.
  """
  def relative_range(minutes, paused_at) do
    to = now(paused_at)
    {DateTime.add(to, -minutes, :minute), to}
  end

  @doc """
  Caps an absolute upper bound at the anchor.

  Custom ranges are already absolute, but their upper bound can sit in the
  future (e.g. "until end of day"), which would let new rows keep arriving
  inside the window while paused.
  """
  def cap(nil, %DateTime{} = paused_at), do: paused_at
  def cap(%DateTime{} = to, %DateTime{} = paused_at), do: Enum.min([to, paused_at], DateTime)
  def cap(to, _paused_at), do: to

  @doc """
  Caps a `{from, to}` range at the anchor, leaving it untouched when live.

  An entirely unset range means the caller has no window of its own (a custom
  range that failed to parse, say) and falls back to a default further down, so
  it is left alone rather than turned into an unbounded-below query.
  """
  def cap_range({nil, nil}, _paused_at), do: {nil, nil}
  def cap_range({from, to}, %DateTime{} = paused_at), do: {from, cap(to, paused_at)}
  def cap_range(range, _paused_at), do: range

  @doc """
  The largest id belonging to the frozen window.

  All recorded rows use UUIDv7 primary keys, so the anchor converts to an id
  ceiling that rides the existing `(tenant_id, id)` index.
  """
  def id_ceiling(%DateTime{} = paused_at), do: UUIDv7.upper_bound(paused_at)
  def id_ceiling(_), do: nil

  @doc """
  Widens a relative lookback so it still reaches `anchor - minutes`.

  For queries whose lower bound is computed from "now" somewhere we do not
  control — an Ash read action taking `minutes`, say — asking for the elapsed
  time on top puts the bottom of the window back where it was at the freeze.
  Pair it with `apply_ceiling/2`, which closes the top.
  """
  def extend_minutes(minutes, %DateTime{} = paused_at) do
    elapsed_seconds = UUIDv7.now() |> DateTime.diff(paused_at, :second) |> max(0)

    minutes + ceil(elapsed_seconds / 60)
  end

  def extend_minutes(minutes, _paused_at), do: minutes

  @doc """
  Closes a query's upper bound at the anchor.

  Lists whose window is open-ended ("everything newer than X") need this to
  freeze; ones that already carry a `to_date` get the same effect by capping
  that date with `cap/2` instead.
  """
  def apply_ceiling(query, %DateTime{} = paused_at) do
    ceiling = id_ceiling(paused_at)
    Ash.Query.filter(query, id <= ^ceiling)
  end

  def apply_ceiling(query, _paused_at), do: query

  @doc """
  Counts rows recorded after the anchor — the "N pending" badge.

  Derived rather than accumulated: while paused no broadcast reaches the
  LiveView to be counted, and a count read back from the anchor also survives a
  reload or a remount, which an in-memory tally does not.

  Returns 0 when live, and on error — a wrong badge is not worth failing a
  render over, so the failure is logged and swallowed.
  """
  def count_new(resource, opts) do
    paused_at = Keyword.get(opts, :paused_at)
    tenant_id = Keyword.get(opts, :tenant_id)

    with %DateTime{} <- paused_at,
         true <- not is_nil(tenant_id) do
      do_count_new(resource, id_ceiling(paused_at), tenant_id, Keyword.get(opts, :actor))
    else
      _ -> 0
    end
  end

  defp do_count_new(resource, ceiling_id, tenant_id, actor) do
    query =
      resource
      |> Ash.Query.new()
      |> Ash.Query.filter(id > ^ceiling_id)

    # No authorize? override: let the actor and the resource's policies decide,
    # the way every other count in the app does. A missing actor should fail the
    # count (and be logged below), not quietly run it unauthorized.
    case Ash.count(query, actor: actor, tenant: tenant_id) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.warning(
          "[FrozenWindow] Failed to count new #{inspect(resource)} rows since pause: #{inspect(error)}"
        )

        0
    end
  end

  defp from_unix_ms(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> dt
      {:error, _} -> nil
    end
  end
end
