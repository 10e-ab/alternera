defmodule AlterneraProxy.Plugins.Script.JsonPathSeek do
  @moduledoc """
  Finds, in a JSON body that arrives in pieces, where the array a path of
  object keys names begins, so a step can stream that array
  (`Plugin.JsonArrayStream`) and send everything before it on as it
  came: a Script whose `stream` line names an array inside the body
  (`Plugins.Script`).

  The path is object keys only (`["data", "items"]` for
  `{"data": {"items": [...]}}`): in an object a key arrives before its
  value, so the seeker knows it is at the array when the `[` comes. Keys
  are compared decoded (`"cust\\u006fmers"` is `customers`), the first
  occurrence of a repeated key wins, and every other value is skipped
  without being kept: only the key being read is held, and a key over
  `:max_key_bytes` (default 65,536) ends the search.

  `feed/2` answers, for each piece, `{:more, seek}` (every byte of it is
  before the array), `{:found, offset}` (the array's `[` is at `offset` in
  this piece) or `:absent`: the path is not there (a key missing, a value
  on the way that is not an object, the target that is not an array) or
  the body is not JSON enough to tell. Nothing is ever changed, so the
  caller sends on every byte the seeker saw, and after `:absent` the rest
  of the body too.
  """

  alias AlterneraProxy.Plugin.JsonPath
  alias Jason.OrderedObject

  defstruct path: [],
            phase: :value,
            depth: 0,
            string?: false,
            escape?: false,
            started?: false,
            key: [],
            key_bytes: 0,
            max_key: 65_536

  @type t :: %__MODULE__{}

  @ws ~c" \t\n\r"

  @doc """
  The keys before an array: the objects on the way to it, with the keys
  that came before it, decoded from `prefix`, every byte of the body
  before the array's `[`. The array's own key is left out. `{:ok,
  object}`, or `:error` for text that does not decode.

      iex> AlterneraProxy.Plugins.Script.JsonPathSeek.head_object(~s({"n":1,"d":{"m":2,"items":), ["d", "items"]) |> elem(1) |> Jason.encode!()
      ~s({"n":1,"d":{"m":2}})
  """
  @spec head_object(binary(), [String.t(), ...]) :: {:ok, OrderedObject.t()} | :error
  def head_object(prefix, [_ | _] = path) do
    case JsonPath.decode(prefix <> "null" <> String.duplicate("}", length(path))) do
      {:ok, %OrderedObject{} = object} -> {:ok, drop_key(object, path, &List.last/1)}
      _not_json -> :error
    end
  end

  @doc """
  The keys after an array: the objects on the way to it, with the keys
  that come after it, decoded from `tail`, every byte of the body after
  the array's `]`. The array's own key is left out. `{:ok, object}`, or
  `:error` for text that does not decode.

      iex> AlterneraProxy.Plugins.Script.JsonPathSeek.tail_object(~s(,"x":3},"t":4}), ["d", "items"]) |> elem(1) |> Jason.encode!()
      ~s({"d":{"x":3},"t":4})
  """
  @spec tail_object(binary(), [String.t(), ...]) :: {:ok, OrderedObject.t()} | :error
  def tail_object(tail, [_ | _] = path) do
    opening = Enum.map_join(path, ":{", &Jason.encode!/1)

    case JsonPath.decode("{" <> opening <> ":null" <> tail) do
      {:ok, %OrderedObject{} = object} -> {:ok, drop_key(object, path, &List.first/1)}
      _not_json -> :error
    end
  end

  # The path's key is the last pair of each object on the way before the
  # array, the first after it.
  defp drop_key(%OrderedObject{values: values} = object, [_key], at) do
    %{object | values: List.delete(values, at.(values))}
  end

  defp drop_key(%OrderedObject{values: values} = object, [_key | rest], at) do
    {key, inner} = pair = at.(values)
    index = Enum.find_index(values, &(&1 == pair))
    %{object | values: List.replace_at(values, index, {key, drop_key(inner, rest, at)})}
  end

  @doc """
  The text that goes out before an array's `[` for `object`, what a
  script made of `head_object/2`: each object on the way with its keys,
  the path's key last, ending with the array's key (`as` when given: the
  name it is sent under) and its colon. `{:ok,
  iodata}`, or `{:error, message}` for an object that is not one, that
  names the array's key, or that does not keep an object on the way.
  """
  @spec encode_head(term(), [String.t(), ...], String.t() | nil) ::
          {:ok, iodata()} | {:error, String.t()}
  def encode_head(object, path, as \\ nil), do: frame(object, path, :head, as)

  @doc """
  An object with nothing in it but the objects on the way to the array
  at `path` (the array's own key left out): what goes around the array
  when the script keeps none of its keys.

      iex> AlterneraProxy.Plugins.Script.JsonPathSeek.skeleton(["d", "items"]) |> Jason.encode!()
      ~s({"d":{}})
  """
  @spec skeleton([String.t(), ...]) :: OrderedObject.t()
  def skeleton([_key]), do: %OrderedObject{values: []}
  def skeleton([key | rest]), do: %OrderedObject{values: [{key, skeleton(rest)}]}

  @doc """
  The text that goes out after an array's `]` for `object`, what a script
  made of `tail_object/2`: the keys of each object on the way, deepest
  first, each object closed. `{:ok, iodata}` or `{:error, message}`, as
  `encode_head/3`.
  """
  @spec encode_tail(term(), [String.t(), ...]) :: {:ok, iodata()} | {:error, String.t()}
  def encode_tail(object, path), do: frame(object, path, :tail, nil)

  defp frame(%OrderedObject{values: pairs}, [key | rest], side, as) do
    # The array's own key is written under its new name; the script must
    # not write either.
    written = if rest == [] and as, do: as, else: key
    {inner, others} = Enum.split_with(pairs, fn {k, _value} -> k in [key, written] end)

    with {:ok, nested} <- nested(inner, written, rest, side, as) do
      {:ok, assemble(side, others, written, nested)}
    end
  end

  defp frame(_other, _path, side, _as),
    do: {:error, "#{hook(side)} must return an object, or nil to keep the keys as they came"}

  # The array's key itself: not the script's to write.
  defp nested([], _key, [], _side, _as), do: {:ok, []}

  defp nested([_ | _], key, [], side, _as),
    do: {:error, "#{hook(side)} must not return #{inspect(key)}: the array goes there"}

  defp nested([{_key, %OrderedObject{} = inner}], _key2, rest, side, as),
    do: frame(inner, rest, side, as)

  defp nested(_inner, key, _rest, side, _as),
    do: {:error, "#{hook(side)} must keep #{inspect(key)} as one object: the array is inside it"}

  # The script function a side's object comes from, for its messages.
  defp hook(:head), do: "head"
  defp hook(:tail), do: "tail"

  defp assemble(:head, others, key, nested),
    do: ["{", pairs(others), if(others == [], do: [], else: ","), Jason.encode!(key), ":", nested]

  defp assemble(:tail, others, _key, nested),
    do: [nested, if(others == [], do: [], else: [",", pairs(others)]), "}"]

  defp pairs(pairs) do
    Enum.map_intersperse(pairs, ",", fn {key, value} ->
      [Jason.encode!(key), ":", Jason.encode_to_iodata!(value)]
    end)
  end

  @max_head_bytes 16 * 1024 * 1024

  @doc """
  How much of a body may come before its array (#{@max_head_bytes} bytes,
  the per-stream send-queue cap an element is held to): the text before
  it is held until the array begins, and a body whose array begins later,
  or that has none, is left as it came.
  """
  @spec max_head_bytes() :: pos_integer()
  def max_head_bytes, do: @max_head_bytes

  @doc "A seeker for the array at `path`, a non-empty list of object keys."
  @spec new([String.t(), ...], keyword()) :: t()
  def new([_ | _] = path, opts \\ []),
    do: %__MODULE__{path: path, max_key: Keyword.get(opts, :max_key_bytes, 65_536)}

  @doc "The next piece: `{:more, seek}`, `{:found, offset}` or `:absent`."
  @spec feed(t(), binary()) :: {:more, t()} | {:found, non_neg_integer()} | :absent
  def feed(%__MODULE__{} = st, bytes), do: step(bytes, 0, st)

  defp step(<<>>, _pos, st), do: {:more, st}

  # Reading a key: up to its closing quote, escapes included.
  defp step(bytes, pos, %{phase: :key} = st) do
    case scan_string(bytes, st.escape?) do
      {:closed, at} ->
        key = IO.iodata_to_binary([st.key, binary_part(bytes, 0, at)])
        <<_::binary-size(^at), ?", rest::binary>> = bytes
        after_key(key, rest, pos + at + 1, st)

      {:open, escape?} ->
        key_bytes = st.key_bytes + byte_size(bytes)

        if key_bytes > st.max_key,
          do: :absent,
          else: {:more, %{st | key: [st.key, bytes], key_bytes: key_bytes, escape?: escape?}}
    end
  end

  # Inside a string of a value being skipped.
  defp step(bytes, pos, %{phase: :skip, string?: true} = st) do
    case scan_string(bytes, st.escape?) do
      {:closed, at} ->
        <<_::binary-size(^at), ?", rest::binary>> = bytes
        step(rest, pos + at + 1, %{st | string?: false, escape?: false})

      {:open, escape?} ->
        {:more, %{st | escape?: escape?}}
    end
  end

  defp step(<<byte, rest::binary>>, pos, st) when byte in @ws and not st.started?,
    do: step(rest, pos + 1, st)

  defp step(<<byte, rest::binary>>, pos, st), do: byte(byte, rest, pos, st)

  # The value at the path's next key: the array once every key matched, an
  # object to look in before that.
  defp byte(?[, _rest, pos, %{phase: :value, path: []}), do: {:found, pos}

  defp byte(?{, rest, pos, %{phase: :value, path: [_ | _]} = st),
    do: step(rest, pos + 1, %{st | phase: :key_or_end})

  defp byte(_byte, _rest, _pos, %{phase: :value}), do: :absent

  # In the object: a key, or its end (the key is not there).
  defp byte(?", rest, pos, %{phase: :key_or_end} = st),
    do: step(rest, pos + 1, %{st | phase: :key, key: [], key_bytes: 0, escape?: false})

  defp byte(?,, rest, pos, %{phase: :key_or_end} = st), do: step(rest, pos + 1, st)
  defp byte(_byte, _rest, _pos, %{phase: :key_or_end}), do: :absent

  defp byte(?:, rest, pos, %{phase: {:colon, true}, path: [_ | path]} = st),
    do: step(rest, pos + 1, %{st | phase: :value, path: path})

  defp byte(?:, rest, pos, %{phase: {:colon, false}} = st),
    do: step(rest, pos + 1, %{st | phase: :skip, depth: 0, started?: false})

  defp byte(_byte, _rest, _pos, %{phase: {:colon, _match?}}), do: :absent

  # Skipping another key's value: to the comma after it, or the object's
  # end, which means the key was not there.
  defp byte(byte, rest, pos, %{phase: :skip, depth: 0} = st) when byte in [?,, ?}] do
    case byte do
      ?, -> step(rest, pos + 1, %{st | phase: :key_or_end, started?: false})
      ?} -> :absent
    end
  end

  defp byte(byte, rest, pos, %{phase: :skip} = st) do
    st =
      case byte do
        ?" -> %{st | string?: true, escape?: false}
        b when b in [?[, ?{] -> %{st | depth: st.depth + 1}
        b when b in [?], ?}] -> %{st | depth: st.depth - 1}
        _other -> st
      end

    step(rest, pos + 1, %{st | started?: true})
  end

  defp after_key(raw, rest, pos, st) do
    case Jason.decode(<<?">> <> raw <> <<?">>) do
      {:ok, key} ->
        step(rest, pos, %{
          st
          | phase: {:colon, key == hd(st.path)},
            key: [],
            key_bytes: 0,
            escape?: false
        })

      {:error, _reason} ->
        :absent
    end
  end

  # Where an open string closes in `bytes` (the offset of its quote), or
  # whether it ends inside an escape.
  defp scan_string(bytes, true) do
    case bytes do
      <<>> -> {:open, true}
      <<_escaped, rest::binary>> -> shift(scan_string(rest, false), 1)
    end
  end

  defp scan_string(bytes, false) do
    case :binary.match(bytes, ["\"", "\\"]) do
      :nomatch ->
        {:open, false}

      {at, 1} ->
        case :binary.at(bytes, at) do
          ?" ->
            {:closed, at}

          ?\\ ->
            rest = binary_part(bytes, at + 1, byte_size(bytes) - at - 1)
            shift(scan_string(rest, true), at + 1)
        end
    end
  end

  defp shift({:closed, at}, by), do: {:closed, at + by}
  defp shift(open, _by), do: open
end
