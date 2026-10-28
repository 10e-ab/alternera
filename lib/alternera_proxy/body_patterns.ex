defmodule AlterneraProxy.BodyPatterns do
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
  through `AlterneraProxy.RegexCache`, because `Regex.replace/3` reports a
  match that ran past the limit as a body with nothing to replace.
  """

  require Logger

  alias AlterneraProxy.RegexCache

  @doc """
  Substitute every match of every pattern in `body` with `token`.

  `invalid_pattern_warning` is the caller's own sentence for the log line
  written when a pattern fails to compile; it says what happened to the body
  ("stored UNREDACTED", "left unmasked for search") so the line is
  actionable on its own.
  """
  @spec substitute(binary(), [binary()], binary(), String.t()) :: binary()
  def substitute(body, patterns, token, invalid_pattern_warning)
      when is_binary(body) and is_list(patterns) and is_binary(token) do
    Enum.reduce(patterns, body, fn pattern, acc ->
      substitute_one(acc, pattern, token, invalid_pattern_warning)
    end)
  end

  def substitute(body, _patterns, _token, _warning), do: body

  @doc """
  Remove every match of every pattern from `body`, key and all — the form
  `AlterneraProxy.Search.MaskedSearch` searches, which Postgres produces with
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
            token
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
    cond do
      String.contains?(match, "=") ->
        [key, _value] = String.split(match, "=", parts: 2)
        "#{key}=#{token}"

      String.contains?(match, ":") ->
        case String.split(match, ":", parts: 2) do
          [key, _value] -> "#{String.trim(key)}: \"#{token}\""
          _ -> token
        end

      true ->
        token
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
