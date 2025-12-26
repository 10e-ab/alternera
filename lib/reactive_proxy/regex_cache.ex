defmodule ReactiveProxy.RegexCache do
  @moduledoc """
  Centralized cache for compiled regular expressions.

  Uses the existing `:routing_rules_cache` ETS table (created by
  `ReactiveProxy.RoutingRules.start_cache/0` at application start).

  Compiling regex patterns is relatively expensive. This module provides a
  centralized cache to avoid recompiling the same patterns repeatedly.

  ## Usage

      # Compile a pattern (cached)
      {:ok, regex} = RegexCache.compile("^api/.*")

      # Compile with options (case insensitive)
      {:ok, regex} = RegexCache.compile("hello", "i")

      # Match helper (compiles and caches automatically)
      RegexCache.match?("^api/.*", "/api/users")
  """

  # Reuse the existing routing rules cache table
  @table_name :routing_rules_cache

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
  Returns false if the pattern is invalid.
  """
  @spec match?(String.t(), String.t()) :: boolean()
  def match?(pattern, string) when is_binary(pattern) and is_binary(string) do
    case compile(pattern) do
      {:ok, regex} -> Regex.match?(regex, string)
      {:error, _} -> false
    end
  end

  @doc """
  Checks if a pattern matches a string (case insensitive).
  Returns false if the pattern is invalid.
  """
  @spec match_case_insensitive?(String.t(), String.t()) :: boolean()
  def match_case_insensitive?(pattern, string)
      when is_binary(pattern) and is_binary(string) do
    case compile(pattern, "i") do
      {:ok, regex} -> Regex.match?(regex, string)
      {:error, _} -> false
    end
  end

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
