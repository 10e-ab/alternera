defmodule ReactiveProxy.RegexCache do
  @moduledoc """
  Centralized cache for compiled regular expressions.

  Uses the existing `:routing_rules_cache` ETS table (created by
  `ReactiveProxy.RoutingRules.start_cache/0` at application start).

  Compiling regex patterns is relatively expensive. This module provides a
  centralized cache to avoid recompiling the same patterns repeatedly.

  ## ReDoS Protection

  This module includes protection against Regular Expression Denial of Service
  (ReDoS) attacks through Erlang's built-in `match_limit` mechanism. When a
  pattern causes excessive backtracking, matching is aborted and logged.

  The default match_limit of 100,000 operations provides:
  - Fast failure (~1ms) for pathological patterns
  - Adequate headroom for legitimate complex patterns
  - Logging of potential attack attempts

  ## Usage

      # Compile a pattern (cached)
      {:ok, regex} = RegexCache.compile("^api/.*")

      # Compile with options (case insensitive)
      {:ok, regex} = RegexCache.compile("hello", "i")

      # Match helper (compiles and caches automatically)
      RegexCache.match?("^api/.*", "/api/users")
  """

  require Logger

  # Reuse the existing routing rules cache table
  @table_name :routing_rules_cache

  # Match limit to prevent ReDoS attacks.
  # Default Erlang limit is 10,000,000 (~116ms worst case).
  # We use 100,000 for faster failure (~1ms worst case).
  @match_limit 100_000

  @doc """
  Compiles a regex pattern, using the cache if available.

  Returns `{:ok, regex}` on success or `{:error, reason}` on failure.
  """
  @spec compile(String.t()) :: {:ok, Regex.t()} | {:error, term()}
  def compile(pattern) when is_binary(pattern) do
    compile(pattern, "")
  end

  @doc """
  Compiles a regex pattern with options, using the cache if available.

  Options are the same as `Regex.compile/2`:
  - "i" - case insensitive
  - "u" - enable unicode matching
  - "m" - multiline mode
  - etc.

  Returns `{:ok, regex}` on success or `{:error, reason}` on failure.
  """
  @spec compile(String.t(), String.t()) :: {:ok, Regex.t()} | {:error, term()}
  def compile(pattern, options) when is_binary(pattern) and is_binary(options) do
    # Cache key namespaced to avoid conflicts with other cache entries
    cache_key = {:regex, pattern, options}

    case lookup(cache_key) do
      {:ok, regex} ->
        {:ok, regex}

      :miss ->
        compile_and_cache(pattern, options, cache_key)
    end
  end

  def compile(nil, _options), do: {:error, :nil_pattern}
  def compile(_pattern, _options), do: {:error, :invalid_pattern}

  @doc """
  Compiles a regex pattern and raises on error.
  Uses the cache if available.
  """
  @spec compile!(String.t()) :: Regex.t()
  def compile!(pattern) do
    compile!(pattern, "")
  end

  @doc """
  Compiles a regex pattern with options and raises on error.
  Uses the cache if available.
  """
  @spec compile!(String.t(), String.t()) :: Regex.t()
  def compile!(pattern, options) do
    case compile(pattern, options) do
      {:ok, regex} -> regex
      {:error, reason} -> raise ArgumentError, "invalid regex pattern: #{inspect(reason)}"
    end
  end

  @doc """
  Checks if a pattern matches a string, compiling and caching the pattern if needed.
  Returns false if the pattern is invalid or if match_limit is exceeded.

  Uses Erlang's `:re` module directly with `match_limit` protection to prevent
  ReDoS attacks. If a pattern causes excessive backtracking, it logs a warning
  and returns false.
  """
  @spec match?(String.t(), String.t()) :: boolean()
  def match?(pattern, string) when is_binary(pattern) and is_binary(string) do
    safe_match(pattern, string, [])
  end

  @doc """
  Checks if a pattern matches a string (case insensitive).
  Returns false if the pattern is invalid or if match_limit is exceeded.
  """
  @spec match_case_insensitive?(String.t(), String.t()) :: boolean()
  def match_case_insensitive?(pattern, string)
      when is_binary(pattern) and is_binary(string) do
    safe_match(pattern, string, [:caseless])
  end

  # Performs regex matching with ReDoS protection via match_limit.
  # Uses Erlang's :re module directly for access to match_limit option.
  defp safe_match(pattern, string, extra_opts) do
    opts = [{:match_limit, @match_limit}, :report_errors | extra_opts]

    case :re.run(string, pattern, opts) do
      {:match, _} ->
        true

      :nomatch ->
        false

      {:error, :match_limit} ->
        Logger.warning(
          "ReDoS protection triggered: pattern exceeded match_limit " <>
            "(pattern=#{inspect(truncate(pattern, 100))}, " <>
            "input_length=#{byte_size(string)})"
        )

        false

      {:error, :match_limit_recursion} ->
        Logger.warning(
          "ReDoS protection triggered: pattern exceeded recursion limit " <>
            "(pattern=#{inspect(truncate(pattern, 100))}, " <>
            "input_length=#{byte_size(string)})"
        )

        false

      {:error, reason} ->
        Logger.debug(
          "Regex match error: #{inspect(reason)} for pattern #{inspect(truncate(pattern, 50))}"
        )

        false
    end
  end

  # Truncates a string to a maximum length for safe logging
  defp truncate(string, max_length) when byte_size(string) > max_length do
    String.slice(string, 0, max_length) <> "..."
  end

  defp truncate(string, _max_length), do: string

  # Private Functions

  defp lookup(cache_key) do
    case :ets.lookup(@table_name, cache_key) do
      [{^cache_key, regex}] -> {:ok, regex}
      [] -> :miss
    end
  rescue
    # Table might not exist yet in tests
    ArgumentError -> :miss
  end

  defp compile_and_cache(pattern, options, cache_key) do
    case Regex.compile(pattern, options) do
      {:ok, regex} = result ->
        # Cache the compiled regex
        try do
          :ets.insert(@table_name, {cache_key, regex})
        rescue
          ArgumentError -> :ok
        end

        result

      {:error, _} = error ->
        error
    end
  end
end
