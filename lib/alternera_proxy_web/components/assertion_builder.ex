defmodule AlterneraProxyWeb.Components.AssertionBuilder do
  @moduledoc """
  Assertion builder component for creating test assertions.

  Provides a visual interface for building complex assertions with:
  - Multiple assertions with type/operator/value selectors
  - AND/OR combinators
  - NOT operators on groups
  - Nested groups for complex logic
  - Dynamic add/remove assertions and groups

  Similar to AdvancedSearch but adapted for assertion validation.
  """

  use Phoenix.Component
  import AlterneraProxyWeb.Components.Disclosure, only: [fold_row: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Testing.Assertions.CallOutcomeAssertion
  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxy.Testing.Assertions.StepRuns
  alias AlterneraProxy.Testing.AssertionSchemas
  import AlterneraProxyWeb.Components.HttpMethodSelect, only: [http_method_select: 1]

  alias AlterneraProxy.Testing.TestMasking
  alias AlterneraProxyWeb.Components.AssertionDiff
  alias AlterneraProxyWeb.Components.MaskedValue

  @doc """
  Renders the assertion builder.

  ## Attributes

    * `assertions` - The assertions structure map (required)
    * `target` - The LiveComponent target for event routing (required)
    * `path` - The path to this group in the structure (default: "")
    * `depth` - Current nesting depth (default: 0)
    * `masking` - The form's masking state
      (`AlterneraProxyWeb.Components.MaskedValue`). With one, the value of an
      assertion on a header or query param the tenant masks is shown as the
      mask token until the row is opened; its ref is
      `"assertion:<path>:<index>"`. Without one nothing is masked, so a
      caller that renders stored values passes it.

  ## Examples

      <.assertion_builder assertions={@assertions} target={@myself} />

  """
  attr :assertions, :map, required: true
  attr :target, :any, required: true
  attr :path, :string, default: ""
  attr :depth, :integer, default: 0
  attr :assertion_types, :list, default: nil
  attr :exchange_data, :map, default: %{}
  attr :masking, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"
  attr :results, :map, default: %{}, doc: "a run's results by assertion id, shown in words"
  attr :compact, :boolean, default: false, doc: "each row one line that opens, for a sidebar"

  attr :opened, :list,
    default: [],
    doc: "ids of rows a compact list starts open, such as one just added"

  def assertion_builder(assigns) do
    # Ensure all attributes are properly set with defaults
    assigns =
      assigns
      |> assign_new(:path, fn -> "" end)
      |> assign_new(:depth, fn -> 0 end)
      |> assign_new(:target, fn -> nil end)
      |> assign_new(:assertion_types, fn -> nil end)
      |> assign_new(:exchange_data, fn -> %{} end)

    ~H"""
    <div class={["assertion-builder", not @compact && "alternera-card p-4"]}>
      <.assertion_group
        assertions={@assertions}
        target={@target}
        path={@path}
        depth={@depth}
        assertion_types={@assertion_types}
        exchange_data={@exchange_data}
        masking={@masking}
        dom_prefix={@dom_prefix}
        results={@results}
        compact={@compact}
        opened={@opened}
      />
    </div>
    """
  end

  @doc """
  Renders an assertion group with combinator toggle, assertions, and nested groups.
  """
  attr :assertions, :map, required: true
  attr :target, :any, required: true
  attr :path, :string, required: true
  attr :depth, :integer, default: 0
  attr :assertion_types, :list, default: nil
  attr :exchange_data, :map, default: %{}
  attr :masking, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"
  attr :results, :map, default: %{}
  attr :compact, :boolean, default: false
  attr :opened, :list, default: []

  def assertion_group(assigns) do
    assertions = Map.get(assigns.assertions, "assertions", [])

    assigns =
      assigns
      |> assign(:combinator, Map.get(assigns.assertions, "combinator", "and"))
      |> assign(:not_flag, Map.get(assigns.assertions, "not", false))
      |> assign(:enabled, Map.get(assigns.assertions, "enabled", true))
      |> assign(:assertion_list, assertions)
      |> assign(:groups, Map.get(assigns.assertions, "groups", []))
      |> assign(:is_root, assigns.depth == 0)

    ~H"""
    <div
      class={[
        "assertion-group rounded-lg transition-opacity",
        not @compact && "p-4",
        @depth > 0 && "mt-3 border-l-4 max-w-fit",
        @enabled && @combinator == "and" && @depth > 0 &&
          "border-blue-400 bg-blue-50 dark:bg-blue-900/20",
        @enabled && @combinator == "or" && @depth > 0 &&
          "border-green-400 bg-green-50 dark:bg-green-900/20",
        !@enabled && @depth > 0 && "border-gray-400 bg-gray-100 dark:bg-gray-900/40 opacity-60",
        @is_root && not @compact && "border border-gray-200 dark:border-gray-700"
      ]}
      id={"#{@dom_prefix}assertion-group-#{@path}"}
    >
      <%!-- Group header with enable/disable, combinator toggle and NOT toggle --%>
      <div class={["flex items-center gap-3", if(@compact, do: "mb-1", else: "mb-3")]}>
        <%!-- Enable/disable checkbox (not for root) --%>
        <label
          :if={!@is_root}
          class="flex items-center cursor-pointer"
          title={if @enabled, do: "Disable this group", else: "Enable this group"}
        >
          <input
            type="checkbox"
            checked={@enabled}
            phx-click="toggle_assertion_group_enabled"
            phx-value-path={@path}
            phx-target={@target}
            aria-label={if @enabled, do: "Disable this group", else: "Enable this group"}
            class="alternera-check"
          />
        </label>

        <%!-- Combinator toggle (AND/OR) --%>
        <div class="flex items-center gap-2">
          <button
            type="button"
            phx-click="toggle_assertion_combinator"
            phx-value-path={@path}
            phx-target={@target}
            class={[
              "px-2 py-1 text-xs font-semibold rounded transition-all duration-150",
              @combinator == "and" &&
                "bg-blue-600 text-white hover:bg-blue-700",
              @combinator == "or" && "bg-green-700 text-white hover:bg-green-800"
            ]}
          >
            {String.upcase(@combinator)}
          </button>

          <%!-- NOT toggle button --%>
          <button
            type="button"
            phx-click="toggle_assertion_group_not"
            phx-value-path={@path}
            phx-target={@target}
            class={[
              "px-2 py-1 text-xs font-semibold rounded transition-all duration-150",
              @not_flag && "bg-red-600 text-white shadow-sm",
              !@not_flag &&
                "bg-gray-200 text-gray-600 hover:bg-gray-300 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
            ]}
            title={
              if @not_flag,
                do: "Click to remove NOT (negate group)",
                else: "Click to add NOT (negate entire group)"
            }
          >
            NOT
          </button>
        </div>

        <%!-- Remove group button (not for root) --%>
        <button
          :if={!@is_root}
          type="button"
          phx-click="remove_assertion_group"
          phx-value-path={@path}
          phx-target={@target}
          class="ml-auto inline-flex items-center gap-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 text-sm font-medium"
          title="Remove group"
          aria-label="Remove group"
        >
          <.icon name="hero-trash" class="w-4 h-4" /> Remove Group
        </button>
      </div>

      <%!-- Assertions list --%>
      <div class={[not @compact && "space-y-2"]} id={"#{@dom_prefix}assertions-#{@path}"}>
        <.assertion_row
          :for={{assertion, idx} <- Enum.with_index(@assertion_list)}
          assertion={assertion}
          path={@path}
          index={idx}
          target={@target}
          assertion_types={@assertion_types}
          exchange_data={@exchange_data}
          masking={@masking}
          dom_prefix={@dom_prefix}
          results={@results}
          compact={@compact}
          opened={@opened}
        />
      </div>

      <%!-- Nested groups --%>
      <div :if={@groups != []} class="mt-3">
        <.assertion_group
          :for={{group, idx} <- Enum.with_index(@groups)}
          assertions={group}
          target={@target}
          path={build_group_path(@path, idx)}
          depth={@depth + 1}
          assertion_types={@assertion_types}
          exchange_data={@exchange_data}
          masking={@masking}
          dom_prefix={@dom_prefix}
          results={@results}
          compact={@compact}
          opened={@opened}
        />
      </div>

      <%!-- Add assertion/group buttons --%>
      <div class="flex gap-2 mt-3">
        <button
          type="button"
          phx-click="add_assertion"
          phx-value-path={@path}
          phx-target={@target}
          class="px-3 py-1.5 text-sm bg-gray-100 hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600 text-gray-900 dark:text-gray-100 rounded-md font-medium transition-colors"
        >
          + Add Assertion
        </button>
        <button
          type="button"
          phx-click="add_assertion_group"
          phx-value-path={@path}
          phx-target={@target}
          class="px-3 py-1.5 text-sm bg-gray-100 hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600 text-gray-900 dark:text-gray-100 rounded-md font-medium transition-colors"
        >
          + Add Group
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a single assertion row with type/operator/value selectors.
  """
  attr :assertion, :map, required: true
  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :target, :any, required: true
  attr :assertion_types, :list, default: nil
  attr :exchange_data, :map, default: %{}
  attr :evaluation_result, :map, default: nil
  attr :masking, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"
  attr :results, :map, default: %{}
  attr :compact, :boolean, default: false
  attr :opened, :list, default: []

  def assertion_row(%{compact: true} = assigns) do
    assertion = assigns.assertion
    types = assigns.assertion_types || []
    type = assertion["type"]
    result = Map.get(assigns.results, assertion["id"])

    assigns =
      assign(assigns,
        label: row_label(type, types),
        run_result: result,
        # Keyed by the assertion's id, not its place: `open` counts only when
        # the fold is first drawn, so a fold that a row at another place had
        # drawn would keep that row's state, and a row just added (`opened`)
        # at a place drawn before would stay shut.
        fold_id:
          "#{assigns.dom_prefix}assertion-fold-" <>
            (assertion["id"] || "#{assigns.path}-#{assigns.index}"),
        masked?:
          value_state(
            assigns.masking,
            assertion,
            "assertion:#{assigns.path}:#{assigns.index}"
          ) == :masked
      )

    ~H"""
    <.fold_row
      id={@fold_id}
      open={fold_open?(@assertion, @run_result) or @assertion["id"] in @opened}
      label={@label}
      detail={row_summary(@assertion, @masked?)}
    >
      <:trailing>
        <span
          :if={@run_result}
          id={"#{@dom_prefix}assertion-#{@path}-#{@index}-result"}
          class={["alternera-pill", run_pill(@run_result)]}
        >
          {if @run_result.passed, do: "Passed", else: "Failed"}
        </span>
      </:trailing>
      {assertion_fields(assigns)}
    </.fold_row>
    """
  end

  def assertion_row(assigns), do: assertion_fields(assigns)

  defp row_label(type, types) do
    if step_assertion?(type),
      do: step_label(type),
      else: Enum.find_value(types, type, fn {label, value} -> value == type && label end)
  end

  @doc """
  Whether a row of a compact list starts open: one that failed, or that still
  waits for its value. A row the list is told to open (`opened`, one just
  added) starts open too.
  """
  @spec fold_open?(map(), map() | nil) :: boolean()
  def fold_open?(assertion, result) do
    match?(%{passed: false}, result) or
      (assertion["type"] != "answered_by" and assertion["value"] in [nil, ""] and
         assertion["operator"] not in ["exists", "not_exists", "is_empty", "not_empty"] and
         assertion["operator"] != "never")
  end

  @doc "What a row checks, on one line: its header or path, operator and value."
  @spec row_summary(map(), boolean()) :: String.t()
  def row_summary(assertion, masked? \\ false) do
    value = if masked?, do: nil, else: summary_of(assertion)

    [
      present(assertion["header_name"]) || present(assertion["path"]),
      assertion["operator"] && String.replace(assertion["operator"], "_", " "),
      summary_value(value)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp summary_of(%{"type" => "answered_by"} = assertion), do: answered_by_text(assertion)

  defp summary_of(%{"type" => "call_outcome", "value" => "failed"} = assertion) do
    case assertion["error_type"] do
      type when is_binary(type) and type != "" -> "failed (#{type})"
      _any -> "failed"
    end
  end

  defp summary_of(assertion), do: assertion["value"]

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: value

  defp summary_value(value) when value in [nil, ""], do: nil
  defp summary_value(value), do: value |> structured_text() |> String.slice(0, 120)

  defp run_pill(%{passed: true}), do: "alternera-pill-sky"
  defp run_pill(_failed), do: "alternera-pill-orange"

  defp assertion_fields(assigns) do
    # Evaluate the assertion against exchange_data if available
    evaluation_result = evaluate_assertion_live(assigns.assertion, assigns.exchange_data)
    value_ref = "assertion:#{assigns.path}:#{assigns.index}"

    assigns =
      assigns
      |> assign(:value_ref, value_ref)
      |> assign(:value_state, value_state(assigns.masking, assigns.assertion, value_ref))
      |> assign(:assertion_type, Map.get(assigns.assertion, "type", "response_time"))
      |> assign(:operator, Map.get(assigns.assertion, "operator", "less_than"))
      |> assign(:value, Map.get(assigns.assertion, "value", ""))
      |> assign(:header_name, Map.get(assigns.assertion, "header_name", ""))
      |> assign(:description, Map.get(assigns.assertion, "description", ""))
      |> assign(:enabled, Map.get(assigns.assertion, "enabled", true))
      |> assign(:evaluation_result, evaluation_result)
      |> assign(:run_result, Map.get(assigns.results, assigns.assertion["id"]))

    # Get available operators for this assertion type
    operators = get_operators_for_type(assigns.assertion_type)

    # Use custom assertion types if provided, otherwise use defaults
    types =
      assigns.assertion_types ||
        [
          {"Response Time", "response_time"},
          {"Status Code", "status_code"},
          {"Response Header", "response_header"},
          {"Response Body", "response_body"}
        ]

    assigns =
      assigns
      |> assign(:available_operators, operators)
      |> assign(:types, types)

    ~H"""
    <div
      class={[
        "assertion-row flex flex-col gap-2 transition-colors",
        not @compact && "p-3 rounded-md border",
        @enabled && not @compact &&
          "bg-white dark:bg-gray-800 border-gray-200 dark:border-gray-700 hover:border-gray-300 dark:hover:border-gray-600",
        !@enabled && not @compact &&
          "bg-gray-100 dark:bg-gray-900 border-gray-300 dark:border-gray-800",
        !@enabled && "opacity-60"
      ]}
      id={"#{@dom_prefix}assertion-#{@path}-#{@index}"}
    >
      <p
        :if={@run_result && (not @compact or !@run_result.passed)}
        id={"#{@dom_prefix}assertion-#{@path}-#{@index}-#{if @compact, do: "reason", else: "result"}"}
      >
        <span :if={not @compact} class={["alternera-pill", run_pill(@run_result)]}>
          {if @run_result.passed, do: "Passed", else: "Failed"}
        </span>
        <span
          :if={!@run_result.passed && @run_result[:reason]}
          class="ml-1 text-xs text-gray-600 dark:text-gray-300"
        >
          {@run_result.reason}
        </span>
      </p>
      <AssertionDiff.assertion_mismatch
        :if={@run_result && @run_result[:mismatch]}
        id={"#{@dom_prefix}assertion-#{@path}-#{@index}"}
        mismatch={@run_result.mismatch}
        assertion_id={@assertion["id"]}
        read_only={@run_result.read_only}
        fix={@run_result[:fix]}
        target={@target}
      />
      <%!-- First row: Enable checkbox, Type selector, Operator selector, Remove button --%>
      <div class="flex flex-col sm:flex-row sm:flex-wrap items-stretch sm:items-center gap-2">
        <div class="flex items-center gap-2">
          <%!-- Enable/disable checkbox --%>
          <label
            class="flex items-center cursor-pointer"
            title={if @enabled, do: "Disable this assertion", else: "Enable this assertion"}
          >
            <input
              type="checkbox"
              checked={@enabled}
              phx-click="toggle_assertion_enabled"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              aria-label={if @enabled, do: "Disable this assertion", else: "Enable this assertion"}
              class="alternera-check"
            />
          </label>

          <%!-- Assertion type selector --%>
          <select
            :if={not step_assertion?(@assertion_type)}
            id={"#{@dom_prefix}assertion-type-#{@path}-#{@index}"}
            name={"assertion_type_#{@path}_#{@index}"}
            aria-label="Assertion type"
            phx-change="update_assertion_type"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="alternera-input-sm flex-1 h-9"
          >
            <option
              :for={{label, value} <- @types}
              value={value}
              selected={@assertion_type == value}
            >
              {label}
            </option>
          </select>
          <span
            :if={step_assertion?(@assertion_type)}
            class="flex-1 text-sm font-medium text-gray-700 dark:text-gray-200"
          >
            {step_label(@assertion_type)}
          </span>
        </div>

        <div class="flex items-center gap-2 sm:flex-1">
          <%!-- Operator selector --%>
          <select
            id={"#{@dom_prefix}assertion-operator-#{@path}-#{@index}"}
            name={"assertion_operator_#{@path}_#{@index}"}
            aria-label="Assertion operator"
            phx-change="update_assertion_operator"
            phx-target={@target}
            class="alternera-input-sm flex-1 h-9"
          >
            <option
              :for={op <- @available_operators}
              value={op}
              selected={op == @operator}
            >
              {format_operator_label(op)}
            </option>
          </select>

          <%!-- Live evaluation indicator --%>
          <div
            :if={@evaluation_result != nil}
            class={[
              "flex items-center gap-1 px-2 py-0.5 rounded text-xs font-medium",
              @evaluation_result.passed &&
                "alternera-pill-green",
              !@evaluation_result.passed &&
                "alternera-pill-red"
            ]}
            title={
              cond do
                @evaluation_result.passed -> "Assertion passes"
                # The reason quotes the value the assertion compares.
                @value_state == :masked -> "Assertion fails"
                true -> @evaluation_result[:reason] || "Assertion fails"
              end
            }
          >
            <svg
              :if={@evaluation_result.passed}
              class="w-3.5 h-3.5"
              fill="currentColor"
              viewBox="0 0 20 20"
            >
              <path
                fill-rule="evenodd"
                d="M16.707 5.293a1 1 0 010 1.414l-8 8a1 1 0 01-1.414 0l-4-4a1 1 0 011.414-1.414L8 12.586l7.293-7.293a1 1 0 011.414 0z"
                clip-rule="evenodd"
              />
            </svg>
            <svg
              :if={!@evaluation_result.passed}
              class="w-3.5 h-3.5"
              fill="currentColor"
              viewBox="0 0 20 20"
            >
              <path
                fill-rule="evenodd"
                d="M4.293 4.293a1 1 0 011.414 0L10 8.586l4.293-4.293a1 1 0 111.414 1.414L11.414 10l4.293 4.293a1 1 0 01-1.414 1.414L10 11.414l-4.293 4.293a1 1 0 01-1.414-1.414L8.586 10 4.293 5.707a1 1 0 010-1.414z"
                clip-rule="evenodd"
              />
            </svg>
            <span>{if @evaluation_result.passed, do: "Pass", else: "Fail"}</span>
          </div>

          <%!-- Remove button, flush right like the condition/header rows --%>
          <button
            type="button"
            phx-click="remove_assertion"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="ml-auto shrink-0 inline-flex items-center justify-center p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            title="Remove assertion"
            aria-label="Remove assertion"
          >
            <.icon name="hero-trash" class="w-4 h-4" />
          </button>
        </div>
      </div>

      <%!-- Second row: Type-specific value inputs --%>
      <div class="flex flex-col sm:flex-row sm:flex-wrap items-stretch sm:items-center gap-2 sm:ml-8">
        <%= case @assertion_type do %>
          <% "response_time" -> %>
            <.response_time_inputs path={@path} index={@index} value={@value} target={@target} />
          <% "status_code" -> %>
            <.status_code_inputs
              path={@path}
              index={@index}
              operator={@operator}
              value={@value}
              target={@target}
            />
          <% "response_header" -> %>
            <.response_header_inputs
              path={@path}
              index={@index}
              operator={@operator}
              header_name={@header_name}
              value={@value}
              target={@target}
              autocomplete_options={Map.get(@exchange_data, :response_header_names, [])}
              value_suggestions={
                get_in(@exchange_data, [:response_header_values, @header_name]) || []
              }
              masking={@masking}
              value_ref={@value_ref}
              value_state={@value_state}
              dom_prefix={@dom_prefix}
            />
          <% "response_body" -> %>
            <.response_body_inputs
              path={@path}
              index={@index}
              operator={@operator}
              value={@value}
              normalize_json={Map.get(@assertion, "normalize_json", false)}
              ignore_fields={Map.get(@assertion, "ignore_fields", "")}
              json_path={Map.get(@assertion, "path", "")}
              schema={Map.get(@assertion, "schema", nil)}
              target={@target}
              response_body={Map.get(@exchange_data, :response_body, "")}
              body_paths={Map.get(@exchange_data, :response_body_paths, %{})}
              dom_prefix={@dom_prefix}
            />
            <%!-- Request assertion types (reuse response components) --%>
          <% "request_header" -> %>
            <.response_header_inputs
              path={@path}
              index={@index}
              operator={@operator}
              header_name={@header_name}
              value={@value}
              target={@target}
              autocomplete_options={Map.get(@exchange_data, :request_header_names, [])}
              value_suggestions={get_in(@exchange_data, [:request_header_values, @header_name]) || []}
              masking={@masking}
              value_ref={@value_ref}
              value_state={@value_state}
              dom_prefix={@dom_prefix}
            />
          <% "request_body" -> %>
            <.response_body_inputs
              path={@path}
              index={@index}
              operator={@operator}
              value={@value}
              normalize_json={Map.get(@assertion, "normalize_json", false)}
              ignore_fields={Map.get(@assertion, "ignore_fields", "")}
              json_path={Map.get(@assertion, "path", "")}
              schema={Map.get(@assertion, "schema", nil)}
              target={@target}
              response_body={Map.get(@exchange_data, :request_body, "")}
              body_paths={Map.get(@exchange_data, :request_body_paths, %{})}
              dom_prefix={@dom_prefix}
            />
          <% "request_method" -> %>
            <.request_method_inputs
              path={@path}
              index={@index}
              operator={@operator}
              value={@value}
              target={@target}
            />
          <% "request_query" -> %>
            <.request_query_inputs
              path={@path}
              index={@index}
              operator={@operator}
              header_name={@header_name}
              value={@value}
              target={@target}
              autocomplete_options={Map.get(@exchange_data, :query_param_names, [])}
              masking={@masking}
              value_ref={@value_ref}
              value_state={@value_state}
              dom_prefix={@dom_prefix}
            />
            <%!-- A pipeline test's (spec 067): the URL sent upstream, who
                  answered, the store writes. The last two hold structured
                  values a run's result gives; they are shown, not typed. --%>
          <% "request_url" -> %>
            <.suggest_input
              name="value"
              id={"#{@dom_prefix}assertion-value-#{@path}-#{@index}"}
              value={if is_binary(@value), do: @value, else: ""}
              suggestions={Map.get(@exchange_data, :request_urls, [])}
              placeholder="https://api.example.com/v1/parts"
              phx-blur="update_assertion_value"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              wrapper_class="w-full"
              class="alternera-input-sm w-full h-9 font-mono"
            />
          <% "answered_by" -> %>
            <span class="text-sm text-gray-700 dark:text-gray-200">
              {answered_by_text(@assertion)}
            </span>
            <%!-- A call test's: how the call ended, and the error's type
                  when it failed (blank: any failure). --%>
          <% "call_outcome" -> %>
            <select
              name="value"
              id={"#{@dom_prefix}assertion-value-#{@path}-#{@index}"}
              aria-label="Outcome"
              phx-change="update_assertion_value"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              class="alternera-input-sm w-40 h-9"
            >
              <option
                :for={outcome <- CallOutcomeAssertion.outcomes()}
                value={outcome}
                selected={outcome == @value}
              >
                {outcome}
              </option>
            </select>
            <input
              :if={@value == "failed"}
              type="text"
              name="value"
              id={"#{@dom_prefix}assertion-error-type-#{@path}-#{@index}"}
              value={Map.get(@assertion, "error_type", "")}
              placeholder="error type, e.g. input_error (blank: any)"
              aria-label="Error type"
              phx-blur="update_assertion_error_type"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              class="alternera-input-sm flex-1 min-w-0 h-9 font-mono"
            />
          <% "call_result" -> %>
            <.response_body_inputs
              path={@path}
              index={@index}
              operator={@operator}
              value={@value}
              normalize_json={Map.get(@assertion, "normalize_json", false)}
              ignore_fields={Map.get(@assertion, "ignore_fields", "")}
              json_path={Map.get(@assertion, "path", "")}
              schema={Map.get(@assertion, "schema", nil)}
              target={@target}
              response_body={Map.get(@exchange_data, :call_result, "")}
              body_paths={%{}}
              dom_prefix={@dom_prefix}
            />
          <% "store_writes" -> %>
            <pre class="w-full text-xs font-mono whitespace-pre-wrap break-all text-gray-700 dark:text-gray-200">{structured_text(@value)}</pre>
            <%!-- Written on the flow's steps, in its sidebar: shown here, and
               saved as they are. --%>
          <% type
             when type in [
                    "step_called",
                    "step_outcome",
                    "step_summary",
                    "step_input",
                    "step_output"
                  ] -> %>
            <span class="text-sm text-gray-700 dark:text-gray-200">
              {step_text(@assertion)}
            </span>
          <% _ -> %>
            <span class="text-sm text-gray-500">Unknown assertion type</span>
        <% end %>
      </div>

      <%!-- Third row: Description --%>
      <div class="sm:ml-8">
        <input
          type="text"
          name="description"
          value={@description}
          placeholder="Description (optional)"
          phx-blur="update_assertion_description"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-full h-8"
        />
      </div>
    </div>
    """
  end

  # Who a pipeline test expects to answer or forward (`Compare.snapshot/1`'s
  # `answered_by`): the pipeline's name, else its id, and how.
  defp answered_by_text(assertion) do
    name = assertion["pipeline_name"] || assertion["pipeline_id"] || "a pipeline"

    case assertion["kind"] do
      kind when is_binary(kind) and kind != "" ->
        "Pipeline #{name} (#{String.replace(kind, "_", " ")})"

      _none ->
        "Pipeline #{name}"
    end
  end

  defp structured_text(value) when is_binary(value), do: value

  defp structured_text(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, text} -> text
      {:error, _not_json} -> inspect(value, pretty: true)
    end
  end

  # How the row's value is shown (`MaskedValue.state/5`): the value of an
  # assertion on a header or a query param follows that key's masking.
  defp value_state(nil, _assertion, _ref), do: :plain

  defp value_state(masking, assertion, ref) do
    MaskedValue.state(
      masking,
      TestMasking.keyed_kind(Map.get(assertion, "type")),
      TestMasking.entry_key(assertion),
      Map.get(assertion, "value"),
      ref
    )
  end

  # The value input of a header or query assertion: the mask token and its
  # control while the value is masked, the input otherwise, with the control
  # that closes an open row beside it.
  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true
  attr :placeholder, :string, default: "value"
  attr :masking, :map, default: nil
  attr :value_ref, :string, default: nil
  attr :value_state, :atom, default: :plain
  attr :class, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"
  attr :suggestions, :list, default: []

  defp keyed_value_input(assigns) do
    ~H"""
    <MaskedValue.masked_value
      :if={@value_state == :masked}
      id={"#{@dom_prefix}assertion-value-#{@path}-#{@index}"}
      ref={@value_ref}
      masking={@masking}
      target={@target}
      class={@class}
    />
    <div :if={@value_state != :masked} class={["flex items-center gap-1 min-w-0", @class]}>
      <.suggest_input
        name="value"
        id={"#{@dom_prefix}assertion-value-#{@path}-#{@index}"}
        value={@value}
        suggestions={@suggestions}
        wrapper_class="w-full min-w-0"
        placeholder={
          if(@value_state == :open and not @masking.permitted,
            do: "Enter a new value (stored value hidden)",
            else: @placeholder
          )
        }
        phx-blur="update_assertion_value"
        phx-value-path={@path}
        phx-value-index={@index}
        phx-target={@target}
        class={[
          "alternera-input-sm w-full min-w-0 h-9",
          @value_state == :open && "border-amber-400 dark:border-amber-500"
        ]}
      />
      <MaskedValue.open_control
        :if={@value_state == :open}
        id={"#{@dom_prefix}assertion-value-#{@path}-#{@index}"}
        ref={@value_ref}
        masking={@masking}
        target={@target}
      />
    </div>
    """
  end

  # Type-specific input components

  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true

  defp response_time_inputs(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <input
        type="number"
        name="value"
        value={@value}
        placeholder="500"
        min="1"
        phx-blur="update_assertion_value"
        phx-value-path={@path}
        phx-value-index={@index}
        phx-target={@target}
        class="alternera-input-sm w-32 h-9"
      />
      <span class="text-sm text-gray-600 dark:text-gray-300">milliseconds</span>
    </div>
    """
  end

  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :operator, :string, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true

  defp status_code_inputs(assigns) do
    ~H"""
    <%= cond do %>
      <% @operator in ["equals", "not_equals"] -> %>
        <input
          type="number"
          name="value"
          value={@value}
          placeholder="200"
          min="100"
          max="599"
          phx-blur="update_assertion_value"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-32 h-9"
        />
      <% @operator == "in_range" -> %>
        <div class="flex items-center gap-2">
          <input
            type="number"
            name="min"
            value={if is_list(@value), do: Enum.at(@value, 0), else: "200"}
            placeholder="200"
            min="100"
            max="599"
            phx-blur="update_assertion_value"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="alternera-input-sm w-24 h-9"
          />
          <span class="text-sm text-gray-600 dark:text-gray-300">to</span>
          <input
            type="number"
            name="max"
            value={if is_list(@value), do: Enum.at(@value, 1), else: "299"}
            placeholder="299"
            min="100"
            max="599"
            phx-blur="update_assertion_value"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="alternera-input-sm w-24 h-9"
          />
        </div>
      <% @operator == "one_of" -> %>
        <div class="flex items-center gap-2">
          <input
            type="text"
            name="value"
            value={if is_list(@value), do: Enum.join(@value, ","), else: @value}
            placeholder="200,201,204"
            phx-blur="update_assertion_value"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="alternera-input-sm w-48 h-9"
          />
          <span class="text-sm text-gray-600 dark:text-gray-300">(comma-separated)</span>
        </div>
      <% true -> %>
        <input
          type="number"
          name="value"
          value={@value}
          placeholder="200"
          phx-blur="update_assertion_value"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-32 h-9"
        />
    <% end %>
    """
  end

  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :operator, :string, required: true
  attr :header_name, :string, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true
  attr :autocomplete_options, :list, default: []
  attr :value_suggestions, :list, default: []
  attr :masking, :map, default: nil
  attr :value_ref, :string, default: nil
  attr :value_state, :atom, default: :plain
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp response_header_inputs(assigns) do
    assigns =
      assign(
        assigns,
        :name_id,
        "#{assigns.dom_prefix}assertion-#{assigns.path}-#{assigns.index}-header-name"
      )

    ~H"""
    <div class="w-full">
      <%= if @operator in ["exists", "not_exists"] do %>
        <%!-- Just header name for exists/not_exists --%>
        <.suggest_input
          id={@name_id}
          name="header_name"
          value={@header_name}
          suggestions={@autocomplete_options}
          placeholder="Header name"
          phx-keyup="update_assertion_header_name"
          phx-debounce="500"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-full h-9"
          wrapper_class="w-full sm:max-w-[200px]"
        />
      <% else %>
        <%!-- Key = Value pattern for other operators --%>
        <div class="flex flex-col sm:flex-row items-stretch sm:items-center gap-2">
          <.suggest_input
            id={@name_id}
            name="header_name"
            value={@header_name}
            suggestions={@autocomplete_options}
            placeholder="Header name"
            phx-keyup="update_assertion_header_name"
            phx-debounce="500"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            class="alternera-input-sm w-full h-9"
            wrapper_class="w-full sm:w-auto sm:flex-1 sm:min-w-[120px] sm:max-w-[180px]"
          />
          <span class="hidden sm:block text-gray-500 dark:text-gray-300 flex-shrink-0">=</span>
          <.keyed_value_input
            path={@path}
            index={@index}
            value={@value}
            target={@target}
            suggestions={@value_suggestions}
            placeholder={get_header_value_placeholder(@operator)}
            masking={@masking}
            value_ref={@value_ref}
            value_state={@value_state}
            class="w-full sm:w-auto sm:flex-1 sm:min-w-[120px] sm:max-w-[220px]"
            dom_prefix={@dom_prefix}
          />
        </div>
      <% end %>
    </div>
    """
  end

  # Response Body assertion inputs
  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :operator, :string, required: true
  attr :value, :any, required: true
  attr :normalize_json, :boolean, default: false
  attr :ignore_fields, :string, default: ""
  attr :json_path, :string, default: ""
  attr :schema, :any, default: nil
  attr :target, :any, required: true
  attr :response_body, :string, default: ""

  attr :body_paths, :map,
    default: %{},
    doc:
      "the body's key-paths, `%{ignore: [...], jsonpath: [...]}` (`BodyPathSuggestions.paths/1`)"

  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"
  attr :carrier, :string, default: "request", doc: "what holds the body, for the empty checks"

  def response_body_inputs(assigns) do
    ~H"""
    <%= cond do %>
      <% @operator in ["is_empty", "not_empty"] -> %>
        <span class="text-sm text-gray-500 dark:text-gray-300">
          {if @operator == "is_empty",
            do: "Passes when the #{@carrier} carries no payload.",
            else: "Passes when the #{@carrier} carries a payload."}
        </span>
      <% @operator == "equals" -> %>
        <div class="flex flex-col gap-2 w-full">
          <textarea
            name="value"
            phx-blur="update_assertion_value"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            placeholder='{"user": "john", "id": 123}'
            rows="4"
            class="alternera-input-sm w-full font-mono"
          >{if is_binary(@value), do: @value, else: (try do Jason.encode!(@value, pretty: true) rescue _ -> inspect(@value) end)}</textarea>
          <div class="flex flex-col gap-1">
            <label class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Ignore fields (optional)
            </label>
            <.suggest_input
              id={"#{@dom_prefix}assertion-#{@path}-#{@index}-ignore-fields"}
              aria-label="Ignore fields (optional)"
              name="ignore_fields"
              value={@ignore_fields}
              suggestions={Map.get(@body_paths, :ignore, [])}
              mode="list"
              placeholder="$.timestamp, $.metadata.updated_at"
              phx-blur="update_assertion_ignore_fields"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              class="alternera-input-sm w-full h-9 font-mono"
            />
            <p class="text-xs text-gray-500 dark:text-gray-300">
              Comma-separated JSONPath expressions for fields to exclude (e.g., $.timestamp, $.items[*].id)
            </p>
          </div>
          <label class="flex items-center gap-2">
            <input
              type="checkbox"
              name="normalize_json"
              checked={@normalize_json}
              phx-click="toggle_normalize_json"
              phx-value-path={@path}
              phx-value-index={@index}
              phx-target={@target}
              class="alternera-check"
            />
            <span class="text-sm text-gray-600 dark:text-gray-300">
              Normalize JSON before comparison
            </span>
          </label>
        </div>
      <% @operator in ["contains", "not_contains"] -> %>
        <textarea
          name="value"
          phx-blur="update_assertion_value"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          placeholder="text to search for"
          rows="3"
          class="alternera-input-sm w-full font-mono"
        >{if is_binary(@value), do: @value, else: (try do Jason.encode!(@value, pretty: true) rescue _ -> inspect(@value) end)}</textarea>
      <% @operator == "matches_regex" -> %>
        <input
          type="text"
          name="value"
          value={if is_binary(@value), do: @value, else: ""}
          placeholder={~S("id":\s*\d+)}
          phx-blur="update_assertion_value"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-full h-9 font-mono"
        />
      <% @operator == "json_path_equals" -> %>
        <div class="flex flex-wrap items-center gap-2">
          <.suggest_input
            id={"#{@dom_prefix}assertion-#{@path}-#{@index}-json-path"}
            name="path"
            value={@json_path}
            suggestions={Map.get(@body_paths, :jsonpath, [])}
            placeholder="$.user.email"
            phx-keyup="update_assertion_json_path"
            phx-debounce="300"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            wrapper_class="w-48"
            class="alternera-input-sm w-full h-9 font-mono"
          />
          <span class="text-gray-500 dark:text-gray-300">=</span>
          <.suggest_input
            id={"#{@dom_prefix}assertion-#{@path}-#{@index}-json-value"}
            name="value"
            value={@value}
            suggestions={get_in(@body_paths, [:values, @json_path]) || []}
            placeholder="expected value"
            phx-blur="update_assertion_value"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            wrapper_class="w-48"
            class="alternera-input-sm w-full h-9"
          />
        </div>
      <% @operator == "json_schema" -> %>
        <div class="flex flex-col gap-2 w-full">
          <label class="text-sm font-medium text-gray-700 dark:text-gray-300">
            JSON Schema Definition
          </label>
          <textarea
            aria-label="JSON Schema Definition"
            name="schema"
            phx-blur="update_assertion_schema"
            phx-value-path={@path}
            phx-value-index={@index}
            phx-target={@target}
            placeholder='{"type": "object", "properties": {"user": {"type": "string"}, "id": {"type": "integer"}}, "required": ["user", "id"]}'
            rows="6"
            class="alternera-input-sm w-full font-mono"
          >{if is_map(@schema), do: Jason.encode!(@schema, pretty: true), else: @schema || ""}</textarea>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Enter a JSON Schema. Its $schema names the version: 2020-12 or draft 7 (also 2019-09, 6 and 4); without one it is read as draft 7.
          </p>
        </div>
      <% true -> %>
        <span class="text-sm text-gray-500">Unknown operator: {@operator}</span>
    <% end %>
    """
  end

  # Request-specific input components

  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :operator, :string, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true

  defp request_method_inputs(assigns) do
    ~H"""
    <%= cond do %>
      <% @operator == "equals" -> %>
        <%!-- Encode path and index in name like: assertion_value_{path}_{index} --%>
        <.http_method_select
          name={"assertion_value_#{@path}_#{@index}"}
          value={@value}
          methods={~w(GET POST PUT PATCH DELETE HEAD OPTIONS)}
          prompt="Select method..."
          aria-label="Request method"
          phx-change="update_assertion_value"
          phx-target={@target}
          class="alternera-input-sm w-48 h-9"
        />
      <% @operator == "one_of" -> %>
        <input
          type="text"
          name="value"
          value={if is_list(@value), do: Enum.join(@value, ", "), else: @value}
          placeholder="GET, POST, PUT"
          phx-blur="update_assertion_value"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-64 h-9"
        />
      <% true -> %>
        <span class="text-sm text-gray-500">Unknown operator: {@operator}</span>
    <% end %>
    """
  end

  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :operator, :string, required: true
  attr :header_name, :string, required: true
  attr :value, :any, required: true
  attr :target, :any, required: true
  attr :autocomplete_options, :list, default: []
  attr :value_suggestions, :list, default: []
  attr :masking, :map, default: nil
  attr :value_ref, :string, default: nil
  attr :value_state, :atom, default: :plain
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp request_query_inputs(assigns) do
    assigns =
      assign(
        assigns,
        :name_id,
        "#{assigns.dom_prefix}assertion-#{assigns.path}-#{assigns.index}-param-name"
      )

    ~H"""
    <div>
      <div class="flex items-center gap-2">
        <.suggest_input
          id={@name_id}
          name="header_name"
          value={@header_name}
          suggestions={@autocomplete_options}
          placeholder="param_name"
          phx-keyup="update_assertion_header_name"
          phx-debounce="500"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          class="alternera-input-sm w-full h-9 font-mono"
          wrapper_class="w-48"
        />
        <%= cond do %>
          <% @operator in ["exists", "not_exists"] -> %>
            <span class="text-sm text-gray-500 dark:text-gray-300">(no value needed)</span>
          <% @operator in ["equals", "contains"] -> %>
            <.keyed_value_input
              path={@path}
              index={@index}
              value={@value}
              target={@target}
              suggestions={@value_suggestions}
              masking={@masking}
              value_ref={@value_ref}
              value_state={@value_state}
              class="w-64"
              dom_prefix={@dom_prefix}
            />
          <% true -> %>
            <span class="text-sm text-gray-500">Unknown operator: {@operator}</span>
        <% end %>
      </div>
    </div>
    """
  end

  # Helper functions

  defp build_group_path("", idx), do: "groups.#{idx}"
  defp build_group_path(path, idx), do: "#{path}.groups.#{idx}"

  # Public so a test can hold every operator offered here against the
  # evaluator that will run it; the dropdown is the only consumer otherwise.
  @doc false
  def get_operators_for_type("response_time"), do: ["less_than", "less_than_or_equal"]

  def get_operators_for_type("status_code"),
    do: ["equals", "not_equals", "one_of", "in_range"]

  def get_operators_for_type("response_header"),
    do: ["exists", "not_exists", "equals", "contains", "matches_regex"]

  def get_operators_for_type("response_body"),
    do: ["equals", "contains", "not_contains", "json_path_equals", "json_schema"]

  # Request assertion types
  def get_operators_for_type("request_header"),
    do: ["exists", "not_exists", "equals", "contains", "matches_regex"]

  def get_operators_for_type("request_body"),
    do: [
      "is_empty",
      "not_empty",
      "equals",
      "contains",
      "matches_regex",
      "json_path_equals",
      "json_schema"
    ]

  def get_operators_for_type("request_method"),
    do: ["equals", "one_of"]

  def get_operators_for_type("request_query"),
    do: ["exists", "not_exists", "equals", "contains"]

  def get_operators_for_type("request_url"), do: ["equals", "contains", "matches_regex"]

  # Pipeline test assertion types (spec 067)
  def get_operators_for_type("answered_by"), do: ["equals"]
  def get_operators_for_type("call_outcome"), do: ["equals"]

  def get_operators_for_type("call_result"),
    do: ["equals", "contains", "not_contains", "json_path_equals", "json_schema"]

  def get_operators_for_type("store_writes"), do: ["equals", "includes"]

  def get_operators_for_type("step_called"), do: ["exactly", "at_least", "never"]
  def get_operators_for_type("step_outcome"), do: ["equals", "not_equals"]
  def get_operators_for_type("step_summary"), do: ["equals", "contains", "exists"]

  def get_operators_for_type(type) when type in ["step_input", "step_output"],
    do: ["equals", "contains", "exists", "matches"]

  def get_operators_for_type(_), do: []

  defp step_assertion?(type),
    do: type in ["step_called", "step_outcome", "step_summary", "step_input", "step_output"]

  defp step_label("step_called"), do: "Called"
  defp step_label("step_outcome"), do: "Outcome"
  defp step_label("step_summary"), do: "Step result"
  defp step_label("step_input"), do: "Input"
  defp step_label("step_output"), do: "Output"

  defp step_text(%{"type" => "step_summary"} = assertion) do
    field = StepRuns.label(assertion["field"] || "")
    "Step #{assertion["step_id"]}: #{field}: #{assertion["value"]}"
  end

  defp step_text(%{"type" => type} = assertion) when type in ["step_input", "step_output"] do
    part =
      case assertion do
        %{"part" => "header", "header_name" => name} -> "header #{name}"
        %{"part" => "body", "path" => "$" <> _rest = path} -> "body #{path}"
        %{"part" => part} -> part
      end

    "Step #{assertion["step_id"]}: #{assertion["side"]} #{part}: #{assertion["value"]}"
  end

  defp step_text(%{"type" => "step_called", "operator" => "never"} = assertion),
    do: "Step #{assertion["step_id"]}"

  defp step_text(assertion), do: "Step #{assertion["step_id"]}: #{assertion["value"]}"

  @doc "An operator as the assertion rows name it."
  def format_operator_label("less_than"), do: "Less Than (<)"
  def format_operator_label("less_than_or_equal"), do: "Less Than or Equal (≤)"
  def format_operator_label("equals"), do: "Equals (=)"
  def format_operator_label("not_equals"), do: "Not Equals (≠)"
  def format_operator_label("one_of"), do: "One Of"
  def format_operator_label("in_range"), do: "In Range"
  def format_operator_label("exists"), do: "Exists"
  def format_operator_label("not_exists"), do: "Does Not Exist"
  def format_operator_label("contains"), do: "Contains"
  def format_operator_label("not_contains"), do: "Does Not Contain"
  def format_operator_label("matches_regex"), do: "Matches Regex"
  def format_operator_label("matches"), do: "Matches"
  def format_operator_label("is_empty"), do: "Is Empty"
  def format_operator_label("not_empty"), do: "Is Not Empty"
  def format_operator_label("json_path_equals"), do: "JSONPath Equals"
  def format_operator_label("json_schema"), do: "JSON Schema"
  def format_operator_label("includes"), do: "Includes"
  def format_operator_label("exactly"), do: "Exactly"
  def format_operator_label("at_least"), do: "At least"
  def format_operator_label("never"), do: "Never"
  def format_operator_label(op), do: op

  defp get_header_value_placeholder("equals"), do: "application/json"
  defp get_header_value_placeholder("contains"), do: "json"
  defp get_header_value_placeholder("matches_regex"), do: "application/(json|xml)"
  defp get_header_value_placeholder(_), do: "value"

  @doc """
  Whether `assertion` holds against the exchange the editor previews, as its
  row's Pass or Fail says: `%{passed: boolean}`, or nil with nothing to check
  it against.
  """
  def evaluate_assertion_live(assertion, exchange_data) when is_map(exchange_data) do
    # Only evaluate if we have exchange data to compare against
    if map_size(exchange_data) == 0 or exchange_data[:suggest_only] do
      nil
    else
      # Build request and response maps from exchange_data
      request = %{
        method: Map.get(exchange_data, :method, ""),
        headers: Map.get(exchange_data, :request_headers, %{}),
        body: Map.get(exchange_data, :request_body, "")
      }

      response = %{
        status: Map.get(exchange_data, :status_code),
        headers: Map.get(exchange_data, :response_headers, %{}),
        response_text_body: Map.get(exchange_data, :response_body, ""),
        response_time_us: Map.get(exchange_data, :response_time_us, 0)
      }

      # A json_schema assertion's registry schemas, read as the newest for
      # the tenant the editor puts beside the exchange (`AssertionSchemas`):
      # only for a row whose schema names one.
      assertion =
        AssertionSchemas.resolve(assertion, Map.get(exchange_data, :tenant_id), :newest)

      case Evaluator.evaluate_single_assertion(assertion, request, response) do
        {:ok, result} -> %{passed: true, details: result}
        {:error, result} -> %{passed: false, details: result, reason: Map.get(result, :reason)}
      end
    end
  rescue
    _ -> nil
  end

  def evaluate_assertion_live(_, _), do: nil
end
