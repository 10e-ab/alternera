defmodule AlterneraProxy.Plugins.Script.JsonLevel do
  @moduledoc false
  # One level of a JSON text that `:json` has already accepted: an object's
  # keys and the text of each value, or an array's value texts, without
  # reading inside the values. `Script.Lua`'s lazy `json.decode` builds a
  # table from one level when a script first touches it, and leaves the
  # tables below as text until they are touched in turn.
  #
  # The text is trusted to be valid JSON, so nothing here reports an error:
  # the scan only looks for the next quote, bracket or brace
  # (`:binary.match/2`), and every value's text is a part of the text it
  # came from, not a copy.

  @ws [?\s, ?\t, ?\n, ?\r]

  @typedoc "An object's keys (their text between the quotes) and value texts, or an array's value texts."
  @type level :: {:object, [{binary(), binary()}]} | {:array, [binary()]}

  @doc "The text without the whitespace around it."
  @spec trim(binary()) :: binary()
  def trim(text) do
    lead = lead(text, 0)
    size = byte_size(text)
    trail = trail(text, size)
    binary_part(text, lead, max(trail - lead, 0))
  end

  defp lead(text, i) when i < byte_size(text) do
    if :binary.at(text, i) in @ws, do: lead(text, i + 1), else: i
  end

  defp lead(_text, i), do: i

  defp trail(text, i) when i > 0 do
    if :binary.at(text, i - 1) in @ws, do: trail(text, i - 1), else: i
  end

  defp trail(_text, i), do: i

  @doc "Whether a value's text is an object or an array."
  @spec container?(binary()) :: boolean()
  def container?(<<c, _rest::binary>>) when c in [?{, ?[], do: true
  def container?(_text), do: false

  @doc "The keys and values one level down in an object's or array's text."
  @spec level(binary()) :: level()
  def level(<<?{, rest::binary>>), do: {:object, members(rest, [])}
  def level(<<?[, rest::binary>>), do: {:array, elements(rest, [])}

  defp members(<<c, rest::binary>>, acc) when c in @ws or c == ?,, do: members(rest, acc)
  defp members(<<?}, _rest::binary>>, acc), do: :lists.reverse(acc)

  defp members(<<?", rest::binary>>, acc) do
    length = string_length(rest, 0)
    <<key::binary-size(^length), ?", rest::binary>> = rest
    rest = colon(rest)
    length = value_length(rest)
    <<value::binary-size(^length), rest::binary>> = rest
    members(rest, [{key, value} | acc])
  end

  defp colon(<<c, rest::binary>>) when c in @ws or c == ?:, do: colon(rest)
  defp colon(rest), do: rest

  defp elements(<<c, rest::binary>>, acc) when c in @ws or c == ?,, do: elements(rest, acc)
  defp elements(<<?], _rest::binary>>, acc), do: :lists.reverse(acc)

  defp elements(rest, acc) do
    length = value_length(rest)
    <<value::binary-size(^length), rest::binary>> = rest
    elements(rest, [value | acc])
  end

  # The bytes a value takes, from its first byte.
  defp value_length(<<?", rest::binary>>), do: string_length(rest, 0) + 2
  defp value_length(<<c, rest::binary>>) when c in [?{, ?[], do: container_length(rest, 1, 1)
  defp value_length(text), do: scalar_length(text, 0)

  # The bytes up to the closing quote, the text after an opening one. A
  # byte at a time: the compiled match loop beats a `:binary.match/2` call
  # per quote on text of many short strings.
  defp string_length(<<?", _rest::binary>>, n), do: n
  defp string_length(<<?\\, _escaped, rest::binary>>, n), do: string_length(rest, n + 2)
  defp string_length(<<_byte, rest::binary>>, n), do: string_length(rest, n + 1)

  # The bytes of an object or array after its opening bracket, the closing
  # one included.
  defp container_length(<<?", rest::binary>>, depth, n) do
    length = string_length(rest, 0)
    <<_string::binary-size(^length), ?", rest::binary>> = rest
    container_length(rest, depth, n + length + 2)
  end

  defp container_length(<<c, rest::binary>>, depth, n) when c in [?{, ?[],
    do: container_length(rest, depth + 1, n + 1)

  defp container_length(<<c, _rest::binary>>, 1, n) when c in [?}, ?]], do: n + 1

  defp container_length(<<c, rest::binary>>, depth, n) when c in [?}, ?]],
    do: container_length(rest, depth - 1, n + 1)

  defp container_length(<<_byte, rest::binary>>, depth, n),
    do: container_length(rest, depth, n + 1)

  defp scalar_length(<<c, rest::binary>>, n) when c not in [?,, ?}, ?] | @ws],
    do: scalar_length(rest, n + 1)

  defp scalar_length(_text, n), do: n

  @doc """
  A scalar value's text as a value: a string, a number, true, false, or
  `:null`. A short string is copied out of the text, a long one is a part
  of it (the text is alive while any of it is still unread).
  """
  @spec scalar(binary()) :: binary() | number() | boolean() | :null
  def scalar(<<?", rest::binary>> = text) do
    inner = binary_part(rest, 0, byte_size(rest) - 1)

    case :binary.match(inner, "\\") do
      :nomatch -> if byte_size(inner) <= 64, do: :binary.copy(inner), else: inner
      _escaped -> :json.decode(text)
    end
  end

  def scalar("true"), do: true
  def scalar("false"), do: false
  def scalar("null"), do: :null

  def scalar(number) do
    case :binary.match(number, [".", "e", "E"]) do
      :nomatch -> :erlang.binary_to_integer(number)
      _float -> :json.decode(number)
    end
  end

  @doc "A key's text between its quotes as the key."
  @spec key(binary()) :: binary()
  def key(inner) do
    case :binary.match(inner, "\\") do
      :nomatch -> inner
      _escaped -> :json.decode(<<?", inner::binary, ?">>)
    end
  end
end
