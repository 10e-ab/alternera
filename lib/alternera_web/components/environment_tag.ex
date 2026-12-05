defmodule AlterneraWeb.Components.EnvironmentTag do
  @moduledoc """
  The environment a request runs in, as the screens show and pick it: a
  proxy user's or reverse site's Environment select, the Environment column
  of their lists, the Environment filter of the monitor's HTTP tab and of
  the Pipelines page's Executions tab, and the Environment line of an
  exchange's and an execution's details.

  Running requests in an environment is licensed (the `:environments`
  feature), but for the tenant's built-in Saved environment, which follows
  saves and every tenant has. `stages/2` is what these screens offer and
  name: every environment with the licence, Saved alone without it.
  `load/2` reads the tenant's environments in the tenant's order
  (`Testing.Environment.by_tenant`), the order the Environments page lists
  them in.

  A recorded row keeps the id of an environment deleted since (a soft
  reference), so `put_environment/2` names it "(deleted environment)" rather
  than dropping it.
  """
  use Phoenix.Component

  require Logger
  require Ash.Query

  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Testing.Environment

  @doc "The filter value for a row that ran in no environment."
  @spec none_value() :: String.t()
  def none_value, do: "none"

  @doc "Whether licensing covers running requests in an environment."
  @spec licensed?() :: boolean()
  def licensed?, do: Alternera.Licensing.feature_enabled?(:environments)

  @doc """
  The tenant's environments in its order; `[]` for no tenant, and on a
  failed read, which is logged.
  """
  @spec load(String.t() | nil, term()) :: [struct()]
  def load(nil, _actor), do: []

  def load(tenant_id, actor) do
    case Environment.by_tenant(tenant_id, tenant: tenant_id, actor: actor) do
      {:ok, environments} ->
        environments

      {:error, error} ->
        Logger.error("Failed to load environments for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc """
  The environments a request may run in, as these screens offer them:
  `load/2` while licensing covers environments, else the built-in Saved
  one alone. A tenant without Saved (its making failed, logged) gets it
  here.
  """
  @spec stages(String.t() | nil, term()) :: [struct()]
  def stages(tenant_id, actor) do
    environments = with_saved(load(tenant_id, actor), tenant_id, actor)
    if licensed?(), do: environments, else: Enum.filter(environments, & &1.builtin)
  end

  # A tenant whose Saved could not be made when it was created
  # (`Environment.ensure_saved/1`, logged there) gets it on the first
  # screen that offers environments.
  defp with_saved(environments, nil, _actor), do: environments

  defp with_saved(environments, tenant_id, actor) do
    if Enum.any?(environments, & &1.builtin) do
      environments
    else
      case Environment.ensure_saved(tenant_id) do
        {:ok, %{}} -> load(tenant_id, actor)
        _none_or_error -> environments
      end
    end
  end

  @doc "`load/2` while licensing covers environments, else `[]`."
  @spec load_if_licensed(String.t() | nil, term()) :: [struct()]
  def load_if_licensed(tenant_id, actor) do
    if licensed?(), do: load(tenant_id, actor), else: []
  end

  @doc """
  An `alternera_select`'s options, `{id, name}`, in the tenant's order:
  the environments that run here. A remote one runs its requests on its
  own installation, so it is left out, unless `current` (the record's
  environment now) names it, which shows marked so the form's refusal
  (`Accounts.Validations.EnvironmentInTenant`) makes sense. A `current`
  that `environments` lacks (one `stages/2` leaves out without the
  licence) shows last, marked, so a save keeps it.
  """
  @spec select_options([map()], String.t() | nil) :: [{String.t(), String.t()}]
  def select_options(environments, current \\ nil) do
    options =
      for environment <- environments,
          environment.location != :remote or environment.id == current do
        if environment.location == :remote,
          do: {environment.id, "#{environment.name} (on another installation)"},
          else: {environment.id, environment.name}
      end

    # A stored choice `stages/2` leaves out (the licence lapsed) stays
    # selected, so a save that does not touch it keeps it (`change/1`).
    if current in [nil, ""] or Enum.any?(options, &(elem(&1, 0) == current)),
      do: options,
      else: options ++ [{current, "Another environment (needs the environments licence)"}]
  end

  @doc """
  The environments a record that picks several (a trigger's places) may
  offer, in the tenant's order: those that run here, and a remote one
  only while `current` (the ids the record names now) holds it, so it
  can be unticked.
  """
  @spec placeable([map()], [String.t()]) :: [map()]
  def placeable(environments, current) do
    current = MapSet.new(current, &to_string/1)

    Enum.filter(
      environments,
      &(&1.location != :remote or MapSet.member?(current, to_string(&1.id)))
    )
  end

  @doc """
  An `alternera_filter_select`'s options, `{label, value}`: Any, None, then
  each environment in the tenant's order.
  """
  @spec filter_options([map()]) :: [{String.t(), String.t()}]
  def filter_options(environments) do
    [{"Any", ""}, {"None", none_value()} | Enum.map(environments, &{&1.name, &1.id})]
  end

  @doc "The environment `id` names among `environments`, or nil."
  @spec find([map()], String.t() | nil) :: map() | nil
  def find(_environments, nil), do: nil
  def find(environments, id), do: Enum.find(environments, &(&1.id == normalize_id(id)))

  @doc """
  The environment `id` names among `environments` (the tenant's whole
  list, `load/2`) for a list's Environment column: as it is while it
  applies, and named "… (needs the environments licence)" while licensing
  does not cover it (any but the built-in Saved one without the licence),
  as the edit form's select names it. nil for none or an id the list lacks.
  """
  @spec stored_label([map()], String.t() | nil) :: map() | nil
  def stored_label(environments, id) do
    case find(environments, id) do
      nil ->
        nil

      %{builtin: true} = environment ->
        environment

      environment ->
        if licensed?(),
          do: environment,
          else: %{environment | name: "#{environment.name} (needs the environments licence)"}
    end
  end

  @doc """
  What a form's Environment select changes, as a map to merge into the
  action's input. A form without the key (the select was not shown)
  changes nothing. "" (None) clears it, which is always allowed; an id sets
  it while licensing covers environments, read again here for a licence
  that lapsed under an open form, and the built-in Saved one always. The
  resource refuses an id of another tenant's environment.
  """
  @spec change(map()) :: map()
  def change(form_params) do
    case form_params["environment_id"] do
      "" ->
        %{environment_id: nil}

      id when is_binary(id) ->
        if licensed?() or saved?(id), do: %{environment_id: id}, else: %{}

      _ ->
        %{}
    end
  end

  @doc """
  Whether a row with `environment_id` passes the filter `value`: "" (Any)
  passes every row, `none_value/0` a row without one, an id the rows that
  ran in it. The live-row twin of `QueryBuilder.apply_environment_filter/2`.
  """
  @spec matches?(term(), String.t() | nil) :: boolean()
  def matches?(_environment_id, value) when value in [nil, ""], do: true
  def matches?(environment_id, "none"), do: is_nil(environment_id)

  def matches?(environment_id, value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> normalize_id(environment_id) == id
      :error -> true
    end
  end

  @doc """
  The filter `value` as a string, "" (Any) for none. Every tenant has the
  filter: it offers `stages/2`.
  """
  @spec sanitize_filter(String.t() | nil) :: String.t()
  def sanitize_filter(value) when is_binary(value), do: value
  def sanitize_filter(_value), do: ""

  @doc """
  Puts the environment `record` ran in on it as `environment_label`
  (`%{name, color}`) for its details: nil when it ran in none;
  "(deleted environment)" for an id
  whose environment is gone, "(environment unavailable)" when the read
  failed (logged).
  """
  @spec put_environment(map(), String.t() | nil) :: map()
  def put_environment(record, tenant_id) do
    Map.put(record, :environment_label, label(Map.get(record, :environment_id), tenant_id))
  end

  @doc """
  `put_environment/2` on many records from `environments`, the tenant's
  list already read (`load/2`), so a page of rows costs no read: an id the
  list lacks reads "(deleted environment)".
  """
  @spec put_environments([map()], [map()]) :: [map()]
  def put_environments(records, environments) do
    Enum.map(records, fn record ->
      Map.put(record, :environment_label, list_label(record, environments))
    end)
  end

  defp list_label(record, environments) do
    case Map.get(record, :environment_id) do
      nil ->
        nil

      id ->
        case find(environments, id) do
          nil -> %{name: "(deleted environment)", color: nil}
          environment -> %{name: environment.name, color: environment.color}
        end
    end
  end

  defp label(nil, _tenant_id), do: nil
  defp label(_id, nil), do: nil

  defp label(id, tenant_id), do: read_label(normalize_id(id), tenant_id)

  defp saved?(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> RequestEnvironment.builtin?(id)
      :error -> false
    end
  end

  defp read_label(id, tenant_id) do
    Environment
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :name, :color])
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %{name: name, color: color}} ->
        %{name: name, color: color}

      {:ok, nil} ->
        %{name: "(deleted environment)", color: nil}

      {:error, error} ->
        Logger.error("Failed to read environment #{id} of tenant #{tenant_id}: #{inspect(error)}")
        %{name: "(environment unavailable)", color: nil}
    end
  end

  @doc "A raw 16-byte id as its string form; any other value as it is."
  @spec normalize_id(term()) :: term()
  def normalize_id(<<_::128>> = raw), do: Ecto.UUID.load!(raw)
  def normalize_id(id), do: id

  attr :environment, :map, default: nil, doc: "`%{name, color}`, or nil for none"
  attr :id, :string, default: nil
  attr :none, :string, default: nil, doc: "What none reads as; nothing when nil"
  attr :class, :string, default: nil

  @doc """
  An environment's colour dot and name, as the Environments page lists it.
  """
  def environment_tag(assigns) do
    ~H"""
    <span :if={@environment} id={@id} class={["inline-flex items-center gap-1.5", @class]}>
      <span
        class="w-2.5 h-2.5 rounded-full shrink-0"
        style={"background-color: #{@environment.color || "#6B7280"}"}
        aria-hidden="true"
      ></span>
      <span class="text-gray-900 dark:text-white">{@environment.name}</span>
    </span>
    <span :if={!@environment && @none} id={@id} class="text-gray-400 dark:text-gray-500">
      {@none}
    </span>
    """
  end
end
