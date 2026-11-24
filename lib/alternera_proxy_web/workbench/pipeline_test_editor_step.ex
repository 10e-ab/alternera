defmodule AlterneraProxyWeb.Workbench.PipelineTestEditorStep do
  @moduledoc """
  What a test holds of one step of the flow, in the flow's sidebar
  (`PipelineTestEditor` with a `section`): its Mock where it can be mocked
  (a Request step's call answers or the Upstream's answer) and its Spy, which
  watches the step without changing the run: Called, and Input and Output
  (`step_input`, `step_output`, `Assertions.StepSpyAssertion`), each row
  showing what the latest run recorded there. On the Upstream, what the step
  received is the request sent, which the whole-test assertions check.

  Other assertions keeps what is neither: a Step result (stored as
  `step_summary`) picks what the step recorded beyond its message
  (`AssertionSuggestions.fields/2`). An `Outcome` (`step_outcome`) can no
  longer be added, Called saying whether a step ran; a saved one still runs,
  and shows here with its delete.

  Each row shows how the latest run left it, in words. `read_only` draws
  the same thing to look at, in the flow's Tests tab outside test edit mode.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Testing.Assertions.StepOutcomeAssertion
  alias AlterneraProxy.Testing.Assertions.StepRuns
  alias AlterneraProxy.Testing.AssertionSuggestions, as: Suggestions
  alias AlterneraProxy.Testing.PipelineTestDraft
  alias AlterneraProxyWeb.Components.AssertionBuilder
  alias AlterneraProxyWeb.Components.AssertionDiff
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.Tests.BodyPathSuggestions
  alias AlterneraProxyWeb.Workbench.PipelineTestEditorView, as: View

  @called_operators [{"exactly", "exactly"}, {"at least", "at_least"}, {"never", "never"}]
  @summary_operators [{"equals", "equals"}, {"contains", "contains"}, {"exists", "exists"}]
  @outcome_operators [{"is", "equals"}, {"is not", "not_equals"}]
  @text_operators [{"equals", "equals"}, {"contains", "contains"}]

  @spy_operators [
    {"equals", "equals"},
    {"contains", "contains"},
    {"exists", "exists"},
    {"matches", "matches"}
  ]
  @spy_types [{"Input", "step_input"}, {"Output", "step_output"}]
  @spy_targets [
    {"Request",
     [
       {"Request method", "method"},
       {"Request URL", "url"},
       {"Request header", "header"},
       {"Request body", "body"},
       {"Request JSON body", "json"}
     ]},
    {"Response",
     [
       {"Response status", "status"},
       {"Response header", "header"},
       {"Response body", "body"},
       {"Response JSON body", "json"}
     ]}
  ]
  @result_type {"Step result", "step_summary"}
  @upstream_types [
    {"Request URL", "request_url"},
    {"Request method", "request_method"},
    {"Request header", "request_header"},
    {"Request body", "request_body"}
  ]

  attr :section, :map, required: true, doc: "`FlowTestEditing.section/1`'s step"
  attr :draft, :map, required: true
  attr :results, :map, required: true, doc: "`Compare.results/1`: each assertion's by its id"
  attr :fields, :any, required: true, doc: "`StepRuns.fields/2`: nil before a run, or masked"
  attr :completions, :map, default: %{}, doc: "`AssertionSuggestions.completions/1`"
  attr :known, :map, default: %{}, doc: "`AssertionSuggestions.data/1`"
  attr :suggested, :list, default: []
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true
  attr :mock, :boolean, default: true, doc: "false where the test's answers are drawn beside it"

  def step(assigns) do
    %{section: section, draft: draft} = assigns

    own = PipelineTestDraft.step_assertions(draft, section.pipeline_id, section.step_id)
    called = Enum.filter(own, &(&1["type"] == "step_called"))
    spy = Enum.filter(own, &(&1["type"] in ["step_input", "step_output"]))
    others = Enum.reject(own, &(&1["type"] in ["step_called", "step_input", "step_output"]))
    others = if section.upstream?, do: PipelineTestDraft.upstream_assertions(draft), else: others

    assigns =
      assign(assigns,
        called: called,
        spy: spy,
        others: others,
        stubs: stubs(section, draft),
        mock?: assigns.mock and (section.upstream? or section.plugin == "request"),
        types: types(section, assigns.fields)
      )

    ~H"""
    <div class="space-y-4">
      <View.suggestions
        :if={not @read_only}
        suggested={@suggested}
        target={@target}
        dom_prefix={@dom_prefix}
      />
      <section :if={@mock?} id={@dom_prefix <> "pte-step-mock"}>
        <h4 class="alternera-flow-details-heading">Mock</h4>
        <View.answers_tab
          draft={@draft}
          only={Enum.map(@stubs, & &1["key"])}
          steps={[]}
          read_only={@read_only}
          target={@target}
          dom_prefix={@dom_prefix}
        />
        <button
          :if={not @read_only and (not @section.upstream? or @stubs == [])}
          type="button"
          id={@dom_prefix <> "pte-step-add-answer"}
          phx-click="add_step_answer"
          phx-target={@target}
          class="alternera-btn alternera-btn-outline alternera-btn-xs mt-2"
        >
          {if @section.upstream?, do: "Add upstream answer", else: "Add call answer"}
        </button>
      </section>
      <.form
        for={%{}}
        id={@dom_prefix <> "pte-step-form"}
        phx-change="step_assertions_change"
        phx-submit="noop"
        phx-target={@target}
        class="space-y-4"
      >
        <fieldset
          id={@dom_prefix <> "pte-step-fields"}
          disabled={@read_only}
          class="min-w-0 space-y-4"
        >
          <section id={@dom_prefix <> "pte-step-called"}>
            <h4 class="alternera-flow-details-heading">Spy</h4>
            <p
              :if={@called == [] and @spy == [] and @read_only}
              class="text-xs text-gray-600 dark:text-gray-300"
            >
              None.
            </p>
            <.row
              :for={assertion <- @called}
              assertion={assertion}
              result={@results[assertion["id"]]}
              read_only={@read_only}
              target={@target}
              dom_prefix={@dom_prefix}
            />
            <button
              :if={@called == [] and not @read_only}
              type="button"
              id={@dom_prefix <> "pte-step-add-called"}
              phx-click="add_step_assertion"
              phx-value-type="step_called"
              phx-target={@target}
              class="alternera-btn alternera-btn-outline alternera-btn-xs"
            >
              Add Called
            </button>
            <.spy_row
              :for={assertion <- @spy}
              assertion={assertion}
              result={@results[assertion["id"]]}
              index={top_index(@draft, assertion)}
              known={@known}
              read_only={@read_only}
              target={@target}
              dom_prefix={@dom_prefix}
            />
            <div :if={not @read_only and not @section.upstream?} class="mt-2 flex flex-wrap gap-2">
              <.add_button
                :for={{label, type} <- spy_types()}
                label={label}
                type={type}
                target={@target}
                dom_prefix={@dom_prefix}
              />
            </div>
          </section>
          <section
            :if={@others != [] or (@types != [] and not @read_only)}
            id={@dom_prefix <> "pte-step-assertions"}
          >
            <h4 class="alternera-flow-details-heading">
              {if @section.upstream?, do: "Assertions on the request sent", else: "Other assertions"}
            </h4>
            <.row
              :for={assertion <- @others}
              assertion={assertion}
              result={@results[assertion["id"]]}
              fields={@fields}
              completions={@completions}
              read_only={@read_only}
              target={@target}
              dom_prefix={@dom_prefix}
            />
            <div :if={not @read_only} class="flex flex-wrap gap-2">
              <.add_button
                :for={{label, type} <- @types}
                label={label}
                type={type}
                target={@target}
                dom_prefix={@dom_prefix}
              />
            </div>
          </section>
        </fieldset>
      </.form>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :type, :string, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  defp add_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@dom_prefix <> "pte-step-add-" <> @type}
      phx-click="add_step_assertion"
      phx-value-type={@type}
      phx-target={@target}
      class="alternera-btn alternera-btn-outline alternera-btn-xs"
    >
      <.icon name="hero-plus" class="w-3 h-3 mr-1" /> {@label}
    </button>
    """
  end

  defp spy_types, do: @spy_types

  # Where the row sits in the expectations, as `AssertionBuilder`'s events name it.
  defp top_index(draft, assertion),
    do: Enum.find_index(draft["expectations"]["assertions"], &(&1["id"] == assertion["id"]))

  # What a step can be asserted on beyond its Spy. A run that recorded nothing
  # else of the step leaves Step result out; before a run it may still be
  # typed by hand.
  defp types(%{upstream?: true}, _fields), do: @upstream_types
  defp types(_section, []), do: []
  defp types(_section, _fields), do: [@result_type]

  # A step's answers: the Upstream's, or a Request step's calls in order.
  defp stubs(%{upstream?: true}, draft),
    do: Enum.filter(draft["stubs"] || [], &(&1["kind"] == "upstream"))

  defp stubs(section, draft) do
    (draft["stubs"] || [])
    |> Enum.filter(fn stub ->
      stub["kind"] == "call" and stub["pipeline_id"] == section.pipeline_id and
        stub["step_id"] == section.step_id
    end)
    |> Enum.sort_by(& &1["ordinal"])
  end

  attr :assertion, :map, required: true
  attr :result, :map, default: nil
  attr :fields, :any, default: nil
  attr :completions, :map, default: %{}
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  defp row(assigns) do
    id = assigns.assertion["id"]

    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "pte-assertion-#{id}",
        name: "assertions[#{id}]",
        type: assigns.assertion["type"]
      )

    ~H"""
    <.fold_row
      id={@id}
      open={AssertionBuilder.fold_open?(@assertion, @result)}
      label={label(@type)}
      detail={AssertionBuilder.row_summary(@assertion)}
    >
      <:trailing>
        <.result_pill result={@result} id={@id <> "-result"} />
        <.remove_button
          id={@id <> "-remove"}
          assertion={@assertion}
          label={label(@type)}
          target={@target}
          read_only={@read_only}
        />
      </:trailing>
      <div class="space-y-2">
        <.result_field
          :if={@type == "step_summary"}
          assertion={@assertion}
          fields={@fields}
          id={@id <> "-field"}
          name={@name <> "[field]"}
        />
        <.suggest_input
          :if={@type == "request_header"}
          id={@id <> "-header"}
          name={@name <> "[header_name]"}
          value={@assertion["header_name"]}
          suggestions={@completions[:request_header_names]}
          placeholder="Header name"
          phx-debounce="300"
          class="alternera-input-sm w-full font-mono"
        />
        <div class="flex items-center gap-2">
          <select
            id={@id <> "-operator"}
            name={@name <> "[operator]"}
            aria-label="Check"
            class="alternera-input-sm w-28"
          >
            <option
              :for={{text, value} <- operators(@type)}
              value={value}
              selected={@assertion["operator"] == value}
            >
              {text}
            </option>
          </select>
          <.value_input
            assertion={@assertion}
            type={@type}
            id={@id <> "-value"}
            name={@name <> "[value]"}
            suggestions={value_suggestions(@assertion, @fields, @completions)}
          />
        </div>
        <p
          :if={@result && not @result.passed && @result[:reason]}
          id={@id <> "-reason"}
          class="break-words text-xs text-gray-600 dark:text-gray-300"
        >
          {@result.reason}
        </p>
      </div>
    </.fold_row>
    """
  end

  # An Input or Output of the Spy: which part of the message, what to check,
  # and what the latest run recorded there. The whole body is a test's body
  # assertion; JSON body is one key or field of it.
  attr :assertion, :map, required: true
  attr :result, :map, default: nil
  attr :index, :integer, required: true
  attr :known, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  defp spy_row(assigns) do
    %{assertion: assertion, dom_prefix: prefix} = assigns
    id = assertion["id"]
    recorded = Suggestions.spy_recorded(assertion, assigns.known)

    assigns =
      assign(assigns,
        id: prefix <> "pte-assertion-#{id}",
        name: "assertions[#{id}]",
        word: label(assertion["type"]),
        chosen: "#{assertion["side"]}:#{assertion["part"]}",
        recorded: recorded,
        mismatch: result_mismatch(assigns.result, assertion, assigns.known),
        body_paths: BodyPathSuggestions.paths(recorded),
        completions: Suggestions.spy_completions(assertion, assigns.known)
      )

    ~H"""
    <.fold_row
      id={@id}
      open={AssertionBuilder.fold_open?(@assertion, @result)}
      label={@word}
      detail={spy_summary(@assertion)}
      data-spy={@assertion["type"]}
    >
      <:trailing>
        <.result_pill result={@result} id={@id <> "-result"} />
        <.remove_button
          id={@id <> "-remove"}
          assertion={@assertion}
          label={@word}
          target={@target}
          read_only={@read_only}
        />
      </:trailing>
      <div class="space-y-2">
        <select
          id={@id <> "-target"}
          name={@name <> "[target]"}
          aria-label="What to look at"
          class="alternera-input-sm w-full"
        >
          <optgroup :for={{group, parts} <- spy_targets()} label={group}>
            <option
              :for={{text, part} <- parts}
              value={String.downcase(group) <> ":" <> part}
              selected={@chosen == String.downcase(group) <> ":" <> part}
            >
              {text}
            </option>
          </optgroup>
        </select>
        <.suggest_input
          :if={@assertion["part"] == "header"}
          id={@id <> "-header"}
          name={@name <> "[header_name]"}
          value={@assertion["header_name"]}
          suggestions={@completions.header_names}
          placeholder="Header name"
          phx-debounce="300"
          class="alternera-input-sm w-full font-mono"
        />
        <.suggest_input
          :if={@assertion["part"] == "json"}
          id={@id <> "-path"}
          name={@name <> "[path]"}
          value={@assertion["path"]}
          suggestions={@completions.paths}
          placeholder="Key or field, as a JSON path: $.user.email"
          phx-debounce="300"
          class="alternera-input-sm w-full font-mono"
        />
        <div :if={@assertion["part"] == "body"} class="space-y-2">
          <select
            id={@id <> "-operator"}
            name={@name <> "[operator]"}
            aria-label="Check"
            class="alternera-input-sm w-full"
          >
            <option
              :for={value <- AssertionBuilder.get_operators_for_type("request_body")}
              value={value}
              selected={@assertion["operator"] == value}
            >
              {AssertionBuilder.format_operator_label(value)}
            </option>
          </select>
          <AssertionBuilder.response_body_inputs
            path=""
            index={@index}
            operator={@assertion["operator"]}
            value={@assertion["value"]}
            normalize_json={Map.get(@assertion, "normalize_json", false)}
            ignore_fields={Map.get(@assertion, "ignore_fields", "")}
            json_path={Map.get(@assertion, "path", "")}
            schema={Map.get(@assertion, "schema")}
            target={@target}
            body_paths={@body_paths}
            dom_prefix={@id <> "-"}
            carrier={@assertion["side"]}
          />
        </div>
        <div :if={@assertion["part"] != "body"} class="flex items-center gap-2">
          <select
            id={@id <> "-operator"}
            name={@name <> "[operator]"}
            aria-label="Check"
            class="alternera-input-sm w-28"
          >
            <option
              :for={{text, value} <- spy_operators()}
              value={value}
              selected={@assertion["operator"] == value}
            >
              {text}
            </option>
          </select>
          <.suggest_input
            :if={@assertion["operator"] != "exists"}
            id={@id <> "-value"}
            name={@name <> "[value]"}
            value={@assertion["value"]}
            suggestions={@completions.values}
            placeholder="Expected"
            phx-debounce="300"
            wrapper_class="min-w-0 flex-1"
            class="alternera-input-sm w-full font-mono"
          />
        </div>
        <p
          :if={@recorded}
          id={@id <> "-recorded"}
          class="break-words text-xs text-gray-600 dark:text-gray-300"
        >
          Recorded: <span class="font-mono">{String.slice(@recorded, 0, 200)}</span>
        </p>
        <p
          :if={@result && not @result.passed && @result[:reason]}
          id={@id <> "-reason"}
          class="break-words text-xs text-gray-600 dark:text-gray-300"
        >
          {@result.reason}
        </p>
        <AssertionDiff.assertion_mismatch
          :if={@mismatch}
          id={@id}
          mismatch={@mismatch}
          assertion_id={@assertion["id"]}
          read_only={@read_only}
          fix={@result && @result[:fix]}
          target={@target}
        />
      </div>
    </.fold_row>
    """
  end

  defp spy_summary(assertion) do
    part = if assertion["part"] == "json", do: "JSON body", else: assertion["part"]
    "#{assertion["side"]} #{part} #{AssertionBuilder.row_summary(assertion)}"
  end

  defp result_mismatch(%{passed: false}, assertion, known),
    do: Suggestions.spy_mismatch(assertion, known)

  defp result_mismatch(_result, _assertion, _known), do: nil

  defp spy_targets, do: @spy_targets
  defp spy_operators, do: @spy_operators

  attr :result, :map, default: nil
  attr :id, :string, required: true

  defp result_pill(assigns) do
    ~H"""
    <span
      :if={@result}
      id={@id}
      class={[
        "alternera-pill",
        TestsPanel.outcome_pill(if(@result.passed, do: :passed, else: :failed))
      ]}
    >
      {if @result.passed, do: "Passed", else: "Failed"}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :assertion, :map, required: true
  attr :label, :string, required: true
  attr :target, :any, required: true
  attr :read_only, :boolean, required: true

  defp remove_button(assigns) do
    ~H"""
    <button
      :if={not @read_only}
      type="button"
      id={@id}
      phx-click="remove_step_assertion"
      phx-value-id={@assertion["id"]}
      phx-target={@target}
      aria-label={"Remove the #{@label} assertion"}
      class="alternera-icon-btn"
    >
      <.icon name="hero-trash" class="w-3.5 h-3.5" />
    </button>
    """
  end

  # What a Step result looks at: a choice among what the latest run recorded,
  # each with the value it had. Typed by hand only with no run to choose from.
  attr :assertion, :map, required: true
  attr :fields, :any, required: true
  attr :id, :string, required: true
  attr :name, :string, required: true

  defp result_field(%{fields: [_ | _]} = assigns) do
    current = assigns.assertion["field"] || ""
    known? = Enum.any?(assigns.fields, &(&1.field == current))
    assigns = assign(assigns, current: current, known?: known?)

    ~H"""
    <select
      id={@id}
      name={@name}
      aria-label="What the step recorded"
      class="alternera-input-sm w-full"
    >
      <option :if={not @known?} value={@current} selected>{StepRuns.label(@current)}</option>
      <option :for={field <- @fields} value={field.field} selected={field.field == @current}>
        {field.label}{if field.value != "", do: " — " <> String.slice(field.value, 0, 60)}
      </option>
    </select>
    """
  end

  defp result_field(assigns) do
    ~H"""
    <input
      type="text"
      id={@id}
      name={@name}
      value={@assertion["field"]}
      aria-label="What the step recorded"
      placeholder="Run the test to choose from what the step recorded"
      phx-debounce="300"
      class="alternera-input-sm w-full font-mono"
    />
    """
  end

  attr :assertion, :map, required: true
  attr :type, :string, required: true
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :suggestions, :list, default: []

  defp value_input(%{type: "step_outcome"} = assigns) do
    assigns = assign(assigns, :outcomes, StepOutcomeAssertion.outcomes() ++ ["not run"])

    ~H"""
    <select id={@id} name={@name} aria-label="Outcome" class="alternera-input-sm min-w-0 flex-1">
      <option :for={outcome <- @outcomes} value={outcome} selected={@assertion["value"] == outcome}>
        {outcome}
      </option>
    </select>
    """
  end

  defp value_input(%{type: "step_called", assertion: %{"operator" => "never"}} = assigns),
    do: ~H""

  defp value_input(%{type: "step_summary", assertion: %{"operator" => "exists"}} = assigns),
    do: ~H""

  defp value_input(%{type: "step_called"} = assigns) do
    ~H"""
    <input
      type="number"
      min="0"
      id={@id}
      name={@name}
      value={@assertion["value"]}
      aria-label="Times"
      phx-debounce="300"
      class="alternera-input-sm w-20"
    />
    <span class="text-xs text-gray-600 dark:text-gray-300">times</span>
    """
  end

  defp value_input(assigns) do
    ~H"""
    <.suggest_input
      id={@id}
      name={@name}
      value={@assertion["value"]}
      suggestions={@suggestions}
      placeholder="Expected"
      phx-debounce="300"
      wrapper_class="min-w-0 flex-1"
      class="alternera-input-sm w-full font-mono"
    />
    """
  end

  # What was recorded for this row's field.
  defp value_suggestions(%{"type" => "step_summary"} = assertion, [_ | _] = fields, _completions) do
    for field <- fields, field.field == assertion["field"], do: field.value
  end

  defp value_suggestions(%{"type" => "request_url"}, _fields, completions),
    do: completions[:request_urls] || []

  defp value_suggestions(%{"type" => "request_header"} = assertion, _fields, completions),
    do: get_in(completions, [:request_header_values, assertion["header_name"]]) || []

  defp value_suggestions(_assertion, _fields, _completions), do: []

  defp operators("step_called"), do: @called_operators
  defp operators("step_outcome"), do: @outcome_operators
  defp operators("step_summary"), do: @summary_operators
  defp operators("request_method"), do: [{"equals", "equals"}]
  defp operators(_request), do: @text_operators

  defp label("step_called"), do: "Called"
  defp label("step_outcome"), do: "Outcome"
  defp label("step_summary"), do: "Step result"
  defp label("step_input"), do: "Input"
  defp label("step_output"), do: "Output"
  defp label("request_method"), do: "Request method"
  defp label("request_url"), do: "Request URL"
  defp label("request_header"), do: "Request header"
  defp label("request_body"), do: "Request body"
  defp label(type), do: type
end
