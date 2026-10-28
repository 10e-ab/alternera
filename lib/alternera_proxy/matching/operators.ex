defmodule AlterneraProxy.Matching.Operators do
  @moduledoc """
  The string comparisons the condition types share
  (`AlterneraProxy.Matching.Conditions`).

  Each function answers one question about a request value and a pattern
  and never raises: a value or a pattern that is not text compares by
  equality and nothing else. Every user regex runs through
  `AlterneraProxy.RegexCache`, under its backtracking limit; a pattern that
  does not compile, or that runs past the limit, does not match (RegexCache
  logs it).

    * `compare/3` — the generic operator table: `equals` (and
      `equals_without_query`, whose query stripping the caller has done),
      `starts_with`, `contains`, `regex` (unanchored), `wildcard`
      (anchored, `*` is any run, case-insensitive); any other operator is
      equality.
    * `wildcard?/2` — the `*` glob alone.
    * `glob?/2` — a glob, or, when the pattern starts with `^` and
      compiles, that regex, anchored by its author (the host-pattern
      reading the pipelines engine has always given a `^` pattern).
    * `paths_equal?/2`, `path_starts_with?/2` — path comparisons that
      tolerate a difference in leading slashes.
    * `template_match/2` — a path against a path template
      (`AlterneraProxy.Matching.PathTemplate`), with the values it names.
  """

  require Logger

  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.RegexCache

  @doc """
  Compares `value` with `pattern` under `operator`.
  """
  @spec compare(term(), term(), String.t() | nil) :: boolean()
  def compare(value, pattern, operator) when is_binary(value) and is_binary(pattern) do
    case operator do
      "equals" -> value == pattern
      "equals_without_query" -> value == pattern
      "starts_with" -> String.starts_with?(value, pattern)
      "contains" -> String.contains?(value, pattern)
      "regex" -> RegexCache.match?(pattern, value)
      "wildcard" -> wildcard?(value, pattern)
      _other -> value == pattern
    end
  end

  def compare(value, pattern, _operator), do: value == pattern

  @doc """
  Whether `value` matches the `*` glob `pattern`, anchored at both ends and
  case-insensitive. Every other character is literal.
  """
  @spec wildcard?(term(), term()) :: boolean()
  def wildcard?(value, pattern) when is_binary(value) and is_binary(pattern) do
    regex_pattern =
      pattern
      |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
      |> String.replace("*", ".*")

    RegexCache.match_case_insensitive?("^#{regex_pattern}$", value)
  end

  def wildcard?(_value, _pattern), do: false

  @doc """
  A glob, or a regex when the pattern starts with `^` and compiles. The
  regex is case-sensitive and anchored only where its author anchored it.
  """
  @spec glob?(term(), term()) :: boolean()
  def glob?(value, pattern), do: wildcard?(value, pattern) or anchored_regex?(value, pattern)

  defp anchored_regex?(value, "^" <> _ = pattern) when is_binary(value) do
    case RegexCache.compile(pattern) do
      {:ok, regex} ->
        RegexCache.match_compiled?(regex, value)

      {:error, reason} ->
        # Not a regex after all: the glob reading (`wildcard?/2`) answers it.
        Logger.debug("Pattern #{inspect(pattern)} is not a regex: #{inspect(reason)}")
        false
    end
  end

  defp anchored_regex?(_value, _pattern), do: false

  @doc """
  Path equality that tolerates a leading-slash difference: the raw paths,
  or both with their leading slashes trimmed.
  """
  @spec paths_equal?(term(), term()) :: boolean()
  def paths_equal?(path, pattern) when is_binary(path) and is_binary(pattern) do
    path == pattern or String.trim_leading(path, "/") == String.trim_leading(pattern, "/")
  end

  def paths_equal?(path, pattern), do: path == pattern

  @doc """
  Path prefix that tolerates a leading-slash difference, as `paths_equal?/2`.
  """
  @spec path_starts_with?(term(), term()) :: boolean()
  def path_starts_with?(path, pattern) when is_binary(path) and is_binary(pattern) do
    String.starts_with?(path, pattern) or
      String.starts_with?(String.trim_leading(path, "/"), String.trim_leading(pattern, "/"))
  end

  def path_starts_with?(_path, _pattern), do: false

  @doc """
  Matches `path` against the path template `template`
  (`AlterneraProxy.Matching.PathTemplate`): `{:ok, params}`, the names it
  declares to their percent-decoded values, or `:no_match`.
  """
  @spec template_match(term(), term()) :: {:ok, %{String.t() => String.t()}} | :no_match
  defdelegate template_match(path, template), to: PathTemplate, as: :match
end
