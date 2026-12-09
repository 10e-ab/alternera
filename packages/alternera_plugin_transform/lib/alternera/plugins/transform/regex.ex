defmodule Alternera.Plugins.Transform.Regex do
  @moduledoc """
  The patterns of a Transform step's `regex_replace` actions, compiled once
  and matched under a backtracking limit.

  A pattern is tenant-authored and runs on whole bodies, so it gets the
  limit the proxy holds every user pattern to (`Alternera.RegexCache`'s
  100,000): `Regex.replace/3` runs under the VM's own 10,000,000 and reports
  a match that ran past it as no match, which would make a catastrophic
  pattern look like one that did not match. The matches are therefore
  walked once with `:re.run/3` under `match_limit` and `:report_errors`; only
  when that completes is the replacement made, with `Regex.replace/3` and
  its syntax (`\\1`, `\\g{1}`).

  `Regex.replace/3` raises on a replacement it cannot parse (`\\g{x}`, an
  unclosed `\\g{1`), so a replacement is checked first
  (`check_replacement/1`): when the step is saved, and again as it runs,
  since a template's resolved value can bring the syntax in.

  A compiled pattern is kept in the SDK's cache (`Plugin.Provisional.Cache`,
  under `"transform"`), keyed by its text: a pattern comes from a saved step,
  never from traffic.
  """

  alias Alternera.Plugin.Provisional.Cache

  require Logger

  @match_limit 100_000

  @doc "The pattern compiled, from the cache when it was compiled before."
  @spec compile(String.t()) :: {:ok, Regex.t()} | {:error, term()}
  def compile(pattern) when is_binary(pattern) do
    Cache.fetch("transform", {:regex, pattern}, fn -> Regex.compile(pattern) end)
  end

  @doc """
  Whether `Regex.replace/3` can take `replacement`: `:ok`, or
  `{:error, message}` for a `\\g{…}` group reference that is not a
  closed number. The check is the replacement parsed for real, on an
  empty match.
  """
  @spec check_replacement(String.t()) :: :ok | {:error, String.t()}
  def check_replacement(replacement) when is_binary(replacement) do
    _ = Regex.replace(~r//, "", replacement)
    :ok
  rescue
    _error in [MatchError, ArgumentError] ->
      {:error,
       "the replacement #{inspect(String.slice(replacement, 0, 100))} has a group " <>
         "reference that is not \\g{N} with N a number"}
  end

  @doc """
  Every match of `pattern` in `string` replaced: `{:ok, result}`, or
  `{:error, reason}` for a pattern that does not compile or that ran past
  the match or recursion limit (logged), or `{:error, {:replacement,
  message}}` for a replacement `check_replacement/1` refuses (logged).
  """
  @spec safe_replace(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def safe_replace(pattern, string, replacement)
      when is_binary(pattern) and is_binary(string) and is_binary(replacement) do
    with {:ok, regex} <- compile(pattern),
         :ok <- runnable_replacement(replacement) do
      opts = [:global, {:capture, :none}, {:match_limit, @match_limit}, :report_errors]

      case :re.run(string, regex.re_pattern, opts) do
        result when result in [:match, :nomatch] ->
          {:ok, Regex.replace(regex, string, replacement)}

        {:error, reason} when reason in [:match_limit, :match_limit_recursion] ->
          Logger.warning(
            "Transform regex_replace stopped: the pattern exceeded #{reason} " <>
              "(pattern=#{inspect(String.slice(pattern, 0, 100))}, " <>
              "input_length=#{byte_size(string)})"
          )

          {:error, reason}

        {:error, reason} ->
          Logger.warning("Transform regex_replace failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp runnable_replacement(replacement) do
    case check_replacement(replacement) do
      :ok ->
        :ok

      {:error, message} ->
        Logger.warning("Transform regex_replace stopped: #{message}")
        {:error, {:replacement, message}}
    end
  end
end
