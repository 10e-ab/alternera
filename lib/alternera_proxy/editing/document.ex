defmodule AlterneraProxy.Editing.Document do
  @moduledoc """
  The working copy of a pipeline an editing session holds
  (`Editing.Session`), and the operations that change it. Pure: no
  process, no database.

  A document is the pipeline in its stored shape, string keys, the fields
  the `:update` action accepts: `"name"`, `"description"`,
  `"host_pattern"`, `"priority"`, `"enabled"`, `"private"`, `"deadline_ms"`,
  `"body_max_bytes"`, `"over_limit"`, `"failure_log_level"`,
  `"request_body_index"`, `"response_body_index"`, `"access_groups"`,
  `"access_proxy_users"`, `"access_scopes"` (the access block, `Pipelines.Access`), `"conditions"`, `"labels"`,
  `"parameters"` (the declared parameters, call and wrapper ones,
  `Pipelines.Declarations`, set as a whole with `set_parameters`),
  `"context"` (the context it owns, `Pipelines.ContextDeclarations`, set
  as a whole with `set_context`), `"source_exchange_id"` and the four
  lists of `Pipelines.Flow` (Before, Implementation, After, On error) as
  node lists (`Pipelines.Node`). Two additions
  live only in the document and are stripped by `to_stored/1`:

    * every branch, catch and condition carries an editing id under
      `"_eid"` (`b-<n>`, `c-<n>`, `cond-<n>`). Steps and containers are
      addressed by their stored `"id"`; branches, catches and conditions
      have no id of their own a client could address (a branch's optional
      `"id"` is not required), so the session gives them one for the life
      of the draft;
    * `"_seq"`, the counter those ids are minted from.

  Every node has its stored id from the moment the document is built
  (`Pipelines.Step.assign_flow_ids/2`, the rule a save applies), so two
  clients always name a node the same way.

  ## Operations

  An operation is a string-keyed map with a `"type"`; the vocabulary is
  `specs/055-live-shared-editing/contracts/session-protocol.md`.
  `apply/2` returns the operation as applied: an id the reducer minted (a
  new node's id, a branch's, a catch's or a condition's `"_eid"`) is
  filled in, so a client that applies the returned operation to the same
  document gets the same document. `move_branch` (`id`, `branch`, `index`)
  came after that vocabulary, with the flow view: it moves a branch among
  its choice's branches, whose order decides which one runs.

  A list is named by a path: a section (`"before"`), or a container's
  id and the list in it: `"<choice id>/branches/<eid>"`,
  `"<choice id>/otherwise"`, `"<try id>/steps"`,
  `"<try id>/catches/<eid>"`, `"<cache id>/steps"`, `"<for each id>/steps"`.

  A For each or an Async runs its own steps when it holds a `"steps"` list
  (`Pipelines.Node`). `set_settings` with `"inline": true` in the settings,
  the editor's mark (never stored), gives it that list, and `drop_steps`
  removes it (`id`; a step made to call a saved pipeline instead). Settings
  with `"inline": false`, or naming a pipeline, park the list instead:
  the steps stay in the document under `"parked_steps"`, which only a
  document has, so choosing Inline steps brings them back, and
  `to_stored/1` leaves them out, so a save drops them. Settings with
  neither leave the list where it is.

  A cache container's own settings (spec 062) are set one field at a time
  with `set_cache` (`cache_fields/0`); a value of nil removes the field,
  so the container falls back to its default. Its condition lists
  (`skip_lookup_when`, `store_when`) are set whole, and so is a response
  cache's `response` object (its rules: `statuses`, `cache_authorized`,
  `allow_set_cookie`, `status_header`); an empty one removes it.

  Conflicts: none are detected. A field set twice keeps the second value;
  an operation on something removed is refused as `:gone`.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugins.Configuration.StepDefaults

  @type t :: %{String.t() => term()}
  @type op :: %{String.t() => term()}
  @type reason :: :gone | {:invalid, String.t()}

  @meta_fields ~w(name description host_pattern priority enabled private deadline_ms body_max_bytes over_limit failure_log_level request_body_index response_body_index)
  # Set with `set_meta` too; stored only when the document has them, so a
  # draft written before the access block leaves the stored one as it is.
  @access_fields ~w(access_groups access_proxy_users access_scopes)
  @node_fields ~w(step_id description enabled on_error timeout_ms)
  @branch_fields ~w(step_id description)
  @catch_fields ~w(errors then)
  @cache_fields ~w(key ttl store skip_lookup_when store_when wait_ms limits response)
  @max_op_bytes 65_536
  @eid "_eid"
  @seq "_seq"

  @doc "The fields `set_meta` may set."
  @spec meta_fields() :: [String.t()]
  def meta_fields, do: @meta_fields ++ @access_fields

  @doc "The fields `set_node` may set."
  @spec node_fields() :: [String.t()]
  def node_fields, do: @node_fields

  @doc "The fields `set_branch` may set."
  @spec branch_fields() :: [String.t()]
  def branch_fields, do: @branch_fields

  @doc "The fields `set_catch` may set."
  @spec catch_fields() :: [String.t()]
  def catch_fields, do: @catch_fields

  @doc "The fields `set_cache` may set."
  @spec cache_fields() :: [String.t()]
  def cache_fields, do: @cache_fields

  @doc "The fields `set_guard` may set on a Throttle or a Circuit breaker."
  @spec guard_fields(:throttle | :circuit_breaker) :: [String.t()]
  def guard_fields(kind), do: Guards.setting_keys(kind)

  @doc "The largest operation `apply/2` accepts, in bytes of its term."
  @spec max_op_bytes() :: pos_integer()
  def max_op_bytes, do: @max_op_bytes

  # ── building and storing ────────────────────────────────────────────────

  @doc """
  The document of a pipeline (a `Pipeline` struct or a map with atom or
  string keys). Missing node ids are assigned as a save would; every
  branch, catch and condition gets an editing id.
  """
  @spec from_stored(map()) :: t()
  def from_stored(pipeline) when is_map(pipeline) do
    fields =
      Map.new(
        @meta_fields ++
          @access_fields ++ ~w(conditions labels parameters context source_exchange_id),
        fn field ->
          {field, read(pipeline, field)}
        end
      )

    sections =
      Map.new(Flow.names(), fn name -> {name, List.wrap(read(pipeline, name))} end)

    sections = Step.assign_flow_ids(sections, sections)

    doc =
      fields
      |> Map.merge(sections)
      |> Map.update!("conditions", &condition_list/1)
      |> Map.update!("labels", &(&1 || %{}))
      |> Map.update!("access_groups", &(&1 || []))
      |> Map.update!("access_proxy_users", &(&1 || []))
      |> Map.update!("access_scopes", &(&1 || []))
      |> Map.update!("parameters", &parameter_list/1)
      |> Map.update!("context", &parameter_list/1)
      |> Map.put(@seq, 0)

    mint_missing(doc)
  end

  @doc "A document for a pipeline not saved yet."
  @spec new(map()) :: t()
  def new(fields \\ %{}) do
    from_stored(
      Map.merge(
        %{
          "name" => "",
          "description" => nil,
          # No host until one is typed or "Any host" is chosen, as the
          # editor starts a new pipeline.
          "host_pattern" => nil,
          "priority" => 100,
          "enabled" => true,
          "private" => false,
          "deadline_ms" => 10_000,
          "body_max_bytes" => nil,
          "over_limit" => "refuse",
          "failure_log_level" => "debug",
          "request_body_index" => "auto",
          "response_body_index" => "auto",
          "access_groups" => [],
          "access_proxy_users" => [],
          "access_scopes" => [],
          "conditions" => [],
          "labels" => %{},
          "parameters" => [],
          "context" => [],
          "source_exchange_id" => nil
        },
        stringify(fields)
      )
    )
  end

  @doc """
  The document as the `:update` (or `:create`) action takes it: atom
  keys, editing ids and the counter stripped. A document without
  `"parameters"` (a draft written before it had them) leaves the stored
  declaration as it is.
  """
  @spec to_stored(t()) :: map()
  def to_stored(doc) do
    sections = Map.new(Flow.names(), fn name -> {name, strip_nodes(doc[name] || [])} end)

    (@meta_fields ++ ~w(labels source_exchange_id))
    |> Map.new(fn field -> {String.to_existing_atom(field), doc[field]} end)
    # A draft written before the field existed has none: not private.
    |> Map.update!(:private, &(&1 == true))
    |> Map.put(:conditions, Enum.map(doc["conditions"] || [], &strip/1))
    |> then(fn stored ->
      if Map.has_key?(doc, "parameters"),
        do: Map.put(stored, :parameters, parameter_list(doc["parameters"])),
        else: stored
    end)
    |> Map.merge(
      for field <- @access_fields, Map.has_key?(doc, field), into: %{} do
        {String.to_existing_atom(field), doc[field] || []}
      end
    )
    |> then(fn stored ->
      if Map.has_key?(doc, "context"),
        do: Map.put(stored, :context, parameter_list(doc["context"])),
        else: stored
    end)
    |> Map.merge(
      Map.new(sections, fn {name, nodes} -> {String.to_existing_atom(name), nodes} end)
    )
  end

  # ── reading ─────────────────────────────────────────────────────────────

  @doc "The node with `id`, at any depth, or nil."
  @spec find(t(), String.t()) :: map() | nil
  def find(doc, id) do
    Enum.find_value(Flow.names(), fn name ->
      doc
      |> Map.get(name, [])
      |> Node.flatten(name)
      |> Enum.find_value(fn {node, _path} -> if Node.id(node) == id, do: node end)
    end)
  end

  @doc "The nodes of the list at `path`, or nil when there is none."
  @spec list(t(), String.t()) :: [map()] | nil
  def list(doc, path) do
    {_doc, found} =
      reduce_lists(doc, nil, fn list, list_path, acc ->
        if list_path == path, do: {list, list}, else: {list, acc}
      end)

    found
  end

  @doc "Every list path of the document, in walk order."
  @spec lists(t()) :: [String.t()]
  def lists(doc) do
    {_doc, paths} = reduce_lists(doc, [], fn list, path, acc -> {list, [path | acc]} end)
    Enum.reverse(paths)
  end

  @doc "Every node id of the document."
  @spec ids(t()) :: [String.t()]
  def ids(doc), do: Enum.flat_map(Flow.names(), &Node.ids(doc[&1] || []))

  @doc """
  Everything a client can address in the document: every node id and
  every branch's, catch's and condition's editing id.
  """
  @spec addresses(t()) :: MapSet.t()
  def addresses(doc), do: doc |> eids([]) |> MapSet.new() |> MapSet.union(MapSet.new(ids(doc)))

  defp eids(%{} = map, acc) do
    acc = if is_binary(map[@eid]), do: [map[@eid] | acc], else: acc
    Enum.reduce(map, acc, fn {_key, value}, acc -> eids(value, acc) end)
  end

  defp eids(list, acc) when is_list(list), do: Enum.reduce(list, acc, &eids/2)
  defp eids(_value, acc), do: acc

  # ── applying ────────────────────────────────────────────────────────────

  @doc """
  Applies `op`. Returns the new document and the operation as applied
  (minted ids filled in), or the reason it was refused.
  """
  @spec apply(t(), op()) :: {:ok, t(), op()} | {:error, reason()}
  def apply(doc, op) when is_map(op) do
    cond do
      :erlang.external_size(op) > @max_op_bytes ->
        {:error, {:invalid, "operation larger than #{@max_op_bytes} bytes"}}

      not is_binary(op["type"]) ->
        {:error, {:invalid, "operation without a type"}}

      true ->
        run(doc, op["type"], op)
    end
  end

  def apply(_doc, _op), do: {:error, {:invalid, "operation must be a map"}}

  defp run(doc, "insert_node", %{"list" => path, "node" => node} = op)
       when is_binary(path) and is_map(node) do
    with :ok <- check_list(doc, path),
         :ok <- check_loop_pivot(doc, path, node),
         {:ok, node, doc} <-
           prepare_node(doc, node |> stringify() |> hold_steps(), section_of(doc, path)) do
      index = clamp(op["index"], list(doc, path))
      {:ok, doc} = update_list(doc, path, &{:ok, List.insert_at(&1, index, node)})
      {:ok, doc, op |> Map.put("node", node) |> Map.put("index", index)}
    end
  end

  defp run(doc, "remove_node", %{"id" => id} = op) when is_binary(id) do
    case pop_node(doc, id) do
      {nil, _doc} -> {:error, :gone}
      {_node, doc} -> {:ok, doc, op}
    end
  end

  defp run(doc, "move_node", %{"id" => id, "list" => path} = op)
       when is_binary(id) and is_binary(path) do
    with :ok <- check_list(doc, path) do
      case pop_node(doc, id) do
        {nil, _doc} ->
          {:error, :gone}

        {node, popped} ->
          if list(popped, path) == nil do
            {:error, {:invalid, "a node cannot move into itself"}}
          else
            with :ok <- check_section(node, section_of(popped, path)),
                 :ok <- check_loop_pivot(popped, path, node) do
              index = clamp(op["index"], list(popped, path))

              {:ok, doc} =
                update_list(popped, path, &{:ok, List.insert_at(&1, index, node)})

              {:ok, doc, Map.put(op, "index", index)}
            end
          end
      end
    end
  end

  defp run(doc, "set_node", %{"id" => id, "field" => field} = op)
       when is_binary(id) and field in @node_fields do
    value = op["value"]

    with :ok <- check_node_field(doc, id, field, value) do
      update_node(doc, id, fn node -> {:ok, put_node_field(node, field, value)} end, op)
    end
  end

  defp run(_doc, "set_node", _op),
    do:
      {:error, {:invalid, "set_node takes an id and a field in #{Enum.join(@node_fields, ", ")}"}}

  defp run(doc, "set_settings", %{"id" => id, "settings" => settings} = op)
       when is_binary(id) and is_map(settings) do
    update_node(
      doc,
      id,
      fn node ->
        if Node.type(node) == :step,
          do: {:ok, put_step_settings(node, stringify(settings))},
          else: {:error, {:invalid, "#{id} is a container, it has no settings"}}
      end,
      op
    )
  end

  defp run(doc, "drop_steps", %{"id" => id} = op) when is_binary(id) do
    update_node(
      doc,
      id,
      fn node ->
        if Node.inline_scope?(node) or Map.has_key?(node, "parked_steps"),
          do: {:ok, Map.drop(node, ["steps", "parked_steps"])},
          else: {:error, {:invalid, "#{id} holds no steps of its own"}}
      end,
      op
    )
  end

  defp run(doc, "add_branch", %{"id" => id} = op) when is_binary(id) do
    {eid, doc} = take_eid(doc, op["branch"], "b")
    branch = %{@eid => eid, "when" => [], "steps" => []}

    update_container(doc, id, :choice, op, fn node ->
      {:ok, Map.update(node, "branches", [branch], &(&1 ++ [branch]))}
    end)
    |> with_op_field("branch", eid)
  end

  defp run(doc, "remove_branch", %{"id" => id, "branch" => eid} = op) when is_binary(id) do
    update_container(doc, id, :choice, op, fn node ->
      remove_part(node, "branches", eid)
    end)
  end

  # A branch to another place among its choice's branches: the choice runs
  # the first whose conditions hold, so their order is what it decides.
  # `index` is the branch's place once moved, clamped to the list.
  defp run(doc, "move_branch", %{"id" => id, "branch" => eid, "index" => index} = op)
       when is_binary(id) and is_integer(index) do
    update_container(doc, id, :choice, op, fn node ->
      branches = node["branches"] || []

      case Enum.find_index(branches, &(&1[@eid] == eid)) do
        nil ->
          {:error, :gone}

        from ->
          {branch, rest} = List.pop_at(branches, from)
          to = index |> max(0) |> min(length(rest))
          {:ok, Map.put(node, "branches", List.insert_at(rest, to, branch))}
      end
    end)
  end

  defp run(doc, "set_branch", %{"id" => id, "branch" => eid, "field" => field} = op)
       when is_binary(id) and field in @branch_fields do
    value = op["value"]

    with :ok <- if(field == "step_id", do: check_branch_id(doc, value), else: :ok) do
      update_container(doc, id, :choice, op, fn node ->
        update_part(node, "branches", eid, &put_text(&1, branch_key(field), value))
      end)
    end
  end

  defp run(doc, "add_otherwise", %{"id" => id} = op) when is_binary(id) do
    update_container(doc, id, :choice, op, fn node ->
      if is_list(node["otherwise"]),
        do: {:ok, node},
        else: {:ok, Map.put(node, "otherwise", [])}
    end)
  end

  defp run(doc, "remove_otherwise", %{"id" => id} = op) when is_binary(id) do
    update_container(doc, id, :choice, op, &{:ok, Map.delete(&1, "otherwise")})
  end

  defp run(doc, "add_catch", %{"id" => id} = op) when is_binary(id) do
    {eid, doc} = take_eid(doc, op["catch"], "c")
    handler = %{@eid => eid, "errors" => [], "when" => [], "steps" => [], "then" => "continue"}

    update_container(doc, id, :try, op, fn node ->
      {:ok, Map.update(node, "catches", [handler], &(&1 ++ [handler]))}
    end)
    |> with_op_field("catch", eid)
  end

  defp run(doc, "remove_catch", %{"id" => id, "catch" => eid} = op) when is_binary(id) do
    update_container(doc, id, :try, op, &remove_part(&1, "catches", eid))
  end

  defp run(doc, "set_catch", %{"id" => id, "catch" => eid, "field" => field} = op)
       when is_binary(id) and field in @catch_fields do
    with {:ok, value} <- catch_value(field, op["value"]) do
      update_container(doc, id, :try, op, fn node ->
        update_part(node, "catches", eid, &{:ok, Map.put(&1, field, value)})
      end)
    end
  end

  # The save checks the values (`Pipelines.FlowCheck`); text is trimmed
  # and an empty one removes the field, as for a typed number.
  defp run(doc, "set_cache", %{"id" => id, "field" => field} = op)
       when is_binary(id) and field in @cache_fields do
    update_container(doc, id, :cache, op, fn node ->
      case cache_value(field, op["value"]) do
        nil -> {:ok, update_settings(node, &Map.delete(&1, field))}
        value -> {:ok, update_settings(node, &Map.put(&1, field, value))}
      end
    end)
  end

  defp run(_doc, "set_cache", _op),
    do:
      {:error,
       {:invalid, "set_cache takes an id and a field in #{Enum.join(@cache_fields, ", ")}"}}

  # A Throttle's or Circuit breaker's setting; the save checks the values
  # (`Pipelines.FlowCheck`). A number typed as text becomes one, and an
  # empty value removes the field, which then takes its default.
  defp run(doc, "set_guard", %{"id" => id, "field" => field} = op) when is_binary(id) do
    update_node(
      doc,
      id,
      fn node ->
        kind = Node.type(node)

        cond do
          not Node.guard?(node) ->
            {:error, {:invalid, "#{id} is not a throttle or a circuit breaker"}}

          field not in Guards.setting_keys(kind) ->
            {:error,
             {:invalid,
              "set_guard on a #{kind} takes a field in #{Enum.join(Guards.setting_keys(kind), ", ")}"}}

          true ->
            case guard_value(op["value"]) do
              nil -> {:ok, update_settings(node, &Map.delete(&1, field))}
              value -> {:ok, update_settings(node, &Map.put(&1, field, value))}
            end
        end
      end,
      op
    )
  end

  defp run(_doc, "set_guard", _op),
    do: {:error, {:invalid, "set_guard takes an id and a field"}}

  defp run(doc, "add_condition", %{"owner" => owner, "condition" => condition} = op)
       when is_binary(owner) and is_map(condition) do
    {eid, doc} = take_eid(doc, condition[@eid], "cond")
    condition = condition |> stringify() |> Map.put(@eid, eid)
    op = Map.put(op, "condition", condition)

    if owner == "match" do
      {:ok, Map.update(doc, "conditions", [condition], &(&1 ++ [condition])), op}
    else
      case update_parts(doc, fn part ->
             if part[@eid] == owner,
               do:
                 {:found, Map.update(part, "when", [condition], &(List.wrap(&1) ++ [condition]))}
           end) do
        {:ok, doc} -> {:ok, doc, op}
        :not_found -> {:error, :gone}
      end
    end
  end

  defp run(doc, "remove_condition", %{"id" => eid} = op) when is_binary(eid) do
    update_condition_list(doc, eid, op, fn list ->
      {:ok, Enum.reject(list, &(&1[@eid] == eid))}
    end)
  end

  defp run(doc, "set_condition", %{"id" => eid, "field" => field} = op)
       when is_binary(eid) and is_binary(field) and field != @eid do
    update_condition_list(doc, eid, op, fn list ->
      {:ok,
       Enum.map(list, fn condition ->
         if condition[@eid] == eid,
           do: put_condition_field(condition, field, op["value"]),
           else: condition
       end)}
    end)
  end

  defp run(doc, "replace_condition", %{"id" => eid, "condition" => condition} = op)
       when is_binary(eid) and is_map(condition) do
    condition = condition |> stringify() |> Map.put(@eid, eid)

    update_condition_list(doc, eid, Map.put(op, "condition", condition), fn list ->
      {:ok, Enum.map(list, &if(&1[@eid] == eid, do: condition, else: &1))}
    end)
  end

  defp run(doc, "set_meta", %{"field" => field} = op) when field in @meta_fields do
    {:ok, Map.put(doc, field, op["value"]), op}
  end

  defp run(doc, "set_meta", %{"field" => field, "value" => value} = op)
       when field in @access_fields do
    if is_list(value) and Enum.all?(value, &is_binary/1),
      do: {:ok, Map.put(doc, field, value), op},
      else: {:error, {:invalid, "#{field} must be a list of strings"}}
  end

  defp run(_doc, "set_meta", _op),
    do: {:error, {:invalid, "set_meta takes a field in #{Enum.join(meta_fields(), ", ")}"}}

  defp run(doc, "set_label", %{"key" => key} = op) when is_binary(key) and key != "" do
    {:ok, Map.update(doc, "labels", %{key => op["value"]}, &Map.put(&1 || %{}, key, op["value"])),
     op}
  end

  defp run(doc, "remove_label", %{"key" => key} = op) when is_binary(key) do
    {:ok, Map.update(doc, "labels", %{}, &Map.delete(&1 || %{}, key)), op}
  end

  # The declaration as a whole: the editor's rows travel together, and the
  # save checks them (`Changes.ValidateDeclarations`).
  defp run(doc, "set_parameters", %{"parameters" => parameters} = op) when is_list(parameters) do
    if Enum.all?(parameters, &is_map/1),
      do: {:ok, Map.put(doc, "parameters", parameters), op},
      else: {:error, {:invalid, "parameters must be a list of objects"}}
  end

  defp run(_doc, "set_parameters", _op),
    do: {:error, {:invalid, "set_parameters takes parameters, a list"}}

  # The context declaration as a whole (spec 063), as the parameters.
  defp run(doc, "set_context", %{"context" => context} = op) when is_list(context) do
    if Enum.all?(context, &is_map/1),
      do: {:ok, Map.put(doc, "context", context), op},
      else: {:error, {:invalid, "context must be a list of objects"}}
  end

  defp run(_doc, "set_context", _op),
    do: {:error, {:invalid, "set_context takes context, a list"}}

  defp run(doc, "set_linked_exchange", op) do
    case op["exchange_id"] do
      id when is_binary(id) or is_nil(id) -> {:ok, Map.put(doc, "source_exchange_id", id), op}
      _other -> {:error, {:invalid, "exchange_id must be a string or null"}}
    end
  end

  defp run(_doc, type, _op), do: {:error, {:invalid, "unknown or incomplete operation #{type}"}}

  # ── nodes ───────────────────────────────────────────────────────────────

  # The steps of an inline For each run as a called pipeline's, which has
  # no pivot: `FlowCheck` refuses one on the save, this as it is placed.
  defp check_loop_pivot(doc, path, node) do
    nodes = [stringify(node)]
    pivot? = nodes |> Node.steps_in() |> Enum.any?(&Flow.pivot?/1)
    container = path |> String.split("/") |> hd()

    if holds_pivot?(nodes) or
         (pivot? and Enum.any?(Flow.names(), &in_loop?(doc[&1], container))),
       do:
         {:error, {:invalid, "Continue and Upstream cannot stand inside a For each or an Async"}},
       else: :ok
  end

  defp holds_pivot?(nodes) do
    nodes
    |> Node.inline_scopes()
    |> Enum.any?(fn loop -> loop["steps"] |> Node.steps_in() |> Enum.any?(&Flow.pivot?/1) end)
  end

  # A node inserted by a client: string keys, an id when it has none (a
  # step's `default_id/2`, a container's `choice-<n>`/`try-<n>`), every
  # branch, catch and condition in it given an editing id, its plugins
  # checked against the section it goes to. Its steps take the pipeline's
  # step defaults (`Plugins.Configuration.StepDefaults`): every way a step
  # is added (the palette, the canvas, the Parallel and Text layouts, the
  # MCP draft tools) inserts it here.
  defp prepare_node(doc, node, section) do
    with :ok <- check_new_node(node, section),
         :ok <- check_new_ids(doc, node) do
      [node] = StepDefaults.stamp_all([node], StepDefaults.of_flow(doc))
      [node] = assign_new_ids([node], ids(doc))
      {[node], doc} = mint_nodes([node], doc)
      {:ok, node, doc}
    end
  end

  defp check_new_node(node, section) do
    node
    |> List.wrap()
    |> Node.steps_in()
    |> Enum.find_value(:ok, fn step -> step_refusal(step, section) end)
  end

  defp step_refusal(step, section) do
    with plugin_id when is_binary(plugin_id) <- Node.step_kind(step),
         {:ok, plugin} <- StepKinds.fetch(plugin_id),
         true <- StepKinds.licensed?(plugin),
         true <- plugin_allowed?(plugin, section) do
      nil
    else
      _ -> {:error, {:invalid, "#{inspect(Node.step_kind(step))} cannot be used in #{section}"}}
    end
  end

  # Whether a plugin may stand in a section, by the sides it declares
  # (`sides/0`): Before runs on the request and so do the Implementation's
  # own steps (an `answer`), After on the response. Continue and Upstream
  # declare `:pivot` and stand in the Implementation only.
  defp plugin_allowed?(plugin, "before"), do: StepKinds.allowed_in?(plugin, :request)
  defp plugin_allowed?(plugin, "after"), do: StepKinds.allowed_in?(plugin, :response)

  defp plugin_allowed?(plugin, "implementation"),
    do: StepKinds.allowed_in?(plugin, :request) or StepKinds.allowed_in?(plugin, :pivot)

  defp plugin_allowed?(plugin, section), do: StepKinds.allowed_in?(plugin, section)

  defp check_section(node, section),
    do: check_new_node(node, section)

  defp check_new_ids(doc, node) do
    taken = MapSet.new(ids(doc), &String.downcase/1)

    case Enum.find(Node.ids([node]), &MapSet.member?(taken, String.downcase(&1))) do
      nil -> :ok
      id -> {:error, {:invalid, "id #{id} is already used in this pipeline"}}
    end
  end

  defp assign_new_ids(nodes, taken) do
    {nodes, _taken} =
      Node.map_reduce_tree(nodes, MapSet.new(taken), fn node, taken ->
        case Node.id(node) do
          nil ->
            base =
              case Node.type(node) do
                :step -> Node.step_kind(node)
                type -> Atom.to_string(type)
              end

            id = Step.default_id(base, taken)
            {Map.put(node, "id", id), MapSet.put(taken, id)}

          id ->
            {node, MapSet.put(taken, id)}
        end
      end)

    nodes
  end

  defp check_node_field(doc, id, "step_id", value) do
    cond do
      not is_binary(value) ->
        {:error, {:invalid, "a node id must be a string"}}

      error = Step.id_error(value) ->
        {:error, {:invalid, error}}

      # Unique regardless of case; a step may change its own id's case.
      String.downcase(value) in Enum.map(ids(doc) -- [id], &String.downcase/1) ->
        {:error, {:invalid, "id #{value} is already used in this pipeline"}}

      true ->
        :ok
    end
  end

  defp check_node_field(_doc, _id, "description", value)
       when not is_binary(value) and not is_nil(value),
       do: {:error, {:invalid, "description must be text"}}

  defp check_node_field(_doc, _id, "enabled", value) when not is_boolean(value),
    do: {:error, {:invalid, "enabled must be true or false"}}

  defp check_node_field(_doc, _id, "on_error", value) when value not in ["fail", "continue"],
    do: {:error, {:invalid, "on_error must be fail or continue"}}

  defp check_node_field(_doc, _id, _field, _value), do: :ok

  defp put_node_field(node, "step_id", value), do: Map.put(node, "id", value)
  defp put_node_field(node, "enabled", true), do: Map.delete(node, "enabled")
  defp put_node_field(node, "enabled", false), do: Map.put(node, "enabled", false)
  defp put_node_field(node, "on_error", "continue"), do: Map.put(node, "on_error", "continue")
  defp put_node_field(node, "on_error", _fail), do: Map.delete(node, "on_error")

  defp put_node_field(node, "timeout_ms", value) do
    case timeout(value) do
      nil -> Map.delete(node, "timeout_ms")
      value -> Map.put(node, "timeout_ms", value)
    end
  end

  defp put_node_field(node, "description", value) do
    {:ok, node} = put_text(node, "description", value)
    node
  end

  # A typed timeout is kept as typed when it is not a number, so the save
  # check reports it on the step.
  defp timeout(value) when is_integer(value), do: value
  defp timeout(nil), do: nil

  defp timeout(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {integer, ""} -> integer
          _ -> trimmed
        end
    end
  end

  defp timeout(value), do: value

  defp put_text(map, key, value) do
    case value do
      text when is_binary(text) ->
        if String.trim(text) == "",
          do: {:ok, Map.delete(map, key)},
          else: {:ok, Map.put(map, key, text)}

      nil ->
        {:ok, Map.delete(map, key)}

      _other ->
        {:error, {:invalid, "#{key} must be text"}}
    end
  end

  defp branch_key("step_id"), do: "id"
  defp branch_key(field), do: field

  defp check_branch_id(_doc, value) when value in [nil, ""], do: :ok

  defp check_branch_id(_doc, value) when is_binary(value) do
    case Step.id_error(value) do
      nil -> :ok
      error -> {:error, {:invalid, error}}
    end
  end

  defp check_branch_id(_doc, _value), do: {:error, {:invalid, "a branch id must be text"}}

  defp catch_value("then", value) when value in ["continue", "propagate"], do: {:ok, value}
  defp catch_value("then", _value), do: {:error, {:invalid, "then must be continue or propagate"}}

  defp catch_value("errors", value) when is_binary(value) do
    {:ok, value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
  end

  defp catch_value("errors", value) when is_list(value) do
    if Enum.all?(value, &is_binary/1),
      do: {:ok, value},
      else: {:error, {:invalid, "errors must be a list of error types"}}
  end

  defp catch_value("errors", _value),
    do: {:error, {:invalid, "errors must be a list of error types"}}

  defp cache_value(field, value) when field in ~w(ttl wait_ms) and is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {integer, ""} -> integer
          _ -> trimmed
        end
    end
  end

  defp cache_value(field, value) when field in ~w(key store) and is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _text -> value
    end
  end

  defp cache_value(field, []) when field in ~w(skip_lookup_when store_when), do: nil

  defp cache_value(field, %{} = object)
       when field in ~w(limits response) and map_size(object) == 0,
       do: nil

  defp cache_value(_field, value), do: value

  defp guard_value(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {integer, ""} -> integer
          _ -> trimmed
        end
    end
  end

  defp guard_value([]), do: nil
  defp guard_value(value), do: value

  # A For each's or an Async's settings, and where its steps go (see the
  # moduledoc): `"inline"` is the editor's mark, read here and never kept.
  # Any other node's settings are put as they are.
  defp put_step_settings(node, settings) do
    if Node.inline_scope_kind?(node["type"]),
      do: put_scope_settings(node, settings),
      else: Map.put(node, "settings", settings)
  end

  defp put_scope_settings(node, settings) do
    {inline, settings} = Map.pop(settings, "inline")
    held = node["steps"] || node["parked_steps"]

    inline? =
      case inline do
        true -> true
        false -> false
        _none -> is_list(node["steps"]) and not Map.has_key?(settings, "pipeline_id")
      end

    node = node |> Map.put("settings", settings) |> Map.drop(["steps", "parked_steps"])

    cond do
      inline? -> Map.put(node, "steps", held || [])
      is_list(held) -> Map.put(node, "parked_steps", held)
      true -> node
    end
  end

  # A node a client inserts: a For each or an Async with the editor's mark
  # in its settings takes its list as `set_settings` gives it one.
  defp hold_steps(node) do
    if Node.inline_scope_kind?(node["type"]),
      do: put_scope_settings(node, Node.settings(node)),
      else: node
  end

  # An around container keeps its plugin's settings under `"settings"`.
  defp update_settings(node, fun), do: Map.put(node, "settings", fun.(Node.settings(node)))

  defp put_condition_field(condition, field, nil), do: Map.delete(condition, field)
  defp put_condition_field(condition, field, value), do: Map.put(condition, field, value)

  # ── containers and their parts ──────────────────────────────────────────

  defp update_container(doc, id, type, op, fun) do
    update_node(
      doc,
      id,
      fn node ->
        if Node.type(node) == type,
          do: fun.(node),
          else: {:error, {:invalid, "#{id} is not a #{type}"}}
      end,
      op
    )
  end

  defp with_op_field({:ok, doc, op}, field, value), do: {:ok, doc, Map.put(op, field, value)}
  defp with_op_field(error, _field, _value), do: error

  defp remove_part(node, key, eid) do
    parts = node[key] || []

    if Enum.any?(parts, &(&1[@eid] == eid)),
      do: {:ok, Map.put(node, key, Enum.reject(parts, &(&1[@eid] == eid)))},
      else: {:error, :gone}
  end

  defp update_part(node, key, eid, fun) do
    parts = node[key] || []

    case Enum.find_index(parts, &(&1[@eid] == eid)) do
      nil ->
        {:error, :gone}

      index ->
        with {:ok, part} <- fun.(Enum.at(parts, index)) do
          {:ok, Map.put(node, key, List.replace_at(parts, index, part))}
        end
    end
  end

  # Calls `fun` on every branch and catch until it answers `{:found, part}`.
  defp update_parts(doc, fun) do
    {doc, found} =
      reduce_lists(doc, false, fn list, _path, found ->
        if found do
          {list, found}
        else
          Enum.map_reduce(list, false, fn node, found ->
            if found, do: {node, found}, else: replace_part_in(node, fun)
          end)
        end
      end)

    if found, do: {:ok, doc}, else: :not_found
  end

  defp replace_part_in(node, fun) do
    key =
      case Node.type(node) do
        :choice -> "branches"
        :try -> "catches"
        _step_or_cache -> nil
      end

    parts = (key && node[key]) || []

    Enum.with_index(parts)
    |> Enum.find_value({node, false}, fn {part, index} ->
      case fun.(part) do
        {:found, part} -> {Map.put(node, key, List.replace_at(parts, index, part)), true}
        _ -> nil
      end
    end)
  end

  # The list holding the condition `eid` (the match conditions, or a
  # branch's or catch's `when`), rebuilt by `fun`.
  defp update_condition_list(doc, eid, op, fun) do
    if Enum.any?(doc["conditions"] || [], &(&1[@eid] == eid)) do
      with {:ok, list} <- fun.(doc["conditions"]) do
        {:ok, Map.put(doc, "conditions", list), op}
      end
    else
      result =
        update_parts(doc, fn part ->
          conditions = List.wrap(part["when"])

          if Enum.any?(conditions, &(&1[@eid] == eid)) do
            {:ok, list} = fun.(conditions)
            {:found, Map.put(part, "when", list)}
          end
        end)

      case result do
        {:ok, doc} -> {:ok, doc, op}
        :not_found -> {:error, :gone}
      end
    end
  end

  # ── lists ───────────────────────────────────────────────────────────────

  # Visits every list of the document, a section first and then the lists
  # of the nodes it holds, depth first. `fun.(list, path, acc)` returns
  # the list to keep and the accumulator; the nodes of the returned list
  # are visited next.
  defp reduce_lists(doc, acc, fun) do
    Enum.reduce(Flow.names(), {doc, acc}, fn name, {doc, acc} ->
      {list, acc} = reduce_list(List.wrap(doc[name]), name, acc, fun)
      {Map.put(doc, name, list), acc}
    end)
  end

  defp reduce_list(list, path, acc, fun) do
    {list, acc} = fun.(list, path, acc)

    Enum.map_reduce(list, acc, fn node, acc ->
      map_child_lists(node, acc, fn child, label, acc ->
        reduce_list(child, "#{Node.id(node)}/#{label}", acc, fun)
      end)
    end)
  end

  defp map_child_lists(node, acc, fun) when is_map(node) do
    case Node.type(node) do
      :step ->
        if Node.inline_scope?(node) do
          {steps, acc} = fun.(List.wrap(node["steps"]), "steps", acc)
          {Map.put(node, "steps", steps), acc}
        else
          {node, acc}
        end

      :choice ->
        {branches, acc} =
          Enum.map_reduce(List.wrap(node["branches"]), acc, fn branch, acc ->
            {steps, acc} = fun.(List.wrap(branch["steps"]), "branches/#{branch[@eid]}", acc)
            {Map.put(branch, "steps", steps), acc}
          end)

        node = Map.put(node, "branches", branches)

        case node["otherwise"] do
          list when is_list(list) ->
            {list, acc} = fun.(list, "otherwise", acc)
            {Map.put(node, "otherwise", list), acc}

          _ ->
            {node, acc}
        end

      :try ->
        {steps, acc} = fun.(List.wrap(node["steps"]), "steps", acc)

        {catches, acc} =
          Enum.map_reduce(List.wrap(node["catches"]), acc, fn handler, acc ->
            {steps, acc} = fun.(List.wrap(handler["steps"]), "catches/#{handler[@eid]}", acc)
            {Map.put(handler, "steps", steps), acc}
          end)

        {node |> Map.put("steps", steps) |> Map.put("catches", catches), acc}

      type when type in [:cache, :throttle, :circuit_breaker, :around] ->
        {steps, acc} = fun.(List.wrap(node["steps"]), "steps", acc)
        {Map.put(node, "steps", steps), acc}
    end
  end

  defp map_child_lists(node, acc, _fun), do: {node, acc}

  defp check_list(doc, path) do
    if list(doc, path) == nil, do: {:error, :gone}, else: :ok
  end

  defp update_list(doc, path, fun) do
    {doc, result} =
      reduce_lists(doc, :not_found, fn list, list_path, acc ->
        if list_path == path and acc == :not_found do
          case fun.(list) do
            {:ok, list} -> {list, :ok}
            error -> {list, error}
          end
        else
          {list, acc}
        end
      end)

    case result do
      :ok -> {:ok, doc}
      :not_found -> {:error, :gone}
      error -> error
    end
  end

  # The section a list path sits in.
  defp section_of(doc, path) do
    if path in Flow.names() do
      path
    else
      [container_id | _] = String.split(path, "/", parts: 2)

      section =
        Enum.find(Flow.names(), fn name ->
          container_id in Node.ids(List.wrap(doc[name]))
        end)

      # The steps a loop holds in On error run on the response.
      if section == "on_error" and in_loop?(doc[section], container_id),
        do: "after",
        else: section
    end
  end

  defp in_loop?(nodes, id) do
    nodes
    |> List.wrap()
    |> Node.inline_scopes()
    |> Enum.any?(&(Node.id(&1) == id or id in Node.ids(&1["steps"])))
  end

  defp update_node(doc, id, fun, op) do
    {doc, result} =
      reduce_lists(doc, :not_found, fn list, _path, acc ->
        case acc == :not_found && Enum.find_index(list, &(Node.id(&1) == id)) do
          index when is_integer(index) ->
            case fun.(Enum.at(list, index)) do
              {:ok, node} -> {List.replace_at(list, index, node), :ok}
              error -> {list, error}
            end

          _ ->
            {list, acc}
        end
      end)

    case result do
      :ok -> {:ok, doc, op}
      :not_found -> {:error, :gone}
      error -> error
    end
  end

  defp pop_node(doc, id) do
    reduce_lists(doc, nil, fn list, _path, found ->
      case found == nil && Enum.find_index(list, &(Node.id(&1) == id)) do
        index when is_integer(index) -> {List.delete_at(list, index), Enum.at(list, index)}
        _ -> {list, found}
      end
    end)
    |> then(fn {doc, found} -> {found, doc} end)
  end

  defp clamp(index, list) when is_integer(index) and index >= 0, do: min(index, length(list))
  defp clamp(_index, list), do: length(list)

  # ── editing ids ─────────────────────────────────────────────────────────

  defp mint_missing(doc) do
    {conditions, doc} = mint_conditions(doc["conditions"], doc)
    doc = Map.put(doc, "conditions", conditions)

    Enum.reduce(Flow.names(), doc, fn name, doc ->
      {nodes, doc} = mint_nodes(doc[name], doc)
      Map.put(doc, name, nodes)
    end)
  end

  defp mint_nodes(nodes, doc) do
    Node.map_reduce_tree(List.wrap(nodes), doc, fn node, doc ->
      case Node.type(node) do
        :choice -> mint_parts(node, "branches", "b", doc)
        :try -> mint_parts(node, "catches", "c", doc)
        _step_or_cache -> {node, doc}
      end
    end)
  end

  defp mint_parts(node, key, prefix, doc) do
    {parts, doc} =
      Enum.map_reduce(List.wrap(node[key]), doc, fn part, doc ->
        {eid, doc} = take_eid(doc, part[@eid], prefix)
        {conditions, doc} = mint_conditions(part["when"], doc)
        {part |> Map.put(@eid, eid) |> Map.put("when", conditions), doc}
      end)

    {Map.put(node, key, parts), doc}
  end

  defp mint_conditions(conditions, doc) do
    Enum.map_reduce(List.wrap(conditions), doc, fn condition, doc ->
      {eid, doc} = take_eid(doc, condition[@eid], "cond")
      {Map.put(condition, @eid, eid), doc}
    end)
  end

  # An editing id: the one given, else the next from the counter.
  defp take_eid(doc, given, _prefix) when is_binary(given) and given != "" do
    {given, bump_past(doc, given)}
  end

  defp take_eid(doc, _given, prefix) do
    seq = (doc[@seq] || 0) + 1
    {"#{prefix}-#{seq}", Map.put(doc, @seq, seq)}
  end

  # A given id from the counter's series moves the counter past it, so a
  # client replaying an applied operation leaves the same counter.
  defp bump_past(doc, given) do
    case Regex.run(~r/-(\d+)\z/, given) do
      [_, digits] ->
        Map.update(doc, @seq, String.to_integer(digits), &max(&1, String.to_integer(digits)))

      _ ->
        doc
    end
  end

  # ── stripping ───────────────────────────────────────────────────────────

  defp strip_nodes(nodes) do
    Node.map_tree(List.wrap(nodes), "", fn node, _path ->
      case Node.type(node) do
        :choice ->
          Map.update(node, "branches", [], &Enum.map(&1, fn part -> strip_part(part) end))

        :try ->
          Map.update(node, "catches", [], &Enum.map(&1, fn part -> strip_catch(part) end))

        :step ->
          unpark(node)

        type when type in [:cache, :throttle, :circuit_breaker, :around] ->
          node
      end
    end)
  end

  @doc """
  `nodes` without the steps parked on a For each that no longer runs them
  (see the moduledoc): the steps a save would keep.
  """
  @spec without_parked([map()]) :: [map()]
  def without_parked(nodes),
    do: Node.map_tree(List.wrap(nodes), "", fn node, _path -> unpark(node) end)

  @doc """
  `doc` with the steps `current` keeps parked put back on the same step,
  by id: Text cannot show them, so a typed document would lose them. An id
  typed in `doc` wins: a parked step holding it stays out, as Text cannot
  show it either and the save would drop it.
  """
  @spec keep_parked(map(), map()) :: map()
  def keep_parked(doc, current) do
    typed = ids(doc)

    parked =
      for name <- Flow.names(),
          step <- Node.steps_in(List.wrap(current[name])),
          is_list(step["parked_steps"]),
          into: %{},
          do: {Node.id(step), Enum.reject(step["parked_steps"], &typed?(&1, typed))}

    if parked == %{} do
      doc
    else
      Enum.reduce(Flow.names(), doc, fn name, doc ->
        Map.update(doc, name, [], fn nodes ->
          Node.map_tree(List.wrap(nodes), name, fn node, _path -> repark(node, parked) end)
        end)
      end)
    end
  end

  @doc """
  The document a pipeline's text reads as (`ExportImport.PipelineText.parse/2`'s
  `fields`), laid over `current`, the document a session holds, so that
  `Editing.Diff.diff(current, result)` changes only what the text changed.

  Branches, catches and conditions carry editing ids the text does not
  show; each one read back takes the id of the one at its place in
  `current` (a node by its id, the rest by position), so an unchanged
  branch is not sent as a new one. The steps `current` keeps parked stay
  (`keep_parked/2`). `fields` holds what the stored pipeline does; the
  linked exchange, which the text does not show, is the caller's to put
  in (`"source_exchange_id"`).
  """
  @spec from_fields(map(), map()) :: map()
  def from_fields(fields, current) do
    fields
    |> from_stored()
    |> strip_eids()
    |> keep_parked(current)
    |> carry_eids(current)
  end

  defp strip_eids(map) when is_map(map),
    do: map |> Map.drop(["_eid", "_seq"]) |> Map.new(fn {k, v} -> {k, strip_eids(v)} end)

  defp strip_eids(list) when is_list(list), do: Enum.map(list, &strip_eids/1)
  defp strip_eids(value), do: value

  defp carry_eids(new, old) when is_map(new) and is_map(old) do
    new =
      case old do
        %{"_eid" => eid} -> Map.put(new, "_eid", eid)
        _none -> new
      end

    Map.new(new, fn {key, value} -> {key, carry_eids(value, Map.get(old, key))} end)
  end

  # A node by its id, anything else by its place in the list.
  defp carry_eids(new, old) when is_list(new) and is_list(old) do
    by_id = for %{"id" => id} = item <- old, is_binary(id), into: %{}, do: {id, item}

    new
    |> Enum.with_index()
    |> Enum.map(fn
      {%{"id" => id} = item, _index} when is_binary(id) ->
        carry_eids(item, Map.get(by_id, id))

      {item, index} ->
        carry_eids(item, Enum.at(old, index))
    end)
  end

  defp carry_eids(new, _old), do: new

  # A loop typed with its own steps keeps them; one typed with a pipeline
  # keeps the list parked; one typed with neither can only be inline, so
  # the parked list comes back as its steps.
  defp repark(%{"type" => type} = node, parked) do
    case Node.inline_scope_kind?(type) and Map.fetch(parked, Node.id(node)) do
      {:ok, steps} ->
        cond do
          Node.inline_scope?(node) -> node
          Map.has_key?(Node.settings(node), "pipeline_id") -> Map.put(node, "parked_steps", steps)
          true -> Map.put(node, "steps", steps)
        end

      _not_parked ->
        node
    end
  end

  defp repark(node, _parked), do: node

  defp typed?(node, typed),
    do: [node] |> Node.steps_in() |> Enum.any?(&(Node.id(&1) in typed))

  @doc "`node` as a save would store it: editing ids and parked steps gone."
  @spec stored_node(map()) :: map()
  def stored_node(node), do: [node] |> strip_nodes() |> hd()

  @doc """
  Refuses an agent's `insert_node` of a For each or an Async that carries steps and
  names a pipeline too, or carries `parked_steps`: the save would refuse
  the first and drop the second unseen, as it does a list the editor
  parked (`without_parked/1`), which is why `run/3` takes such a node.
  """
  @spec check_inline_steps([map()]) :: :ok | {:error, {:invalid, String.t()}}
  def check_inline_steps(ops) do
    loose =
      for %{"type" => "insert_node", "node" => %{} = node} <- List.wrap(ops),
          step <- Node.steps_in([stringify(node)]),
          Node.inline_scope_kind?(Node.step_kind(step)),
          Map.has_key?(step, "parked_steps") or
            (Node.inline_scope?(step) and Map.has_key?(Node.settings(step), "pipeline_id")),
          do: Node.id(step)

    case loose do
      [] ->
        :ok

      [id | _] ->
        {:error, {:invalid, ~s(#{inspect(id)} runs its own steps or a pipeline, not both)}}
    end
  end

  defp unpark(node) when is_map(node), do: Map.delete(node, "parked_steps")
  defp unpark(node), do: node

  # A catch is stored without an empty `errors` or `when`: none means any
  # error, unconditionally.
  defp strip_catch(part) do
    part
    |> strip_part()
    |> Map.reject(fn {key, value} -> key in ["errors", "when"] and value == [] end)
  end

  defp strip_part(part) do
    part
    |> strip()
    |> Map.update("when", [], &Enum.map(List.wrap(&1), fn condition -> strip(condition) end))
  end

  defp strip(map) when is_map(map), do: Map.delete(map, @eid)

  # ── helpers ─────────────────────────────────────────────────────────────

  # Conditions as a list; the condition editor's map of key to condition
  # gives its values.
  defp condition_list(conditions) when is_list(conditions), do: Enum.filter(conditions, &is_map/1)
  defp condition_list(%{} = conditions), do: conditions |> Map.values() |> Enum.filter(&is_map/1)
  defp condition_list(_conditions), do: []

  defp parameter_list(parameters) when is_list(parameters),
    do: parameters |> Enum.filter(&is_map/1) |> Enum.map(&stringify/1)

  defp parameter_list(_parameters), do: []

  defp read(map, field) do
    case Map.fetch(map, field) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(field))
    end
  end

  defp stringify(%_{} = struct), do: struct

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
