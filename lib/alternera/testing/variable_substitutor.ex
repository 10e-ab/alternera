defmodule Alternera.Testing.VariableSubstitutor do
  @moduledoc """
  Loads the values of the `{{VARIABLE_NAME}}` references in test/probe fields.
  `Alternera.VariablePlaceholders` is the syntax and the substitution.

  ## Resolution Order

  When loading variables, the resolution order is:
  1. Environment-specific variables (of the environment the caller names)
  2. Global variables

  Environment variables override global variables with the same key.
  Without the `environments` licence an environment's variables are not
  read: every caller gets the global variables only, and the
  environment's rows stay stored for when the licence returns.

  ## Secret Handling

  Secret values are decrypted only when needed for substitution.
  For logging/display, secrets are masked back to `{{VARIABLE_NAME}}` format.

  ## Caching

  Variables are cached in ETS to avoid repeated database queries during test matching.
  Cache is invalidated when variables are created, updated, or deleted.
  """

  alias Alternera.KeptReads
  alias Alternera.StepWait
  alias Alternera.Testing.Variable

  require Ash.Query
  require Logger

  # ETS table for caching variables
  @cache_table :variable_substitutor_cache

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

  `ProbeExecutor` uses the secret keys to mask secret values in the
  `variables_used` it records. A key is listed when any scope defines it as
  secret, even if a plain variable in another scope supplies the value.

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
    environment_id = licensed_environment(environment_id)
    cache_key = {tenant_id, environment_id}

    # Check cache first
    case lookup_cache(cache_key) do
      {:ok, cached} ->
        cached

      :miss ->
        # A read that failed is not cached: "could not read" is not "no
        # variables", and until 2026-11-02 the empty result stood until the
        # tenant's next variable write. The request runs without variables
        # once; the next one asks again.
        case read_variables_with_secrets(tenant_id, environment_id) do
          {:ok, result} ->
            cache_put(cache_key, result)
            result

          :error ->
            {%{}, []}
        end
    end
  end

  @doc """
  `load_variables_with_secrets/2` that says when the read failed:
  `{:ok, {variables_map, secret_keys}}`, or `:error` (logged where it
  failed) rather than no variables. For a caller that acts on a variable
  being gone, which a failed read must not look like.
  """
  @spec fetch_variables_with_secrets(String.t(), String.t() | nil) ::
          {:ok, {map(), [String.t()]}} | :error
  def fetch_variables_with_secrets(tenant_id, environment_id) do
    environment_id = licensed_environment(environment_id)
    cache_key = {tenant_id, environment_id}

    case lookup_cache(cache_key) do
      {:ok, cached} ->
        {:ok, cached}

      :miss ->
        with {:ok, result} <- read_variables_with_secrets(tenant_id, environment_id) do
          cache_put(cache_key, result)
          {:ok, result}
        end
    end
  end

  # The environment a load reads: the one named while `environments` is
  # licensed, else none (globals only). Decided before the cache key, so a
  # licence change picks the other key rather than a stale entry.
  defp licensed_environment(nil), do: nil

  defp licensed_environment(environment_id) do
    if Alternera.Licensing.feature_enabled?(:environments), do: environment_id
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

  defp read_variables_with_secrets(tenant_id, environment_id),
    do: StepWait.run(fn -> do_load_variables_with_secrets(tenant_id, environment_id) end)

  defp do_load_variables_with_secrets(tenant_id, environment_id) do
    KeptReads.read({:variables, tenant_id, environment_id}, fn ->
      read_variables(tenant_id, environment_id)
    end)
  end

  defp read_variables(tenant_id, environment_id) do
    with {:ok, global_vars} <- load_global_variables(tenant_id),
         {:ok, env_vars} <- load_environment_variables(tenant_id, environment_id) do
      {:ok, build_variables(tenant_id, global_vars, env_vars)}
    end
  end

  defp build_variables(tenant_id, global_vars, env_vars) do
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

  @doc """
  The names of the tenant's variables, `%{plain: names, secret: names}`,
  each sorted, an environment's kind winning over the global one's: read
  from the records' keys and secret flags, so no value is decrypted, and a
  variable whose value cannot be produced is still named. A read that
  fails is logged and names none.
  """
  @spec variable_names(String.t() | nil, String.t() | nil) ::
          %{plain: [String.t()], secret: [String.t()]}
  def variable_names(nil, _environment_id), do: %{plain: [], secret: []}

  def variable_names(tenant_id, environment_id) do
    environment_id = licensed_environment(environment_id)

    with {:ok, global_vars} <- load_global_variables(tenant_id),
         {:ok, env_vars} <- load_environment_variables(tenant_id, environment_id) do
      kinds = Map.new(global_vars ++ env_vars, &{to_string(&1.key), &1.is_secret == true})

      %{
        plain: for({name, false} <- kinds, do: name) |> Enum.sort(),
        secret: for({name, true} <- kinds, do: name) |> Enum.sort()
      }
    else
      :error -> %{plain: [], secret: []}
    end
  end

  @doc """
  `variable_names/2` for every environment a request can run in: the
  global variables alone (`environment: nil`), then each environment that
  has variables of its own, by name, its kinds over the global ones'. A
  check that must hold wherever the pipeline runs
  (`Pipelines.Changes.ValidateTenantVars`) checks each. Without the
  `environments` licence only the global one. A read that fails is logged
  and names none.
  """
  @spec variable_names_everywhere(String.t() | nil) :: [
          %{environment: String.t() | nil, plain: [String.t()], secret: [String.t()]}
        ]
  def variable_names_everywhere(nil), do: [%{environment: nil, plain: [], secret: []}]

  def variable_names_everywhere(tenant_id) do
    case Alternera.Testing.Variable
         |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
         |> Ash.read(tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, vars} ->
        {global, own} = Enum.split_with(vars, &(&1.is_global == true))
        global_kinds = kinds(global)

        own =
          if Alternera.Licensing.feature_enabled?(:environments),
            do:
              own |> Enum.reject(&is_nil(&1.environment_id)) |> Enum.group_by(& &1.environment_id),
            else: %{}

        environments = environment_names(tenant_id, Map.keys(own))

        [
          Map.put(names_of(global_kinds), :environment, nil)
          | own
            |> Enum.map(fn {environment_id, env_vars} ->
              global_kinds
              |> Map.merge(kinds(env_vars))
              |> names_of()
              |> Map.put(:environment, Map.get(environments, environment_id, environment_id))
            end)
            |> Enum.sort_by(& &1.environment)
        ]

      {:error, error} ->
        Logger.error("Failed to load the variables of tenant #{tenant_id}: #{inspect(error)}")
        [%{environment: nil, plain: [], secret: []}]
    end
  end

  # The names of the environments `ids`, by id; a failed read is logged and
  # the ids stand for themselves.
  defp environment_names(_tenant_id, []), do: %{}

  defp environment_names(tenant_id, ids) do
    case Alternera.Testing.Environment
         |> Ash.Query.filter(id in ^ids)
         |> Ash.Query.select([:id, :name])
         |> Ash.read(tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, environments} ->
        Map.new(environments, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error("Failed to load the environments of tenant #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  defp kinds(vars), do: Map.new(vars, &{to_string(&1.key), &1.is_secret == true})

  defp names_of(kinds) do
    %{
      plain: for({name, false} <- kinds, do: name) |> Enum.sort(),
      secret: for({name, true} <- kinds, do: name) |> Enum.sort()
    }
  end

  defp load_global_variables(tenant_id) do
    case Alternera.Testing.Variable
         |> Ash.Query.for_read(:list_global)
         |> Ash.read(tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, vars} ->
        {:ok, vars}

      {:error, error} ->
        Logger.error("Failed to load global variables: #{inspect(error)}")
        :error
    end
  end

  defp load_environment_variables(_tenant_id, nil), do: {:ok, []}

  defp load_environment_variables(tenant_id, environment_id) do
    case Alternera.Testing.Variable
         |> Ash.Query.for_read(:list_by_environment, %{environment_id: environment_id})
         |> Ash.read(tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, vars} ->
        {:ok, vars}

      {:error, error} ->
        Logger.error("Failed to load environment variables: #{inspect(error)}")
        :error
    end
  end
end
