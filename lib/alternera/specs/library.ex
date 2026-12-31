defmodule Alternera.Specs.Library do
  @moduledoc """
  The tenant's specs and everything done to them: what the pages, the MCP
  tools, the assistant and the import call. Each function takes the
  tenant and the actor, runs under the resources' policies (every member
  reads, a tenant admin or a developer writes) and finds what it names within the
  tenant.

  ## What comes back

  `list/2` gives, per spec, `%{spec, participants, pipelines,
  api_definitions, counts}`; `get/3` the same with `features`, `systems`,
  `flows` and `data_rows`:

    * `participants`, `pipelines`, `api_definitions`: the links of that
      kind, each `%{link_id, spec_id, kind, id, name, role, exists?}`.
      `name` is the object's name today, or the name it had when linked
      once it is gone (`exists?: false`); `role` is only on a system.
    * `counts`: how many scenarios are in each proof state
      (`Specs.Proof`), every state named.
    * `features`: in order, each `%{name, scenarios}` with the scenarios
      in order, each `%{scenario, proof, tests}`; a test is `%{id, name,
      pipeline_id, pipeline, enabled, outcome, ran_at}`, `outcome` and
      `ran_at` from its latest stored result (nil when it never ran).
    * `systems`: the participants as a request's picture takes its
      systems, each `%{id, name, role, exists?}` with `id` as text and
      `role` one of the six roles (`other` when the link has none).
    * `flows`, `data_rows`: the spec's landscape rows as stored, under
      string keys, each with its `"id"`
      (`Alternera.Landscape.FlowRows`); `Alternera.Landscape.FlowPath`
      reads a flow against `systems`.

  ## Errors

  A write gives `{:error, :not_found}` for an id the tenant does not have
  (or the actor may not read), `{:error, message}` with a sentence for a
  refusal made here (a feature with scenarios, an unknown feature), and
  `{:error, %Ash.Error{}}` for one the resources make (a name in use, a
  policy). `error_message/1` turns any of them into a sentence. Every
  error is logged here before it is returned: a refusal as a warning, a
  failure as an error.
  """

  require Logger

  alias Alternera.Specs.Brief
  alias Alternera.Specs.Change
  alias Alternera.Specs.Document
  alias Alternera.Specs.History
  alias Alternera.Specs.Link
  alias Alternera.Specs.Reading
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioChange
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.Specs.UnlinkEffect
  alias Alternera.Specs.Writing

  @typedoc "A tenant's id."
  @type tenant_id :: String.t()

  @typedoc "Who acts: a user (with their API key, if any) or the system actor."
  @type actor :: term()

  @typedoc "A spec with what it points at and how its scenarios stand (see the module doc)."
  @type summary :: %{
          spec: Spec.t(),
          participants: [map()],
          pipelines: [map()],
          api_definitions: [map()],
          counts: %{Alternera.Specs.Proof.state() => non_neg_integer()}
        }

  @typedoc "A `summary` with the spec's `features`, their scenarios, proof and tests."
  @type view :: map()

  @type failure :: {:error, :not_found | String.t() | Ash.Error.t()}

  # Reading

  @doc "The tenant's specs by name, each with its participants, pipelines, API definitions and proof counts."
  @spec list(tenant_id(), actor()) :: {:ok, [summary()]} | failure()
  def list(tenant_id, actor), do: Reading.list(tenant_id, actor)

  @doc "One spec in full (see the module doc), or `{:ok, nil}` when the tenant has none with this id."
  @spec get(tenant_id(), actor(), String.t()) :: {:ok, view() | nil} | failure()
  def get(tenant_id, actor, spec_id), do: Reading.get(tenant_id, actor, spec_id)

  @doc "How many specs the tenant has (the Specs tab's count)."
  @spec count(tenant_id(), actor()) :: {:ok, non_neg_integer()} | failure()
  def count(tenant_id, actor), do: Reading.count(tenant_id, actor)

  @doc "The sentences of every scenario of the tenant, by spec id, in order: what the list's find box searches."
  @spec scenario_texts(tenant_id(), actor()) :: {:ok, %{String.t() => [String.t()]}} | failure()
  def scenario_texts(tenant_id, actor), do: Reading.scenario_texts(tenant_id, actor)

  @doc "The specs a pipeline serves (those that link to it), by name: what the assistant is handed when it works on the pipeline."
  @spec for_pipeline(tenant_id(), actor(), String.t()) :: {:ok, [Spec.t()]} | failure()
  def for_pipeline(tenant_id, actor, pipeline_id),
    do: Reading.for_pipeline(tenant_id, actor, pipeline_id)

  @doc """
  What the tests of a pipeline prove: `scenarios`, every scenario of the specs
  that link to the pipeline, `%{id, text, feature, spec_id, spec}` in the
  specs' order (the ones a test of it may be said to prove, `link_test/4`),
  and `by_test`, a test's id to the ids of the scenarios it is linked to.
  """
  @spec proved_for_pipeline(tenant_id(), actor(), String.t()) ::
          {:ok, %{scenarios: [map()], by_test: %{String.t() => [String.t()]}}} | failure()
  def proved_for_pipeline(tenant_id, actor, pipeline_id),
    do: Reading.proved_for_pipeline(tenant_id, actor, pipeline_id)

  @doc """
  A spec, as `get/3` gives it, as short Markdown for an AI assistant: name,
  summary, participants, then each feature with its scenarios' sentences,
  their Given, When and Then when they have them, an open question, and
  one word of proof in brackets (`proven`, `failing`, `not-run`,
  `untested`, `question`). No ids, timestamps or test names.
  """
  @spec brief(view()) :: String.t()
  def brief(%{features: _} = view), do: Brief.render(view)

  @doc "`brief/1` of the spec with this id; `{:error, :not_found}` when there is none."
  @spec brief(tenant_id(), actor(), String.t()) :: {:ok, String.t()} | failure()
  def brief(tenant_id, actor, spec_id) do
    case get(tenant_id, actor, spec_id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, view} -> {:ok, brief(view)}
      {:error, error} -> {:error, error}
    end
  end

  # Specs

  @doc "Creates a spec from `name`, `summary` and `features` (a list of names)."
  @spec create(tenant_id(), actor(), map()) :: {:ok, Spec.t()} | failure()
  def create(tenant_id, actor, attrs),
    do: tenant_id |> Writing.create(actor, attrs) |> logged("create a spec", tenant_id)

  @doc "Changes a spec's `name` or `summary`."
  @spec update(tenant_id(), actor(), String.t(), map()) :: {:ok, Spec.t()} | failure()
  def update(tenant_id, actor, spec_id, attrs),
    do:
      tenant_id
      |> Writing.update(actor, spec_id, attrs)
      |> logged("update spec #{spec_id}", tenant_id)

  @doc "Deletes a spec with its scenarios and links; the systems, pipelines, API definitions and tests stay."
  @spec delete(tenant_id(), actor(), String.t()) :: :ok | failure()
  def delete(tenant_id, actor, spec_id),
    do: tenant_id |> Writing.delete(actor, spec_id) |> logged("delete spec #{spec_id}", tenant_id)

  @doc """
  Writes a whole spec from one document, in one transaction: creates it,
  or with an `id` brings it up to the document. `%{id, name, summary,
  features: [%{name, scenarios: [%{id, text, given, when, then,
  question}]}], replace}` under atom or string keys. A scenario is matched
  by `id`, else by its exact text, else it is new. Nothing the document
  leaves out is removed unless it says `replace: true`
  (`Specs.Document` has the rules). Gives the spec as `get/3` does.
  """
  @spec write_document(tenant_id(), actor(), map()) :: {:ok, view()} | failure()
  def write_document(tenant_id, actor, document),
    do: tenant_id |> Document.write(actor, document) |> logged("write a spec document", tenant_id)

  # Features

  @doc "Adds a feature to a spec, last or at `index` (from 0)."
  @spec add_feature(tenant_id(), actor(), String.t(), String.t(), non_neg_integer() | nil) ::
          {:ok, Spec.t()} | failure()
  def add_feature(tenant_id, actor, spec_id, name, index \\ nil),
    do:
      tenant_id
      |> Writing.add_feature(actor, spec_id, name, index)
      |> logged("add a feature to spec #{spec_id}", tenant_id)

  @doc "Renames a feature; its scenarios go with it."
  @spec rename_feature(tenant_id(), actor(), String.t(), String.t(), String.t()) ::
          {:ok, Spec.t()} | failure()
  def rename_feature(tenant_id, actor, spec_id, from, to),
    do:
      tenant_id
      |> Writing.rename_feature(actor, spec_id, from, to)
      |> logged("rename a feature of spec #{spec_id}", tenant_id)

  @doc "Puts a spec's features in the order of `names`, which names each of them once."
  @spec reorder_features(tenant_id(), actor(), String.t(), [String.t()]) ::
          {:ok, Spec.t()} | failure()
  def reorder_features(tenant_id, actor, spec_id, names),
    do:
      tenant_id
      |> Writing.reorder_features(actor, spec_id, names)
      |> logged("reorder the features of spec #{spec_id}", tenant_id)

  @doc "Removes an empty feature; one with scenarios is refused."
  @spec remove_feature(tenant_id(), actor(), String.t(), String.t()) ::
          {:ok, Spec.t()} | failure()
  def remove_feature(tenant_id, actor, spec_id, name),
    do:
      tenant_id
      |> Writing.remove_feature(actor, spec_id, name)
      |> logged("remove a feature of spec #{spec_id}", tenant_id)

  # Scenarios

  @doc """
  Adds a scenario to a spec: `feature` (one of the spec's) and `text`,
  with `given`, `when`, `then`, `question` and `added_in_version` when
  there are any. It goes last under its feature, or at `position` (from
  0), the ones after it moving down.
  """
  @spec add_scenario(tenant_id(), actor(), String.t(), map()) :: {:ok, Scenario.t()} | failure()
  def add_scenario(tenant_id, actor, spec_id, attrs),
    do:
      tenant_id
      |> Writing.add_scenario(actor, spec_id, attrs)
      |> logged("add a scenario to spec #{spec_id}", tenant_id)

  @doc "Changes what a scenario says: any of `text`, `given`, `when`, `then` and `question`; a key left out stays as it is."
  @spec update_scenario(tenant_id(), actor(), String.t(), map()) ::
          {:ok, Scenario.t()} | failure()
  def update_scenario(tenant_id, actor, scenario_id, attrs),
    do:
      tenant_id
      |> Writing.update_scenario(actor, scenario_id, attrs)
      |> logged("update scenario #{scenario_id}", tenant_id)

  @doc "Sets what must be answered before the scenario can be built; it is `:question` until cleared."
  @spec set_question(tenant_id(), actor(), String.t(), String.t()) ::
          {:ok, Scenario.t()} | failure()
  def set_question(tenant_id, actor, scenario_id, question) when is_binary(question),
    do: update_scenario(tenant_id, actor, scenario_id, %{question: question})

  @doc "Clears a scenario's question: it is answered."
  @spec clear_question(tenant_id(), actor(), String.t()) :: {:ok, Scenario.t()} | failure()
  def clear_question(tenant_id, actor, scenario_id),
    do: update_scenario(tenant_id, actor, scenario_id, %{question: nil})

  @doc "Moves a scenario under `feature` (nil: where it is) to `index` there (from 0; nil: last)."
  @spec move_scenario(tenant_id(), actor(), String.t(), String.t() | nil, non_neg_integer() | nil) ::
          {:ok, Scenario.t()} | failure()
  def move_scenario(tenant_id, actor, scenario_id, feature, index \\ nil),
    do:
      tenant_id
      |> Writing.move_scenario(actor, scenario_id, feature, index)
      |> logged("move scenario #{scenario_id}", tenant_id)

  @doc "Deletes a scenario and its links to tests; its versions stay."
  @spec remove_scenario(tenant_id(), actor(), String.t()) :: :ok | failure()
  def remove_scenario(tenant_id, actor, scenario_id),
    do:
      tenant_id
      |> Writing.remove_scenario(actor, scenario_id)
      |> logged("remove scenario #{scenario_id}", tenant_id)

  # Landscape: flows and data rows

  @doc """
  Sets the spec's flows, the whole list in order. A row is `%{"id",
  "name", "starts_when", "does", "from", "to", "comes_through",
  "goes_through", "no_caller", "pipeline_id"}` under string or atom keys
  (`Alternera.Landscape.FlowRows`); one without an id gets one. A flow
  may name only systems the spec links to and a pipeline of the tenant.
  """
  @spec set_flows(tenant_id(), actor(), String.t(), [map()]) :: {:ok, Spec.t()} | failure()
  def set_flows(tenant_id, actor, spec_id, rows),
    do:
      tenant_id
      |> Writing.set_rows(actor, spec_id, :flows, rows)
      |> logged("set the flows of spec #{spec_id}", tenant_id)

  @doc """
  Sets the spec's data rows, the whole list in order: `%{"id", "what",
  "from", "to", "sensitivity", "note"}`; one without an id gets one.
  """
  @spec set_data_rows(tenant_id(), actor(), String.t(), [map()]) :: {:ok, Spec.t()} | failure()
  def set_data_rows(tenant_id, actor, spec_id, rows),
    do:
      tenant_id
      |> Writing.set_rows(actor, spec_id, :data_rows, rows)
      |> logged("set the data rows of spec #{spec_id}", tenant_id)

  @doc """
  Adds a flow, or replaces the one that has the row's `"id"` (the whole
  row: a key left out is cleared). A new flow goes last, or at `index`
  (from 0); with an `index` a flow that is there moves to it. Gives the
  flow as saved, with its id.
  """
  @spec put_flow(tenant_id(), actor(), String.t(), map(), non_neg_integer() | nil) ::
          {:ok, map()} | failure()
  def put_flow(tenant_id, actor, spec_id, row, index \\ nil),
    do:
      tenant_id
      |> Writing.put_row(actor, spec_id, :flows, row, index)
      |> logged("save a flow of spec #{spec_id}", tenant_id)

  @doc "Removes the flow with this id from the spec."
  @spec remove_flow(tenant_id(), actor(), String.t(), String.t()) :: {:ok, Spec.t()} | failure()
  def remove_flow(tenant_id, actor, spec_id, row_id),
    do:
      tenant_id
      |> Writing.remove_row(actor, spec_id, :flows, row_id)
      |> logged("remove a flow of spec #{spec_id}", tenant_id)

  @doc "As `put_flow/5`, for a data row."
  @spec put_data_row(tenant_id(), actor(), String.t(), map(), non_neg_integer() | nil) ::
          {:ok, map()} | failure()
  def put_data_row(tenant_id, actor, spec_id, row, index \\ nil),
    do:
      tenant_id
      |> Writing.put_row(actor, spec_id, :data_rows, row, index)
      |> logged("save a data row of spec #{spec_id}", tenant_id)

  @doc "Removes the data row with this id from the spec."
  @spec remove_data_row(tenant_id(), actor(), String.t(), String.t()) ::
          {:ok, Spec.t()} | failure()
  def remove_data_row(tenant_id, actor, spec_id, row_id),
    do:
      tenant_id
      |> Writing.remove_row(actor, spec_id, :data_rows, row_id)
      |> logged("remove a data row of spec #{spec_id}", tenant_id)

  # Links

  @doc """
  Points a spec at a system, a pipeline or an API definition of the tenant
  (`kind` as an atom or text). `role: "sends"` says what a system does
  here, one of `Alternera.Landscape.FlowRows.roles/0`. Linking what is
  already linked gives that link, with the role
  changed when one is given.
  """
  @spec link(tenant_id(), actor(), String.t(), atom() | String.t(), String.t(), keyword()) ::
          {:ok, Link.t()} | failure()
  def link(tenant_id, actor, spec_id, kind, target_id, opts \\ []),
    do:
      tenant_id
      |> Writing.link(actor, spec_id, kind, target_id, opts)
      |> logged("link #{kind} #{target_id} to spec #{spec_id}", tenant_id)

  @doc """
  Removes a link. Unlinking a pipeline also takes its tests off the spec's
  scenarios, and unlinking a system removes the flows that name it and
  the data rows that come from or go to it, in the same transaction, so
  show `unlink_effect/5` to whoever asks first.
  """
  @spec unlink(tenant_id(), actor(), String.t(), atom() | String.t(), String.t()) ::
          :ok | failure()
  def unlink(tenant_id, actor, spec_id, kind, target_id),
    do:
      tenant_id
      |> Writing.unlink(actor, spec_id, kind, target_id)
      |> logged("unlink #{kind} #{target_id} from spec #{spec_id}", tenant_id)

  @doc """
  What `unlink/5` would take with it, `%{scenarios:, flows:, data:}`
  (`Specs.UnlinkEffect`). For a pipeline, `scenarios`: the scenarios that
  have a test of it, each with `tests` (how many of its tests go) and
  `left` (how many it keeps; 0 means it loses its proof). For a system,
  `flows` (`%{id, name}`) and `data` (`%{id, what}`): the flows that name
  it and the data rows whose from or to is its name. Every list is empty
  for an API definition and for what takes nothing along.
  """
  @spec unlink_effect(tenant_id(), actor(), String.t(), atom() | String.t(), String.t()) ::
          {:ok, UnlinkEffect.t()} | failure()
  def unlink_effect(tenant_id, actor, spec_id, kind, target_id),
    do:
      tenant_id
      |> UnlinkEffect.of(actor, spec_id, kind, target_id)
      |> logged("read what unlinking #{kind} #{target_id} from spec #{spec_id} takes", tenant_id)

  @doc "Says that a pipeline test proves a scenario; only a test of a pipeline the spec links to. Linking twice gives the same link."
  @spec link_test(tenant_id(), actor(), String.t(), String.t()) ::
          {:ok, ScenarioTest.t()} | failure()
  def link_test(tenant_id, actor, scenario_id, test_id),
    do:
      tenant_id
      |> Writing.link_test(actor, scenario_id, test_id)
      |> logged("link test #{test_id} to scenario #{scenario_id}", tenant_id)

  @doc "Takes a test off a scenario."
  @spec unlink_test(tenant_id(), actor(), String.t(), String.t()) :: :ok | failure()
  def unlink_test(tenant_id, actor, scenario_id, test_id),
    do:
      tenant_id
      |> Writing.unlink_test(actor, scenario_id, test_id)
      |> logged("unlink test #{test_id} from scenario #{scenario_id}", tenant_id)

  # A change made on a copy of the landscape (a request that names the spec)

  @doc """
  The spec's landscape as a copy of it starts: `{:ok, %{"systems",
  "flows", "data_rows"}}`, the systems as `%{"id", "role"}`, or `{:error,
  :not_found}`. Read within the tenant, past the policies.
  """
  @spec landscape(tenant_id(), String.t()) :: {:ok, Change.landscape()} | failure()
  def landscape(tenant_id, spec_id),
    do:
      tenant_id
      |> Change.landscape(spec_id)
      |> logged("read the landscape of spec #{spec_id}", tenant_id)

  @doc """
  Brings back into the spec what was changed on a copy of its landscape
  (`Specs.Change` has the rules): `landscape` is the copy now, `%{systems:,
  flows:, data_rows:}`, `base` what it was copied from and `reason`
  `%{request_id:, request_name:}`, kept on the versions so the history says
  why. One transaction; the writes skip the policies and are stamped with
  `actor` (a user, or the system actor). Gives `%{added:, changed:,
  removed:, kept:, landscape:}`: the rows it added, changed and removed
  (`%{part, id, name}`), a sentence for each thing it kept against the
  copy, and the spec's landscape afterwards (the next base).
  `{:error, :not_found}` when the tenant has no such spec.
  """
  @spec apply_change(tenant_id(), actor(), String.t(), map(), map() | nil, map()) ::
          {:ok, Change.summary()} | failure()
  def apply_change(tenant_id, actor, spec_id, landscape, base, reason),
    do:
      tenant_id
      |> Change.apply(actor, spec_id, landscape, base, reason)
      |> logged("apply a change to spec #{spec_id}", tenant_id)

  @doc """
  What `apply_change/6` would do now, without writing: the same `added`,
  `changed`, `removed` and `kept`.
  """
  @spec pending_change(tenant_id(), String.t(), map(), map() | nil) ::
          {:ok, Change.plan()} | failure()
  def pending_change(tenant_id, spec_id, landscape, base),
    do:
      tenant_id
      |> Change.pending(spec_id, landscape, base)
      |> logged("read what a change would do to spec #{spec_id}", tenant_id)

  @doc """
  Brings into the spec what a list of scenario changes says
  (`Specs.ScenarioChange` has the rules, `Alternera.Specs.ScenarioRows`
  the rows): the rows that have not landed yet are written, each stamped
  with `build`, in one transaction, past the policies, as `actor` and with
  `reason` (`%{request_id:, request_name:}`) on the versions. Gives
  `%{added:, reworded:, removed:, kept:, features:, rows:}`: the scenarios
  it added, reworded and removed (`%{id, scenario_id, text, feature}`), a
  sentence for each thing that went another way than a row said, the
  features it added and the rows as they are afterwards.
  `{:error, :not_found}` when the tenant has no such spec.
  """
  @spec apply_scenario_changes(tenant_id(), actor(), String.t(), [map()], pos_integer(), map()) ::
          {:ok, ScenarioChange.summary()} | failure()
  def apply_scenario_changes(tenant_id, actor, spec_id, rows, build, reason),
    do:
      tenant_id
      |> ScenarioChange.apply(actor, spec_id, rows, build, reason)
      |> logged("apply scenario changes to spec #{spec_id}", tenant_id)

  # History

  @doc """
  What changed on the spec, its scenarios and its links, newest first
  (`Specs.History`): entries of `id`, `at`, `who`, `changes`,
  `undoable?` and `reason` (`%{request_id:, request_name:}` when a built
  request brought the change, else nil). At most `limit` entries (default
  `Specs.History.default_limit/0`; `:all` for every one). The tests
  linked to scenarios are not versioned and so not in it.
  """
  @spec history(tenant_id(), actor(), String.t(), keyword()) ::
          {:ok, [History.entry()]} | failure()
  def history(tenant_id, actor, spec_id, opts \\ []),
    do:
      tenant_id
      |> History.read(actor, spec_id, opts)
      |> logged("read the history of spec #{spec_id}", tenant_id)

  @doc """
  Puts back what one entry of `history/4` changed (the entry, or its
  `id`), in one transaction: `{:ok, notes}`, the notes saying what could
  not come back (a restored scenario's links to tests). An undo that no
  longer fits is refused with a sentence. Needs the rights of an edit, and
  is itself a change in the history.
  """
  @spec undo(tenant_id(), actor(), String.t(), History.entry() | String.t()) ::
          {:ok, [String.t()]} | failure()
  def undo(tenant_id, actor, spec_id, %{id: entry_id}),
    do: undo(tenant_id, actor, spec_id, entry_id)

  def undo(tenant_id, actor, spec_id, entry_id) when is_binary(entry_id),
    do:
      tenant_id
      |> put_back(actor, spec_id, entry_id)
      |> logged("undo #{entry_id} of spec #{spec_id}", tenant_id)

  # The entry is read again: what is put back is what the versions say,
  # not what a page was given some time ago.
  defp put_back(tenant_id, actor, spec_id, entry_id) do
    with {:ok, entries} <- History.read(tenant_id, actor, spec_id, limit: :all),
         %{} = entry <- Enum.find(entries, {:error, :not_found}, &(&1.id == entry_id)),
         do: History.Undo.run(tenant_id, actor, spec_id, entry)
  end

  @doc """
  Saves a scenario's whole form in one transaction: its content (`text`,
  `given`, `when`, `then`, `question`; a key left out stays) and, with
  `feature`, the feature it sits under (it goes last there when that
  changes). Nothing is saved when either part is refused.
  """
  @spec revise_scenario(tenant_id(), actor(), String.t(), map()) ::
          {:ok, Scenario.t()} | failure()
  def revise_scenario(tenant_id, actor, scenario_id, attrs),
    do:
      tenant_id
      |> Writing.revise_scenario(actor, scenario_id, attrs)
      |> logged("revise scenario #{scenario_id}", tenant_id)

  @doc "An error of this module as a sentence for a person or the assistant."
  @spec error_message(term()) :: String.t()
  def error_message(:not_found), do: "There is no such spec, scenario or link."
  def error_message(message) when is_binary(message), do: message

  def error_message(%{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, "; ", &error_message/1)

  def error_message(%Ash.Error.Forbidden.Policy{}), do: "You may not do this."

  def error_message(%{field: field, message: message})
      when is_binary(message) and not is_nil(field),
      do: "#{field} #{message}"

  def error_message(error) when is_exception(error), do: Exception.message(error)
  def error_message(error), do: inspect(error)

  # A refusal (not found, a rule of this module, an invalid or forbidden
  # write) is a warning; anything else failed and is an error.
  defp logged({:error, error} = result, what, tenant_id) do
    message = "Specs: could not #{what} in #{tenant_id}: #{inspect(error)}"

    if refusal?(error), do: Logger.warning(message), else: Logger.error(message)
    result
  end

  defp logged(result, _what, _tenant_id), do: result

  defp refusal?(error),
    do:
      error == :not_found or is_binary(error) or is_struct(error, Ash.Error.Invalid) or
        is_struct(error, Ash.Error.Forbidden)
end
