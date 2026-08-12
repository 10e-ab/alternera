defmodule ReactiveProxyWeb.Live.Shared.ExpansionIds do
  @moduledoc """
  Short row ids for the expanded-row URL params.

  Expanded-row state is only ever intersected against the ids currently loaded
  on the page — it never fetches a row by itself — so the URL does not need a
  whole UUID per expanded row, only enough to tell this page's rows apart. We
  carry the last 12 hex characters, which cuts a 36-character id (plus its
  separator) from 37 characters to 13.

  ## Why the suffix and not the prefix

  These ids are UUIDv7s: the leading 12 hex characters are a millisecond
  timestamp, so rows recorded in the same millisecond — the norm for
  bulk-recorded exchanges — share them. The trailing characters come from
  `rand_b` and are random. Over a 1000-row page, 48 random bits put the
  collision probability near 1e-9, and a collision would expand one extra row,
  nothing worse.

  ## The two boundaries

  Assigns and templates keep **full** ids throughout, so the usual
  `MapSet.member?(expanded, row.id)` check is unaffected. Only the edges know
  about short ids:

    * `to_param/2` shortens on the way into the URL.
    * `resolve/2` runs where the caller already pruned the set to the visible
      rows: it keeps the FULL id of every loaded row whose id — or short id —
      is in the set. Same contract as the `MapSet.intersection/2` it replaces,
      plus the short-to-full upgrade. For most pages this is enough, because
      every pass that reads the param is followed by a load before anything
      renders.
    * `upgrade/2` is the non-destructive variant. `SearchLive` needs it: it
      diffs the URL's set against the one in assigns to decide which stream rows
      to re-render, and that runs on patches that do not reload results — so
      short ids have to be matched up before the diff rather than after. It maps
      what the loaded rows account for and leaves the rest alone, so ids whose
      page has not arrived yet survive until `resolve/2` sees them.

  Values that are not UUID-shaped (the tree params carry group paths, not row
  ids) pass through every function untouched.
  """

  @short_len 12
  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  # URL-length guard shared by every expansion param: ids past this stay in the
  # tab's assigns but are not written to the URL, so a remount restores at most
  # this many expansions. It lives next to the encoding it is sized against.
  @default_max 50

  @doc """
  Shortens one id to its last #{@short_len} hex characters. Anything that is not
  a UUID is returned unchanged.
  """
  def short(id) do
    value = to_string(id)
    downcased = String.downcase(value)

    if Regex.match?(@uuid_re, downcased) do
      binary_part(downcased, byte_size(downcased) - @short_len, @short_len)
    else
      value
    end
  end

  @doc """
  Parses a comma-separated param value into a MapSet. Ids stay in whatever form
  the URL carried them; `resolve/2` or `upgrade/2` restores the full ones.
  """
  def parse(nil), do: MapSet.new()
  def parse(""), do: MapSet.new()

  def parse(value) when is_binary(value) do
    value |> String.split(",", trim: true) |> MapSet.new()
  end

  def parse(_value), do: MapSet.new()

  @doc """
  Renders a set of full ids as a param value: shortened, sorted for URL
  stability, and capped at `max` so a pathological number of expansions cannot
  blow up the URL. Returns `""` for an empty set.
  """
  def to_param(set, max \\ @default_max) do
    if MapSet.size(set) == 0 do
      ""
    else
      # Sort and cap on the FULL ids, then shorten. Sorting the short ids would
      # order by the random suffix, so which ids survive the cap would be
      # unrelated to anything the user can see; full UUIDv7s sort chronologically.
      set
      |> Enum.sort()
      |> Enum.take(max)
      |> Enum.map(&short/1)
      |> Enum.join(",")
    end
  end

  @doc """
  Keeps only the rows in `loaded_ids` that the set names, returning their FULL
  ids. Replaces `MapSet.intersection(set, loaded_ids)` at prune sites, matching
  short ids from the URL as well as full ones already in assigns.
  """
  def resolve(set, loaded_ids) do
    if MapSet.size(set) == 0 do
      MapSet.new()
    else
      for id <- loaded_ids,
          full = to_string(id),
          member?(set, full),
          into: MapSet.new(),
          do: full
    end
  end

  @doc """
  Swaps every short id the loaded rows can account for for its full id, and
  leaves everything else in place. For sites that re-read the URL param into
  assigns on every pass, where dropping ids whose page has not arrived yet
  would lose the expansion the link was restoring.
  """
  def upgrade(set, loaded_ids) do
    if MapSet.size(set) == 0 do
      set
    else
      Enum.reduce(loaded_ids, set, fn id, acc ->
        full = to_string(id)
        short = short(full)

        if short != full and MapSet.member?(acc, short) do
          acc |> MapSet.delete(short) |> MapSet.put(full)
        else
          acc
        end
      end)
    end
  end

  defp member?(set, full) do
    MapSet.member?(set, full) or MapSet.member?(set, short(full))
  end
end
