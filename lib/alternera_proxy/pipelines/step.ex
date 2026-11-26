defmodule AlterneraProxy.Pipelines.Step do
  @moduledoc """
  One step of a pipeline, as stored in its flow or its On error
  (`Pipelines.Flow`), at any depth of the step tree (`Pipelines.Node`):

      %{
        "id" => "rewrite-1",
        "description" => "Tags staging traffic",
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [...]},
        "on_error" => "continue",
        "timeout_ms" => 2000
      }

  `plugin` is a plugin id (`AlterneraProxy.Plugins`); `settings` belongs to
  that plugin and is checked by its `init/1` on every write
  (`Pipelines.Changes.ValidateSections`). The step's side of the flow's
  pivot is its phase, so its settings carry no `direction` (the runner
  injects it). Steps run
  in tree order.

  `on_error` is the step's error policy: `"continue"` (a failure is
  recorded and the exchange goes on with the message as it was), stored
  only then; absent means `fail`, the default for every plugin (a failure
  goes to the nearest `try`, else On error, else the exchange fails
  closed). A new step starts with its plugin's `initial_policy/1`, which
  the editors store: go on for a plugin whose `on_error/0` says
  `:continue` (Set). `policy/1` reads it.
  `timeout_ms` is optional, 1..600 000 (default 10 000).

  `id` is the step id, which identifies the step within its pipeline (not
  to be confused with the plugin id in `plugin`): letters, digits, `-`
  and `_`, starting with a letter or digit, at most 64 characters, unique
  within the pipeline regardless of case (the flow and On error, all
  depths; a container's id included). It is optional on every write: a node without
  one gets `default_id/2` (`assign_ids/2`, run by `ValidateSections`),
  once, and keeps it — moving the node never changes it.
  A step stored before step ids existed, or read from a version or a
  compiled module made before then, has none; `display_id/2` stands in for
  it.

  `description` is optional free text about the step: trimmed, a blank one
  is left out, at most 500 characters, no control characters but the line
  break. It is not unique, does not identify the step and is not recorded
  on executions.

  `enabled` is optional: a step is enabled unless it says
  `"enabled" => false`. A disabled step is stored with that key and an
  enabled one without it (`normalize/1` drops `true`), so steps stored
  before the key existed are enabled. A disabled step never runs
  (`Pipelines.Runner` prepares it as disabled and records its outcome as
  `:disabled`); its settings are still checked on every write, so enabling
  it again holds no surprise. Anything but a boolean is refused
  (`enabled_error/1`).

  None of these, nor `on_error` and `timeout_ms`, is part of the step as
  its plugin sees it (`definition/1`), so changing any of them does not
  change the step.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.StepKinds

  @type t :: %{required(String.t()) => term()}

  @max_id_length 64
  # No `.` (the separator of `${steps.<id>.<output>.<path>}`), no space,
  # `}` or quote (they end a template or a script's string).
  @id_pattern ~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/
  @max_description_length 500
  # Any control character but the line feed (a description may run over
  # several lines; `normalize/1` turns CR LF and a lone CR into one).
  @description_control_characters ~r/[^\P{Cc}\n]/u

  @doc "The longest step id a write accepts."
  @spec max_id_length() :: pos_integer()
  def max_id_length, do: @max_id_length

  @doc "The longest step description a write accepts, in characters."
  @spec max_description_length() :: pos_integer()
  def max_description_length, do: @max_description_length

  @doc """
  The stored form of a step: string keys, `settings` defaulting to `%{}`,
  `id` and `description` trimmed and left out when absent or blank (a
  description's line breaks as `\\n`), `enabled` kept only when `false`,
  `on_error` kept only when it is not `"fail"` (the default),
  `timeout_ms` kept when given. An id or description that is not a
  string, an `enabled` that is not a boolean, an `on_error` or a
  `timeout_ms` that is not valid, is kept as it came, for the `*_error/1`
  functions to refuse.
  Returns `:error` for anything that is not an object naming a plugin.
  """
  @spec normalize(term()) :: {:ok, t()} | :error
  def normalize(%{} = step) do
    settings = Map.get(step, "settings", Map.get(step, :settings)) || %{}

    case {kind(step), is_map(settings)} do
      {{key, kind}, true} ->
        normalized =
          key
          |> head(kind, stringify(settings))
          |> put_present("id", normalize_id(Map.get(step, "id", Map.get(step, :id))))
          |> put_present(
            "description",
            normalize_description(Map.get(step, "description", Map.get(step, :description)))
          )
          |> put_present(
            "enabled",
            normalize_enabled(Map.get(step, "enabled", Map.get(step, :enabled)))
          )
          |> put_present(
            "on_error",
            normalize_policy(Map.get(step, "on_error", Map.get(step, :on_error)))
          )
          |> put_present("timeout_ms", Map.get(step, "timeout_ms", Map.get(step, :timeout_ms)))
          |> put_present("steps", inline_steps(step, kind))
          # An editing document's parked steps (`Editing.Document`); a write
          # refuses the key (`FlowCheck`).
          |> put_present("parked_steps", parked_steps(step, kind))

        {:ok, normalized}

      _other ->
        :error
    end
  end

  def normalize(_step), do: :error

  # Where the step names its kind: `"plugin"`, or `"type"` for a step of
  # the language's own (`Node.typed_steps/0`). A step that names a typed
  # kind as its plugin (a Continue stored the old way) keeps it there, for the
  # write's check to refuse as an unknown plugin.
  defp kind(step) do
    plugin = Map.get(step, "plugin", Map.get(step, :plugin))
    type = Map.get(step, "type", Map.get(step, :type))

    cond do
      is_binary(plugin) and plugin != "" -> {"plugin", plugin}
      is_binary(type) and type in Node.typed_steps() -> {"type", type}
      true -> nil
    end
  end

  # A pivot has no settings; every other step has its own.
  defp head("type", pivot, _settings) when pivot in ["continue", "upstream"],
    do: %{"type" => pivot}

  defp head(key, kind, settings), do: %{key => kind, "settings" => settings}

  # What an inline For each or Async holds; `FlowCheck` checks it as nodes.
  defp inline_steps(step, kind) do
    if Node.inline_scope_kind?(kind), do: Map.get(step, "steps", Map.get(step, :steps))
  end

  defp parked_steps(step, kind) do
    if Node.inline_scope_kind?(kind), do: Map.get(step, "parked_steps")
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp normalize_id(nil), do: nil
  defp normalize_id(id) when is_binary(id), do: blank_to_nil(String.trim(id))
  defp normalize_id(other), do: other

  defp normalize_description(nil), do: nil

  defp normalize_description(description) when is_binary(description) do
    description
    |> String.replace(["\r\n", "\r"], "\n")
    |> String.trim()
    |> blank_to_nil()
  end

  defp normalize_description(other), do: other

  # Enabled is the default, so it is not stored.
  defp normalize_enabled(true), do: nil
  defp normalize_enabled(other), do: other

  # Fail is the default policy, so it is not stored.
  defp normalize_policy(policy) do
    case known_policy(policy) do
      "fail" -> nil
      nil -> policy
      known -> known
    end
  end

  defp known_policy(policy) when policy in ["fail", :fail], do: "fail"
  defp known_policy(policy) when policy in ["continue", :continue], do: "continue"
  defp known_policy(_other), do: nil

  @doc """
  The error policy a new step of `plugin` starts with, which the editors
  store with it: `"continue"` when the plugin says so (`on_error/0`), else
  `"fail"`. A stored step without one fails (`policy/1`), so a step saved
  before a plugin's answer changed keeps acting as it did.
  """
  @spec initial_policy(term()) :: String.t()
  def initial_policy(plugin) when is_binary(plugin) do
    with {:ok, module} <- StepKinds.fetch(plugin),
         true <- function_exported?(module, :on_error, 0),
         :continue <- module.on_error() do
      "continue"
    else
      _fail -> "fail"
    end
  end

  def initial_policy(_plugin), do: "fail"

  @doc """
  A stored step's error policy, `"fail"` or `"continue"`: the one it
  stores, else `"fail"`.
  """
  @spec policy(map()) :: String.t()
  def policy(step) when is_map(step),
    do: known_policy(Map.get(step, "on_error", Map.get(step, :on_error))) || "fail"

  @doc ~s|Why `policy` is not a valid `on_error`, or nil when it is (`"fail"`, `"continue"`).|
  @spec policy_error(term()) :: String.t() | nil
  def policy_error(policy) when policy in ["continue", "fail"], do: nil
  def policy_error(other), do: ~s(on_error must be "continue" or "fail", not #{inspect(other)})

  @doc "Why `timeout_ms` is not a valid step timeout, or nil when it is."
  @spec timeout_error(term()) :: String.t() | nil
  def timeout_error(ms) when is_integer(ms) and ms >= 1 and ms <= 600_000, do: nil

  def timeout_error(ms),
    do: "timeout_ms must be a whole number of milliseconds, 1..600000, not #{inspect(ms)}"

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  @doc """
  The step id, or nil when the step has none (absent, blank or not a
  string). Takes a stored step, string or atom keys.
  """
  @spec id(term()) :: String.t() | nil
  def id(%{} = step) do
    case Map.get(step, "id", Map.get(step, :id)) do
      id when is_binary(id) -> normalize_id(id)
      _other -> nil
    end
  end

  def id(_step), do: nil

  @doc """
  The step's description, or nil when it has none (absent, blank or not a
  string). Takes a stored step, string or atom keys.
  """
  @spec description(term()) :: String.t() | nil
  def description(%{} = step) do
    case Map.get(step, "description", Map.get(step, :description)) do
      description when is_binary(description) -> normalize_description(description)
      _other -> nil
    end
  end

  def description(_step), do: nil

  @doc """
  Whether the step runs: true unless it says `enabled` is `false`. Takes a
  stored step, string or atom keys.
  """
  @spec enabled?(term()) :: boolean()
  def enabled?(%{} = step), do: Map.get(step, "enabled", Map.get(step, :enabled)) != false
  def enabled?(_step), do: true

  @doc """
  Why `enabled` is not a valid value for a step's `enabled`, or nil when
  it is (a boolean). Takes the value as `normalize/1` stores it.
  """
  @spec enabled_error(term()) :: String.t() | nil
  def enabled_error(enabled) when is_boolean(enabled), do: nil
  def enabled_error(_enabled), do: "enabled must be true or false"

  @doc """
  Why `id` is not a valid step id, or nil when it is.
  """
  @spec id_error(term()) :: String.t() | nil
  def id_error(id) when is_binary(id) do
    cond do
      String.length(id) > @max_id_length ->
        "id #{inspect(id)} is longer than #{@max_id_length} characters"

      not Regex.match?(@id_pattern, id) ->
        ~s(id #{inspect(id)} must be letters, digits, "-" and "_", starting with a letter or digit)

      true ->
        nil
    end
  end

  def id_error(id), do: "id #{inspect(id)} must be a string"

  @doc """
  Why `description` is not a valid step description, or nil when it is.
  Takes the description as `normalize/1` stores it.
  """
  @spec description_error(term()) :: String.t() | nil
  def description_error(description) when is_binary(description) do
    cond do
      not String.valid?(description) ->
        "description is not valid UTF-8 text"

      String.length(description) > @max_description_length ->
        "description is longer than #{@max_description_length} characters"

      Regex.match?(@description_control_characters, description) ->
        "description must not contain control characters other than a line break"

      true ->
        nil
    end
  end

  def description_error(_description), do: "description must be a string"

  @doc """
  The id a new step of `plugin` (a plugin id) gets in a pipeline whose
  steps already use the step ids `taken`: `<plugin>-<n>`, `n` the smallest
  positive number for which no step has that id (counted per plugin:
  `rewrite-1`, `transform-1`, `transform-2`). A plugin id that is not a
  slug is made one (lowercase, other characters as `-`).
  """
  @spec default_id(String.t() | nil, Enumerable.t()) :: String.t()
  def default_id(plugin, taken) do
    base = id_base(plugin)
    # Ids are unique regardless of case.
    taken = MapSet.new(taken, &String.downcase/1)

    1
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(&"#{base}-#{&1}")
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  @doc """
  Whether `id` is among the step ids `taken`, regardless of case: ids are
  unique regardless of case, so `Fetch` takes `fetch`.
  """
  @spec id_taken?(String.t(), Enumerable.t()) :: boolean()
  def id_taken?(id, taken) do
    id = String.downcase(id)
    Enum.any?(taken, &(is_binary(&1) and String.downcase(&1) == id))
  end

  # Leaves room for "-<n>" within the length limit.
  defp id_base(plugin) do
    base =
      plugin
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9-]+/, "-")
      |> String.trim_leading("-")
      |> String.slice(0, @max_id_length - 10)

    if base == "", do: "step", else: base
  end

  @doc """
  Gives every node without an id one, in tree order (`Pipelines.Node`): a
  step its stored id or its default, a container `choice-<n>` / `try-<n>` /
  `cache-<n>`.
  A step identical to one of `previous` (the pipeline's stored nodes, any
  depth: same plugin and settings) takes that step's id when no other node
  has it — the one at its own position among the steps first, when
  several are identical — so a client that sends the nodes back without
  their ids keeps them. Every other node gets its `default_id/2`, each
  seeing the ids given before it. Nodes with an id are kept as they are.
  Takes stored nodes (`normalize/1`); anything else is passed through.
  """
  @spec assign_ids([t()], [t()]) :: [t()]
  def assign_ids(nodes, previous \\ []) when is_list(nodes) do
    [nodes] = assign_lists([nodes], previous)
    nodes
  end

  @doc """
  `assign_ids/2` across a pipeline's flow and On error at once (`Pipelines.Flow`,
  string keys): ids are unique across both. `previous` holds the stored
  lists. Only the keys present are returned.
  """
  @spec assign_flow_ids(map(), map()) :: map()
  def assign_flow_ids(lists, previous \\ %{}) do
    names = Enum.filter(Flow.names(), &Map.has_key?(lists, &1))

    previous_nodes =
      Enum.flat_map(Flow.names(), fn name ->
        case Map.get(
               previous || %{},
               name,
               Map.get(previous || %{}, String.to_existing_atom(name))
             ) do
          list when is_list(list) -> list
          _ -> []
        end
      end)

    assigned = assign_lists(Enum.map(names, &List.wrap(Map.get(lists, &1))), previous_nodes)
    names |> Enum.zip(assigned) |> Map.new()
  end

  defp assign_lists(lists, previous) do
    all = Enum.flat_map(lists, &AlterneraProxy.Pipelines.Node.flatten(&1, ""))

    taken =
      all
      |> Enum.map(fn {node, _path} -> if is_map(node), do: id(node) end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    previous_steps = AlterneraProxy.Pipelines.Node.steps_in(Enum.filter(previous, &is_map/1))

    # Stored ids no node was given: {position, definition, id}.
    available =
      for {step, position} <- Enum.with_index(previous_steps),
          is_map(step),
          id = id(step),
          not id_taken?(id, taken),
          do: {position, definition(step), id}

    # First every step identical to a stored one takes its id, then the
    # rest get their defaults, so a default never takes an id a later
    # identical step would have kept.
    {lists, {_available, taken, _position}} =
      Enum.map_reduce(lists, {available, taken, 0}, fn list, acc ->
        AlterneraProxy.Pipelines.Node.map_reduce_tree(list, acc, &keep_previous_id/2)
      end)

    {lists, _taken} =
      Enum.map_reduce(lists, taken, fn list, taken ->
        AlterneraProxy.Pipelines.Node.map_reduce_tree(list, taken, &default_node_id/2)
      end)

    lists
  end

  defp keep_previous_id(node, {available, taken, position} = acc) do
    cond do
      not is_map(node) ->
        {node, acc}

      AlterneraProxy.Pipelines.Node.type(node) != :step ->
        {node, acc}

      not is_nil(id(node)) ->
        {node, {available, taken, position + 1}}

      entry = previous_entry(available, node, position) ->
        {_position, _definition, stored_id} = entry

        {Map.put(node, "id", stored_id),
         {List.delete(available, entry), MapSet.put(taken, stored_id), position + 1}}

      true ->
        {node, {available, taken, position + 1}}
    end
  end

  defp default_node_id(node, taken) do
    if is_map(node) and is_nil(id(node)) do
      base =
        case Node.type(node) do
          :step -> plugin(node)
          type -> Atom.to_string(type)
        end

      id = default_id(base, taken)
      {Map.put(node, "id", id), MapSet.put(taken, id)}
    else
      {node, taken}
    end
  end

  # The stored step identical to `step`: the one at its position when that
  # one is, else the first.
  defp previous_entry(available, step, position) do
    definition = definition(step)
    same = Enum.filter(available, fn {_position, other, _id} -> other == definition end)
    Enum.find(same, &(elem(&1, 0) == position)) || List.first(same)
  end

  @doc """
  The step id to show for a step: its own, or `<plugin>-<position>`
  (1-based) for one stored, versioned or compiled before steps had ids.
  """
  @spec display_id(term(), pos_integer()) :: String.t()
  def display_id(step, position) do
    id(step) || "#{id_base(plugin(step))}-#{position}"
  end

  @doc """
  The step as its plugin sees it: its plugin and settings, without the
  step id, the description and `enabled`. Two steps with the same
  definition are the same step to `ValidateSteps`' exemptions, so
  disabling or enabling a stored step does not change it.
  """
  @spec definition(t()) :: t()
  def definition(%{} = step),
    do:
      Map.drop(step, [
        "id",
        :id,
        "description",
        :description,
        "enabled",
        :enabled,
        "on_error",
        :on_error,
        "timeout_ms",
        :timeout_ms
      ])

  defp plugin(%{} = step), do: Node.step_kind(step)
  defp plugin(_step), do: nil

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
