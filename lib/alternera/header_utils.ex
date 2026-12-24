defmodule Alternera.HeaderUtils do
  @moduledoc """
  Shared utilities for working with HTTP headers.
  Provides case-insensitive header lookups for both map and list formats.
  """

  import Bitwise, only: [bor: 2]

  # One ASCII byte lower-cased, inline: no call, so eight bytes cost one
  # reduction in `ascii_down/2`.
  defmacrop lower(c) do
    quote do
      if unquote(c) >= ?A and unquote(c) <= ?Z, do: unquote(c) + 32, else: unquote(c)
    end
  end

  defguardp lower_ascii(c) when c < ?A or (c > ?Z and c < 128)

  @doc """
  `String.downcase/1`, for the text the proxy lower-cases on every request:
  header names and the short header values it compares (`keep-alive`,
  `chunked`).

  The result is the one `String.downcase/1` gives, for every binary. What
  differs is the work: `String.downcase/1` walks the text a code point at a
  time and builds a new binary whatever it holds, and a request head was
  lower-cased about 300 times that way, some 5,000 calls. Here a text that
  is already lower-case ASCII comes back as it is, after a scan that takes
  eight bytes a step; ASCII with capitals is rebuilt eight bytes a step;
  only a text with a byte past 127 goes to `String.downcase/1`.
  """
  @spec downcase(binary()) :: binary()
  def downcase(text) when is_binary(text), do: scan_lower(text, text)

  defp scan_lower(<<a, b, c, d, e, f, g, h, rest::binary>>, text)
       when lower_ascii(a) and lower_ascii(b) and lower_ascii(c) and lower_ascii(d) and
              lower_ascii(e) and lower_ascii(f) and lower_ascii(g) and lower_ascii(h),
       do: scan_lower(rest, text)

  defp scan_lower(<<a, b, c, d, rest::binary>>, text)
       when lower_ascii(a) and lower_ascii(b) and lower_ascii(c) and lower_ascii(d),
       do: scan_lower(rest, text)

  defp scan_lower(<<a, rest::binary>>, text) when lower_ascii(a), do: scan_lower(rest, text)
  defp scan_lower(<<>>, text), do: text
  defp scan_lower(_capital_or_wide, text), do: ascii_down(text, text, <<>>)

  defp ascii_down(<<a, b, c, d, e, f, g, h, rest::binary>>, text, acc)
       when bor(bor(bor(a, b), bor(c, d)), bor(bor(e, f), bor(g, h))) < 128 do
    ascii_down(
      rest,
      text,
      <<acc::binary, lower(a), lower(b), lower(c), lower(d), lower(e), lower(f), lower(g),
        lower(h)>>
    )
  end

  defp ascii_down(<<a, b, c, d, rest::binary>>, text, acc)
       when bor(bor(a, b), bor(c, d)) < 128,
       do: ascii_down(rest, text, <<acc::binary, lower(a), lower(b), lower(c), lower(d)>>)

  defp ascii_down(<<a, rest::binary>>, text, acc) when a < 128,
    do: ascii_down(rest, text, <<acc::binary, lower(a)>>)

  defp ascii_down(<<>>, _text, acc), do: acc
  defp ascii_down(_wide, text, _acc), do: String.downcase(text)

  @doc """
  A header name's lower-case form, taken where the name enters in a
  spelling nobody has settled yet: a line of a raw head, a head a step, a
  mock or an answer wrote, an upstream's HTTP/2 head. `downcase/1` under a
  name that says so.

  This is the "once" of "a name is lower-cased once". A list that came
  out of such a place (`parsed.headers`, an upstream's parsed response
  head, an HTTP/2 list that passed `HeaderTranslator.validate_request/1`)
  holds its names in lower case, and nothing after it calls this again:
  it matches the names as they are, or compares a name spelled either way
  with `lower?/2`.
  """
  @spec entering_name(binary()) :: binary()
  def entering_name(name) when is_binary(name), do: downcase(name)

  @doc """
  A header value, a host, a scheme, a media type, a token (`keep-alive`,
  `chunked`) or any other text that is not a header name, in lower case,
  to compare it: `downcase/1` under a name that says it is not a header
  name being lower-cased.
  """
  @spec lower_value(binary()) :: binary()
  def lower_value(value) when is_binary(value), do: downcase(value)

  @doc """
  Whether `text` is its own lower-case form (`downcase(text) == text`):
  the check an HTTP/2 field name is held to, which lower-cases nothing.
  """
  @spec lower_case?(binary()) :: boolean()
  def lower_case?(text) when is_binary(text), do: downcase(text) == text

  @doc """
  `String.downcase(text, :ascii)`, with `downcase/1`'s shortcuts: `A` to
  `Z` lower-cased and every other byte kept, a text without a capital
  handed back as it is.
  """
  @spec downcase_ascii(binary()) :: binary()
  def downcase_ascii(text) when is_binary(text), do: scan_capital(text, text)

  defguardp no_capital(c) when c < ?A or c > ?Z

  defp scan_capital(<<a, b, c, d, e, f, g, h, rest::binary>>, text)
       when no_capital(a) and no_capital(b) and no_capital(c) and no_capital(d) and
              no_capital(e) and no_capital(f) and no_capital(g) and no_capital(h),
       do: scan_capital(rest, text)

  defp scan_capital(<<a, rest::binary>>, text) when no_capital(a), do: scan_capital(rest, text)
  defp scan_capital(<<>>, text), do: text
  defp scan_capital(_capital, text), do: bytes_down(text, <<>>)

  defp bytes_down(<<a, b, c, d, e, f, g, h, rest::binary>>, acc) do
    bytes_down(
      rest,
      <<acc::binary, lower(a), lower(b), lower(c), lower(d), lower(e), lower(f), lower(g),
        lower(h)>>
    )
  end

  defp bytes_down(<<a, rest::binary>>, acc), do: bytes_down(rest, <<acc::binary, lower(a)>>)
  defp bytes_down(<<>>, acc), do: acc

  @doc """
  `String.trim/1`, for a header name or value cut out of a head. A text
  that starts and ends with a printable ASCII byte has nothing to trim and
  comes back as it is; any other goes to `String.trim/1`.
  """
  @spec trim(binary()) :: binary()
  def trim(<<first, _rest::binary>> = text) when first > 32 and first < 127 do
    last = :binary.last(text)
    if last > 32 and last < 127, do: text, else: String.trim(text)
  end

  def trim(text) when is_binary(text), do: String.trim(text)

  @doc """
  The search pattern for the line end of a head (`"\r\n"`), compiled once
  for the node (`:binary.compile_pattern/1`).

  `:binary.split/3` and `:binary.match/2` given a binary compile it into a
  search pattern on every call, and a request head is split and searched
  some 270 times on its way through: a native sample of a load run had
  about 4 % of the schedulers' busy time in that compiling. The compiled
  pattern is kept in `:persistent_term`, which a process reads without
  copying it.
  """
  @spec crlf() :: :binary.cp()
  def crlf, do: pattern(:crlf, "\r\n")

  @doc "The search pattern for `\":\"`, compiled once (`crlf/0`)."
  @spec colon() :: :binary.cp()
  def colon, do: pattern(:colon, ":")

  @doc "The search pattern for `\",\"`, compiled once (`crlf/0`)."
  @spec comma() :: :binary.cp()
  def comma, do: pattern(:comma, ",")

  @doc "The search pattern for `\"?\"`, compiled once (`crlf/0`)."
  @spec question() :: :binary.cp()
  def question, do: pattern(:question, "?")

  @doc "The search pattern for `\"@\"`, compiled once (`crlf/0`)."
  @spec at_sign() :: :binary.cp()
  def at_sign, do: pattern(:at_sign, "@")

  @doc """
  The search pattern for `text`, compiled once (`crlf/0`) and kept under
  `name`. For a module's own fixed patterns: `name` is an atom the module
  owns, and `text` the same on every call.
  """
  @spec pattern(atom(), binary() | [binary()]) :: :binary.cp()
  def pattern(name, text) when is_atom(name) do
    key = {__MODULE__, :pattern, name}

    case :persistent_term.get(key, nil) do
      nil ->
        compiled = :binary.compile_pattern(text)
        :persistent_term.put(key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  @doc """
  Whether `text`, in any case, is `lower`, which the caller gives in lower
  case, asked without lower-casing `text`. For texts of the same size it is
  `downcase(text) == lower`; texts of different sizes are never equal, even
  where a Unicode lower-casing would make them so (below). The sizes are
  compared first, then the bytes one at a time with `A` to `Z` folded,
  stopping at the first that differs; only a text with a byte past 127 is
  lower-cased whole, to give `downcase/1`'s answer.

  This is how a header name, or a value such as `keep-alive`, is compared
  wherever the text may be spelled as a client or a step wrote it (a raw
  head line, a recorded head, a step's headers): the head keeps its
  spelling, and nearly every name is told from the wanted one by its size
  alone. A list the HTTP/1.1 parser made (`Http1Head.parse_header_lines/1`)
  holds its names in lower case already and is matched on them directly.

  The size test makes the comparison ASCII's, as HTTP's is: a name that
  only a Unicode lower-casing would bring to `lower` (the Kelvin sign for
  `k`, three bytes for one) is not it.
  """
  @spec lower?(binary(), binary()) :: boolean()
  def lower?(text, lower) when is_binary(text) and is_binary(lower),
    do: byte_size(text) == byte_size(lower) and same_name?(text, lower)

  @doc """
  Whether `text`, in any case, is one of `lowers`, each given in lower
  case: `downcase(text) in lowers`, with `lower?/2`'s size test first.
  """
  @spec lower_in?(binary(), Enumerable.t()) :: boolean()
  def lower_in?(text, lowers) when is_binary(text), do: Enum.any?(lowers, &lower?(text, &1))

  @doc """
  `text` lower-cased when that is one of `lowers`, else nil: for a `case`
  over the few names a caller tells apart (`lower?/2` against each).
  """
  @spec lower_among(binary(), [binary()]) :: binary() | nil
  def lower_among(text, lowers) when is_binary(text), do: Enum.find(lowers, &lower?(text, &1))

  # Two texts of one size, equal when lower-cased, asked without
  # lower-casing either: a byte at a time, A to Z folded, stopping at the
  # first that differs, which for two different header names is nearly
  # always the first or second. The walk decides only over ASCII: a byte
  # past 127 sends the whole of both texts to `downcase/1` (a character's
  # case, or a broken sequence's, is not a byte's), so the answer is always
  # `downcase(a) == lower` for `same_name?/2`, whose second text is lower case
  # already, and `downcase(a) == downcase(b)` for `same_name_any_case?/2`.
  defp same_name?(text, lower) do
    case fold_equal(text, lower, :first) do
      :wide -> downcase(text) == lower
      equal? -> equal?
    end
  end

  defp same_name_any_case?(a, b) do
    case fold_equal(a, b, :both) do
      :wide -> downcase(a) == downcase(b)
      equal? -> equal?
    end
  end

  defp fold_equal(<<x, a::binary>>, <<y, b::binary>>, fold) when x < 128 and y < 128 do
    cond do
      x == y -> fold_equal(a, b, fold)
      fold == :first and lower(x) == y -> fold_equal(a, b, fold)
      fold == :both and lower(x) == lower(y) -> fold_equal(a, b, fold)
      true -> false
    end
  end

  defp fold_equal(<<>>, <<>>, _fold), do: true
  defp fold_equal(_a, _b, _fold), do: :wide

  @doc """
  Looks up a header value by name, case-insensitively.

  Supports headers stored as maps (`%{"Content-Type" => "text/html"}`)
  or keyword/tuple lists (`[{"Content-Type", "text/html"}]`).

  Returns the string value if found, or `nil` if not found or headers is `nil`.
  """
  @spec get_header_case_insensitive(map() | list() | nil, String.t()) :: String.t() | nil
  def get_header_case_insensitive(nil, _name), do: nil

  def get_header_case_insensitive(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if same_spelling_of?(to_string(k), name), do: to_string(v)
    end)
  end

  def get_header_case_insensitive(_headers, _name), do: nil

  @doc """
  Writes `value` under `name`, reusing the casing of an existing entry.

  Headers are stored with their original casing, so a plain `Map.put/3` with a
  canonical name adds a second entry when the map already carries the header
  spelled differently. This replaces in place instead, and falls back to `name`
  when the header is absent.

  A map that already holds the header under several spellings — the state a
  plain `Map.put/3` used to create — comes back holding it once, under the first
  spelling. Leaving the others would keep a stale value that a replay then sends
  alongside the new one.
  """
  @spec put_header_case_insensitive(map() | nil, String.t(), String.t()) :: map()
  def put_header_case_insensitive(nil, name, value), do: %{name => value}

  def put_header_case_insensitive(headers, name, value) when is_map(headers) do
    existing =
      for {key, _value} <- headers, same_spelling_of?(to_string(key), name), do: key

    headers
    |> Map.drop(existing)
    |> Map.put(List.first(existing) || name, value)
  end

  # Two names, either in any case, the same when lower-cased: sizes first,
  # then `same_name_any_case?/2`, so neither is lower-cased.
  defp same_spelling_of?(a, b), do: byte_size(a) == byte_size(b) and same_name_any_case?(a, b)
end
