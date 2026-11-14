defmodule AlterneraProxy.Pipelines.VariableManifest do
  @moduledoc """
  What a set of pipelines needs from the environment it runs in: every
  tenant variable it references (`{{NAME}}`, `{{secret.NAME}}`), with its
  kind and where it is used, and the steps that may read variables by a
  name nothing shows.

  A release's file carries it as `requires` (`to_file/1`), a plain
  variable with its value where the file was exported, as a suggestion,
  a secret by name and kind only. The import offers to create what the
  target lacks; Activate refuses while anything is missing or of the
  wrong kind (`Pipelines.Releases.activate/3`). Both check the target as
  it is then (`check/3`).

  The references are read as the save-time checks read them
  (`Pipelines.TenantVars.placed_templates/2`): every text a step's plugin
  names in `templates/1`, the conditions of branches, catches and caches,
  and the match conditions; and every text of the pipeline's schedules'
  `inputs` and `source_settings`, when the pipeline carries them under
  `schedules` (an export's documents, `Pipelines.Schedules.Transfer`). A
  step whose plugin says it may read others
  (`StepAnalysis.tenant_vars_unseen?/1`, a script's `tenant.var(name)`
  with a computed name) is listed under `unseen`: a warning, never a
  gate. A disabled pipeline runs nothing and needs nothing.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.TenantVars

  @type kind :: :plain | :secret
  @typedoc """
  Where a variable is used: a pipeline, and a node's id or nil for its
  match; or one of its schedules, by name, with `step` nil.
  """
  @type place :: %{
          required(:pipeline) => String.t(),
          required(:step) => String.t() | nil,
          optional(:schedule) => String.t()
        }
  @type variable :: %{name: String.t(), kind: kind(), used_in: [place()]}
  @type t :: %{variables: [variable()], unseen: [place()]}

  @typedoc """
  One variable against a tenant (`check/3`): `:present`; `:differs`, a
  plain one whose value here is not the suggestion; `:missing`; or
  `:wrong_kind`, defined here as the other kind, which counts as missing.
  `suggestion` is the value where the pipelines came from (plain only),
  `current` the plain value here.
  """
  @type item :: %{
          name: String.t(),
          kind: kind(),
          status: :present | :differs | :missing | :wrong_kind,
          suggestion: String.t() | nil,
          current: String.t() | nil,
          used_in: [place()]
        }

  @doc "The manifest of `pipelines` (stored records or export maps)."
  @spec of([map()]) :: t()
  def of(pipelines) do
    pipelines = Enum.filter(pipelines, &(is_map(&1) and field(&1, :enabled) != false))

    uses =
      for pipeline <- pipelines,
          name = to_string(field(pipeline, :name) || ""),
          {place, templates} <-
            TenantVars.placed_templates(sections(pipeline), field(pipeline, :conditions)),
          {text, _allowed} when is_binary(text) <- templates,
          refs = TenantVars.refs(text),
          {kind, names} <- [plain: refs.plain, secret: refs.secret],
          var <- names,
          do: {{var, kind}, %{pipeline: name, step: step_id(place)}}

    variables =
      (uses ++ Enum.flat_map(pipelines, &schedule_uses/1))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{name, kind}, places} ->
        %{name: name, kind: kind, used_in: Enum.uniq(places)}
      end)
      |> Enum.sort_by(&{&1.name, &1.kind})

    unseen =
      for pipeline <- pipelines,
          name = to_string(field(pipeline, :name) || ""),
          {_key, nodes} <- sections(pipeline),
          step <- Node.steps_in(List.wrap(nodes)),
          StepAnalysis.tenant_vars_unseen?(step),
          uniq: true,
          do: %{pipeline: name, step: Node.id(step)}

    %{variables: variables, unseen: unseen}
  end

  # The variables a pipeline's schedules name: in their inputs and their
  # source's settings, at any depth.
  defp schedule_uses(pipeline) do
    name = to_string(field(pipeline, :name) || "")

    for schedule <- List.wrap(field(pipeline, :schedules)),
        is_map(schedule),
        schedule_name = to_string(field(schedule, :name) || ""),
        text <- texts([field(schedule, :inputs), field(schedule, :source_settings)]),
        refs = TenantVars.refs(text),
        {kind, names} <- [plain: refs.plain, secret: refs.secret],
        var <- names,
        do: {{var, kind}, %{pipeline: name, step: nil, schedule: schedule_name}}
  end

  defp texts(text) when is_binary(text), do: [text]
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(%{} = map), do: map |> Map.values() |> texts()
  defp texts(_other), do: []

  @doc "Whether `manifest` names nothing."
  @spec empty?(t()) :: boolean()
  def empty?(%{variables: [], unseen: []}), do: true
  def empty?(_manifest), do: false

  @doc """
  `manifest` as a file carries it (`requires`): each variable with its
  kind and uses, a plain one with its value in `tenant_id` when it has one.
  A secret's value never leaves, whatever the masking scope: a plain value
  is configuration, not recorded traffic, so it is carried in every export.
  """
  @spec to_file(t(), String.t() | nil) :: map()
  def to_file(%{variables: variables, unseen: unseen}, tenant_id) do
    values = plain_values(tenant_id)

    %{
      "variables" =>
        Enum.map(variables, fn variable ->
          %{
            "name" => variable.name,
            "kind" => Atom.to_string(variable.kind),
            "used_in" => Enum.map(variable.used_in, &place_to_file/1)
          }
          |> put_value(variable, values)
        end),
      "may_read_other_variables" => Enum.map(unseen, &place_to_file/1)
    }
  end

  defp put_value(entry, %{kind: :plain, name: name}, values) when is_map_key(values, name),
    do: Map.put(entry, "value", Map.fetch!(values, name))

  defp put_value(entry, _variable, _values), do: entry

  defp place_to_file(%{pipeline: pipeline, schedule: schedule}),
    do: %{"pipeline" => pipeline, "schedule" => schedule}

  defp place_to_file(%{pipeline: pipeline, step: nil}), do: %{"pipeline" => pipeline}

  defp place_to_file(%{pipeline: pipeline, step: step}),
    do: %{"pipeline" => pipeline, "step" => step}

  @doc """
  The suggestions a file's `requires` holds: the value of each plain
  variable, by name. A value given for a secret is ignored; anything not
  a list of entries reads as none.
  """
  @spec suggestions(term()) :: %{String.t() => String.t()}
  def suggestions(%{"variables" => variables}) when is_list(variables) do
    for %{"name" => name, "value" => value} = entry <- variables,
        is_binary(name) and is_binary(value),
        Map.get(entry, "kind", "plain") == "plain",
        into: %{},
        do: {name, value}
  end

  def suggestions(_requires), do: %{}

  @doc """
  Each variable of `manifest` against `tenant_id`'s variables now, with
  `suggestions` (`suggestions/1`) for the plain ones. Secrets are never
  compared: a present secret is `:present`.
  """
  @spec check(t(), String.t(), %{String.t() => String.t()}) :: [item()]
  def check(%{variables: variables}, tenant_id, suggestions \\ %{}) do
    %{secret_keys: secret_keys, values: values} =
      TenantVars.scope(tenant_id, TenantVars.environment(nil))

    Enum.map(variables, fn %{name: name, kind: kind, used_in: used_in} ->
      here = here(name, secret_keys, values)
      suggestion = if kind == :plain, do: Map.get(suggestions, name)
      current = if match?({:plain, _}, here), do: elem(here, 1)

      %{
        name: name,
        kind: kind,
        status: status(kind, here, suggestion),
        suggestion: suggestion,
        current: current,
        used_in: used_in
      }
    end)
  end

  # How `name` is defined in the tenant: `:none`, `:secret` or `{:plain, value}`.
  defp here(name, secret_keys, values) do
    cond do
      MapSet.member?(secret_keys, name) -> :secret
      Map.has_key?(values, name) -> {:plain, Map.get(values, name)}
      true -> :none
    end
  end

  defp status(_kind, :none, _suggestion), do: :missing
  defp status(:secret, :secret, _suggestion), do: :present
  defp status(:secret, {:plain, _}, _suggestion), do: :wrong_kind
  defp status(:plain, :secret, _suggestion), do: :wrong_kind

  defp status(:plain, {:plain, current}, suggestion)
       when suggestion != nil and suggestion != current,
       do: :differs

  defp status(:plain, {:plain, _}, _suggestion), do: :present

  @doc "The items that stop an activation: missing or of the wrong kind."
  @spec missing([item()]) :: [item()]
  def missing(items), do: Enum.filter(items, &(&1.status in [:missing, :wrong_kind]))

  @doc "Whether `items` hold anything a person would act on: missing, wrong kind or differing."
  @spec attention?([item()]) :: boolean()
  def attention?(items), do: Enum.any?(items, &(&1.status != :present))

  @doc """
  What the forms over `items` ask to write (`Testing.ManifestVariables`),
  from their params, `%{name => %{"value" => text, "update" => "true"}}`:
  a missing variable whose field holds text is created with it, one of
  the wrong kind is made the kind the pipelines use, and a differing plain
  one is given the field's value only when its Update is ticked. An empty
  field leaves the item as it is: the import or the form can be finished
  with items left.
  """
  @spec writes([item()], map()) :: [tuple()]
  def writes(items, params) when is_map(params) do
    Enum.flat_map(items, fn %{name: name, kind: kind, status: status} ->
      field = Map.get(params, name, %{})
      value = if is_map(field), do: Map.get(field, "value"), else: nil
      update? = is_map(field) and Map.get(field, "update") == "true"
      filled? = is_binary(value) and value != ""

      case status do
        :missing when filled? -> [{:create, name, kind, value}]
        :wrong_kind when filled? -> [{:retype, name, kind, value}]
        :differs when filled? and update? -> [{:update, name, value}]
        _left -> []
      end
    end)
  end

  def writes(_items, _params), do: []

  @doc "A variable as a reference reads: `{{NAME}}` or `{{secret.NAME}}`."
  @spec reference(item() | variable()) :: String.t()
  def reference(%{kind: :secret, name: name}), do: "{{secret.#{name}}}"
  def reference(%{name: name}), do: "{{#{name}}}"

  @doc ~s|One place in words: `"a", step s1`, `"a", match conditions` or `"a", schedule nightly`.|
  @spec place_text(place()) :: String.t()
  def place_text(%{pipeline: pipeline, schedule: schedule}),
    do: "#{inspect(pipeline)}, schedule #{schedule}"

  def place_text(%{pipeline: pipeline, step: nil}), do: "#{inspect(pipeline)}, match conditions"
  def place_text(%{pipeline: pipeline, step: step}), do: "#{inspect(pipeline)}, step #{step}"

  @doc "A sentence on `items` that stop an activation, for a refusal: nil when none do."
  @spec missing_text([item()]) :: String.t() | nil
  def missing_text(items) do
    case missing(items) do
      [] ->
        nil

      missing ->
        "needs tenant variables that are missing or of the other kind: " <>
          Enum.map_join(missing, ", ", &reference/1)
    end
  end

  defp plain_values(nil), do: %{}

  defp plain_values(tenant_id) do
    scope = TenantVars.scope(tenant_id, TenantVars.environment(nil))
    Map.drop(scope.values, MapSet.to_list(scope.secret_keys))
  end

  defp step_id(:conditions), do: nil
  defp step_id(node), do: Node.id(node) || Node.step_kind(node) || "(unnamed)"

  defp sections(pipeline), do: Map.new(Flow.names(), &{&1, List.wrap(field(pipeline, &1))})

  defp field(pipeline, key) when is_atom(key) do
    case Map.fetch(pipeline, key) do
      {:ok, value} -> value
      :error -> Map.get(pipeline, Atom.to_string(key))
    end
  end

  # `Flow.names/0` gives the section keys as strings; a struct or an
  # atom-keyed map holds them as atoms. No atom is made from the key.
  defp field(pipeline, key) when is_binary(key) do
    case Map.fetch(pipeline, key) do
      {:ok, value} ->
        value

      :error ->
        Enum.find_value(Map.to_list(pipeline), fn
          {name, value} when is_atom(name) -> if Atom.to_string(name) == key, do: value
          _entry -> nil
        end)
    end
  end
end
