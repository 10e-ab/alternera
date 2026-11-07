defmodule AlterneraProxy.MaskToken do
  @moduledoc """
  A stand-in for a masked value that says which value it is without saying
  what it is: `masked:` and eight hex digits, an HMAC of the value under a
  key of the tenant's own.

  Masking (`AlterneraProxy.DataMasker`) shows every hidden value as the same
  `**********`, which tells a viewer that a value is hidden and nothing
  else. A pipeline test needs one thing more: whether two values are the
  same one. A test of a pipeline that must forward the recorded
  `Authorization` header untouched fails with "expected `**********`, got
  `**********`" under the stars; with tokens it reads "expected
  masked:7f3a9c21, got masked:0b44e1d9" or "got nothing", and the person
  or the assistant reading it sees which case it is.

  The same value always gives the same token in one tenant, wherever it is
  shown: the test editor, a test's text, a failure. Two tenants give two
  tokens for one value, so a token says nothing across tenants. The key is
  derived from the endpoint's `secret_key_base`: a plain hash of a short
  value (`production`, `true`, a six-digit id) is undone by hashing every
  candidate, which the key prevents. The token has a fixed length, so it
  does not tell a value's length either.

  A token goes back to its value only through `resolve/2`, against a
  dictionary of the values a viewer was shown as tokens (`dictionary/2`):
  the stored test a text changes, or the exchange a test is drawn from.
  There is no lookup from a token to a value anywhere else.
  """

  require Logger

  alias AlterneraProxy.EndpointConfig

  @prefix "masked:"
  @pattern ~r/masked:[0-9a-f]{8}/

  @doc "The token of `value` in `tenant_id`."
  @spec token(String.t() | nil, String.t()) :: String.t()
  def token(tenant_id, value) when is_binary(value) do
    mac = :crypto.mac(:hmac, :sha256, key(tenant_id), value)
    @prefix <> Base.encode16(binary_part(mac, 0, 4), case: :lower)
  end

  @doc "The regex a token matches."
  @spec pattern() :: Regex.t()
  def pattern, do: @pattern

  @doc "Whether `text` holds a token."
  @spec token?(term()) :: boolean()
  def token?(text) when is_binary(text), do: Regex.match?(@pattern, text)
  def token?(_text), do: false

  @doc """
  The tokens of `values` in `tenant_id`, each to the value it stands for:
  what `resolve/2` and `hide/2` take. A value that is not text is left out.

  Two values with one token (32 bits, so rare) keep the first and log a
  warning: that token then resolves to the first value.
  """
  @spec dictionary(String.t() | nil, [term()]) :: %{String.t() => String.t()}
  def dictionary(tenant_id, values) do
    for value <- values, is_binary(value), value != "", reduce: %{} do
      acc ->
        token = token(tenant_id, value)

        case acc do
          %{^token => ^value} ->
            acc

          %{^token => _other} ->
            Logger.warning("Two masked values share the token #{token}; it resolves to the first")
            acc

          _new ->
            Map.put(acc, token, value)
        end
    end
  end

  @doc """
  `term` with each token in its strings replaced by the value
  `dictionary` holds for it: `{:ok, term}`, or `{:error, tokens}` with the
  tokens the dictionary does not hold, in the order met.
  """
  @spec resolve(term(), %{String.t() => String.t()}) :: {:ok, term()} | {:error, [String.t()]}
  def resolve(term, dictionary) do
    case term |> tokens_in() |> Enum.reject(&Map.has_key?(dictionary, &1)) do
      [] -> {:ok, replace_tokens(term, dictionary)}
      unknown -> {:error, unknown}
    end
  end

  @doc "Every token in the strings of `term`, each once, in the order met."
  @spec tokens_in(term()) :: [String.t()]
  def tokens_in(term), do: term |> strings() |> Enum.flat_map(&scan/1) |> Enum.uniq()

  defp scan(text), do: @pattern |> Regex.scan(text) |> List.flatten()

  defp strings(text) when is_binary(text), do: [text]

  defp strings(%{} = map) when not is_struct(map),
    do: Enum.flat_map(map, fn {_k, v} -> strings(v) end)

  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(_other), do: []

  defp replace_tokens(text, dictionary) when is_binary(text),
    do: Regex.replace(@pattern, text, &Map.fetch!(dictionary, &1))

  defp replace_tokens(%{} = map, dictionary) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, replace_tokens(v, dictionary)} end)

  defp replace_tokens(list, dictionary) when is_list(list),
    do: Enum.map(list, &replace_tokens(&1, dictionary))

  defp replace_tokens(other, _dictionary), do: other

  @doc """
  `term` with every value of `dictionary` in its strings replaced by its
  token, the longest value first so that a value holding a shorter one is
  replaced whole, and only where it stands alone: not inside a longer run
  of letters and digits, so that a short hidden value such as `on` leaves
  `content-type` alone. What a failure is shown as: its reason, the value
  expected and the value seen quote the values a test holds.
  """
  @spec hide(term(), %{String.t() => String.t()}) :: term()
  def hide(term, dictionary) when map_size(dictionary) == 0, do: term

  def hide(term, dictionary) do
    # Each value's pattern is compiled once here, not once per string.
    # Matched as bytes, without the "u" flag, so that a value or a text that
    # is not valid UTF-8 (a header, a recorded body) is hidden instead of
    # raising. UTF-8 is self-synchronising: a valid value matched as bytes
    # in a valid text starts and ends on character boundaries. The
    # boundary check is then ASCII letters and digits only.
    by_value =
      dictionary
      |> Enum.sort_by(fn {_token, value} -> -byte_size(value) end)
      |> Enum.map(fn {token, value} ->
        regex = Regex.compile!("(?<![[:alnum:]])" <> Regex.escape(value) <> "(?![[:alnum:]])")

        {regex, token}
      end)

    hide_with(term, by_value)
  end

  # Each pass leaves the tokens already in the text alone, those an earlier
  # pass put there among them: a shorter hidden value (`masked`, or eight
  # hex digits) must not match inside one and corrupt it.
  defp hide_with(text, by_value) when is_binary(text) do
    Enum.reduce(by_value, text, fn {regex, token}, acc ->
      @pattern
      |> Regex.split(acc, include_captures: true)
      |> Enum.map_join(fn part ->
        if token?(part), do: part, else: Regex.replace(regex, part, token)
      end)
    end)
  end

  defp hide_with(%{} = map, by_value) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, hide_with(v, by_value)} end)

  defp hide_with(list, by_value) when is_list(list), do: Enum.map(list, &hide_with(&1, by_value))
  defp hide_with(other, _by_value), do: other

  defp key(tenant_id) do
    secret =
      case EndpointConfig.env([])[:secret_key_base] do
        secret when is_binary(secret) and secret != "" ->
          secret

        _missing ->
          warn_missing_secret()
          ""
      end

    :crypto.hash(:sha256, "#{secret}:masked-value-token:#{tenant_id}")
  end

  # Logged once per node: without the secret the tokens are unkeyed.
  defp warn_missing_secret do
    unless :persistent_term.get({__MODULE__, :missing_secret_warned}, false) do
      :persistent_term.put({__MODULE__, :missing_secret_warned}, true)
      Logger.warning("Masked value tokens are unkeyed: the endpoint has no secret_key_base")
    end
  end
end
