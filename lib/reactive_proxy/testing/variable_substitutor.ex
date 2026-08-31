defmodule ReactiveProxy.Testing.VariableSubstitutor do
  @moduledoc """
  Handles variable substitution in test/probe fields.

  Variables are referenced using `{{VARIABLE_NAME}}` syntax.
  Variable names must be uppercase with underscores and numbers only (e.g., API_KEY, BASE_URL_V2).

  ## Resolution Order

  When loading variables, the resolution order is:
  1. Environment-specific variables (from active environment)
  2. Global variables

  Environment variables override global variables with the same key.

  ## Secret Handling

  Secret values are decrypted only when needed for substitution.
  For logging/display, secrets are masked back to `{{VARIABLE_NAME}}` format.

  ## Caching

  Variables are cached in ETS to avoid repeated database queries during test matching.
  Cache is invalidated when variables are created, updated, or deleted.
  """

  alias ReactiveProxy.Testing.Variable

  require Logger

  # ETS table for caching variables
  @cache_table :variable_substitutor_cache

  # Pattern for {{VARIABLE_NAME}} - only uppercase letters, numbers, and underscores
  @variable_pattern ~r/\{\{([A-Z0-9_]+)\}\}/

  @doc """
  Initializes the ETS cache for variables.
  Should be called on application startup.
  """
  def init_cache do
    case :ets.info(@cache_table) do
      :undefined ->
        :ets.new(@cache_table, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Invalidates the variable cache for a tenant.
  Should be called when variables are created, updated, or deleted.
  """
  def invalidate_cache(tenant_id) do
    case :ets.info(@cache_table) do
      :undefined ->
        :ok

      _ ->
        # Delete all entries for this tenant (matching on tenant_id in the key tuple)
        match_spec = [
          {{{:"$1", :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ]

        :ets.select_delete(@cache_table, match_spec)
        :ok
    end
  end

  @doc """
  Clears the entire variable cache.
  """
  def clear_cache do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.delete_all_objects(@cache_table)
    end
  end

  @doc """
  Extracts all variable names from a string.

  Returns a unique list of variable names found in the string.

  ## Examples

      iex> extract_variables("{{BASE_URL}}/{{VERSION}}")
      ["BASE_URL", "VERSION"]

      iex> extract_variables("no variables")
      []
  """
  @spec extract_variables(String.t() | nil) :: [String.t()]
  def extract_variables(nil), do: []

  def extract_variables(string) when is_binary(string) do
    @variable_pattern
    |> Regex.scan(string)
    |> Enum.map(fn [_full, name] -> name end)
    |> Enum.uniq()
  end

  @doc """
  Substitutes variables in a string with their values.

  Unmatched variables are left unchanged (e.g., `{{MISSING}}` stays as `{{MISSING}}`).

  ## Examples

      iex> substitute("{{BASE_URL}}/api", %{"BASE_URL" => "https://example.com"})
      "https://example.com/api"
  """
  @spec substitute(String.t() | nil, map()) :: String.t() | nil
  def substitute(nil, _variables), do: nil
  def substitute("", _variables), do: ""

  def substitute(string, variables) when is_binary(string) and is_map(variables) do
    Regex.replace(@variable_pattern, string, fn _full_match, var_name ->
      Map.get(variables, var_name, "{{#{var_name}}}")
    end)
  end

  @doc """
  Recursively substitutes variables in a map.

  Handles nested maps and lists. Non-string values are preserved.

  ## Examples

      iex> substitute_map(%{"url" => "{{BASE_URL}}"}, %{"BASE_URL" => "https://example.com"})
      %{"url" => "https://example.com"}
  """
  @spec substitute_map(map() | nil, map()) :: map() | nil
  def substitute_map(nil, _variables), do: nil
  def substitute_map(map, _variables) when map == %{}, do: %{}

  def substitute_map(map, variables) when is_map(map) and is_map(variables) do
    Map.new(map, fn {key, value} ->
      {key, substitute_value(value, variables)}
    end)
  end

  defp substitute_value(value, variables) when is_binary(value) do
    substitute(value, variables)
  end

  defp substitute_value(value, variables) when is_map(value) do
    substitute_map(value, variables)
  end

  defp substitute_value(value, variables) when is_list(value) do
    Enum.map(value, &substitute_value(&1, variables))
  end

  defp substitute_value(value, _variables), do: value

  @doc """
  Masks secret values in a string, replacing them with their variable patterns.

  This is used for logging and displaying executed requests without exposing secrets.

  ## Examples

      iex> mask_secrets("Bearer secret-key-123", %{"API_KEY" => "secret-key-123"}, ["API_KEY"])
      "Bearer {{API_KEY}}"
  """
  @spec mask_secrets(String.t() | nil, map(), [String.t()]) :: String.t() | nil
  def mask_secrets(nil, _variables, _secret_keys), do: nil
  def mask_secrets("", _variables, _secret_keys), do: ""
  def mask_secrets(string, _variables, []), do: string

  def mask_secrets(string, variables, secret_keys) when is_binary(string) do
    Enum.reduce(secret_keys, string, fn key, acc ->
      case Map.get(variables, key) do
        nil -> acc
        "" -> acc
        value -> String.replace(acc, value, "{{#{key}}}")
      end
    end)
  end

  @doc """
  Loads all variables for a tenant, optionally filtered by environment.

  Returns a map of variable names to their values (secrets are decrypted).

  ## Arguments

  - `tenant_id` - The tenant UUID
  - `environment_id` - Optional environment UUID. If nil, only global variables are loaded.

  ## Resolution Order

  Environment variables override global variables with the same key.
  """
  @spec load_variables(String.t(), String.t() | nil) :: map()
  def load_variables(tenant_id, environment_id) do
    {variables, _secret_keys} = load_variables_with_secrets(tenant_id, environment_id)
    variables
  end

  @doc """
  Loads variables and returns both the variable map and the list of secret keys.

  This is useful when you need to mask secrets after substitution.

  ## Returns

  A tuple of `{variables_map, secret_keys_list}`
  """
  @spec load_variables_with_secrets(String.t() | nil, String.t() | nil) :: {map(), [String.t()]}
  # Variables are tenant-scoped, so with no tenant there are none to load. Both
  # reads below would fail with `Ash.Error.Invalid.TenantRequired` — a question
  # with a static answer, asked of the database and logged as an error on every
  # call. Not cached either: there is nothing to remember.
  def load_variables_with_secrets(nil, _environment_id), do: {%{}, []}

  def load_variables_with_secrets(tenant_id, environment_id) do
    cache_key = {tenant_id, environment_id}

    # Check cache first
    case lookup_cache(cache_key) do
      {:ok, cached} ->
        cached

      :miss ->
        # Load from database
        result = do_load_variables_with_secrets(tenant_id, environment_id)
        # Cache the result
        cache_put(cache_key, result)
        result
    end
  end

  defp lookup_cache(cache_key) do
    case :ets.info(@cache_table) do
      :undefined ->
        :miss

      _ ->
        case :ets.lookup(@cache_table, cache_key) do
          [{^cache_key, result}] -> {:ok, result}
          [] -> :miss
        end
    end
  end

  defp cache_put(cache_key, result) do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.insert(@cache_table, {cache_key, result})
    end
  end

  defp do_load_variables_with_secrets(tenant_id, environment_id) do
    # Load global variables first
    global_vars = load_global_variables(tenant_id)

    # Load environment-specific variables if environment_id provided
    env_vars =
      if environment_id do
        load_environment_variables(tenant_id, environment_id)
      else
        []
      end

    # Build variable map with environment overriding global
    {variables, secret_keys, undecryptable} =
      (global_vars ++ env_vars)
      |> Enum.reduce({%{}, [], []}, fn var, {vars_acc, secrets_acc, bad_acc} ->
        new_secrets =
          if var.is_secret && var.key not in secrets_acc do
            [var.key | secrets_acc]
          else
            secrets_acc
          end

        # A variable whose value cannot be produced (undecryptable secret or
        # absent value) must not enter the map as nil: substitute/2 would
        # crash on a nil replacement, and Map.has_key?-based checks would
        # treat it as resolved. Deleting the key (including a global value
        # this variable overrides) makes consumers report it as missing and
        # fail loudly instead.
        case Variable.fetch_decrypted_value(var) do
          {:ok, value} ->
            {Map.put(vars_acc, var.key, value), new_secrets, bad_acc}

          {:error, :decrypt_failed} ->
            {Map.delete(vars_acc, var.key), new_secrets, [var.key | bad_acc]}

          {:error, :no_value} ->
            {Map.delete(vars_acc, var.key), new_secrets, bad_acc}
        end
      end)

    # An environment variable overrides a global one of the same key, so a
    # global that failed to decrypt may have been repopulated by a working
    # env copy — reporting it as missing would send an operator chasing a
    # failure that isn't there. Keep only keys absent from the final map, and
    # dedupe: a key that failed in BOTH scopes was accumulated twice.
    log_undecryptable_secrets(
      tenant_id,
      undecryptable |> Enum.reject(&Map.has_key?(variables, &1)) |> Enum.uniq()
    )

    {variables, secret_keys}
  end

  # One line per variable load, not one per undecryptable key. These keys are
  # stale data that never fixes itself, so a per-key log repeats the same
  # message on every cache build and drowns the error log.
  defp log_undecryptable_secrets(_tenant_id, []), do: :ok

  defp log_undecryptable_secrets(tenant_id, keys) do
    Logger.error(
      "[VariableSubstitutor] #{length(keys)} secret variable(s) cannot be decrypted for " <>
        "tenant #{tenant_id} and will resolve as missing: #{Enum.join(Enum.sort(keys), ", ")} " <>
        "— the CLOAK_KEY encryption key likely changed since the values were saved; " <>
        "re-enter them"
    )
  end

  defp load_global_variables(tenant_id) do
    case ReactiveProxy.Testing.Variable
         |> Ash.Query.for_read(:list_global)
         |> Ash.read(tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, vars} ->
        vars

      {:error, error} ->
        Logger.error("Failed to load global variables: #{inspect(error)}")
        []
    end
  end

  defp load_environment_variables(tenant_id, environment_id) do
    case ReactiveProxy.Testing.Variable
         |> Ash.Query.for_read(:list_by_environment, %{environment_id: environment_id})
         |> Ash.read(tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, vars} ->
        vars

      {:error, error} ->
        Logger.error("Failed to load environment variables: #{inspect(error)}")
        []
    end
  end

  @doc """
  Validates that all variables referenced in a string are present in the variables map.

  ## Returns

  - `:ok` if all variables are present
  - `{:error, {:missing_variables, list}}` if some variables are missing
  """
  @spec validate_all_variables_present(String.t() | nil, map()) ::
          :ok | {:error, {:missing_variables, [String.t()]}}
  def validate_all_variables_present(nil, _variables), do: :ok
  def validate_all_variables_present("", _variables), do: :ok

  def validate_all_variables_present(string, variables) when is_binary(string) do
    required = extract_variables(string)

    missing =
      required
      |> Enum.reject(&Map.has_key?(variables, &1))

    if missing == [] do
      :ok
    else
      {:error, {:missing_variables, missing}}
    end
  end

  @doc """
  Validates all variables in multiple fields are present.

  Takes a list of strings to check and returns the first error found.
  """
  @spec validate_fields([String.t() | nil], map()) ::
          :ok | {:error, {:missing_variables, [String.t()]}}
  def validate_fields(fields, variables) do
    all_required =
      fields
      |> Enum.flat_map(&extract_variables/1)
      |> Enum.uniq()

    missing =
      all_required
      |> Enum.reject(&Map.has_key?(variables, &1))

    if missing == [] do
      :ok
    else
      {:error, {:missing_variables, missing}}
    end
  end
end
