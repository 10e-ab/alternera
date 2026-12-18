defmodule Alternera.Pipelines.FlowCheck do
  @moduledoc """
  Checks and normalizes a pipeline's sections and On error on a write
  (`Pipelines.Changes.ValidateSections` runs it). Pure: no database; what
  it needs from elsewhere comes in the options.

  Every node of the sections and of On error, at every depth (`Pipelines.Node`):

    * a step must name an installed plugin whose `init/1` accepts its
      settings (with the direction its side gives it); its settings carry
      no `direction` (the side is its phase); its `on_error` is
      `"continue"` or `"fail"`; its `timeout_ms` is 1..600 000; its id,
      description and `enabled` as `Pipelines.Step` says;
    * a step the write changes holds no `${…}` that `Plugin.Template.check/1`
      does not know in the texts its plugin's `exchange_templates/1` lists
      (a stored one keeps loading through `init/1` and running as it is);
    * a plugin stands only where its `sides/0` allow (Configuration on the
      request side only: its overrides are read before the upstream is
      dialled);
    * a `choice` holds at least one branch, each with at least one
      condition and a list of steps, and may hold `otherwise`; a `try`
      holds steps and at least one catch, each with a list of steps, a
      `then` of `continue` or `propagate`, and optional error types (slugs,
      or `*`) and conditions; a `cache` holds at least one step, a key
      (`Store.CacheKey`), a `ttl` in seconds, a `wait_ms` of 0..60 000, a
      store name, `skip_lookup_when` and `store_when` condition lists and
      `limits`, all optional; `disabled: true` is stored as `enabled:
      false`; it holds no Continue or Upstream and no `response` (the
      cache around the upstream call is not supported yet); containers
      carry no `on_error` and no `timeout_ms`, and no key the stored
      shape does not have;
    * branch and catch conditions use the pipeline match's vocabulary
      (`Pipelines.Condition`) plus `var`, `response_status`,
      `response_header` and `error` (`Pipelines.Matcher.node_matches?/2`);
      a body condition is refused (branch on a variable a body step
      wrote: a choice after a body step waits for the body), as is an
      unknown type; `response_status`, `response_header` and a
      `key_exchange` condition on the `upstream` connection only on the
      response side (After, the catches around the pivot) and in On
      error;
    * ids are unique across the sections and On error, at every depth;
    * a step that only runs on the head (a Rewrite, a Configuration) is
      refused inside a choice that waits for the body, one after a body
      step (`Pipelines.Runner`), or inside a cache whose key reads the
      body, where it would never run.

  A write is accepted with warnings (`check_with_warnings/3`): an
  Implementation of own steps that cannot produce a response (not on a
  private pipeline, `private?: true`, which no request reaches), and a cache
  key that reads a variable no step before the container writes (Q1: when
  it is not set, the container bypasses), and a Set step with no values,
  which changes nothing (the editor adds one empty).

  The sections (`Pipelines.Flow`):

    * a Continue or Upstream step stands only in Implementation, as its
      only node, or as the only step of a Try that is its only node;
      anywhere else (Before, After, a Choice branch, a catch, beside
      another node, On error) is refused;
    * Upstream is refused when the pipeline's site has no upstream
      (`upstream?: false`);
    * a Call runs a pipeline's Before, own Implementation steps and After,
      and skips a pivot, so a called pipeline may hold one;
    * plugins are checked with their section's direction: `request` in
      Before, `answer` in an Implementation of own steps (they may write
      the response they make), `response` in After; response targets in
      Before are refused by the plugin.

  A message names the section and the node: `"before step rewrite-1:
  …"`, or its path for a node without an id yet (`"after step
  after/2: …"`).

  The exemptions stay, judged on the step's definition (`Step.definition/1`)
  against every step stored anywhere in the pipeline: a stored step whose
  plugin is not installed, or now refuses its settings, may
  stay as it is, or move. An import keeps a step of a plugin that is not
  installed (`import?`).
  """

  require Logger

  alias Alternera.Matching.Conditions
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.Condition
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PathParams
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.VarRefs
  alias Alternera.Plugin.StepOutputs
  alias Alternera.Plugin.Template

  @match_types ~w(path method header headers query protocol port client_ip client client_group
                  client_scope key_exchange url boolean)
  @var_operators ~w(equals not_equals exists not_empty contains regex)
  @status_operators ~w(equals in_list class range)
  @error_fields ~w(type message step_id status target attempt outputs step request response cause)
  @var_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @legacy_keys ~w(on_receive on_send continue)
  @legacy_atoms %{"on_receive" => :on_receive, "on_send" => :on_send, "continue" => :continue}

  @doc "The pipeline match types a branch or catch condition may use (no body types)."
  @spec match_types() :: [String.t()]
  def match_types, do: @match_types

  @doc "The operators of a `var` (and `response_header` and `error`) condition."
  @spec var_operators() :: [String.t()]
  def var_operators, do: @var_operators

  @doc "The operators of a `response_status` condition."
  @spec status_operators() :: [String.t()]
  def status_operators, do: @status_operators

  @doc "The fields of the error an `error` condition may name."
  @spec error_fields() :: [String.t()]
  def error_fields, do: @error_fields

  @choice_keys ~w(id type description enabled branches otherwise)
  @try_keys ~w(id type description enabled steps catches)
  @cache_keys ~w(id type description enabled key ttl store skip_lookup_when store_when wait_ms limits response steps)
  @cache_limit_keys ~w(max_entries max_value_bytes max_bytes max_body_bytes spill_threshold_bytes)
  @max_ttl_seconds 31_536_000
  @max_wait_ms 60_000
  @guard_keys ~w(id type description enabled steps)
  @around_keys ~w(id type plugin description enabled settings steps)
  # What an around keeps beside its settings.
  @around_node_keys ~w(id description enabled steps)
  # The keys a step keeps (`Step.normalize/1`). Any other is refused rather
  # than dropped: a setting written beside "settings" instead of under it
  # would otherwise save a step without it, and nothing would say so.
  @step_keys ~w(id plugin settings description enabled on_error timeout_ms)
  # The keys of a step stored under its type (`Node.typed_steps/0`).
  @typed_step_keys ~w(id type settings description enabled on_error timeout_ms)
  @branch_keys ~w(id description when steps)
  @catch_keys ~w(errors when steps then)

  @type errors :: [{atom(), String.t()}]

  @doc """
  Checks `lists` (any of the sections and `on_error`, the lists the write changes;
  string or atom keys). `stored` holds the pipeline's stored lists, for
  the exemptions and the ids. Returns the normalized lists (only those
  given, string-keyed nodes, ids assigned) or the errors, each `{list,
  message}`.

  Options: `import?` (keep steps of plugins that are not installed),
  `unchanged` (the stored lists this write does not change, for the
  uniqueness of ids), `upstream?` (whether the pipeline's site has an
  upstream; nil when not known, which accepts Upstream), `tenant_id` (the
  pipeline's, which the steps are prepared for to place them in their
  phases).
  """
  @spec check(map(), map(), keyword()) :: {:ok, map()} | {:error, errors()}
  def check(lists, stored, opts \\ []) do
    case check_with_warnings(lists, stored, opts) do
      {:ok, normalized, _warnings} -> {:ok, normalized}
      {:error, errors} -> {:error, errors}
    end
  end

  @doc """
  `check/3`, with the warnings a write is accepted with: an
  Implementation of own steps that cannot produce a response
  (data-model rule 10), unless `opts` says `private?: true`;
  `callee_answers` (`Pipelines.CallAnswers.answering/1`) says which
  callees answer for a Call step there, none without it.
  """
  @spec check_with_warnings(map(), map(), keyword()) ::
          {:ok, map(), [String.t()]} | {:error, errors()}
  def check_with_warnings(lists, stored, opts \\ []) do
    import? = Keyword.get(opts, :import?, false)
    stored_definitions = stored |> all_nodes() |> Node.steps_in() |> Enum.map(&definition/1)

    base = %{
      stored: stored_definitions,
      import?: import?,
      upstream?: Keyword.get(opts, :upstream?),
      tenant_id: Keyword.get(opts, :tenant_id)
    }

    legacy_errors =
      for key <- @legacy_keys,
          Map.has_key?(lists, key) or Map.has_key?(lists, Map.fetch!(@legacy_atoms, key)),
          do:
            {:implementation,
             "#{key} is gone: a pipeline's steps are in before, implementation and after (Continue and Upstream are steps in implementation)"}

    {normalized, errors} =
      Enum.reduce(Flow.keys(), {%{}, legacy_errors}, fn key, {acc, errors} ->
        case fetch(lists, key) do
          :error ->
            {acc, errors}

          {:ok, nodes} when is_list(nodes) ->
            {nodes, node_errors} = check_top(key, nodes, base)
            {Map.put(acc, Atom.to_string(key), nodes), errors ++ node_errors}

          {:ok, _other} ->
            {acc, errors ++ [{key, "#{key} must be a list of steps"}]}
        end
      end)

    unchanged = Keyword.get(opts, :unchanged, %{})
    errors = errors ++ id_errors(normalized, unchanged)

    all = Map.merge(stringify_keys(unchanged), normalized)

    # Each later check only once the earlier ones found nothing.
    # The pairs span Before and After, which a change may touch one of.
    {errors, prepared} = paired_and_prepared(errors, all, Keyword.get(opts, :tenant_id))

    errors =
      Enum.reduce(
        [
          fn -> phase_errors(all, prepared) end,
          fn -> step_ref_errors(all) end,
          fn -> invalidate_errors(all) end
        ],
        errors,
        fn check, errors -> if errors == [], do: check.(), else: errors end
      )

    case errors do
      [] ->
        assigned = Step.assign_flow_ids(normalized, stored)

        response_warnings =
          if Keyword.get(opts, :private?, false),
            do: [],
            else: warnings(assigned, Keyword.get(opts, :callee_answers, fn _id -> false end))

        {:ok, assigned,
         response_warnings ++
           cache_key_warnings(assigned) ++
           for_each_unwritten_warnings(assigned) ++
           exchange_guard_warnings(assigned) ++
           step_warnings(assigned) ++
           empty_set_warnings(assigned) ++ runs_before_warnings(prepared)}

      errors ->
        {:error, errors}
    end
  end

  # Each section's top level with its side. Implementation holds either a
  # pivot (alone, or alone in a Try) or its own steps, not both.
  defp check_top(:on_error, nodes, base) do
    check_list(
      nodes,
      "on_error",
      nil,
      Map.merge(base, %{section: :on_error, side: :on_error, slot: :none})
    )
  end

  defp check_top(:implementation, nodes, base) do
    pivot? =
      match?([node | _] when is_map(node), nodes) and
        (Flow.pivot?(hd(nodes)) or Flow.pivot_try?(hd(nodes)) or Flow.pivot_cache?(hd(nodes)))

    nodes
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {node, index}, errors ->
      path = Node.child_path("implementation", nil, index)
      slot = if index == 0, do: :top, else: :none
      # A node beside the pivot is checked as an own step; the one error
      # it gets is that it stands beside the pivot.
      side = if pivot? and index == 0, do: :pivot, else: :implementation
      ctx = Map.merge(base, %{section: :implementation, side: side, slot: slot})
      {node, node_errors} = check_node(node, path, ctx)

      beside =
        if pivot? and index > 0,
          do: [
            err(
              ctx,
              node,
              path,
              "Implementation holds either #{pivot_name(hd(nodes))} or its own steps, not both: " <>
                "move this node to Before or After"
            )
          ],
          else: []

      {node, errors ++ node_errors ++ beside}
    end)
  end

  defp check_top(key, nodes, base) when key in [:before, :after] do
    side = Flow.section_side(key)

    check_list(
      nodes,
      Atom.to_string(key),
      nil,
      Map.merge(base, %{section: key, side: side, slot: :none})
    )
  end

  defp pivot_name(node) do
    step = if Flow.pivot?(node), do: node, else: pivot_inside(node)
    "#{plugin_name(step)} #{Node.id(step) || ""}" |> String.trim()
  end

  # The pivot in a Try or a cache around it, at any of the two depths.
  defp pivot_inside(node) do
    inner = hd(Map.get(node, "steps", Map.get(node, :steps)))
    if Flow.pivot?(inner), do: inner, else: pivot_inside(inner)
  end

  defp plugin_name(step) do
    case StepKinds.fetch(to_string(Node.step_kind(step))) do
      {:ok, plugin} -> StepKinds.meta(plugin).name
      :error -> "the pivot"
    end
  end

  # An Implementation of own steps answers with what they produce, a
  # callee's included (`Pipelines.CallAnswers`); nothing that can produce
  # one, and it fails `no_response` (data-model rule 10).
  defp warnings(%{"implementation" => implementation}, callee_answers) do
    if Flow.pivot_kind(implementation) == nil and
         not Runner.produces_response?(implementation, callee_answers),
       do: [
         "the implementation has no Continue or Upstream and no step that makes a response: " <>
           "every request it matches will fail with no_response"
       ],
       else: []
  end

  defp warnings(_normalized, _callee_answers), do: []

  # What each step's plugin finds questionable in its settings
  # (`StepAnalysis.warnings/1`), named by its section and id.
  defp step_warnings(normalized) do
    for section <- Flow.names(),
        {node, path} <- Node.flatten(Map.get(normalized, section, []), section),
        is_map(node),
        Node.type(node) == :step,
        warning <- StepAnalysis.warnings(node),
        do: "#{section} step #{Node.id(node) || path}: #{warning}"
  end

  # A Set step with no rows writes nothing. The editor adds one empty, so
  # a half-built pipeline still saves; the warning says the step does
  # nothing yet. Named "Step <id>:" so the Text layout puts it on that
  # step's line (`ExportImport.PipelineText.diagnostics/2`).
  defp empty_set_warnings(normalized) do
    for key <- Flow.keys(),
        {%{"plugin" => "set"} = node, _path} <-
          Node.flatten(Map.get(normalized, Atom.to_string(key), []), key),
        Map.get(node, "enabled", true) != false,
        List.wrap(get_in(node, ["settings", "values"])) == [] do
      "Step #{node["id"]}: a Set step with no values changes nothing"
    end
  end

  # The steps in Before that open the rest of the exchange, in walk order
  # (`StepAnalysis.exchange_opener/1`), and the Closes at After's top level
  # (`Constructs.Close`).
  defp openers(normalized) do
    ids = opener_plugins()

    for {node, _path} <- Node.flatten(Map.get(normalized, "before", []), "before"),
        is_map(node),
        Node.step_kind(node) in ids,
        do: node
  end

  defp closes(normalized) do
    for node <- Map.get(normalized, "after", []),
        is_map(node),
        Node.step_kind(node) == "close",
        do: node
  end

  defp closed_id(close), do: get_in(close, ["settings", "of"])

  @doc """
  The installed plugins whose step in Before opens the rest of the exchange,
  each closed by a Close in After
  (`c:Alternera.Plugin.Provisional.Analysis.exchange_opener/0`), in the
  registry's display order.
  """
  @spec opener_plugins() :: [String.t()]
  def opener_plugins, do: Enum.map(StepAnalysis.openers(), &elem(&1, 0))

  @doc "The openers' names as one phrase: `Throttle, Circuit breaker or Response cache`."
  @spec opener_names() :: String.t()
  def opener_names do
    case StepAnalysis.openers()
         |> Enum.map(fn {_id, module, _opener} -> StepKinds.meta(module).name end)
         |> Enum.split(-1) do
      {[], []} -> "opening"
      {[], [last]} -> last
      {first, [last]} -> Enum.join(first, ", ") <> " or " <> last
    end
  end

  # Each opening step has one Close, each Close names one, and the Closes
  # stand in the reverse order of their steps: the scopes nest.
  defp pair_errors(normalized) do
    openers = openers(normalized)
    opener_ids = openers |> Enum.map(&Map.get(&1, "id")) |> Enum.filter(&is_binary/1)
    closed = normalized |> closes() |> Enum.map(&closed_id/1)

    unknown =
      for of <- Enum.uniq(closed), of not in opener_ids do
        {:after, "Close #{of}: no #{opener_names()} step #{of} in Before"}
      end

    twice =
      for {of, count} <- Enum.frequencies(closed), count > 1, of in opener_ids do
        {:after, "#{of} is closed #{count} times: it has one Close"}
      end

    missing =
      for opener <- openers, id = Map.get(opener, "id"), is_binary(id), id not in closed do
        {:before, "#{opener_name(opener["plugin"])} #{id}: its Close is missing from After"}
      end

    order =
      if unknown == [] and twice == [] and missing == [] and closed != Enum.reverse(opener_ids),
        do: [
          {:after,
           "the Closes stand in the reverse order of their steps in Before (#{Enum.join(Enum.reverse(opener_ids), ", ")}): " <>
             "the step opened last closes first"}
        ],
        else: []

    unknown ++ twice ++ missing ++ order
  end

  # An opener that ends an exchange at once (a refusal, a hit) belongs
  # before one that holds it up: a step that stands after an opener of a
  # higher rank (`exchange_opener/0`'s `rank`) is warned about. A breaker
  # after a throttle refuses only once a turn was waited for; a response
  # cache after either makes its hits wait or be refused too.
  defp exchange_guard_warnings(normalized) do
    ranked =
      for node <- openers(normalized),
          id = Map.get(node, "id"),
          is_binary(id),
          %{rank: rank} <- [StepAnalysis.exchange_opener(Node.step_kind(node))],
          do: {id, opener_name(Node.step_kind(node)), rank}

    for {{earlier, earlier_name, earlier_rank}, index} <- Enum.with_index(ranked),
        {later, later_name, later_rank} <- Enum.drop(ranked, index + 1),
        later_rank < earlier_rank do
      "before #{later}: this #{later_name} step stands after the #{earlier_name} step #{earlier}, " <>
        "so a request it would answer or refuse at once still goes through #{earlier} first; " <>
        "put the #{later_name} step first"
    end
  end

  # A cache key reading a variable no step before the container writes:
  # set by another pipeline it may be, but when it is not, the key does
  # not resolve and the container bypasses (Q1).
  defp cache_key_warnings(normalized) do
    flat =
      ~w(before implementation after)
      |> Enum.flat_map(fn section -> Node.flatten(Map.get(normalized, section, []), section) end)

    flat
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{%{"type" => "around"} = node, path}, index} ->
        if Node.type(node) == :cache,
          do:
            unwritten_key_vars(
              flat,
              index,
              Map.get(Node.settings(node), "key"),
              "cache #{Node.id(node) || path}"
            ),
          else: []

      {{%{"plugin" => _plugin} = node, path}, index} ->
        case StepAnalysis.response_cache_settings(node) do
          nil ->
            []

          settings ->
            key = Map.get(settings, "key")
            unwritten_key_vars(flat, index, key, "response cache #{Node.id(node) || path}")
        end

      _other ->
        []
    end)
  end

  # A For each over a variable no step before it writes: set by another
  # pipeline it may be, but when it is not, `on_empty` decides, and its
  # default runs nothing, so a mistyped name would pass unnoticed. A loop
  # that fails on no elements says so itself.
  defp for_each_unwritten_warnings(normalized) do
    flat =
      ~w(before implementation after)
      |> Enum.flat_map(fn section -> Node.flatten(Map.get(normalized, section, []), section) end)

    flat
    |> Enum.with_index()
    |> Enum.flat_map(fn {{node, path}, index} ->
      settings = Node.settings(node)

      with "for_each" <- Node.step_kind(node),
           true <- Map.get(node, "enabled", true) != false,
           true <- Map.get(settings, "on_empty") != "fail",
           %{"in" => "vars", "name" => name} when is_binary(name) <- Map.get(settings, "each"),
           written = flat |> Enum.take(index) |> Enum.map(&elem(&1, 0)) |> VarRefs.writes(),
           false <- name in written do
        [
          "for each #{Node.id(node) || path}: each reads var.#{name}, which no step before it " <>
            "writes; when no other pipeline sets it, the loop finds no elements and, as " <>
            "If there are no elements says, runs nothing or is skipped"
        ]
      else
        _other -> []
      end
    end)
  end

  defp unwritten_key_vars(flat, index, key, label) do
    written = flat |> Enum.take(index) |> Enum.map(&elem(&1, 0)) |> VarRefs.writes()

    for name <- CacheKey.vars(key), name not in written do
      "#{label}: its key reads var.#{name}, which no step before it " <>
        "writes; when no other pipeline sets it, the key does not resolve and the cache is " <>
        "bypassed"
    end
  end

  # The errors of where steps run, from one preparation of the sections by
  # the runner itself, so the save and the walk agree. It is prepared for
  # the pipeline's tenant: a step that names an API definition or a
  # registry schema has no phases until it is read.
  # The pair errors once nothing else was found, and the sections prepared
  # once those found nothing either (nil otherwise): the phase checks and
  # the runs-before warnings read the same preparation.
  defp paired_and_prepared([], all, tenant_id) do
    case pair_errors(all) do
      [] -> {[], prepare_phases(all, tenant_id)}
      errors -> {errors, nil}
    end
  end

  defp paired_and_prepared(errors, _all, _tenant_id), do: {errors, nil}

  defp prepare_phases(lists, tenant_id) when is_map(lists) do
    lists
    |> Map.take(~w(before implementation after))
    |> Runner.prepare(%{tenant_id: tenant_id, schemas: :newest})
  end

  defp phase_errors(lists, prepared) when is_map(lists) do
    sections = Map.take(lists, ~w(before implementation after))

    stranded_errors(prepared) ++
      early_read_errors(sections, prepared) ++
      call_phase_errors(prepared) ++ cache_close_body_errors(sections, prepared)
  end

  # A Call resolves its inputs where it is entered (`Runner`'s
  # preparation): on the head, unless it reads what only the body phase
  # gives, the output of a step there or a variable such a step writes;
  # then it follows that step into the body phase. Two Calls cannot be
  # placed so: one that reads such a value but whose result a step held on
  # the head or the pivot reads (it stays there, and would read the value
  # missing), and
  # one that follows but whose callee (as found now), or a pipeline that one
  # calls, has steps that work on the head (the call, entered in the body
  # phase, would skip them, or a head check's head run).
  defp call_phase_errors(prepared) do
    for {steps, body} <- [
          {prepared.flow.request, :request_body},
          {prepared.flow.response, :response_body}
        ],
        step <- Node.steps_in(steps),
        Map.get(step, :construct) == :call,
        message <- call_phase_error(step, body) do
      section = step.path |> String.split("/") |> hd()

      {String.to_existing_atom(section),
       "#{section} step #{Map.get(step, :id) || step.path}: #{message}"}
    end
  end

  defp call_phase_error(%{early_call_reads: true}, _body) do
    [
      "it reads what a step above it gives only in the body phase, but a step below it " <>
        "that runs on the head, or the Upstream, reads its result, so the call is made on " <>
        "the head, before that value exists, and would read it missing: move the step that " <>
        "reads its result after a step of the body phase, or have it write only variables"
    ]
  end

  defp call_phase_error(%{needs: [body]} = step, body) do
    case Runner.unreached_on_body_entry(step, body) do
      [] ->
        []

      ids ->
        [
          "it reads what a step above it gives only in the body phase, so the call is made " <>
            "there, but the pipeline it calls has steps that work on the head " <>
            "(#{Enum.join(ids, ", ")}), which would not do so: pass the value from the head, " <>
            "or change those steps to write only variables"
        ]
    end
  end

  defp call_phase_error(_step, _body), do: []

  # A step that runs only on the head (a Rewrite, a header write) listed
  # after a step of its side's body phase runs before it (`Runner`'s
  # preparation marks it `runs_before`): it sees nothing that step did. A
  # Call counts only when its callee runs in the body phase, as found now,
  # and a Call on the head is not named.
  # Steps that write only variables run after it instead, unless such a
  # head step reads what they write: then they stay on the head too, and
  # are named as well. The warning names the first body step above it,
  # which is where moving it up must take it.
  defp runs_before_warnings(prepared) do
    for {steps, body} <- [
          {prepared.flow.request, :request_body},
          {prepared.flow.response, :response_body}
        ],
        by_ref = step_refs_index(steps),
        step <- Node.steps_in(steps),
        # A Call on the head reads nothing a body step gives: it would
        # follow it, or the save refuses it (`call_phase_errors/1`).
        Map.get(step, :construct) != :call,
        before = Map.get(step, :runs_before, []),
        earlier = Enum.filter(before, &body_step?(Map.get(by_ref, &1), body)),
        earlier != [] do
      section = step.path |> String.split("/") |> hd()
      label = "#{section} step #{Map.get(step, :id) || step.path}"

      if Map.get(step, :held_on_head) == true do
        "#{label}: it stays on the head, before step #{List.first(earlier)} listed above " <>
          "it, which runs in the body phase, because a step below it that runs on the head " <>
          "reads what it writes; move it above that step if it does not depend on it"
      else
        "#{label}: it runs on the head, before step #{List.first(earlier)} listed above " <>
          "it, which runs in the body phase, so it sees nothing that step does; move it " <>
          "above that step if it does not depend on it, or use a step that writes only " <>
          "variables, which runs after it"
      end
    end
    |> Enum.uniq()
  end

  defp step_refs_index(steps),
    do: for(step <- Node.steps_in(steps), into: %{}, do: {Map.get(step, :id) || step.path, step})

  defp body_step?(nil, _body), do: false

  defp body_step?(%{construct: :call} = step, body),
    do: Runner.holds_body?(step, body)

  defp body_step?(step, body), do: body in Map.get(step, :needs, [])

  # A Response cache step's Close keeps the response as it reached it: the
  # head at the Close, and the body as the upstream sent it, which the door
  # tees, or as the request side made it. A step above the Close that works
  # on the body would change what the client gets but not what is kept, and
  # a hit, which runs only the steps below the Close, would lose it.
  defp cache_close_body_errors(sections, prepared) do
    caches =
      for node <-
            Map.get(sections, "before", []) |> Node.flatten("before") |> Enum.map(&elem(&1, 0)),
          is_map(node) and StepAnalysis.response_cache?(Node.step_kind(node)),
          do: Map.get(node, "id")

    closes = closes(sections)

    for {close, close_index} <- Enum.with_index(Map.get(sections, "after", [])),
        close in closes,
        of = closed_id(close),
        of in caches,
        step <- Node.steps_in(prepared.flow.response),
        :response_body in Map.get(step, :needs, []),
        after_index(step.path) < close_index do
      {:after,
       "after step #{Map.get(step, :id) || step.path}: it works on the response body above the " <>
         "Close of the response cache #{of}, which keeps the body as the response arrived; " <>
         "move the step below the Close"}
    end
  end

  defp after_index("after/" <> rest) do
    {index, _rest} = Integer.parse(rest)
    index
  end

  defp after_index(_path), do: -1

  # A choice after a body step waits for the body (`Runner`): a step in it
  # that only runs on the head would never run (`stranded`).
  defp stranded_errors(prepared) do
    for step <- Node.steps_in(prepared.flow.request ++ prepared.flow.response),
        Map.has_key?(step, :stranded),
        section = step.path |> String.split("/") |> hd() do
      label = "#{section} step #{Map.get(step, :id) || step.path}"

      {String.to_existing_atom(section),
       if(step.stranded == Runner.stranded_reason(),
         do:
           "#{label}: this step runs on the head, but the choice it is in waits for the body, " <>
             "because a step before it runs in the body phase: move the step before that one, " <>
             "or write the header with a Transform",
         else:
           "#{label}: this step runs on the head, but the cache it is in waits for the body, " <>
             "because its key reads the body: move the step out of the cache, or key it on " <>
             "something the head carries"
       )}
    end
  end

  # A head step runs before every body step of its side (`Runner`), so one
  # that reads the output of an earlier step of that side's body phase
  # would read it missing. A step that can follow such a step runs after it
  # (`Plugin.Signature.follows?/1`: it writes only variables, or the response of an
  # Implementation of own steps); any other is refused here, with what the
  # runner's own preparation says about both steps' phases.
  defp early_read_errors(sections, prepared) do
    needs =
      for step <- Node.steps_in(prepared.flow.request ++ prepared.flow.response),
          id = Map.get(step, :id),
          is_binary(id),
          into: %{},
          do: {id, Map.get(step, :needs, [])}

    ~w(before implementation after)
    |> Enum.flat_map(&walk_order(&1, Map.get(sections, &1, [])))
    |> Enum.flat_map_reduce(MapSet.new(), &early_reads(&1, &2, needs))
    |> elem(0)
  end

  # One walked node: the errors of a head step reading an earlier body
  # step's output, and the body steps seen so far (`{id, phase}`).
  defp early_reads({:step, id, refs, section, label}, body_ids, needs) do
    step_needs = Map.get(needs, id, [])

    errors =
      case head_body(step_needs) do
        nil ->
          []

        body ->
          for ref <- Enum.uniq(refs), MapSet.member?(body_ids, {ref, body}) do
            {String.to_existing_atom(section),
             "#{label}: reads the output of step #{ref}, which runs in the body phase, " <>
               "but this step runs on the head, before it, and would read nothing: a step " <>
               "that reads a body step's output may write only variables, or the response " <>
               "of an Implementation of own steps"}
          end
      end

    body_ids =
      for phase <- step_needs,
          phase in [:request_body, :response_body],
          reduce: body_ids,
          do: (acc -> MapSet.put(acc, {id, phase}))

    {errors, body_ids}
  end

  defp early_reads(_container, body_ids, _needs), do: {[], body_ids}

  # The body phase of a head step's side, nil for a step that is not one.
  defp head_body([:request]), do: :request_body
  defp head_body([:response]), do: :response_body
  defp head_body(_needs), do: nil

  # A step output is read by a later step of the same pipeline: one
  # before it in the flow (Before, Implementation, After, depth first), or
  # any step of the flow from On error, which runs after the flow failed
  # (`Plugin.StepOutputs`). A script that reaches `steps` by a computed
  # name cannot be checked here: it reads missing at run time.
  defp step_ref_errors(lists) do
    flow =
      Enum.flat_map(~w(before implementation after)a, &walk_order("#{&1}", Flow.get(lists, &1)))

    flow_ids =
      for {kind, id, _refs, _section, _label} <- flow,
          kind in [:step, :cache],
          id,
          into: MapSet.new(),
          do: id

    on_error = walk_order("on_error", Flow.get(lists, :on_error))

    {errors, _seen} = Enum.flat_map_reduce(flow, MapSet.new(), &ref_errors(&1, &2, flow_ids))
    {on_error_errors, _seen} = Enum.flat_map_reduce(on_error, flow_ids, &ref_errors(&1, &2, nil))

    errors ++ on_error_errors ++ inline_step_ref_errors(lists) ++ inline_input_errors(lists)
  end

  # The steps inside an inline scope read each other's outputs, as a
  # pipeline's do, and no others: what they need comes in as an input.
  defp inline_step_ref_errors(lists) do
    for {list, _loop, steps} <- inline_bodies(sections_of(lists)),
        error <- body_ref_errors(to_string(list), steps) do
      error
    end
  end

  defp body_ref_errors(section, steps) do
    walked = walk_order(section, steps)

    ids =
      for {kind, id, _refs, _section, _label} <- walked,
          kind in [:step, :cache],
          id,
          into: MapSet.new(),
          do: id

    {errors, _seen} = Enum.flat_map_reduce(walked, MapSet.new(), &ref_errors(&1, &2, ids))
    errors
  end

  # Inside a scope an input is one it passes, or in a loop `item` and
  # `index`.
  defp inline_input_errors(lists) do
    for {list, scope, steps} <- inline_bodies(sections_of(lists)),
        passed = scope_inputs(scope) ++ input_names(scope),
        {id, names} <- CallInputs.node_refs(steps, list),
        name <- names,
        name not in passed do
      section = list |> to_string() |> String.to_existing_atom()

      {section,
       "#{section_label(section)} step #{id}: reads input #{name}, which " <>
         "#{scope_name(scope)} does not pass: add it to #{scope_noun(scope)}'s inputs"}
    end
  end

  defp scope_inputs(scope) do
    if Node.step_kind(scope) == "for_each", do: CallInputs.reserved_for_each(), else: []
  end

  defp scope_noun(scope),
    do: if(Node.step_kind(scope) == "async", do: "the async step", else: "the loop")

  # `For each audit` or `Async audit`, as a message names a scope.
  defp scope_name(scope) do
    kind = if Node.step_kind(scope) == "async", do: "Async", else: "For each"
    "#{kind} #{Node.id(scope)}"
  end

  defp input_names(loop) do
    for %{"name" => name} <- List.wrap(get_in(loop, ["settings", "inputs"])), do: name
  end

  defp sections_of(lists), do: Map.new(Flow.keys(), &{&1, Flow.get(lists, &1)})

  defp ref_errors({kind, id, refs, section, label}, seen, flow_ids) do
    errors =
      for ref <- Enum.uniq(refs), not MapSet.member?(seen, ref) do
        {String.to_existing_atom(section),
         "#{label}: reads the output of step #{ref}, " <> ref_reason(ref, id, flow_ids)}
      end

    # A cache's outputs are there once its steps ran (`{:cache, …}` comes
    # after them); its `store_when` reads what they left.
    seen = if kind in [:step, :cache] and id, do: MapSet.put(seen, id), else: seen
    {errors, seen}
  end

  defp ref_reason(id, id, _flow_ids), do: "its own: a step reads only the steps before it"

  defp ref_reason(ref, _id, flow_ids) do
    if flow_ids && MapSet.member?(flow_ids, ref),
      do: "which comes after it: a step reads only the steps before it",
      else:
        "which is not a step of this pipeline (step outputs stay in their pipeline; " <>
          "share a value with another pipeline through a variable)"
  end

  # A Store step's invalidate names a cache container of the same
  # pipeline, whose key and store it uses.
  defp invalidate_errors(lists) do
    flat = Enum.flat_map(Flow.keys(), &Node.flatten(Flow.get(lists, &1), &1))

    caches =
      for {%{} = node, _path} <- flat,
          Node.type(node) == :cache or StepAnalysis.response_cache?(Node.step_kind(node)),
          id = Node.id(node),
          do: id

    for {%{"plugin" => "store", "settings" => %{"operation" => "invalidate"} = settings} = step,
         path} <- flat,
        cache = Map.get(settings, "cache"),
        is_binary(cache),
        cache not in caches do
      section = path |> String.split("/") |> hd() |> String.to_existing_atom()

      {section,
       "#{section} step #{Node.id(step) || path}: invalidates cache #{cache}, which is not a " <>
         "cache container or Response cache step of this pipeline"}
    end
  end

  # The nodes of a list depth first, each with the step ids it reads: a
  # step's settings and script, a container's own conditions.
  defp walk_order(section, nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.flat_map(fn {node, index} ->
      walk_node(section, node, Node.child_path(section, nil, index))
    end)
  end

  defp walk_node(section, node, path) when is_map(node) do
    node = stringify(node)
    label = "#{section} step #{Node.id(node) || path}"

    case Node.type(node) do
      :cache ->
        settings = Node.settings(node)

        reads =
          ref_ids(%{"key" => settings["key"], "skip_lookup_when" => settings["skip_lookup_when"]})

        [{:container, Node.id(node), reads, section, label}] ++
          Enum.flat_map(List.wrap(node["steps"]), &walk_node(section, &1, path)) ++
          [
            {:cache, Node.id(node), ref_ids(%{"store_when" => settings["store_when"]}), section,
             label}
          ]

      type when type in [:choice, :try, :throttle, :circuit_breaker, :around] ->
        conditions =
          Enum.flat_map(List.wrap(node["branches"]) ++ List.wrap(node["catches"]), fn part ->
            if is_map(part), do: List.wrap(Map.get(part, "when")), else: []
          end)

        children =
          (List.wrap(node["branches"]) ++ [%{"steps" => node["otherwise"]}])
          |> Enum.concat([%{"steps" => node["steps"]}])
          |> Enum.concat(List.wrap(node["catches"]))
          |> Enum.flat_map(fn part ->
            if is_map(part), do: List.wrap(Map.get(part, "steps")), else: []
          end)

        [{:container, Node.id(node), ref_ids(conditions), section, label}] ++
          Enum.flat_map(children, &walk_node(section, &1, path))

      _step ->
        [
          {:step, Node.id(node), ref_ids(node["settings"]) ++ script_ref_ids(node), section,
           label}
        ]
    end
  end

  defp walk_node(_section, _node, _path), do: []

  defp ref_ids(term), do: term |> StepOutputs.settings_refs() |> Enum.map(&elem(&1, 0))

  defp script_ref_ids(node) do
    case node |> StepAnalysis.reads() |> StepOutputs.script_refs() do
      {:ok, pairs} -> Enum.map(pairs, &elem(&1, 0))
      :unknown -> []
    end
  end

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp stringify_keys(_other), do: %{}

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        {:ok, value || []}

      :error ->
        with {:ok, value} <- Map.fetch(map, Atom.to_string(key)), do: {:ok, value || []}
    end
  end

  defp all_nodes(lists) when is_map(lists),
    do: Enum.flat_map(Flow.keys(), &Flow.get(lists, &1))

  defp all_nodes(_other), do: []

  defp definition(step) do
    case Step.normalize(step) do
      {:ok, normalized} -> Step.definition(normalized)
      :error -> step
    end
  end

  # ── nodes ──────────────────────────────────────────────────────────────

  defp check_list(nodes, parent, segment, ctx) do
    nodes
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {node, index}, errors ->
      path = Node.child_path(parent, segment, index)
      {node, node_errors} = check_node(node, path, ctx)
      {node, errors ++ node_errors}
    end)
  end

  defp check_node(node, path, ctx) when is_map(node) do
    case Map.get(node, "type", Map.get(node, :type)) do
      nil ->
        check_step(node, path, ctx)

      type when type in ["choice", :choice] ->
        check_choice(stringify(node), path, ctx)

      type when type in ["try", :try] ->
        check_try(stringify(node), path, ctx)

      type when type in ["around", :around] ->
        check_around(stringify(node), path, ctx)

      type when type in ["for_each", "async", "continue", "upstream"] ->
        check_step(node, path, ctx)

      other ->
        {node,
         [
           {ctx.section,
            "#{label(node, path, ctx)}: unknown node type #{inspect(other)} " <>
              "(choice, try, around, for_each, async, continue or upstream)"}
         ]}
    end
  end

  defp check_node(node, path, ctx),
    do:
      {node,
       [
         {ctx.section,
          "#{label(%{}, path, ctx)}: must be an object (a step, a choice, a try or an around)"}
       ]}

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp label(node, path, ctx) do
    "#{ctx.section} step #{(is_map(node) && Node.id(node)) || path}"
  end

  defp err(ctx, node, path, message), do: {ctx.section, "#{label(node, path, ctx)}: #{message}"}

  # ── containers ─────────────────────────────────────────────────────────

  defp check_choice(node, path, ctx) do
    errors = keys_errors(node, @choice_keys, path, ctx) ++ identity_errors(node, path, ctx)
    ctx = %{ctx | slot: :nested}

    {branches, branch_errors} =
      case Map.get(node, "branches") do
        [_ | _] = branches ->
          branches
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {branch, index}, acc ->
            {branch, errs} = check_branch(branch, node, path, index, ctx)
            {branch, acc ++ errs}
          end)

        _ ->
          {[], [err(ctx, node, path, "a choice needs at least one branch")]}
      end

    # Branch ids tell the branches of one choice apart, so two cannot share one.
    duplicate_errors =
      branches
      |> Enum.map(&Map.get(&1, "id"))
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies()
      |> Enum.filter(fn {_id, n} -> n > 1 end)
      |> Enum.map(fn {id, _n} ->
        err(ctx, node, path, "two branches have the id #{inspect(id)}")
      end)

    branch_errors = branch_errors ++ duplicate_errors

    {otherwise, otherwise_errors} =
      case Map.get(node, "otherwise") do
        nil -> {nil, []}
        list when is_list(list) -> check_list(list, path, "otherwise", ctx)
        _ -> {nil, [err(ctx, node, path, "otherwise must be a list of steps")]}
      end

    node =
      node
      |> Map.take(@choice_keys)
      |> Map.put("type", "choice")
      |> Map.put("branches", branches)
      |> put_present("otherwise", otherwise)
      |> normalize_identity()

    {node, errors ++ branch_errors ++ otherwise_errors}
  end

  defp check_branch(branch, node, path, index, ctx) when is_map(branch) do
    branch = stringify(branch)
    where = "branch #{index + 1}"

    # A branch's optional id and description, checked as a node's are.
    identity_errors =
      [
        case Map.get(branch, "id") do
          nil -> nil
          id -> Step.id_error(id)
        end,
        case Map.get(branch, "description") do
          nil -> nil
          description -> Step.description_error(description)
        end
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&err(ctx, node, path, "#{where}: #{&1}"))

    errors = keys_errors(branch, @branch_keys, path, ctx, where) ++ identity_errors

    {conditions, condition_errors} =
      case Map.get(branch, "when") do
        [_ | _] = conditions ->
          {conditions, conditions_errors(conditions, node, path, ctx, where)}

        _ ->
          {[], [err(ctx, node, path, "#{where} needs at least one condition (when)")]}
      end

    {steps, step_errors} =
      case Map.get(branch, "steps", []) do
        list when is_list(list) -> check_list(list, path, "branch:#{index}", ctx)
        _ -> {[], [err(ctx, node, path, "#{where}'s steps must be a list")]}
      end

    checked =
      %{"when" => conditions, "steps" => steps}
      |> Map.merge(Map.take(branch, ["id", "description"]))
      |> normalize_identity()

    {checked, errors ++ condition_errors ++ step_errors}
  end

  defp check_branch(_branch, node, path, index, ctx),
    do:
      {%{"when" => [], "steps" => []},
       [err(ctx, node, path, "branch #{index + 1} must be an object")]}

  defp check_try(node, path, ctx) do
    errors = keys_errors(node, @try_keys, path, ctx) ++ identity_errors(node, path, ctx)

    body_slot =
      case Map.get(node, "steps") do
        [_one] when ctx.slot == :top -> :try_alone
        _ -> :nested
      end

    {steps, step_errors} =
      case Map.get(node, "steps", []) do
        list when is_list(list) -> check_list(list, path, "try", %{ctx | slot: body_slot})
        _ -> {[], [err(ctx, node, path, "a try's steps must be a list")]}
      end

    # A catch never holds a pivot. The catches of the Try around the pivot
    # run on the response side, where a failure below surfaces.
    catch_side = if ctx.side == :pivot, do: :response, else: ctx.side
    ctx = %{ctx | slot: :nested, side: catch_side}

    {catches, catch_errors} =
      case Map.get(node, "catches") do
        [_ | _] = catches ->
          catches
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {handler, index}, acc ->
            {handler, errs} = check_catch(handler, node, path, index, ctx)
            {handler, acc ++ errs}
          end)

        _ ->
          {[], [err(ctx, node, path, "a try needs at least one catch")]}
      end

    node =
      node
      |> Map.take(@try_keys)
      |> Map.merge(%{"type" => "try", "steps" => steps, "catches" => catches})
      |> normalize_identity()

    {node, errors ++ step_errors ++ catch_errors}
  end

  # An around container (`Node`): the plugin it names holds its steps,
  # with that plugin's settings. A Response cache's and a guard's settings
  # are checked as `check_cache/3` and `check_guard/4` check them, on the
  # node with its settings beside its own keys, and nested again after.
  defp check_around(node, path, ctx) do
    settings = Map.get(node, "settings", %{})

    errors =
      keys_errors(node, @around_keys, path, ctx) ++
        if(is_map(settings), do: [], else: [err(ctx, node, path, "settings must be an object")])

    settings = if is_map(settings), do: stringify(settings), else: %{}

    case Node.type(node) do
      :around ->
        {node,
         errors ++
           [
             err(
               ctx,
               node,
               path,
               "an around names the plugin that holds its steps: " <>
                 Enum.join(Enum.sort(Node.around_plugins()), ", ") <>
                 ", not #{inspect(Map.get(node, "plugin"))}"
             )
           ]}

      kind ->
        own = Enum.filter(Map.keys(settings), &(&1 in @around_keys))

        own_errors =
          Enum.map(own, &err(ctx, node, path, "#{&1} is not a setting of #{around_word(kind)}"))

        flat =
          settings
          |> Map.drop(@around_keys)
          |> Map.merge(Map.take(node, @around_node_keys))
          # The prepared form's kind, which `Node.type/1` and `Flow` read.
          |> Map.put("type", kind)

        {checked, kind_errors} =
          if kind == :cache,
            do: check_cache(flat, path, ctx),
            else: check_guard(flat, kind, path, ctx)

        {nest_around(checked, Map.fetch!(node, "plugin")), errors ++ own_errors ++ kind_errors}
    end
  end

  defp nest_around(checked, plugin) do
    checked
    |> Map.take(@around_node_keys)
    |> Map.merge(%{
      "type" => "around",
      "plugin" => plugin,
      "settings" => Map.drop(checked, ["type" | @around_node_keys])
    })
  end

  defp around_word(:cache), do: "a response cache"
  defp around_word(:throttle), do: "a throttle"
  defp around_word(:circuit_breaker), do: "a circuit breaker"

  # A Throttle or Circuit breaker (`Pipelines.Guards`). Its settings are
  # checked by `Guards.setting_errors/2`; the Upstream step cannot sit in
  # one, as its call is the site's and not a step's outbound call.
  defp check_guard(node, kind, path, ctx) do
    word = if kind == :throttle, do: "a throttle", else: "a circuit breaker"
    allowed = @guard_keys ++ Guards.setting_keys(kind)

    errors =
      keys_errors(node, allowed, path, ctx) ++
        identity_errors(node, path, ctx) ++
        Enum.map(Guards.setting_errors(kind, node), &err(ctx, node, path, &1))

    {steps, step_errors} =
      case Map.get(node, "steps") do
        [_ | _] = list ->
          if Enum.any?(list, &(is_map(&1) and Flow.pivot?(&1))),
            do:
              {list,
               [
                 err(
                   ctx,
                   node,
                   path,
                   "#{word} holds the steps that call out; Upstream and Continue stay outside it"
                 )
               ]},
            else: check_list(list, path, Atom.to_string(kind), %{ctx | slot: :nested})

        list when is_list(list) or is_nil(list) ->
          {[], [err(ctx, node, path, "#{word} needs at least one step")]}

        _other ->
          {[], [err(ctx, node, path, "#{word}'s steps must be a list")]}
      end

    node =
      node
      |> Map.take(allowed)
      |> Map.merge(%{"type" => Atom.to_string(kind), "steps" => steps})
      |> normalize_identity()

    {node, errors ++ step_errors}
  end

  # A cache (spec 062 S2, contracts/cache-node.md). Around the upstream
  # call (a cache holding the pivot) comes later: refused for now, as its
  # `response` settings are.
  defp check_cache(node, path, ctx) do
    errors =
      keys_errors(node, @cache_keys, path, ctx) ++
        identity_errors(node, path, ctx) ++ cache_setting_errors(node, path, ctx)

    {steps, step_errors} =
      case Map.get(node, "steps") do
        [_ | _] = list ->
          case Enum.find(list, &(is_map(&1) and Flow.pivot?(&1))) do
            nil -> check_list(list, path, "cache", Map.merge(ctx, %{slot: :nested, cache?: true}))
            pivot -> cache_pivot(list, pivot, node, path, ctx)
          end

        list when is_list(list) or is_nil(list) ->
          {[], [err(ctx, node, path, "a cache needs at least one step")]}

        _other ->
          {[], [err(ctx, node, path, "a cache's steps must be a list")]}
      end

    kept =
      if response_cache?(node, ctx),
        do: @cache_keys,
        else: @cache_keys -- ["response"]

    node =
      node
      |> Map.take(kept)
      |> Map.merge(%{"type" => "cache", "steps" => steps})
      |> normalize_identity()

    {node, errors ++ step_errors}
  end

  # A cache whose only step is the pivot: around Upstream, alone in
  # Implementation (or alone in a Try there), it is the response cache
  # (spec 062 S3); around Continue it is refused (A2), and so is a pivot
  # in any other cache.
  defp cache_pivot(list, pivot, node, path, ctx) do
    message =
      cond do
        Flow.kind(pivot) == :continue ->
          "a cache can wrap an Upstream step; caching around Continue is not supported yet"

        response_cache?(node, ctx) ->
          nil

        true ->
          "a cache around Upstream stands only in Implementation, alone (or alone in a Try), " <>
            "with Upstream as its only step"
      end

    case message do
      nil -> check_list(list, path, "cache", %{ctx | slot: :cache_alone})
      message -> {list, [err(ctx, node, path, message)]}
    end
  end

  defp response_cache?(node, ctx),
    do: ctx.slot in [:top, :try_alone] and Flow.pivot_cache?(node)

  defp cache_setting_errors(node, path, ctx) do
    {own, settings} =
      if response_cache?(node, ctx) do
        {[], node}
      else
        {[
           if(Map.has_key?(node, "response"),
             do: "response is for a cache around the Upstream step only"
           )
         ], Map.delete(node, "response")}
      end

    own
    |> Enum.reject(&is_nil/1)
    |> Enum.concat(cache_settings_errors(settings))
    |> Enum.map(&err(ctx, node, path, &1))
    |> Enum.concat(
      cache_conditions(node, "skip_lookup_when", path, condition_ctx(node, ctx, :request))
    )
    |> Enum.concat(
      cache_conditions(node, "store_when", path, condition_ctx(node, ctx, :response))
    )
  end

  @doc """
  What is wrong with a cache's settings (string keys): its `key`, `ttl`,
  `wait_ms`, `store`, `response` rules and `limits`, as messages. A cache
  container's are checked with it, and a plugin's through
  `Plugin.Provisional.Checks.cache_settings_errors/1`.
  """
  @spec cache_settings_errors(map()) :: [String.t()]
  def cache_settings_errors(settings) when is_map(settings) do
    [
      if(Map.has_key?(settings, "key"), do: CacheKey.error(Map.get(settings, "key"))),
      bounded(
        settings,
        "ttl",
        0,
        @max_ttl_seconds,
        "ttl must be a whole number of seconds, 0 to #{@max_ttl_seconds}"
      ),
      bounded(settings, "wait_ms", 0, @max_wait_ms, "wait_ms must be 0 to #{@max_wait_ms}"),
      case Map.get(settings, "store") do
        nil ->
          nil

        name ->
          unless Store.valid_name?(name),
            do: "store must be a store name: up to 64 letters, digits, _ . or -"
      end,
      response_rules_error(Map.get(settings, "response")),
      limits_error(Map.get(settings, "limits"))
    ]
    |> Enum.reject(&is_nil/1)
  end

  # A response cache looks up before the upstream call and decides to
  # keep on the response head: its conditions read those.
  defp condition_ctx(node, ctx, side),
    do: if(response_cache?(node, ctx), do: %{ctx | side: side}, else: ctx)

  @response_rule_keys ~w(statuses cache_authorized allow_set_cookie status_header)

  defp response_rules_error(nil), do: nil

  defp response_rules_error(%{} = rules),
    do: Enum.find_value(rules, fn {key, value} -> response_rule_error(to_string(key), value) end)

  defp response_rules_error(_other), do: "response must be an object"

  defp response_rule_error(key, _value) when key not in @response_rule_keys,
    do: "response.#{key} is not a rule (#{Enum.join(@response_rule_keys, ", ")})"

  defp response_rule_error("statuses", value) do
    unless is_list(value) and value != [] and
             Enum.all?(value, &(is_integer(&1) and &1 in 100..599)),
           do: "response.statuses must be a list of HTTP statuses"
  end

  defp response_rule_error(key, value),
    do: unless(is_boolean(value), do: "response.#{key} must be true or false")

  defp bounded(node, key, min, max, message) do
    case Map.fetch(node, key) do
      :error -> nil
      {:ok, nil} -> nil
      {:ok, value} when is_integer(value) and value >= min and value <= max -> nil
      {:ok, _bad} -> message
    end
  end

  defp limits_error(nil), do: nil

  defp limits_error(%{} = limits) do
    Enum.find_value(limits, fn {key, value} ->
      key = to_string(key)

      cond do
        key not in @cache_limit_keys ->
          "limits.#{key} is not a limit (#{Enum.join(@cache_limit_keys, ", ")})"

        is_nil(value) ->
          nil

        not is_integer(value) or value < 1 ->
          "limits.#{key} must be a whole number of 1 or more"

        true ->
          nil
      end
    end)
  end

  defp limits_error(_other), do: "limits must be an object"

  defp cache_conditions(node, key, path, ctx) do
    case Map.get(node, key) do
      nil -> []
      list when is_list(list) -> conditions_errors(list, node, path, ctx, key)
      _other -> [err(ctx, node, path, "#{key} must be a list of conditions")]
    end
  end

  defp check_catch(handler, node, path, index, ctx) when is_map(handler) do
    handler = stringify(handler)
    where = "catch #{index + 1}"
    errors = keys_errors(handler, @catch_keys, path, ctx, where)

    {types, type_errors} = catch_types(Map.get(handler, "errors"), node, path, ctx, where)
    {conditions, condition_errors} = catch_when(Map.get(handler, "when"), node, path, ctx, where)

    then_errors =
      if Map.get(handler, "then") in ["continue", "propagate"],
        do: [],
        else: [err(ctx, node, path, ~s(#{where}: then must be "continue" or "propagate"))]

    {steps, step_errors} =
      case Map.get(handler, "steps", []) do
        list when is_list(list) -> check_list(list, path, "catch:#{index}", ctx)
        _ -> {[], [err(ctx, node, path, "#{where}'s steps must be a list")]}
      end

    handler =
      %{"steps" => steps, "then" => Map.get(handler, "then")}
      |> put_present("errors", types)
      |> put_present("when", conditions)

    {handler, errors ++ type_errors ++ condition_errors ++ then_errors ++ step_errors}
  end

  defp check_catch(_handler, node, path, index, ctx),
    do:
      {%{"steps" => [], "then" => "continue"},
       [err(ctx, node, path, "catch #{index + 1} must be an object")]}

  defp catch_types(nil, _node, _path, _ctx, _where), do: {nil, []}

  defp catch_types(list, node, path, ctx, where) when is_list(list) do
    bad = Enum.reject(list, &(&1 == "*" or Error.valid_type?(&1)))

    {list,
     Enum.map(
       bad,
       &err(ctx, node, path, "#{where}: error type #{inspect(&1)} is not a slug (or *)")
     )}
  end

  defp catch_types(_other, node, path, ctx, where),
    do: {nil, [err(ctx, node, path, "#{where}: errors must be a list of error types")]}

  defp catch_when(nil, _node, _path, _ctx, _where), do: {nil, []}

  defp catch_when(list, node, path, ctx, where) when is_list(list),
    do: {list, conditions_errors(list, node, path, ctx, where)}

  defp catch_when(_other, node, path, ctx, where),
    do: {nil, [err(ctx, node, path, "#{where}: when must be a list of conditions")]}

  defp keys_errors(map, allowed, path, ctx, where \\ nil) do
    case Map.keys(map) -- allowed do
      [] ->
        []

      extra ->
        prefix = if where, do: "#{where}: ", else: ""

        [
          err(
            ctx,
            map,
            path,
            "#{prefix}#{Enum.join(Enum.sort(extra), ", ")} is not part of this node"
          )
        ]
    end
  end

  defp identity_errors(node, path, ctx) do
    [
      case Map.get(node, "id") do
        nil -> nil
        id -> Step.id_error(id)
      end,
      case Map.get(node, "description") do
        nil -> nil
        description -> Step.description_error(description)
      end,
      case Map.get(node, "enabled") do
        nil -> nil
        enabled -> Step.enabled_error(enabled)
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&err(ctx, node, path, &1))
  end

  # A container's id, description and enabled stored as a step's are.
  defp normalize_identity(node) do
    node
    |> update_present("id", &(&1 |> to_string() |> String.trim()))
    |> update_present("description", fn
      description when is_binary(description) ->
        description |> String.replace(["\r\n", "\r"], "\n") |> String.trim()

      other ->
        other
    end)
    |> Map.reject(fn
      {"enabled", true} -> true
      {"description", ""} -> true
      {"id", ""} -> true
      _ -> false
    end)
  end

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when not is_nil(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # ── conditions ─────────────────────────────────────────────────────────

  defp conditions_errors(conditions, node, path, ctx, where) do
    conditions
    |> condition_list_errors(condition_side(ctx.side))
    |> Enum.map(&err(ctx, node, path, "#{where}, #{&1}"))
  end

  @doc """
  What is wrong with a list of conditions read on `side`, one message per
  wrong condition, `"condition <n>: …"` (1-based): `condition_error/2` on
  each.
  """
  @spec condition_list_errors([term()], atom()) :: [String.t()]
  def condition_list_errors(conditions, side) when is_list(conditions) do
    conditions
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {condition, index} ->
      case condition_error(condition, side) do
        nil -> []
        message -> ["condition #{index}: #{message}"]
      end
    end)
  end

  # Own Implementation steps decide before any response exists.
  defp condition_side(:implementation), do: :request
  defp condition_side(side), do: side

  @doc """
  The steps of `lists` (sections and On error, string or atom keys) that
  read a path parameter the pipeline's template does not name (spec 056
  S3): `${path.<name>}` in a setting, or the location `{"in": "path",
  "name": name}` (`Pipelines.PathParams.references/1`). `conditions` are
  the pipeline's, whose template (`PathParams.template/1`) names the
  parameters. One `{list, message}` per step and name. `${path}` alone is
  the request path and needs no template.
  """
  @spec path_param_errors(map(), term()) :: errors()
  def path_param_errors(lists, conditions) do
    declared = PathParams.names(conditions)

    has =
      case declared do
        [] -> "it has no path template"
        names -> "its template names #{Enum.map_join(names, ", ", &"{#{&1}}")}"
      end

    outer =
      for {list, nodes} <- strip_inline(lists),
          is_list(nodes),
          step <- Node.steps_in(nodes),
          name <- PathParams.references(Map.get(step, "settings")),
          name not in declared do
        section = list |> to_string() |> String.to_existing_atom()

        {section,
         "#{section_label(section)} step #{Map.get(step, "id")}: path.#{name} is not a " <>
           "parameter of the pipeline's path template (#{has})"}
      end

    # A scope's steps run as a called pipeline's: no path values reach them.
    inline =
      for {list, scope, steps} <- inline_bodies(lists),
          step <- Node.steps_in(steps),
          name <- PathParams.references(Map.get(step, "settings")) do
        section = list |> to_string() |> String.to_existing_atom()

        {section,
         "#{section_label(section)} step #{Map.get(step, "id")}: reads path.#{name}, which " <>
           "does not reach the steps inside #{scope_name(scope)}: pass it to " <>
           "#{scope_noun(scope)} as an input"}
      end

    outer ++ inline
  end

  @doc """
  The nodes of `lists` (sections and On error, string or atom keys) that
  read a variable no step of the pipeline writes (spec 063 S3, V2): a
  pipeline's variables are its own, so such a read reads nothing. The
  writes count over all of `lists`, so a variable written in After and
  read in Before saves. One `{list, message}` per node and name; a
  container's own conditions count, not what it holds.
  """
  @spec var_ref_errors(map()) :: errors()
  def var_ref_errors(lists) do
    outer = strip_inline(lists)
    written = outer |> Map.values() |> VarRefs.writes()

    outer_errors =
      for {list, nodes} <- outer,
          is_list(nodes),
          {id, read} <- Node.walk(nodes, list, &node_var_reads/2),
          {name, row} <- read,
          name not in written do
        section = list |> to_string() |> String.to_existing_atom()

        {section,
         "#{section_label(section)} step #{id}: #{row}reads variable #{name}, which no step of this " <>
           "pipeline writes: use context or a parameter to share a value between pipelines"}
      end

    outer_errors ++ inline_var_errors(lists)
  end

  # An inline scope's steps are a pipeline of their own: they read what
  # they write, and what the scope's inputs pass in.
  defp inline_var_errors(lists) do
    for {list, scope, steps} <- inline_bodies(lists),
        written = VarRefs.writes([Node.without_inline(steps)]),
        {id, read} <- Node.walk(Node.without_inline(steps), list, &node_var_reads/2),
        {name, row} <- read,
        name not in written do
      section = list |> to_string() |> String.to_existing_atom()

      {section,
       "#{section_label(section)} step #{id}: #{row}reads variable #{name}, which no step inside " <>
         "#{scope_name(scope)} writes: pass it to #{scope_noun(scope)} as an input and read " <>
         "input.<name>"}
    end
  end

  # Every section with what its inline scopes hold taken out.
  defp strip_inline(lists) do
    Map.new(lists, fn
      {list, nodes} when is_list(nodes) -> {list, Node.without_inline(nodes)}
      other -> other
    end)
  end

  # Every inline scope of `lists` with its section and its steps.
  defp inline_bodies(lists) do
    for {list, nodes} <- lists,
        is_list(nodes),
        scope <- Node.inline_scopes(nodes) do
      {list, scope, Map.get(scope, "steps", Map.get(scope, :steps))}
    end
  end

  # A node and what it reads itself. An element that is not a node (a
  # section the shape checks have not yet refused) reads nothing.
  defp node_var_reads(node, path) when is_map(node),
    do: {Node.id(node) || path, at_rows(node, own_var_reads(node))}

  defp node_var_reads(_other, path), do: {path, []}

  # The variables a node reads itself: a step whole, a container's own
  # conditions and settings without the nodes it holds.
  defp own_var_reads(node) when is_map(node) do
    own =
      case Node.type(node) do
        :step ->
          Map.drop(node, ["steps", :steps])

        :choice ->
          node |> without_nodes_at(["branches", :branches]) |> Map.drop(["otherwise", :otherwise])

        :try ->
          node |> without_nodes_at(["catches", :catches]) |> Map.drop(["steps", :steps])

        :cache ->
          Map.take(Node.settings(node), ["key", "skip_lookup_when", "store_when"])

        guard when guard in [:throttle, :circuit_breaker, :around] ->
          %{}
      end

    VarRefs.reads(own)
  end

  # Each name with the row of the step that reads it, labelled as the
  # plugin's `exchange_templates/1` labels its texts ("Set value 2",
  # "input 1") and as its editor reads a row's save error back
  # (`Plugin.RowError`), so the error shows at that row; "" for a read in
  # no labelled text. A name read by several rows is reported at each.
  defp at_rows(node, names) do
    rows = read_rows(node)

    Enum.flat_map(names, fn name ->
      case for({label, reads} <- rows, name in reads, uniq: true, do: {name, label <> ": "}) do
        [] -> [{name, ""}]
        at -> at
      end
    end)
  end

  defp read_rows(node) do
    with :step <- Node.type(node),
         {:ok, plugin} <- StepKinds.fetch(to_string(Node.step_kind(node))),
         true <- function_exported?(plugin, :exchange_templates, 1),
         settings when is_map(settings) <- Node.settings(node) do
      for {label, text} <- plugin.exchange_templates(settings), do: {label, VarRefs.reads(text)}
    else
      _no_rows -> []
    end
  end

  # A stored node has string keys, one built in code atom keys: both.
  defp without_nodes_at(node, keys) do
    Enum.reduce(keys, node, fn key, node ->
      if Map.has_key?(node, key), do: Map.update!(node, key, &without_nodes/1), else: node
    end)
  end

  defp without_nodes(list) when is_list(list),
    do: Enum.map(list, &if(is_map(&1), do: Map.drop(&1, ["steps", :steps]), else: &1))

  defp without_nodes(other), do: other

  defp section_label(:on_error), do: "on error"
  defp section_label(section), do: to_string(section)

  @doc """
  Why a branch or catch condition is refused on `side` (`:request`,
  `:response`, `:on_error`), or nil when it is accepted.
  """
  @spec condition_error(term(), atom()) :: String.t() | nil
  def condition_error(%{"type" => type} = condition, side) when is_binary(type) do
    cond do
      Matcher.body_condition?(condition) ->
        "a branch or catch cannot be decided on a body; read the value into a variable " <>
          "with a body step and branch on the variable"

      type == "var" ->
        var_condition_error(condition)

      type == "step" ->
        step_condition_error(condition)

      type in ["input", "context"] ->
        named_value_condition_error(type, condition)

      type == "response_status" ->
        status_condition_error(condition, side)

      type == "response_header" ->
        response_header_condition_error(condition, side)

      type == "error" ->
        error_condition_error(condition)

      type in @match_types ->
        match_condition_error(condition, side)

      true ->
        "unknown condition type #{inspect(type)}"
    end
  end

  def condition_error(%{} = _condition, _section), do: "a condition needs a type"
  def condition_error(_condition, _section), do: "a condition must be an object"

  # A match condition that reads what the request side has not got yet.
  defp side_error(%{"type" => "key_exchange"} = condition, :request) do
    if Conditions.key_exchange_field(condition) == "upstream" do
      "an upstream key exchange condition cannot be used on the request side (Before, or " <>
        "Implementation's own steps): the upstream connection is not made yet"
    end
  end

  defp side_error(_condition, _side), do: nil

  defp var_condition_error(condition) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      not (is_binary(condition["name"]) and Regex.match?(@var_name, condition["name"])) ->
        "a variable condition needs a variable name"

      not (is_nil(condition["path"]) or is_binary(condition["path"])) ->
        "the path of a variable condition is text, like items.0.sku"

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  # An input of the call or an inner parameter: a name, then as a
  # variable condition.
  defp named_value_condition_error(type, condition) do
    if CallInputs.name?(condition["name"]),
      do: var_condition_error(Map.put(condition, "name", type)),
      else:
        if(type == "context",
          do: "a context condition needs the context name",
          else: "an input condition needs the input's name"
        )
  end

  defp step_condition_error(condition) do
    cond do
      not named?(condition["id"]) ->
        "a step output condition needs the step's id"

      not named?(condition["output"]) ->
        "a step output condition needs the output's name (body, status, headers, …)"

      not (is_nil(condition["key"]) or is_binary(condition["key"])) ->
        "the key of a step output condition is text"

      not (is_nil(condition["path"]) or is_binary(condition["path"])) ->
        "the path of a step output condition is text, like value.0.No"

      true ->
        var_operator_error(condition)
    end
  end

  defp named?(value), do: is_binary(value) and String.trim(value) != ""

  defp var_operator_error(condition) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  defp response_header_condition_error(_condition, :request),
    do:
      "a response header condition cannot be used on the request side (Before, or Implementation's own steps): there is no response yet"

  defp response_header_condition_error(condition, _side) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      not (is_binary(condition["name"]) and String.trim(condition["name"]) != "") ->
        "a response header condition needs a header name"

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  defp status_condition_error(_condition, :request),
    do:
      "a response status condition cannot be used on the request side (Before, or Implementation's own steps): there is no response yet"

  defp status_condition_error(condition, _side) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      operator not in @status_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@status_operators, ", ")}"

      is_nil(condition["value"]) or condition["value"] == "" ->
        "a response status condition needs a value"

      true ->
        nil
    end
  end

  defp error_condition_error(condition) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      Map.get(condition, "name", "type") not in @error_fields ->
        "an error condition reads one of #{Enum.join(@error_fields, ", ")}"

      message = error_reference_error(condition["name"], condition, operator) ->
        message

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  # What `outputs` and `cause` need beside the name: a key, a path.
  defp error_reference_error("outputs", condition, _operator) do
    unless text?(condition["key"]),
      do: "an error condition on outputs needs a key: the variable a To row writes, or its output"
  end

  # The cause is a whole error: only whether there is one can be asked of it
  # without a path; a value is read inside it.
  defp error_reference_error("cause", condition, operator) do
    unless operator in ~w(exists not_empty) or text?(condition["path"]),
      do:
        "an error condition on cause needs a path to compare a value, like type or response.status; without one only exists and not_empty"
  end

  defp error_reference_error(_name, _condition, _operator), do: nil

  defp text?(value), do: is_binary(value) and String.trim(value) != ""

  defp match_condition_error(condition, side) do
    side_error(condition, side) || changeset_error(condition)
  end

  defp changeset_error(condition) do
    case Condition.changeset(
           %Alternera.Pipelines.Condition{},
           condition
         ) do
      %{valid?: true} ->
        nil

      changeset ->
        Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} ->
          "#{field} #{message}"
        end)
    end
  end

  defp regex_error(pattern) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, _} -> nil
      {:error, {reason, _at}} -> "the pattern does not compile: #{reason}"
    end
  end

  defp regex_error(_pattern), do: "a regex condition needs a pattern"

  # ── steps ──────────────────────────────────────────────────────────────

  defp check_step(raw, path, ctx) do
    case Step.normalize(raw) do
      {:ok, step} ->
        {step, inline_errors} = check_inline(step, path, ctx)
        # The checks read every step's kind as its plugin: a step stored
        # under its type (`Node.typed_steps/0`) is checked as one named so.
        view = check_view(step)

        errors =
          step_key_errors(raw, step, path, ctx) ++
            typed_plugin_errors(step, path, ctx) ++
            inline_errors ++
            identity_errors(view, path, ctx) ++
            policy_errors(view, path, ctx) ++
            direction_errors(view, path, ctx) ++
            pivot_errors(view, path, ctx) ++
            side_errors(view, path, ctx) ++
            placed_errors(view, path, ctx)

        case plugin_errors(view, path, ctx) do
          [] -> {step, errors}
          plugin_errors -> {step, errors ++ plugin_errors}
        end

      :error ->
        {raw,
         [
           err(
             ctx,
             raw,
             path,
             ~s{must be an object with a "plugin", optional "settings", "id", "description", "enabled", "on_error" and "timeout_ms", or a "type" (for_each, async, continue, upstream)}
           )
         ]}
    end
  end

  defp check_view(%{"type" => kind} = step), do: Map.put(step, "plugin", kind)
  defp check_view(step), do: step

  # A step of the language's own is stored under its type, never as a
  # plugin.
  defp typed_plugin_errors(%{"plugin" => kind} = step, path, ctx) do
    if kind in Node.typed_steps(),
      do: [err(ctx, step, path, ~s(#{kind} is not a plugin: write it as {"type": "#{kind}", …}))],
      else: []
  end

  defp typed_plugin_errors(_step, _path, _ctx), do: []

  defp step_key_errors(raw, step, path, ctx) do
    allowed = step_keys(step)

    case raw |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in allowed)) do
      [] ->
        []

      extra ->
        [
          err(
            ctx,
            step,
            path,
            "#{Enum.join(Enum.sort(extra), ", ")} is not part of #{step_word(step)}; " <>
              "a step's settings go under settings"
          )
        ]
    end
  end

  defp step_keys(%{"type" => "for_each"}), do: ["steps" | @typed_step_keys]
  defp step_keys(%{"type" => "async"}), do: ["steps" | @typed_step_keys]
  defp step_keys(%{"type" => _pivot}), do: @typed_step_keys -- ["settings"]
  defp step_keys(_step), do: @step_keys

  defp step_word(%{"type" => "async"}), do: "an async"
  defp step_word(%{"type" => kind}), do: "a #{kind}"
  defp step_word(_step), do: "a step"

  # A For each or an Async runs a pipeline or its own steps: having
  # `"steps"` says it runs its own, and they are checked where they stand,
  # a loop's on the step's side, an Async's on the request side of the run
  # it starts. They run as a called pipeline's do, so a pivot stands
  # nowhere in them (`pivot_errors/3`, by `slot`).
  defp check_inline(%{"type" => type} = step, path, ctx) do
    if Node.inline_scope_kind?(type),
      do: check_scope(type, step, path, ctx),
      else: {step, []}
  end

  defp check_inline(step, _path, _ctx), do: {step, []}

  defp check_scope(type, step, path, ctx) do
    settings = Node.settings(step)
    word = scope_word(type)

    case {Map.get(step, "steps"), Map.has_key?(settings, "pipeline_id")} do
      {[_ | _] = list, false} ->
        inner =
          Map.merge(ctx, %{
            slot: :nested,
            side: Node.inline_side(type, ctx.side),
            inline_scope: word
          })

        {steps, errors} = check_list(list, path, Node.inline_segment(step), inner)
        {Map.put(step, "steps", steps), errors}

      {[_ | _], true} ->
        {step, [err(ctx, step, path, "#{word} runs its own steps or a pipeline, not both")]}

      {[], _pipeline?} ->
        {step, [err(ctx, step, path, "#{word} with its own steps needs at least one step")]}

      {nil, true} ->
        {step, []}

      {nil, false} ->
        {step,
         [
           err(
             ctx,
             step,
             path,
             "#{word} names the pipeline it #{scope_verb(type)} (pipeline_id) or holds steps"
           )
         ]}

      {_other, _pipeline?} ->
        {Map.delete(step, "steps"), [err(ctx, step, path, "#{word}'s steps must be a list")]}
    end
  end

  defp scope_word("for_each"), do: "a for each"
  defp scope_word("async"), do: "an async"

  defp scope_verb("for_each"), do: "runs"
  defp scope_verb("async"), do: "starts"

  defp policy_errors(step, path, ctx) do
    [
      case Map.get(step, "on_error") do
        nil -> nil
        policy -> Step.policy_error(policy)
      end,
      case Map.get(step, "timeout_ms") do
        nil -> nil
        ms -> Step.timeout_error(ms)
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&err(ctx, step, path, &1))
  end

  defp direction_errors(%{"settings" => %{"direction" => _}} = step, path, ctx),
    do: [err(ctx, step, path, "settings take no direction: the side is the step's phase")]

  defp direction_errors(_step, _path, _ctx), do: []

  # Where a pivot may stand (`Pipelines.Flow`): Implementation's first and
  # only node, or alone in a Try that is; never in Before, After, On
  # error, a catch or a branch; Upstream not on a site with no upstream.
  defp pivot_errors(%{"plugin" => id} = step, path, ctx) when id in ["continue", "upstream"] do
    name = if id == "continue", do: "Continue", else: "Upstream"

    place =
      if ctx.section == :implementation and ctx.slot in [:top, :try_alone, :cache_alone],
        do: [],
        else: [
          err(ctx, step, path, "#{name} stands only in Implementation, alone (or alone in a Try)")
        ]

    upstream =
      if id == "upstream" and ctx.upstream? == false,
        do: [
          err(
            ctx,
            step,
            path,
            "Upstream calls the site's upstream, and the site this pipeline's host reaches has no upstream; use Continue (it reaches the 404) or make the response with the implementation's own steps"
          )
        ],
        else: []

    place ++ upstream
  end

  defp pivot_errors(_step, _path, _ctx), do: []

  # A plugin stands only where its `sides/0` allows. A pivot's place is
  # `pivot_errors/3`'s, an unknown plugin `plugin_errors/3`'s.
  defp side_errors(%{"plugin" => id}, _path, _ctx) when id in ["continue", "upstream"], do: []

  defp side_errors(%{"plugin" => id} = step, path, %{side: side} = ctx) do
    # Own Implementation steps run in the request phase.
    side = if side == :implementation, do: :request, else: side

    with {:ok, plugin} <- StepKinds.fetch(id),
         sides = plugin.sides(),
         false <- side in sides do
      name = StepKinds.meta(plugin).name
      [err(ctx, step, path, "a #{name} step stands on #{side_names(sides)} only")]
    else
      _ -> []
    end
  end

  defp side_errors(_step, _path, _ctx), do: []

  # Where a step may stand is checked first; only a step that stands
  # where it may has its settings checked against the flow, by its plugin's
  # `flow_errors/2` (`Plugin.Provisional.Checks`).
  defp placed_errors(step, path, ctx) do
    case exchange_guard_errors(step, path, ctx) do
      [] -> flow_hook_errors(step, path, ctx)
      errors -> errors
    end
  end

  defp flow_hook_errors(%{"plugin" => id} = step, path, ctx) when is_binary(id) do
    with {:ok, plugin} <- StepKinds.fetch(id),
         true <- function_exported?(plugin, :flow_errors, 2) do
      step
      |> plugin.flow_errors(%{section: ctx.section, side: ctx.side})
      |> Enum.map(&err(ctx, step, path, &1))
    else
      _none -> []
    end
  end

  defp flow_hook_errors(_step, _path, _ctx), do: []

  # A step whose plugin opens the rest of the exchange from Before
  # (`StepAnalysis.exchange_opener/1`) does so once per exchange, so not in
  # a loop, and not in a cache container, whose hit would skip it. Its
  # Close stands at After's top level (`pair_errors/1` pairs them).
  defp exchange_guard_errors(%{"plugin" => "close"} = step, path, ctx) do
    if ctx.section == :after and ctx.slot == :none,
      do: [],
      else: [err(ctx, step, path, "a Close stands at the top level of After")]
  end

  defp exchange_guard_errors(%{"plugin" => id} = step, path, ctx) when is_binary(id) do
    case StepAnalysis.exchange_opener(id) do
      nil -> []
      opener -> opener_errors(step, id, opener, path, ctx)
    end
  end

  defp exchange_guard_errors(_step, _path, _ctx), do: []

  defp opener_errors(step, id, opener, path, ctx) do
    name = opener_name(id)

    cond do
      ctx.section != :before ->
        [
          err(
            ctx,
            step,
            path,
            "a #{name} step stands in Before only; around steps elsewhere, use a #{name} container"
          )
        ]

      is_binary(Map.get(ctx, :inline_scope)) ->
        [
          err(
            ctx,
            step,
            path,
            "a #{name} step cannot stand in #{ctx.inline_scope}: the rest of the exchange runs once"
          )
        ]

      Map.get(ctx, :cache?, false) ->
        [err(ctx, step, path, "a #{name} step cannot stand in a cache container")]

      not is_binary(Map.get(step, "id")) ->
        [err(ctx, step, path, "a #{name} step needs an id: its Close names it")]

      # Going on past a refusal would call the partner anyway: what a
      # refused request does is the step's on_refusal. An opener that
      # refuses nothing (`refusal_status: nil`) checks its own on_error.
      opener.refusal_status != nil and Map.get(step, "on_error", "fail") != "fail" ->
        [
          err(
            ctx,
            step,
            path,
            "a #{name} step fails on a refusal or skips to After (its on_refusal); it takes no other on_error"
          )
        ]

      true ->
        []
    end
  end

  # The plugin's own name; an opener is always installed.
  defp opener_name(id) do
    case StepKinds.fetch(to_string(id)) do
      {:ok, plugin} -> StepKinds.meta(plugin).name
      :error -> to_string(id)
    end
  end

  @side_labels %{
    request: "Before (or Implementation's own steps)",
    response: "After",
    on_error: "On error",
    pivot: "the pivot"
  }

  defp side_names(sides), do: Enum.map_join(sides, " and ", &Map.fetch!(@side_labels, &1))

  defp plugin_errors(%{"plugin" => id} = step, path, ctx) do
    case StepKinds.fetch(id) do
      {:ok, plugin} ->
        case PluginSwitches.off_reason(id, ctx.tenant_id) do
          nil -> init_errors(plugin, step, path, ctx)
          reason -> switched_off_errors(id, reason, step, path, ctx)
        end

      :error ->
        cond do
          ctx.import? ->
            Logger.warning(
              "Pipeline import keeps a step of plugin #{inspect(id)}, which is not installed; it will not run"
            )

            []

          stored?(step, ctx) ->
            []

          true ->
            [err(ctx, step, path, "plugin #{inspect(id)} is not installed")]
        end
    end
  end

  defp init_errors(plugin, step, path, ctx) do
    case init(plugin, step, ctx) do
      :ok -> []
      {:error, message} -> [err(ctx, step, path, message)]
    end
  end

  # A plugin turned off (`PluginSwitches`) is refused as one that is not
  # installed is: a stored step and an import keep it, a new or changed
  # step is refused, and the message says why.
  defp switched_off_errors(id, reason, step, path, ctx) do
    text = PluginSwitches.reason_text(reason)

    cond do
      ctx.import? ->
        Logger.warning(
          "Pipeline import keeps a step of plugin #{inspect(id)}, which is #{text}; it will not run"
        )

        []

      stored?(step, ctx) ->
        []

      true ->
        [err(ctx, step, path, "plugin #{inspect(id)} is #{text}")]
    end
  end

  defp stored?(step, ctx), do: Step.definition(step) in ctx.stored

  # Checked with the direction the section gives the step, as the runner
  # prepares it (`Flow.direction/1`). On error has none of its own:
  # it is checked for the request, where most plugins take the most.
  defp init(plugin, step, ctx) do
    settings = Node.settings(step)

    settings =
      if Map.get(StepKinds.meta(plugin), :directional, false) == true,
        do:
          Map.put(
            settings,
            "direction",
            Flow.direction(ctx.side) || "request"
          ),
        else: settings

    case StepKinds.init(plugin, settings) do
      {:ok, _opts} ->
        if stored?(step, ctx), do: :ok, else: exchange_templates(plugin, settings)

      {:error, messages} ->
        message = Enum.join(messages, "; ")

        if stored?(step, ctx) do
          Logger.warning(
            "Pipeline write keeps a stored #{StepKinds.meta(plugin).id} step as it was, " <>
              "although its plugin refuses it now: #{message}"
          )

          :ok
        else
          {:error, message}
        end
    end
  end

  # A `${…}` no template knows is left in the text when the step runs; a
  # step being written is refused for it (`Plugin.Template.check/1`). Only
  # here, not in `init/1`: the runner loads a stored step through `init/1`,
  # and one saved before this check keeps running as it did.
  defp exchange_templates(plugin, settings) do
    if function_exported?(plugin, :exchange_templates, 1) do
      settings
      |> plugin.exchange_templates()
      |> Enum.find_value(:ok, fn {label, text} ->
        case Template.check(text) do
          :ok -> nil
          {:error, message} -> {:error, "#{label}: #{message}"}
        end
      end)
    else
      :ok
    end
  end

  # ── ids ────────────────────────────────────────────────────────────────

  # Ids unique across every list the write gives and the stored ones it
  # does not change; a clash is the written node's (the stored ones were
  # checked when they were written).
  defp id_errors(normalized, unchanged) do
    stored_seen =
      Flow.keys()
      |> Enum.reject(&Map.has_key?(normalized, Atom.to_string(&1)))
      |> Enum.flat_map(fn key ->
        unchanged
        |> Flow.get(key)
        |> Node.flatten(Atom.to_string(key))
        |> Enum.flat_map(fn {node, path} -> stored_id(node, "#{key} step #{path}") end)
      end)
      |> Map.new()

    {errors, _seen} =
      normalized
      |> written_nodes()
      |> Enum.reduce({[], stored_seen}, &check_id/2)

    errors
  end

  defp stored_id(node, where) do
    case node_id(node) do
      nil -> []
      id -> [{id, where}]
    end
  end

  defp node_id(node) when is_map(node) do
    case Node.id(node) do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  defp node_id(_node), do: nil

  defp written_nodes(normalized) do
    Enum.flat_map(Flow.keys(), fn key ->
      case Map.fetch(normalized, Atom.to_string(key)) do
        {:ok, nodes} ->
          nodes
          |> Node.flatten(Atom.to_string(key))
          |> Enum.map(fn {node, path} -> {key, node, path} end)

        :error ->
          []
      end
    end)
  end

  # A written node's id against the ones seen so far.
  defp check_id({key, node, path}, {errors, seen}) do
    where = "#{key} step #{path}"

    case node_id(node) do
      nil ->
        {errors, seen}

      id ->
        # Unique regardless of case: `Fetch` and `fetch` read as one step.
        case Map.fetch(seen, String.downcase(id)) do
          {:ok, earlier} ->
            {errors ++ [{key, "#{where}: id #{inspect(id)} is already used by #{earlier}"}], seen}

          :error ->
            {errors, Map.put(seen, String.downcase(id), where)}
        end
    end
  end
end
