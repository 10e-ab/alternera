defmodule Alternera.Plugins.Script.JsonEdits do
  @moduledoc false
  # What a script changed in its own body's `json` table (`req.json` /
  # `res.json`, `Script.Lua`), as edits of the body's document
  # (`Plugin.JsonDoc`): the values it changed, the keys it added or
  # removed, the elements it dropped from the end of an array. Everything
  # else keeps its bytes, whitespace and number spellings included, and a
  # body held in a file is never read whole for it.
  #
  # The comparison follows the table down from the root. A table is
  # unchanged when it is still the lazy table over the very span it had
  # (never touched, `Lua.lazy_entry/2`); a table built from the document
  # (`Lua.origin/2`) is compared with its span: one built a level at a
  # time member by member (each member against its own span, which the
  # document walk gives again), one built from its text read whole as a
  # unit (its text as `json.encode` writes it against the span's, so a
  # value read and written back unchanged is no change), and a large array
  # built an element at a time (`Lua.origin/2`'s `:partial`) element by
  # element for the elements it built, the rest untouched. A table that is
  # anywhere else than where it came from (moved, `t[2] = t[1]`, a table
  # of the other message) is written at its new place: the untouched one
  # as the bytes of its span, any other encoded. The comparison goes by
  # the table, never by the slot, so an alias is never mistaken for an
  # untouched value.
  #
  # A document cannot grow an array in place, and an edit walks the
  # document from its root, so an array that grew, one with more than
  # `@max_array_edits` edits, and a body with more than `@max_edits` in
  # all are written whole instead (`raw/3`): the untouched parts as their
  # bytes, which reads them. A root that changed kind, or more edits than
  # that, gives `{:whole, text}`, the new body.

  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugins.Script.Lua

  @max_array_edits 256
  @max_edits 4_096

  @type edit :: {:put_raw, [String.t()], iodata()} | {:remove, [String.t()]}

  @doc """
  The edits that bring `side`'s document to the table `root`, in the order
  they apply: `{:edits, edits}` (empty when nothing changed), or
  `{:whole, text}`. Encoding a changed value raises `ArgumentError` and
  throws `{:too_large, cap}` as `json.encode` does, within `budget`.
  """
  @spec edits(tuple(), :req | :res, tuple(), Lua.markers(), non_neg_integer()) ::
          {:edits, [edit()]} | {:whole, binary()}
  def edits(root, side, st, markers, budget) do
    doc = Lua.json_doc(st, side)
    {:ok, span} = JsonDoc.locate(doc, [])
    ctx = %{st: st, markers: markers, budget: budget, side: side, doc: doc}

    JsonDoc.reading(doc, fn ->
      case diff(root, span, [], ctx) do
        edits when length(edits) > @max_edits -> {:whole, whole(root, span, ctx)}
        edits -> {:edits, edits}
      end
    end)
  catch
    {:whole_root, ctx_root} -> {:whole, whole(ctx_root.root, ctx_root.span, ctx_root.ctx)}
  end

  @doc """
  `edits` applied to `doc` in order. Each walks the document from its root
  and writes its text again, so this runs where the script does, within its
  time and memory.
  """
  @spec apply_edits(JsonDoc.t(), [edit()]) :: {:ok, JsonDoc.t()} | {:error, term()}
  def apply_edits(doc, edits) do
    Enum.reduce_while(edits, {:ok, doc}, fn edit, {:ok, doc} ->
      case apply_edit(doc, edit) do
        {:ok, doc} -> {:cont, {:ok, doc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp apply_edit(doc, {:put_raw, segments, raw}), do: JsonDoc.put_raw(doc, segments, raw)
  defp apply_edit(doc, {:remove, segments}), do: JsonDoc.remove(doc, segments)

  defp whole(root, span, ctx),
    do: JsonDoc.reading(ctx.doc, fn -> root |> raw(span, ctx) |> IO.iodata_to_binary() end)

  # The edits for `value` at `path`, where the document has the value at
  # `span`.
  defp diff({:tref, _index} = tref, span, path, ctx) do
    %{markers: markers, side: side} = ctx

    cond do
      tref == markers.null ->
        scalar_diff(tref, span, path, ctx)

      entry = Lua.lazy_entry(ctx.st, tref) ->
        case entry do
          {:doc, ^side, start, length} when {start, length} == span -> []
          _elsewhere -> put(path, moved(tref, entry, ctx), span, ctx)
        end

      origin = same_origin(tref, span, ctx) ->
        case origin do
          :level -> level_diff(tref, span, path, ctx)
          :text -> text_diff(tref, span, path, ctx)
          :partial -> partial_diff(tref, span, path, ctx)
        end

      true ->
        put(path, encode(tref, ctx), span, ctx)
    end
  end

  defp diff(value, span, path, ctx), do: scalar_diff(value, span, path, ctx)

  # How the table was built from this very span, or nil.
  defp same_origin(tref, {start, length}, %{side: side} = ctx) do
    case Lua.origin(ctx.st, tref) do
      {^side, ^start, ^length, how} -> how
      _other -> nil
    end
  end

  # A scalar is unchanged when the document's value there reads as the
  # same one (so `1.50` read and written back stays `1.50`).
  defp scalar_diff(value, {start, length} = span, path, ctx) do
    if JsonDoc.kind(ctx.doc, start) == :scalar and
         Lua.scalar(JsonDoc.bytes(ctx.doc, start, length), ctx.markers) == value,
       do: [],
       else: put(path, encode(value, ctx), span, ctx)
  end

  # A table built from its text read whole: changed when it no longer
  # writes as that text does.
  defp text_diff(tref, {start, length} = span, path, ctx) do
    now = encode(tref, ctx)

    if now == Lua.canonical(JsonDoc.bytes(ctx.doc, start, length)),
      do: [],
      else: put(path, now, span, ctx)
  end

  defp level_diff(tref, {start, _length} = span, path, ctx) do
    {indexed, keyed} = Lua.table_parts(tref, ctx.st)

    case JsonDoc.kind(ctx.doc, start) do
      :object when indexed == [] -> object_diff(tref, keyed, start, path, ctx)
      :array when keyed == [] -> array_diff(tref, indexed, start, span, path, ctx)
      _other -> put(path, encode(tref, ctx), span, ctx)
    end
  end

  # Each first member against its span, a key gone removed, a key added
  # appended.
  defp object_diff(tref, keyed, start, path, ctx) do
    now = Map.new(keyed, fn {key, value} -> {Lua.json_key(key), value} end)
    members = first_members(tref, start, ctx)

    changed =
      Enum.flat_map(members, fn {key, span} ->
        case Map.fetch(now, key) do
          {:ok, value} -> diff(value, span, path ++ [key], ctx)
          :error -> [{:remove, path ++ [key]}]
        end
      end)

    known = MapSet.new(members, &elem(&1, 0))

    added =
      for {key, value} <- keyed,
          key = Lua.json_key(key),
          not MapSet.member?(known, key),
          do: {:put_raw, path ++ [key], encode(value, ctx)}

    changed ++ added
  end

  # An object's members, the first of a repeated key: as its level found
  # them when it was built (`Lua.level_spans/2`), else walked again.
  defp first_members(tref, start, ctx) do
    members =
      Lua.level_spans(ctx.st, tref) ||
        ctx.doc |> JsonDoc.fold_members(start, [], &[{&1, &2} | &3]) |> :lists.reverse()

    members
    |> Enum.reduce({[], %{}}, fn {key, span}, {acc, seen} ->
      if is_map_key(seen, key),
        do: {acc, seen},
        else: {[{key, span} | acc], Map.put(seen, key, true)}
    end)
    |> elem(0)
    |> :lists.reverse()
  end

  # An array's element spans, as its level found them, else walked again.
  defp element_spans(tref, start, ctx) do
    Lua.level_spans(ctx.st, tref) ||
      ctx.doc |> JsonDoc.fold_elements(start, [], &[&1 | &2]) |> :lists.reverse()
  end

  # Each element against its span, elements gone from the end removed
  # last to first; an array that grew, or one with many edits, written
  # whole.
  defp array_diff(tref, indexed, start, span, path, ctx) do
    spans = element_spans(tref, start, ctx)
    values = array_values(indexed)
    count = length(spans)

    if length(values) > count do
      put(path, raw(tref, span, ctx), span, ctx)
    else
      changed =
        values
        |> Enum.zip(spans)
        |> Enum.with_index()
        |> Enum.flat_map(fn {{value, span}, i} ->
          diff(value, span, path ++ [Integer.to_string(i)], ctx)
        end)

      removed =
        for i <- (count - 1)..length(values)//-1,
            do: {:remove, path ++ [Integer.to_string(i)]}

      edits = changed ++ removed

      if length(edits) > @max_array_edits,
        do: put(path, raw(tref, span, ctx), span, ctx),
        else: edits
    end
  end

  # The elements a large array built, each against its span; it has no
  # other change, as a write builds it whole (`Lua.partial_elements/2`).
  defp partial_diff(tref, {start, _length} = span, path, ctx) do
    edits =
      Lua.partial_elements(ctx.st, tref)
      |> Enum.sort()
      |> Enum.flat_map(fn {i, value} ->
        {:ok, element} = JsonDoc.element(ctx.doc, start, i - 1)
        diff(value, element, path ++ [Integer.to_string(i - 1)], ctx)
      end)

    if length(edits) > @max_array_edits,
      do: put(path, raw(tref, span, ctx), span, ctx),
      else: edits
  end

  # 1..n, the largest index naming n; an index without a value is null
  # (`Lua.from_lua/4`'s rule).
  defp array_values([]), do: []

  defp array_values(indexed) do
    {n, _value} = List.last(indexed)
    present = Map.new(indexed)
    Enum.map(1..n, &Map.get(present, &1))
  end

  # The value at `span`'s place written anew. The root cannot be put
  # (`JsonDoc.put_raw/3`): it becomes the whole body.
  defp put([], _raw, span, ctx),
    do: throw({:whole_root, %{root: root(ctx), span: span, ctx: ctx}})

  defp put(path, raw, _span, _ctx), do: [{:put_raw, path, raw}]

  defp root(ctx), do: Lua.json_root(ctx.st, ctx.side)

  # A lazy table somewhere else than its span: its own bytes, from its
  # document or its text.
  defp moved(_tref, {:doc, side, start, length}, ctx),
    do: JsonDoc.bytes(Lua.json_doc(ctx.st, side), start, length)

  defp moved(tref, _text, ctx), do: encode(tref, ctx)

  # The text of `value` where the document had `span`: the span's bytes
  # where nothing changed, a level-built container member by member, any
  # other value encoded.
  defp raw({:tref, _index} = tref, {start, length} = span, %{side: side} = ctx) do
    entry = Lua.lazy_entry(ctx.st, tref)

    cond do
      tref == ctx.markers.null -> raw_scalar(tref, span, ctx)
      match?({:doc, ^side, ^start, ^length}, entry) -> JsonDoc.bytes(ctx.doc, start, length)
      entry != nil -> moved(tref, entry, ctx)
      same_origin(tref, span, ctx) == :level -> level_raw(tref, start, ctx)
      same_origin(tref, span, ctx) == :partial -> partial_raw(tref, start, ctx)
      text_diff(tref, span, [:here], ctx) == [] -> JsonDoc.bytes(ctx.doc, start, length)
      true -> encode(tref, ctx)
    end
  end

  defp raw(scalar, span, ctx), do: raw_scalar(scalar, span, ctx)

  defp raw_scalar(value, {start, length} = span, ctx) do
    if scalar_diff(value, span, [:here], ctx) == [],
      do: JsonDoc.bytes(ctx.doc, start, length),
      else: encode(value, ctx)
  end

  defp level_raw(tref, start, ctx) do
    {indexed, keyed} = Lua.table_parts(tref, ctx.st)

    case JsonDoc.kind(ctx.doc, start) do
      :object when indexed == [] ->
        now = Map.new(keyed, fn {key, value} -> {Lua.json_key(key), value} end)
        members = first_members(tref, start, ctx)
        known = MapSet.new(members, &elem(&1, 0))

        kept =
          for {key, span} <- members,
              Map.has_key?(now, key),
              do: [encode(key, ctx), ?:, raw(Map.fetch!(now, key), span, ctx)]

        added =
          for {key, value} <- keyed,
              key = Lua.json_key(key),
              not MapSet.member?(known, key),
              do: [encode(key, ctx), ?:, encode(value, ctx)]

        [?{, Enum.intersperse(kept ++ added, ?,), ?}]

      :array when keyed == [] ->
        spans = element_spans(tref, start, ctx)
        values = array_values(indexed)
        {old, new} = Enum.split(values, length(spans))
        kept = old |> Enum.zip(spans) |> Enum.map(fn {value, span} -> raw(value, span, ctx) end)
        [?[, Enum.intersperse(kept ++ Enum.map(new, &encode(&1, ctx)), ?,), ?]]

      _other ->
        encode(tref, ctx)
    end
  end

  # A large array built an element at a time: each element it built as
  # `raw/3` writes it, the others as their bytes.
  defp partial_raw(tref, start, ctx) do
    built = Lua.partial_elements(ctx.st, tref)

    elements =
      ctx.doc
      |> JsonDoc.fold_elements(start, {[], 1}, fn {at, size} = span, {acc, i} ->
        text =
          case Map.fetch(built, i) do
            {:ok, value} -> raw(value, span, ctx)
            :error -> JsonDoc.bytes(ctx.doc, at, size)
          end

        {[text | acc], i + 1}
      end)
      |> elem(0)
      |> :lists.reverse()

    [?[, Enum.intersperse(elements, ?,), ?]]
  end

  defp encode(value, ctx), do: Lua.encode_lua(value, ctx.st, ctx.markers, ctx.budget)
end
