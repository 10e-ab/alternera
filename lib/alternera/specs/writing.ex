defmodule Alternera.Specs.Writing do
  @moduledoc """
  The writes behind `Specs.Library`, one thing at a time: a spec, its
  features, its scenarios and what they link to. Each runs as `actor`
  under the resources' policies and finds what it changes within the
  tenant, so an id of another tenant is `{:error, :not_found}`.

  A write that touches several rows (a feature renamed with its
  scenarios, a scenario moved among its neighbours) runs in one
  transaction. Attributes are taken under atom or string keys, as a page
  and an MCP tool give them.
  """

  require Ash.Query
  require Logger

  alias Alternera.Repo
  alias Alternera.Specs.Link
  alias Alternera.Specs.Rows
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets

  @content [:text, :given, :when, :then, :question]

  # Specs

  @doc false
  def create(tenant_id, actor, attrs),
    do:
      Ash.create(Spec, take(attrs, [:name, :summary, :features]), actor: actor, tenant: tenant_id)

  @doc false
  def update(tenant_id, actor, spec_id, attrs) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         do: Ash.update(spec, take(attrs, [:name, :summary]), actor: actor)
  end

  @doc false
  def delete(tenant_id, actor, spec_id) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         do: Ash.destroy(spec, actor: actor)
  end

  # Features

  @doc false
  def add_feature(tenant_id, actor, spec_id, name, index) when is_binary(name) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id) do
      at = index || length(spec.features)
      put_features(spec, actor, List.insert_at(spec.features, at, name))
    end
  end

  @doc false
  def rename_feature(tenant_id, actor, spec_id, from, to) when is_binary(to) do
    to = String.trim(to)

    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         :ok <- has_feature(spec, from) do
      features = Enum.map(spec.features, &if(&1 == from, do: to, else: &1))

      transaction(fn ->
        with {:ok, spec} <- put_features(spec, actor, features),
             {:ok, scenarios} <- under(spec, actor, from),
             :ok <- each(scenarios, &move(&1, actor, %{feature: to})),
             do: {:ok, spec}
      end)
    end
  end

  @doc false
  def reorder_features(tenant_id, actor, spec_id, names) when is_list(names) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id) do
      if Enum.sort(names) == Enum.sort(spec.features),
        do: put_features(spec, actor, names),
        else: {:error, "The order must name each of the spec's features once."}
    end
  end

  @doc false
  def remove_feature(tenant_id, actor, spec_id, name) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         :ok <- has_feature(spec, name),
         {:ok, scenarios} <- under(spec, actor, name) do
      case length(scenarios) do
        0 ->
          put_features(spec, actor, spec.features -- [name])

        count ->
          {:error,
           "The feature has #{count} #{if count == 1, do: "scenario", else: "scenarios"}: " <>
             "move or remove them first."}
      end
    end
  end

  @doc false
  def put_features(%Spec{features: features} = spec, _actor, features), do: {:ok, spec}

  def put_features(%Spec{} = spec, actor, features),
    do: Ash.update(spec, %{features: features}, actor: actor)

  defp has_feature(spec, name) do
    if name in spec.features,
      do: :ok,
      else: {:error, "The spec has no feature #{inspect(name)}."}
  end

  # Scenarios

  @doc false
  def add_scenario(tenant_id, actor, spec_id, attrs) do
    attrs = take(attrs, [:feature, :position, :added_in_version | @content])

    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         {:ok, siblings} <- under(spec, actor, attrs[:feature]) do
      at = min(attrs[:position] || length(siblings), length(siblings))

      transaction(fn ->
        with {:ok, scenario} <- insert(spec, actor, Map.put(attrs, :position, at)),
             :ok <- renumber(List.insert_at(siblings, at, scenario), actor),
             do: {:ok, scenario}
      end)
    end
  end

  @doc false
  def insert(%Spec{} = spec, actor, attrs) do
    attrs = attrs |> tidy() |> Map.put(:spec_id, spec.id)
    Ash.create(Scenario, attrs, action: :add, actor: actor, tenant: spec.tenant_id)
  end

  @doc false
  def update_scenario(tenant_id, actor, scenario_id, attrs) do
    with {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id),
         do: edit(scenario, actor, take(attrs, @content))
  end

  @doc false
  def revise_scenario(tenant_id, actor, scenario_id, attrs) do
    content = take(attrs, @content)
    feature = attrs |> take([:feature]) |> Map.get(:feature)

    with {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id) do
      transaction(fn ->
        with {:ok, edited} <- edit(scenario, actor, content),
             do: rehome(tenant_id, actor, edited, feature)
      end)
    end
  end

  defp rehome(_tenant_id, _actor, scenario, feature) when feature in [nil, ""],
    do: {:ok, scenario}

  defp rehome(_tenant_id, _actor, %Scenario{feature: feature} = scenario, feature),
    do: {:ok, scenario}

  defp rehome(tenant_id, actor, scenario, feature),
    do: move_scenario(tenant_id, actor, scenario.id, feature, nil)

  @doc false
  def edit(%Scenario{} = scenario, actor, attrs) do
    attrs = tidy(attrs)

    if Enum.all?(attrs, fn {key, value} -> Map.fetch!(scenario, key) == value end),
      do: {:ok, scenario},
      else: Ash.update(scenario, attrs, action: :edit, actor: actor)
  end

  @doc false
  def move_scenario(tenant_id, actor, scenario_id, feature, index) do
    with {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id),
         {:ok, spec} <- fetch(Spec, tenant_id, actor, scenario.spec_id),
         feature = feature || scenario.feature,
         {:ok, siblings} <- under(spec, actor, feature) do
      others = Enum.reject(siblings, &(&1.id == scenario.id))
      at = min(index || length(others), length(others))

      transaction(fn ->
        with {:ok, moved} <- move(scenario, actor, %{feature: feature, position: at}),
             :ok <- renumber(List.insert_at(others, at, moved), actor),
             do: {:ok, moved}
      end)
    end
  end

  @doc false
  def move(%Scenario{} = scenario, actor, attrs) do
    if Enum.all?(attrs, fn {key, value} -> Map.fetch!(scenario, key) == value end),
      do: {:ok, scenario},
      else: Ash.update(scenario, attrs, action: :move, actor: actor)
  end

  @doc false
  def remove_scenario(tenant_id, actor, scenario_id) do
    with {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id),
         do: Ash.destroy(scenario, actor: actor)
  end

  @doc "Gives each of `scenarios` its place in the list as its position."
  @spec renumber([Scenario.t()], term()) :: :ok | {:error, term()}
  def renumber(scenarios, actor) do
    scenarios
    |> Enum.with_index()
    |> each(fn {scenario, index} -> move(scenario, actor, %{position: index}) end)
  end

  @doc "The spec's scenarios under `feature`, or all of them for nil, in order."
  @spec under(Spec.t(), term(), String.t() | nil) :: {:ok, [Scenario.t()]} | {:error, term()}
  def under(%Spec{} = spec, actor, feature) do
    query =
      Scenario
      |> Ash.Query.filter(spec_id == ^spec.id)
      |> Ash.Query.sort(position: :asc, inserted_at: :asc, id: :asc)

    query = if feature, do: Ash.Query.filter(query, feature == ^feature), else: query
    Ash.read(query, actor: actor, tenant: spec.tenant_id)
  end

  # The lines of Given and Then trimmed, the blank ones left out: a pasted
  # list keeps its empty lines otherwise, and the resource refuses them.
  defp tidy(attrs) do
    Map.new(attrs, fn
      {key, lines} when key in [:given, :then] and is_list(lines) -> {key, lines(lines)}
      {key, nil} when key in [:given, :then] -> {key, []}
      {key, text} when key in [:when, :question, :text] and is_binary(text) -> {key, blank(text)}
      pair -> pair
    end)
  end

  defp lines(lines),
    do: lines |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))

  defp blank(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  # Landscape: flows and data rows

  @landscape %{
    flows: %{main: "name", missing: "A flow needs a name.", gone: "The spec has no such flow."},
    data_rows: %{
      main: "what",
      missing: "A data row needs what moves.",
      gone: "The spec has no such data row."
    }
  }

  @doc false
  def set_rows(tenant_id, actor, spec_id, field, rows)
      when is_map_key(@landscape, field) and is_list(rows) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id) do
      transaction(fn ->
        with {:ok, spec} <- locked(spec), do: put_rows(spec, actor, field, rows)
      end)
    end
  end

  @doc false
  def put_row(tenant_id, actor, spec_id, field, row, index)
      when is_map_key(@landscape, field) and is_map(row) do
    id = row_id(row) || Ecto.UUID.generate()
    row = row |> Map.delete(:id) |> Map.put("id", id)

    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id) do
      transaction(fn ->
        with {:ok, spec} <- locked(spec),
             rows = Rows.put(Map.fetch!(spec, field), row, index),
             {:ok, spec} <- put_rows(spec, actor, field, rows) do
          case Rows.find(Map.fetch!(spec, field), id) do
            nil -> {:error, @landscape[field].missing}
            saved -> {:ok, saved}
          end
        end
      end)
    end
  end

  @doc false
  def remove_row(tenant_id, actor, spec_id, field, row_id) when is_map_key(@landscape, field) do
    with {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id) do
      transaction(fn ->
        with {:ok, spec} <- locked(spec) do
          rows = Map.fetch!(spec, field)

          if is_binary(row_id) and Rows.find(rows, row_id),
            do: put_rows(spec, actor, field, Rows.remove(rows, row_id)),
            else: {:error, @landscape[field].gone}
        end
      end)
    end
  end

  # A row that is dropped for want of its main column would vanish in
  # silence from a whole list too, so it is refused here.
  defp put_rows(spec, actor, field, rows) do
    main = @landscape[field].main

    if Enum.all?(rows, &(is_map(&1) and filled?(&1[main] || &1[String.to_existing_atom(main)]))),
      do: Ash.update(spec, %{field => rows}, action: :set_landscape, actor: actor),
      else: {:error, @landscape[field].missing}
  end

  defp filled?(text), do: is_binary(text) and String.trim(text) != ""

  defp row_id(row) do
    case row["id"] || row[:id] do
      id when is_binary(id) and id != "" -> id
      _none -> nil
    end
  end

  # Links

  @doc false
  def link(tenant_id, actor, spec_id, kind, target_id, opts) do
    with {:ok, kind} <- kind(kind),
         {:ok, target_id} <- cast(target_id),
         {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         {:ok, existing} <- find_link(spec, actor, kind, target_id) do
      attrs = %{spec_id: spec.id, kind: kind, target_id: target_id}
      put_link(existing, actor, Keyword.fetch(opts, :role), attrs, tenant_id)
    end
  end

  # A link that is there keeps its role unless one is given.
  defp put_link(nil, actor, role, attrs, tenant_id) do
    attrs =
      case role do
        {:ok, role} -> Map.put(attrs, :role, role)
        :error -> attrs
      end

    Ash.create(Link, attrs, actor: actor, tenant: tenant_id)
  end

  defp put_link(%Link{role: role} = link, _actor, {:ok, role}, _attrs, _tenant_id),
    do: {:ok, link}

  defp put_link(%Link{} = link, _actor, :error, _attrs, _tenant_id), do: {:ok, link}

  defp put_link(%Link{} = link, actor, {:ok, role}, _attrs, _tenant_id),
    do: Ash.update(link, %{role: role}, actor: actor)

  @doc false
  def unlink(tenant_id, actor, spec_id, kind, target_id) do
    with {:ok, kind} <- kind(kind),
         {:ok, target_id} <- cast(target_id),
         {:ok, spec} <- fetch(Spec, tenant_id, actor, spec_id),
         {:ok, %Link{} = link} <- find_link(spec, actor, kind, target_id) do
      case transaction(fn -> unlink_with_rows(spec, actor, link) end) do
        {:ok, :ok} -> :ok
        {:error, error} -> {:error, error}
      end
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  # A system leaves with the flows and data rows that use it
  # (`Specs.UnlinkEffect` says which beforehand): a flow naming a system
  # the spec no longer links to could not be saved again.
  defp unlink_with_rows(spec, actor, %Link{kind: :system} = link) do
    with {:ok, spec} <- locked(spec),
         {:ok, using} <- using(spec, link),
         {:ok, _spec} <- drop_rows(spec, actor, link, using),
         :ok <- Ash.destroy(link, actor: actor),
         do: {:ok, :ok}
  end

  defp unlink_with_rows(_spec, actor, link) do
    with :ok <- Ash.destroy(link, actor: actor), do: {:ok, :ok}
  end

  @doc "The flows and data rows of the spec that use the system a link points at: `{:ok, %{flows:, data:}}`."
  @spec using(Spec.t(), Link.t() | %{target_id: String.t(), target_name: String.t() | nil}) ::
          {:ok, %{flows: [map()], data: [map()]}} | {:error, term()}
  def using(%Spec{} = spec, %{target_id: target_id, target_name: kept_name}) do
    id = to_string(target_id)

    with {:ok, names} <- Targets.names(spec.tenant_id, :system, [id]) do
      {:ok,
       %{
         flows: Rows.flows_using(spec.flows, id),
         data: Rows.data_using(spec.data_rows, [names[id] || kept_name])
       }}
    end
  end

  defp drop_rows(spec, _actor, _link, %{flows: [], data: []}), do: {:ok, spec}

  defp drop_rows(spec, actor, link, %{flows: flows, data: data}) do
    Logger.info(
      "Specs: unlinking system #{link.target_id} (#{link.target_name}) from spec #{spec.id} " <>
        "removes #{length(flows)} flow(s) (#{Enum.map_join(flows, ", ", & &1["name"])}) and " <>
        "#{length(data)} data row(s) (#{Enum.map_join(data, ", ", & &1["what"])})"
    )

    attrs = %{flows: spec.flows -- flows, data_rows: spec.data_rows -- data}
    Ash.update(spec, attrs, action: :set_landscape, actor: actor)
  end

  defp kind(kind) do
    case Targets.parse_kind(kind) do
      nil -> {:error, "A spec links to a system, a pipeline or an api_definition."}
      kind -> {:ok, kind}
    end
  end

  defp find_link(spec, actor, kind, target_id) do
    Link
    |> Ash.Query.filter(spec_id == ^spec.id and kind == ^kind and target_id == ^target_id)
    |> Ash.read_one(actor: actor, tenant: spec.tenant_id)
  end

  @doc false
  def link_test(tenant_id, actor, scenario_id, test_id) do
    with {:ok, test_id} <- cast(test_id),
         {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id),
         {:ok, nil} <- find_pair(scenario, actor, test_id) do
      attrs = %{scenario_id: scenario.id, pipeline_test_id: test_id}
      Ash.create(ScenarioTest, attrs, actor: actor, tenant: tenant_id)
    end
  end

  @doc false
  def unlink_test(tenant_id, actor, scenario_id, test_id) do
    with {:ok, test_id} <- cast(test_id),
         {:ok, scenario} <- fetch(Scenario, tenant_id, actor, scenario_id),
         {:ok, %ScenarioTest{} = pair} <- find_pair(scenario, actor, test_id) do
      Ash.destroy(pair, actor: actor)
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp find_pair(scenario, actor, test_id) do
    ScenarioTest
    |> Ash.Query.filter(scenario_id == ^scenario.id and pipeline_test_id == ^test_id)
    |> Ash.read_one(actor: actor, tenant: scenario.tenant_id)
  end

  # Shared with `Specs.Document`

  @doc "One record of the tenant that `actor` may read, or `{:error, :not_found}`."
  @spec fetch(module(), String.t(), term(), term()) :: {:ok, struct()} | {:error, term()}
  def fetch(resource, tenant_id, actor, id) do
    with {:ok, id} <- cast(id),
         {:ok, %{} = record} <-
           Ash.get(resource, id, actor: actor, tenant: tenant_id, not_found_error?: false) do
      {:ok, record}
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp cast(id) do
    case is_binary(id) && byte_size(id) == 36 && Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      _not_an_id -> {:error, :not_found}
    end
  end

  @doc "The `keys` of `attrs` that are there, under atom or string keys, as atom keys."
  @spec take(map(), [atom()]) :: map()
  def take(attrs, keys) do
    for key <- keys, reduce: %{} do
      taken ->
        case attrs do
          %{^key => value} -> Map.put(taken, key, value)
          _ -> take_string(taken, attrs, key)
        end
    end
  end

  defp take_string(taken, attrs, key) do
    case Map.fetch(attrs, Atom.to_string(key)) do
      {:ok, value} -> Map.put(taken, key, value)
      :error -> taken
    end
  end

  @doc "Runs `fun` on each of `items` until one fails: `:ok`, or the first `{:error, _}`."
  @spec each(Enumerable.t(), (term() -> {:ok, term()} | {:error, term()})) ::
          :ok | {:error, term()}
  def each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:ok, _done} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  @doc """
  The spec as it is now, its row locked until the transaction ends. A
  spec's flows and data rows are each one list, written whole: without
  the lock, two saves that read the same list would each write theirs and
  the first would be lost. Call it inside `transaction/1`, on a spec the
  actor was already allowed to read (the read here skips the policies).
  """
  @spec locked(Spec.t()) :: {:ok, Spec.t()} | {:error, term()}
  def locked(%Spec{id: id, tenant_id: tenant_id}) do
    Spec
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %Spec{} = spec} -> {:ok, spec}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Runs `fun` in a transaction, rolling back on `{:error, _}`."
  @spec transaction((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def transaction(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, value} -> value
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end
end
