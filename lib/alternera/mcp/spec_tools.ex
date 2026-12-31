defmodule Alternera.Mcp.SpecTools do
  @moduledoc """
  MCP tools for specs (`Alternera.Specs`): what happens today for each
  thing that flows between a tenant's systems, its scenarios, the pipeline
  tests that prove them, what a spec points at, and its history.

  Each tool runs as the key's user through `Specs.Library`, as the Specs
  pages do, under the resources' own policies: every role reads, a tenant
  admin or a developer writes (as pipeline tests are written), capped at
  the key's role. What an argument names by name is found within the
  tenant (`Mcp.SpecRefs`), and a name that fits several is refused.

  `Specs.Library` logs every failed write and read itself; the tools turn
  its errors into a sentence (`Library.error_message/1`) and log only what
  they read on their own.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Intakes.FlowStates
  alias Alternera.Landscape.FlowPath
  alias Alternera.Landscape.FlowRows
  alias Alternera.Mcp.SpecRefs
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Specs.History
  alias Alternera.Specs.Library
  alias Alternera.Specs.Targets
  alias Alternera.Specs.UnlinkEffect

  @spec_doc "Spec id or exact name"
  @scenario_doc "Scenario id (get_spec format json)"
  @kind_doc "system, pipeline or api_definition"
  @kinds [:system, :pipeline, :api_definition]

  @scenario_parts [:text, :given, :when, :then]
  @roles_doc Enum.join(FlowRows.roles(), ", ")
  @flow_texts [:name, :starts_when, :does]
  @flow_ends [:from, :to, :comes_through, :goes_through]
  @data_parts [:what, :from, :to, :sensitivity, :note]

  json_api do
    type "spec-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/specs/:spec/details", :get_spec
      route :post, "/specs", :save_spec
      route :delete, "/specs/:spec", :delete_spec
      route :get, "/specs/:spec/history", :get_spec_history
      route :post, "/specs/:spec/history/:entry/undo", :undo_spec_change
      route :post, "/specs/:spec/links", :link_spec
      route :delete, "/specs/:spec/links", :unlink_spec, query_params: [:kind, :target, :confirm]
      route :post, "/specs/:spec/flows", :save_spec_flow
      route :delete, "/specs/:spec/flows/:flow", :remove_spec_flow
      route :post, "/specs/:spec/data", :save_spec_data
      route :delete, "/specs/:spec/data/:data", :remove_spec_data
      route :post, "/spec-scenarios", :save_spec_scenario
      route :delete, "/spec-scenarios/:scenario", :remove_spec_scenario
      route :post, "/spec-scenarios/:scenario/question", :ask_about_spec_scenario
      route :post, "/spec-scenarios/:scenario/tests", :link_scenario_test
      route :delete, "/spec-scenarios/:scenario/tests/:test", :unlink_scenario_test
    end
  end

  actions do
    action :list_specs, :map do
      description """
      Every spec of the tenant (what happens today for one thing that
      flows between systems): summary, participants (systems with their
      role), pipelines, API definitions and its scenarios counted by proof
      (proven, failing, cannot_run, not_run, no_test, question).
      """

      run fn _input, context ->
        with_context(context, "list_specs", fn tenant_id, actor ->
          with {:ok, specs} <- library(Library.list(tenant_id, actor)) do
            {:ok, %{specs: Enum.map(specs, &summary/1), count: length(specs)}}
          end
        end)
      end
    end

    action :get_spec, :map do
      description """
      One spec. format brief (default): short Markdown, its features and
      under each the scenarios' sentences with their Given, When, Then,
      open question and one word of proof, and its landscape (flows and
      data that moves). format json: the same with the ids of the
      scenarios, their linked tests, the flows and the data rows, which
      the other spec tools take.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :format, :string do
        description "brief or json"
        default "brief"
        constraints match: ~r/\A(brief|json)\z/
      end

      run fn input, context ->
        with_context(context, "get_spec", fn tenant_id, actor ->
          with {:ok, id} <- SpecRefs.spec(tenant_id, actor, input.arguments.spec),
               {:ok, view} <- found(Library.get(tenant_id, actor, id)) do
            {:ok, shown(view, input.arguments.format, tenant_id, actor)}
          end
        end)
      end
    end

    action :save_spec, :map do
      description """
      Writes a whole spec in one go. Without spec: creates it (name
      needed). With spec: updates it; name and summary left out stay.
      features is the document, the spec's features in order (a feature is
      the argument feature): [{name, scenarios: [{text, given: [..], when,
      then: [..], question, id}]}]. A scenario with an id is
      that one; without, one whose text is exactly the same is that one,
      any other is new. Unless replace is true nothing is removed:
      features and scenarios left out stay, after the document's. With
      replace true the document is the whole spec and every scenario it
      leaves out is deleted. Links to systems, pipelines, API definitions
      are not touched (link_spec). Returns the spec as get_spec json.
      """

      argument :spec, :string, description: @spec_doc <> "; leave out to create"
      argument :name, :string, description: "What flows, not the systems (Sales quotations)"
      argument :summary, :string, description: "One or two sentences"

      argument :features, {:array, :map} do
        description "The features: [{name, scenarios: [{text, given, when, then, question, id}]}]"
      end

      argument :replace, :boolean do
        description "The document is the whole spec: delete what it leaves out"
        default false
      end

      run fn input, context ->
        with_context(context, "save_spec", fn tenant_id, actor ->
          with {:ok, document} <- document(tenant_id, actor, input.arguments),
               {:ok, view} <- library(Library.write_document(tenant_id, actor, document)) do
            {:ok, full(view, tenant_id, actor)}
          end
        end)
      end
    end

    action :delete_spec, :map do
      description "Deletes a spec with its scenarios and links; what it points at stays."

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "delete_spec", fn tenant_id, actor ->
          with {:ok, view} <- view_of(tenant_id, actor, input.arguments.spec),
               :ok <- library(Library.delete(tenant_id, actor, view.spec.id)) do
            {:ok, %{deleted: true, spec_id: view.spec.id, name: view.spec.name}}
          end
        end)
      end
    end

    action :save_spec_scenario, :map do
      description """
      Adds a scenario to a spec (spec, feature and text) or changes one
      (scenario; what is left out stays). text is one plain sentence of
      what happens; given and then are lists, when one line. feature is
      the feature it sits under, one of the spec's;
      position counts from 0 under it (default: last).
      """

      argument :scenario, :uuid, description: @scenario_doc <> "; leave out to add"
      argument :spec, :string, description: @spec_doc <> "; to add"
      argument :feature, :string, description: "The feature: one of the spec's"
      argument :text, :string, description: "One plain sentence"
      argument :given, {:array, :string}, description: "What holds before"
      argument :when, :string, description: "What happens"
      argument :then, {:array, :string}, description: "What must then be true"

      argument :position, :integer do
        description "Place under the feature, from 0"
        constraints min: 0
      end

      run fn input, context ->
        with_context(context, "save_spec_scenario", fn tenant_id, actor ->
          save_spec_scenario(tenant_id, actor, input.arguments)
        end)
      end
    end

    action :remove_spec_scenario, :map do
      description """
      Deletes a scenario and its links to tests. Never to make a test
      pass: a scenario goes only when a person says it no longer holds.
      """

      argument :scenario, :uuid do
        description @scenario_doc
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "remove_spec_scenario", fn tenant_id, actor ->
          id = input.arguments.scenario

          with :ok <- library(Library.remove_scenario(tenant_id, actor, id)),
               do: {:ok, %{removed: true, scenario_id: id}}
        end)
      end
    end

    action :ask_about_spec_scenario, :map do
      description """
      Sets a scenario's open question, or clears it with an empty one.
      When a scenario has a gap you cannot settle yourself, ask instead of
      guessing: with a question it is not built until a person answers.
      """

      argument :scenario, :uuid do
        description @scenario_doc
        allow_nil? false
      end

      argument :question, :string do
        description "What must be answered; empty clears"
        allow_nil? false
        constraints allow_empty?: true
      end

      run fn input, context ->
        with_context(context, "ask_about_spec_scenario", fn tenant_id, actor ->
          %{scenario: id, question: question} = input.arguments

          result =
            if String.trim(question) == "",
              do: Library.clear_question(tenant_id, actor, id),
              else: Library.set_question(tenant_id, actor, id, question)

          with {:ok, scenario} <- library(result), do: {:ok, scenario(scenario)}
        end)
      end
    end

    action :link_spec, :map do
      description """
      Points a spec at a system, a pipeline or an API definition. role
      says what a system does here and places it in the spec's picture:
      sends, receives, sends_receives (both), looked_up, between (a
      system in the middle that the data passes through, such as a
      message queue) or other. Linking again keeps the link and changes
      the role when one is given.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :kind, :atom do
        description @kind_doc
        allow_nil? false
        constraints one_of: @kinds
      end

      argument :target, :string do
        description "Id or name (a system's key too)"
        allow_nil? false
      end

      argument :role, :string,
        description: "A system's role in the spec: " <> @roles_doc <> ". A caller only sends"

      run fn input, context ->
        with_context(context, "link_spec", fn tenant_id, actor ->
          args = input.arguments
          opts = if args[:role], do: [role: args.role], else: []

          with {:ok, spec_id} <- SpecRefs.spec(tenant_id, actor, args.spec),
               {:ok, target_id} <- SpecRefs.target(tenant_id, actor, args.kind, args.target),
               {:ok, link} <-
                 library(Library.link(tenant_id, actor, spec_id, args.kind, target_id, opts)) do
            {:ok, link(link)}
          end
        end)
      end
    end

    action :unlink_spec, :map do
      description """
      Takes a system, a pipeline or an API definition off a spec; the
      object itself stays. Unlinking a pipeline also takes its tests off
      the spec's scenarios, and unlinking a system removes the flows that
      name it and the data rows that come from or go to it: when there
      are any, the first call unlinks nothing and returns the scenarios
      that would lose tests (and which lose their proof), the flows and
      the data rows that would go. Tell the person, and call again with
      confirm true only once they agree.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :kind, :atom do
        description @kind_doc
        allow_nil? false
        constraints one_of: @kinds
      end

      argument :target, :string do
        description "Id or name, as the spec lists it"
        allow_nil? false
      end

      argument :confirm, :boolean do
        description "The person agreed to what the first call listed"
        default false
      end

      run fn input, context ->
        with_context(context, "unlink_spec", fn tenant_id, actor ->
          unlink_spec(tenant_id, actor, input.arguments)
        end)
      end
    end

    action :save_spec_flow, :map do
      description """
      Adds a flow to a spec's landscape (spec and name) or changes one
      (flow; what is left out stays): something that happens between the
      spec's systems, drawn in its picture. from and to name systems the
      spec links to (link_spec first); left out they mean every sender
      and every other system, empty Alternera itself. comes_through and
      goes_through name a linked system with role between that the flow
      passes on its way into or out of Alternera. pipeline is the
      pipeline that runs the flow; naming one draws the flow as built and
      proves nothing: the scenarios' tests do.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :flow, :string, description: "Flow id or name (get_spec json); leave out to add"
      argument :name, :string, description: "What happens, in a few words (Create a quotation)"

      argument :starts_when, :string do
        description "What starts it; empty clears"
        constraints allow_empty?: true
      end

      argument :does, :string do
        description "What it does, a sentence; empty clears"
        constraints allow_empty?: true
      end

      argument :from, {:array, :string}, description: "Systems it starts at: id, key or name"

      argument :to, {:array, :string}, description: "Systems it goes to: id, key or name"

      argument :comes_through, :string do
        description "A between system on the way in; empty clears"
        constraints allow_empty?: true
      end

      argument :goes_through, :string do
        description "A between system on the way out; empty clears"
        constraints allow_empty?: true
      end

      argument :no_caller, :boolean, description: "Nothing is known to start it yet"

      argument :pipeline, :string do
        description "Id or name; then drawn as built. Empty clears"
        constraints allow_empty?: true
      end

      argument :position, :integer do
        description "Place among the flows, from 0"
        constraints min: 0
      end

      run fn input, context ->
        with_context(context, "save_spec_flow", fn tenant_id, actor ->
          save_spec_flow(tenant_id, actor, input.arguments)
        end)
      end
    end

    action :remove_spec_flow, :map do
      description """
      Removes a flow from a spec's landscape. The pipeline and the
      systems it named stay.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :flow, :string do
        description "Flow id or name (get_spec json)"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "remove_spec_flow", fn tenant_id, actor ->
          %{spec: spec, flow: flow} = input.arguments

          with {:ok, view} <- view_of(tenant_id, actor, spec),
               {:ok, row} <- row_of(view.flows, "name", flow, "flow of the spec"),
               {:ok, _spec} <-
                 library(Library.remove_flow(tenant_id, actor, view.spec.id, row["id"])) do
            {:ok, %{removed: true, spec_id: view.spec.id, flow_id: row["id"]}}
          end
        end)
      end
    end

    action :save_spec_data, :map do
      description """
      Adds a row to the data that moves in a spec (spec and what) or
      changes one (data; what is left out stays): a kind of record or
      message, where it comes from and where it ends up, in words (the
      systems' names), and how sensitive it is.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :data, :string,
        description: "Data row id or its what (get_spec json); leave out to add"

      argument :what, :string, description: "The kind of record or message (Quotation head)"

      argument :from, :string do
        description "Where it comes from; empty clears"
        constraints allow_empty?: true
      end

      argument :to, :string do
        description "Where it ends up; empty clears"
        constraints allow_empty?: true
      end

      argument :sensitivity, :string do
        description "Business, Personal data, Confidential or Public; empty clears"
        constraints allow_empty?: true
      end

      argument :note, :string do
        description "Anything to know; empty clears"
        constraints allow_empty?: true
      end

      argument :position, :integer do
        description "Place among the data rows, from 0"
        constraints min: 0
      end

      run fn input, context ->
        with_context(context, "save_spec_data", fn tenant_id, actor ->
          save_spec_data(tenant_id, actor, input.arguments)
        end)
      end
    end

    action :remove_spec_data, :map do
      description "Removes a row from the data that moves in a spec."

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :data, :string do
        description "Data row id or its what (get_spec json)"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "remove_spec_data", fn tenant_id, actor ->
          %{spec: spec, data: data} = input.arguments

          with {:ok, view} <- view_of(tenant_id, actor, spec),
               {:ok, row} <- row_of(view.data_rows, "what", data, "data row of the spec"),
               {:ok, _spec} <-
                 library(Library.remove_data_row(tenant_id, actor, view.spec.id, row["id"])) do
            {:ok, %{removed: true, spec_id: view.spec.id, data_id: row["id"]}}
          end
        end)
      end
    end

    action :link_scenario_test, :map do
      description """
      Says that a pipeline test proves a scenario: the scenario is proven
      while the test's latest run passes. Only a test of a pipeline the
      spec links to.
      """

      argument :scenario, :uuid do
        description @scenario_doc
        allow_nil? false
      end

      argument :test, :string do
        description "Pipeline test id or name"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "link_scenario_test", fn tenant_id, actor ->
          %{scenario: id, test: test} = input.arguments

          with {:ok, view} <- spec_of(tenant_id, actor, id),
               pipelines = Enum.map(view.pipelines, & &1.id),
               {:ok, test_id} <- SpecRefs.test(tenant_id, actor, pipelines, test),
               {:ok, _pair} <- library(Library.link_test(tenant_id, actor, id, test_id)) do
            {:ok, %{linked: true, scenario_id: id, test_id: test_id}}
          end
        end)
      end
    end

    action :unlink_scenario_test, :map do
      description """
      Takes a pipeline test off a scenario. Never to hide a failing test:
      a test goes only when it no longer proves the scenario.
      """

      argument :scenario, :uuid do
        description @scenario_doc
        allow_nil? false
      end

      argument :test, :string do
        description "Pipeline test id or name"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "unlink_scenario_test", fn tenant_id, actor ->
          %{scenario: id, test: test} = input.arguments

          with {:ok, view} <- spec_of(tenant_id, actor, id),
               {:ok, linked} <-
                 SpecRefs.pick(tests_of(view, id), test, "test linked to the scenario"),
               :ok <- library(Library.unlink_test(tenant_id, actor, id, linked.id)) do
            {:ok, %{unlinked: true, scenario_id: id, test_id: linked.id}}
          end
        end)
      end
    end

    action :get_spec_history, :map do
      description """
      What changed on a spec, newest first: its name and summary, features,
      scenarios (wording, Given, When, Then, questions, places), links,
      flows and data rows.
      Each entry: id, at, who, undoable, its changes (what, before,
      after) and, when a built request brought it, reason (the request).
      What one person changed within a second is one entry. Why
      something is as it is may be here. Tests linked to scenarios are
      not in it.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :limit, :integer do
        description "Most entries (default 20)"
        default 20
        constraints min: 1, max: 200
      end

      run fn input, context ->
        with_context(context, "get_spec_history", fn tenant_id, actor ->
          %{spec: spec, limit: limit} = input.arguments

          with {:ok, id} <- SpecRefs.spec(tenant_id, actor, spec),
               {:ok, entries} <- library(Library.history(tenant_id, actor, id, limit: limit)) do
            {:ok, %{spec_id: id, entries: Enum.map(entries, &entry/1), count: length(entries)}}
          end
        end)
      end
    end

    action :undo_spec_change, :map do
      description """
      Puts back what one entry of get_spec_history changed, whole or not
      at all. Refused with the reason when the spec was changed again
      since: undo the later change first. Returns notes on what could not
      come back (a restored scenario's links to tests). The undo is a new
      entry of the history.
      """

      argument :spec, :string do
        description @spec_doc
        allow_nil? false
      end

      argument :entry, :string do
        description "Entry id (get_spec_history)"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "undo_spec_change", fn tenant_id, actor ->
          %{spec: spec, entry: entry_id} = input.arguments

          with {:ok, id} <- SpecRefs.spec(tenant_id, actor, spec),
               {:ok, entries} <- library(Library.history(tenant_id, actor, id, limit: :all)),
               {:ok, entry} <- entry_of(entries, entry_id),
               {:ok, notes} <- library(Library.undo(tenant_id, actor, id, entry_id)) do
            {:ok, %{undone: true, spec_id: id, put_back: entry(entry).changes, notes: notes}}
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_specs, :get_spec, :get_spec_history]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :save_spec,
             :save_spec_scenario,
             :remove_spec_scenario,
             :ask_about_spec_scenario,
             :link_spec,
             :unlink_spec,
             :save_spec_flow,
             :remove_spec_flow,
             :save_spec_data,
             :remove_spec_data,
             :delete_spec,
             :link_scenario_test,
             :unlink_scenario_test,
             :undo_spec_change
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  # `Specs.Library` logged the error; the caller gets it as a sentence.
  defp library({:error, error}), do: {:error, Library.error_message(error)}
  defp library(result), do: result

  defp found({:ok, nil}), do: {:error, Library.error_message(:not_found)}
  defp found(result), do: library(result)

  defp entry_of(entries, id) do
    case Enum.find(entries, &(&1.id == id)) do
      nil -> {:error, "The spec's history has no entry #{inspect(id)}"}
      entry -> {:ok, entry}
    end
  end

  # An entry of `Specs.History` without what only an undo needs; a part
  # that is empty is left out.
  defp entry(entry) do
    compact(%{
      id: entry.id,
      at: entry.at,
      who: entry.who,
      undoable: entry.undoable?,
      reason: reason(entry),
      changes: Enum.map(entry.changes, &change/1)
    })
  end

  # The request a change came from, with the words the history page says.
  defp reason(%{reason: %{request_id: id, request_name: name}} = entry),
    do: %{request_id: id, request: name, says: History.reason_words(entry)}

  defp reason(_entry), do: nil

  defp change(change) do
    details =
      for {label, before, now} <- change.details,
          do: compact(%{part: label, before: before, after: now})

    compact(%{
      what: change.what,
      before: change.before,
      after: change.after,
      details: if(details != [], do: details)
    })
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  # The spec a scenario belongs to, in full: the scenario is found among
  # the specs the user may read.
  defp spec_of(tenant_id, actor, scenario_id) do
    with {:ok, specs} <- library(Library.list(tenant_id, actor)) do
      specs
      |> Enum.find_value(fn %{spec: spec} ->
        case Library.get(tenant_id, actor, spec.id) do
          {:ok, %{} = view} -> if tests_of(view, scenario_id), do: view
          _other -> nil
        end
      end)
      |> case do
        nil -> {:error, "No scenario has the id #{scenario_id}"}
        view -> {:ok, view}
      end
    end
  end

  # The tests linked to a scenario of the spec; nil when it has no such
  # scenario.
  defp tests_of(view, scenario_id) do
    view.features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find_value(&if(&1.scenario.id == scenario_id, do: &1.tests))
  end

  defp links(view, :system), do: view.participants
  defp links(view, :pipeline), do: view.pipelines
  defp links(view, :api_definition), do: view.api_definitions

  # The link is found among the spec's own, so one to an object that is
  # gone can still be taken off by the name it had.
  defp unlink_spec(tenant_id, actor, %{kind: kind} = args) do
    with {:ok, spec_id} <- SpecRefs.spec(tenant_id, actor, args.spec),
         {:ok, view} <- found(Library.get(tenant_id, actor, spec_id)),
         {:ok, linked} <-
           SpecRefs.pick(links(view, kind), args.target, "#{Targets.word(kind)} of the spec"),
         {:ok, effect} <-
           library(Library.unlink_effect(tenant_id, actor, spec_id, kind, linked.id)) do
      target = %{spec_id: spec_id, kind: kind, id: linked.id, name: linked.name}

      if UnlinkEffect.none?(effect) or args.confirm,
        do: unlink(tenant_id, actor, target, effect),
        else: {:ok, Map.merge(target, needs_confirm(effect))}
    end
  end

  defp unlink(tenant_id, actor, target, effect) do
    with :ok <- library(Library.unlink(tenant_id, actor, target.spec_id, target.kind, target.id)) do
      {:ok, target |> Map.put(:unlinked, true) |> Map.merge(taken(effect))}
    end
  end

  defp needs_confirm(effect) do
    %{unlinked: false, needs_confirm: true, note: confirm_note(effect)}
    |> Map.merge(taken(effect))
  end

  # What an unlink takes along: the scenarios always (the tests of a
  # pipeline), the flows and data rows when a system takes any.
  defp taken(effect) do
    %{scenarios: Enum.map(effect.scenarios, &effect/1)}
    |> put_some(:flows, effect.flows)
    |> put_some(:data_rows, effect.data)
  end

  defp put_some(map, _key, []), do: map
  defp put_some(map, key, rows), do: Map.put(map, key, rows)

  defp confirm_note(%{scenarios: [_ | _] = scenarios}) do
    losing = Enum.count(scenarios, &(&1.left == 0))

    "Nothing was unlinked. Unlinking takes this pipeline's tests off #{length(scenarios)} " <>
      "scenario(s); #{losing} of them would be left without proof. Tell the person which, " <>
      "and call again with confirm true only once they agree."
  end

  defp confirm_note(%{flows: flows, data: data}) do
    "Nothing was unlinked. Unlinking this system removes #{length(flows)} flow(s) that name it " <>
      "and #{length(data)} data row(s) that come from or go to it. Tell the person which, " <>
      "and call again with confirm true only once they agree."
  end

  defp effect(effect) do
    %{
      scenario_id: effect.scenario_id,
      text: effect.text,
      tests_taken: effect.tests,
      tests_left: effect.left,
      loses_proof: effect.left == 0
    }
  end

  # save_spec's arguments as `Library.write_document/3` takes them.
  defp document(tenant_id, actor, args) do
    document =
      args
      |> Map.take([:name, :summary, :features, :replace])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    case args[:spec] do
      nil ->
        {:ok, document}

      spec ->
        with {:ok, id} <- SpecRefs.spec(tenant_id, actor, spec),
             do: {:ok, Map.put(document, :id, id)}
    end
  end

  defp save_spec_scenario(tenant_id, actor, %{scenario: id} = args) when is_binary(id) do
    # What the scenario says and its feature in one transaction
    # (`Library.revise_scenario/4`); a place under the feature is a move
    # after it.
    form = args |> Map.take([:feature | @scenario_parts]) |> Map.reject(&is_nil(elem(&1, 1)))

    with false <- form == %{} and is_nil(args[:position]),
         {:ok, revised} <- library(Library.revise_scenario(tenant_id, actor, id, form)),
         {:ok, placed} <- place(tenant_id, actor, revised, args[:position]) do
      {:ok, scenario(placed)}
    else
      true ->
        {:error, "Give what to change: text, given, when, then, feature or position."}

      {:error, error} ->
        {:error, error}
    end
  end

  defp save_spec_scenario(tenant_id, actor, %{spec: spec, feature: feature, text: text} = args)
       when is_binary(spec) and is_binary(feature) and is_binary(text) do
    attrs = Map.take(args, [:feature, :position | @scenario_parts])

    with {:ok, spec_id} <- SpecRefs.spec(tenant_id, actor, spec),
         {:ok, scenario} <- library(Library.add_scenario(tenant_id, actor, spec_id, attrs)) do
      {:ok, scenario(scenario)}
    end
  end

  defp save_spec_scenario(_tenant_id, _actor, _args),
    do: {:error, "Give scenario to change one, or spec, feature and text to add one."}

  defp place(_tenant_id, _actor, scenario, nil), do: {:ok, scenario}

  defp place(tenant_id, actor, scenario, position),
    do: library(Library.move_scenario(tenant_id, actor, scenario.id, nil, position))

  defp view_of(tenant_id, actor, spec) do
    with {:ok, id} <- SpecRefs.spec(tenant_id, actor, spec),
         do: found(Library.get(tenant_id, actor, id))
  end

  # A landscape row by its id, else by its main column (a flow's name, a
  # data row's what).
  defp row_of(rows, main, value, what) do
    rows
    |> Enum.map(&%{id: &1["id"], name: &1[main], row: &1})
    |> SpecRefs.pick(value, what)
    |> case do
      {:ok, %{row: row}} -> {:ok, row}
      {:error, error} -> {:error, error}
    end
  end

  # The flow that is there with what the arguments give laid over it: an
  # argument left out stays, an empty text clears.
  defp save_spec_flow(tenant_id, actor, args) do
    with {:ok, view} <- view_of(tenant_id, actor, args.spec),
         {:ok, row} <- row_to_save(view.flows, "name", args[:flow], args[:name], "flow"),
         {:ok, ends} <- flow_ends(tenant_id, actor, view, args),
         {:ok, pipeline} <- flow_pipeline(tenant_id, actor, args[:pipeline]),
         row =
           row
           |> Map.merge(texts(args, @flow_texts))
           |> Map.merge(ends)
           |> Map.merge(pipeline)
           |> Map.merge(no_caller(args[:no_caller])),
         {:ok, saved} <-
           library(Library.put_flow(tenant_id, actor, view.spec.id, row, args[:position])) do
      {:ok,
       flow(saved, view, FlowStates.read(tenant_id, actor, [saved]))
       |> Map.put(:spec_id, view.spec.id)}
    end
  end

  defp save_spec_data(tenant_id, actor, args) do
    with {:ok, view} <- view_of(tenant_id, actor, args.spec),
         {:ok, row} <- row_to_save(view.data_rows, "what", args[:data], args[:what], "data row"),
         row = Map.merge(row, texts(args, @data_parts)),
         {:ok, saved} <-
           library(Library.put_data_row(tenant_id, actor, view.spec.id, row, args[:position])) do
      {:ok, Map.put(saved, "spec_id", view.spec.id)}
    end
  end

  defp row_to_save(_rows, main, nil, text, word) do
    if is_binary(text) and String.trim(text) != "",
      do: {:ok, %{}},
      else: {:error, "Give #{main} to add a #{word}, or name the #{word} to change."}
  end

  defp row_to_save(rows, main, value, _text, word),
    do: row_of(rows, main, value, "#{word} of the spec")

  defp texts(args, keys) do
    for key <- keys, is_binary(args[key]), into: %{}, do: {Atom.to_string(key), args[key]}
  end

  defp no_caller(nil), do: %{}
  defp no_caller(true), do: %{"no_caller" => "true"}
  defp no_caller(false), do: %{"no_caller" => ""}

  # The systems the arguments name, among the spec's own, as their ids.
  defp flow_ends(tenant_id, actor, view, args) do
    find = &linked_system(tenant_id, actor, view, &1)

    Enum.reduce_while(@flow_ends, {:ok, %{}}, fn key, {:ok, ends} ->
      case flow_end(find, args[key]) do
        :none -> {:cont, {:ok, ends}}
        {:ok, value} -> {:cont, {:ok, Map.put(ends, Atom.to_string(key), value)}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp flow_end(_find, nil), do: :none
  defp flow_end(_find, ""), do: {:ok, ""}
  defp flow_end(find, value) when is_binary(value), do: find.(value)

  defp flow_end(find, values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, ids} ->
      case flow_end(find, value) do
        {:ok, id} when id != "" -> {:cont, {:ok, ids ++ [id]}}
        {:ok, ""} -> {:cont, {:ok, ids}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # By what the spec's links hold (id, name) first, so a system that is
  # gone is still found; else in the registry, which knows the keys.
  defp linked_system(tenant_id, actor, view, value) do
    with {:error, message} <- SpecRefs.pick(view.systems, value, "system of the spec"),
         {:ok, id} <- registered(tenant_id, actor, value, message) do
      if Enum.any?(view.systems, &(&1.id == id)),
        do: {:ok, id},
        else: {:error, "The system #{inspect(value)} is not linked to the spec: link_spec first"}
    else
      {:ok, %{id: id}} -> {:ok, id}
      {:error, message} -> {:error, message}
    end
  end

  # Unknown there too: the refusal is about the spec's systems.
  defp registered(tenant_id, actor, value, message) do
    with {:error, _unknown} <- SpecRefs.target(tenant_id, actor, :system, value),
         do: {:error, message}
  end

  defp flow_pipeline(_tenant_id, _actor, nil), do: {:ok, %{}}

  defp flow_pipeline(tenant_id, actor, name) do
    if String.trim(name) == "" do
      {:ok, %{"pipeline_id" => ""}}
    else
      with {:ok, id} <- SpecRefs.target(tenant_id, actor, :pipeline, name),
           do: {:ok, %{"pipeline_id" => id}}
    end
  end

  # A flow as stored, with its path in words and how far it has come.
  defp flow(flow, view, states) do
    Map.merge(flow, %{
      "path" => FlowPath.path_words(flow, view.systems, "spec"),
      "state" => to_string(FlowStates.of(flow, states).state)
    })
  end

  defp shown(view, "json", tenant_id, actor), do: full(view, tenant_id, actor)

  defp shown(view, _brief, _tenant_id, _actor),
    do: %{id: view.spec.id, name: view.spec.name, brief: Library.brief(view)}

  defp summary(view) do
    %{
      id: view.spec.id,
      name: view.spec.name,
      summary: view.spec.summary,
      participants: Enum.map(view.participants, &linked/1),
      pipelines: Enum.map(view.pipelines, &linked/1),
      api_definitions: Enum.map(view.api_definitions, &linked/1),
      scenarios: view.counts
    }
  end

  defp full(view, tenant_id, actor) do
    states = FlowStates.read(tenant_id, actor, view.flows)

    view
    |> summary()
    |> Map.merge(%{
      features: Enum.map(view.features, &feature/1),
      flows: Enum.map(view.flows, &flow(&1, view, states)),
      data_rows: view.data_rows
    })
  end

  defp feature(%{name: name, scenarios: scenarios}) do
    %{
      name: name,
      scenarios:
        Enum.map(scenarios, fn %{scenario: scenario, proof: proof, tests: tests} ->
          # The spec and the feature are what it is listed under, and its
          # place is its place in the list.
          scenario
          |> scenario()
          |> Map.drop([:spec_id, :feature, :position])
          |> Map.merge(%{proof: proof, tests: Enum.map(tests, &test/1)})
        end)
    }
  end

  @scenario_fields [:id, :spec_id, :feature, :position, :text, :given, :when, :then, :question]

  defp scenario(scenario), do: Map.take(scenario, @scenario_fields)

  defp test(test),
    do: Map.take(test, [:id, :name, :pipeline, :pipeline_id, :enabled, :outcome, :why, :ran_at])

  # A link as a spec lists it; `exists` false once the object is gone.
  defp linked(%{kind: :system} = link),
    do: %{id: link.id, name: link.name, role: link.role, exists: link.exists?}

  defp linked(link), do: %{id: link.id, name: link.name, exists: link.exists?}

  defp link(link) do
    %{
      linked: true,
      spec_id: link.spec_id,
      kind: link.kind,
      id: link.target_id,
      name: link.target_name,
      role: link.role
    }
  end
end
