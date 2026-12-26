defmodule Alternera.BodyPatterns do
  @moduledoc """
  The one regex engine behind body masking and body redaction.

  `DataMasker` (display-time, reversible) and `DataRedactor` (write-time,
  permanent) both take a tenant's list of regex patterns and substitute
  every match in a body. They differ only in the token they substitute —
  the mask value, `[REDACTED]`, or `""` for search filtering — so the
  matching, the structure-preserving replacement and the invalid-pattern
  handling live here once. Keeping two copies let them drift: the
  WebSocket recorder was masking at write time because the masker's engine
  was the one it reached for.

  A match is replaced in a way that keeps its shape: `key=value` becomes
  `key=<token>`, a JSON `"key": "value"` becomes `"key": "<token>"`, and
  anything else is replaced whole. A pattern that does not compile is
  skipped with a warning naming the pattern — the body passes through
  untouched for that pattern, which the caller's warning text says out loud
  because a silently skipped pattern is data on disk or on screen that the
  operator believes is hidden.

  A pattern that compiles but runs past the match limit on a body is the
  other way round. The body is whatever a client or an upstream sent, so the
  sender decides whether the pattern finishes, and a pattern that did not
  finish has hidden nothing: the whole body is given up. `substitute/4`
  returns the token in its place, `remove/3` returns `""`, and
  `any_match?/3` answers that the body holds masked data. Matching goes
  through `Alternera.RegexCache`, because `Regex.replace/3` reports a
  match that ran past the limit as a body with nothing to replace.
  """

  require Logger

  alias Alternera.RegexCache

  @doc """
  Substitute every match of every pattern in `body` with `token`.

  `invalid_pattern_warning` is the caller's own sentence for the log line
  written when a pattern fails to compile; it says what happened to the body
  ("stored UNREDACTED", "left unmasked for search") so the line is
  actionable on its own.

  `token` may be a function of the value a match replaces (the part after
  `=` or `:`, unquoted, or the whole match): masking by tokens
  (`Alternera.MaskToken`) gives each value its own. A body given up
  for a pattern that did not finish is then the token of the whole body.
  """
  @spec substitute(binary(), [binary()], binary() | (binary() -> binary()), String.t()) ::
          binary()
  def substitute(body, patterns, token, invalid_pattern_warning)
      when is_binary(body) and is_list(patterns) and (is_binary(token) or is_function(token, 1)) do
    Enum.reduce(patterns, body, fn pattern, acc ->
      substitute_one(acc, pattern, token, invalid_pattern_warning)
    end)
  end

  def substitute(body, _patterns, _token, _warning), do: body

  @doc """
  The patterns of `patterns` that compile, compiled, for a caller that
  applies them many times over one body and should log a bad one once.
  `invalid_pattern_warning` is as in `substitute/4`.
  """
  @spec compile_all([binary()], String.t()) :: [Regex.t()]
  def compile_all(patterns, invalid_pattern_warning) when is_list(patterns) do
    Enum.flat_map(patterns, fn pattern ->
      case compile(pattern) do
        {:ok, regex} ->
          [regex]

        {:error, reason} ->
          warn(invalid_pattern_warning, pattern, reason)
          []
      end
    end)
  end

  @doc """
  Where the regexes match in `body`: `{start, length}` in bytes, empty
  matches left out, or `{:error, :match_limit}` when one ran past the match
  limit, which leaves nothing known about the body. `limit_factor` is as in
  `RegexCache.spans/3`.
  """
  @spec spans(binary(), [Regex.t()], pos_integer()) ::
          {:ok, [{non_neg_integer(), pos_integer()}]} | {:error, :match_limit}
  def spans(body, regexes, limit_factor \\ 1) when is_binary(body) and is_list(regexes) do
    Enum.reduce_while(regexes, {:ok, []}, fn regex, {:ok, spans} ->
      case RegexCache.spans(regex, body, limit_factor) do
        {:ok, found} ->
          {:cont, {:ok, Enum.filter(found, fn {_start, length} -> length > 0 end) ++ spans}}

        {:error, reason} ->
          warn_withheld(regex.source, reason, byte_size(body))
          {:halt, {:error, :match_limit}}
      end
    end)
  end

  @doc """
  `body` with each of `spans` (`spans/2`) replaced as `substitute/4` replaces
  a match. Spans that overlap are one match, and it keeps its key only when
  one of them covers the rest and none of the rest reaches into the key:
  otherwise it is replaced whole, since the key would be part of a match.
  """
  @spec replace_spans(binary(), [{non_neg_integer(), pos_integer()}], binary()) :: binary()
  def replace_spans(body, spans, token) when is_binary(body) and is_binary(token) do
    {pieces, from} =
      spans
      |> Enum.uniq()
      |> Enum.sort()
      |> merge_spans([])
      |> Enum.reduce({[], 0}, fn {{start, length} = span, parts}, {pieces, from} ->
        between = binary_part(body, from, start - from)
        matched = binary_part(body, start, length)

        replaced =
          if keeps_key?(matched, span, parts), do: replace_match(matched, token), else: token

        {[replaced, between | pieces], start + length}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(body, from, byte_size(body) - from) | pieces]))
  end

  # Each merged span with the spans it was made of.
  defp merge_spans([], merged), do: Enum.reverse(merged)

  defp merge_spans([{start, length} = span | rest], [{{last, last_length}, parts} | merged])
       when start < last + last_length do
    covered = {last, max(last_length, start + length - last)}
    merge_spans(rest, [{covered, [span | parts]} | merged])
  end

  defp merge_spans([span | rest], merged), do: merge_spans(rest, [{span, [span]} | merged])

  defp keeps_key?(_matched, _span, [_one]), do: true

  defp keeps_key?(matched, {start, _length} = span, parts) do
    value_start = start + key_size(matched)

    span in parts and
      Enum.all?(parts, fn {from, _} = part -> part == span or from >= value_start end)
  end

  # What `replace_match/2` keeps of a match, up to its `=` or `:`.
  defp key_size(matched) do
    separator = if String.contains?(matched, "="), do: "=", else: ":"

    case :binary.match(matched, separator) do
      {position, 1} -> position + 1
      :nomatch -> 0
    end
  end

  @doc """
  Remove every match of every pattern from `body`, key and all — the form
  `Alternera.MaskedSearch` searches, which Postgres produces with
  `regexp_replace(body, pattern, '', 'g')`. Unlike `substitute/4` it keeps
  nothing of the match, because the SQL side cannot.
  """
  @spec remove(binary(), [binary()], String.t()) :: binary()
  def remove(body, patterns, invalid_pattern_warning)
      when is_binary(body) and is_list(patterns) do
    Enum.reduce(patterns, body, fn pattern, acc ->
      case compile(pattern) do
        {:ok, regex} ->
          case RegexCache.replace(regex, acc, "") do
            {:ok, removed} ->
              removed

            {:error, reason} ->
              warn_withheld(pattern, reason, byte_size(acc))
              ""
          end

        {:error, reason} ->
          warn(invalid_pattern_warning, pattern, reason)
          acc
      end
    end)
  end

  def remove(body, _patterns, _warning), do: body

  @doc """
  Whether any pattern matches `body`. An invalid pattern counts as no match
  and logs `invalid_pattern_warning`.
  """
  @spec any_match?(binary(), [binary()], String.t()) :: boolean()
  def any_match?(body, patterns, invalid_pattern_warning)
      when is_binary(body) and is_list(patterns) do
    Enum.any?(patterns, fn pattern ->
      case compile(pattern) do
        {:ok, regex} ->
          case RegexCache.run_compiled(regex, body) do
            {:ok, matched?} ->
              matched?

            {:error, reason} ->
              warn_withheld(pattern, reason, byte_size(body))
              true
          end

        {:error, reason} ->
          warn(invalid_pattern_warning, pattern, reason)
          false
      end
    end)
  end

  def any_match?(_body, _patterns, _warning), do: false

  defp substitute_one(body, pattern, token, warning) when is_binary(pattern) do
    case compile(pattern) do
      {:ok, regex} ->
        case RegexCache.replace(regex, body, &replace_match(&1, token)) do
          {:ok, substituted} ->
            substituted

          {:error, reason} ->
            warn_withheld(pattern, reason, byte_size(body))
            token_for(token, body)
        end

      {:error, reason} ->
        warn(warning, pattern, reason)
        body
    end
  end

  defp substitute_one(body, _pattern, _token, _warning), do: body

  # Keep the key and swap only the value for the two shapes the patterns
  # are written for (`key=value`, `"key": "value"`); anything else goes whole.
  defp replace_match(match, token) do
    case split_match(match) do
      {:pair, key, value} -> "#{key}=#{token_for(token, value)}"
      {:json, key, value} -> "#{key}: \"#{token_for(token, value)}\""
      {:whole, value} -> token_for(token, value)
    end
  end

  defp split_match(match) do
    cond do
      String.contains?(match, "=") ->
        [key, value] = String.split(match, "=", parts: 2)
        {:pair, key, value}

      String.contains?(match, ":") ->
        [key, value] = String.split(match, ":", parts: 2)
        {:json, String.trim(key), value |> String.trim() |> unquote_value()}

      true ->
        {:whole, match}
    end
  end

  defp unquote_value("\"" <> rest = value) do
    if String.ends_with?(rest, "\""), do: String.slice(rest, 0..-2//1), else: value
  end

  defp unquote_value(value), do: value

  defp token_for(token, value) when is_function(token, 1), do: token.(value)
  defp token_for(token, _value), do: token

  @doc """
  The values every match of `patterns` in `body` hides, as `substitute/4`
  with a function token passes them, each once: the whole body when a
  pattern did not finish on it. `invalid_pattern_warning` is as in
  `substitute/4`.
  """
  @spec matched_values(binary(), [binary()], String.t()) :: [binary()]
  def matched_values(body, patterns, invalid_pattern_warning)
      when is_binary(body) and is_list(patterns) do
    regexes = compile_all(patterns, invalid_pattern_warning)

    case spans(body, regexes) do
      {:ok, found} ->
        found
        |> Enum.map(fn {start, length} -> binary_part(body, start, length) end)
        |> Enum.map(&match_value/1)
        |> Enum.uniq()

      {:error, :match_limit} ->
        [body]
    end
  end

  def matched_values(_body, _patterns, _warning), do: []

  defp match_value(match) do
    case split_match(match) do
      {:pair, _key, value} -> value
      {:json, _key, value} -> value
      {:whole, value} -> value
    end
  end

  defp compile(pattern) when is_binary(pattern), do: Regex.compile(pattern)
  defp compile(_pattern), do: {:error, :not_a_string}

  defp warn_withheld(pattern, reason, size) do
    Logger.warning(
      "[BodyPatterns] pattern did not finish on a #{size}-byte body (#{inspect(reason)}); " <>
        "the whole body is withheld. pattern=#{inspect(pattern)}"
    )
  end

  defp warn(warning, pattern, reason) do
    Logger.warning("#{warning} pattern=#{inspect(pattern)}, reason=#{inspect(reason)}")
  end
end
