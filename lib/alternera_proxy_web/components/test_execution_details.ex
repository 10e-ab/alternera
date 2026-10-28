defmodule AlterneraProxyWeb.Components.TestExecutionDetails do
  @moduledoc """
  A test execution's details: its result, Timing, Failure Reason, the
  Assertion Results with their diffs and the actions that settle them, the
  Request and the Response with its body. Drawn by the tests list's
  Execution Details modal (`AlterneraProxyWeb.Tests.TestsListTab`, where the
  failure review adds its own header above them) and by the Workbench's
  test execution item (`AlterneraProxyWeb.Workbench.TestExecutionItem`).

  Rendering reads nothing. What the caller keeps beside the execution
  (`AlterneraProxyWeb.Live.Shared.TestExecutionView`): the re-checked
  assertion states, the assertions accepted so far, the tenant's ignore
  paths and whether the viewer may ignore a path tenant-wide. The actions
  are events to `target`: `update_assertion`, `accept_assertion_operator`,
  `enable_normalize_json`, `ignore_assertion_field` and
  `globally_ignore_assertion_field`, and the body pane's own
  (`prettify_body`, `show_raw_body`, `expand_nested_json`,
  `collapse_nested_json`).

  The values shown pass `masking_scope` first (`TestDisplayMasking`): the
  execution holds what was observed, which the accept actions write.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.AlterneraDetailsView, only: [body_display: 1]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_detail_list: 1]

  alias AlterneraProxy.Testing.AssertionHelpers
  alias AlterneraProxy.Testing.Review.Assertions, as: ReviewAssertions
  alias AlterneraProxy.Testing.TestDisplayMasking
  alias AlterneraProxyWeb.Components.TestExecutionComponents
  alias AlterneraProxyWeb.DiffHelper

  @doc """
  The details of `execution` (loaded with its test, its assertion results
  enriched). Two sibling elements, the result line and the details grid,
  for a `space-y-*` container of the caller's.
  """
  attr :execution, :map, required: true
  attr :masking_scope, :any, required: true, doc: "`TestDisplayMasking.scope/2`'s answer"
  attr :tenant_id, :string, default: nil
  attr :timezone, :string, default: "UTC"
  attr :target, :any, required: true, doc: "where the actions go"

  attr :assertion_states, :map,
    default: %{},
    doc:
      "assertion id => `:passing | :failing | :unknown` (`TestExecutionView.assertion_states/2`)"

  attr :resolved_assertions, :any, default: MapSet.new(), doc: "assertion ids accepted so far"
  attr :ignore_globals, :list, default: [], doc: "the tenant's assertion ignore paths"
  attr :tenant_admin, :boolean, default: false, doc: "show \"Ignore for all tests\""

  attr :id_prefix, :string,
    default: "",
    doc: "put before every DOM id, for a copy beside the page's (the Workbench's `wb-`)"

  def execution_details(assigns) do
    ~H"""
    <%!-- Header with badges --%>
    <div class="flex items-center gap-3">
      <span class={[
        "px-2 py-1 text-xs font-medium rounded-full",
        @execution.execution_result == :success &&
          "ap-pill-blue",
        @execution.execution_result == :failure &&
          "ap-pill-red",
        @execution.execution_result == :error &&
          "ap-pill-orange"
      ]}>
        {@execution.execution_result}
      </span>
      <span class="text-sm text-gray-500 dark:text-gray-300">
        {format_datetime(@execution.inserted_at, @timezone)}
      </span>
      <%= if @execution.triggered_by do %>
        <span class="text-xs text-gray-400">
          triggered by {@execution.triggered_by}
        </span>
      <% end %>
    </div>

    <%!-- What happened on the left, the payload on the right: the body
          is the tall element, and stacking it under the assertions meant
          scrolling past everything to reach it. --%>
    <% resp = @execution.response_snapshot || %{}
    body_record = TestExecutionComponents.response_body_record(@execution)
    has_response = map_size(resp) > 0 %>
    <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
      <div class={["space-y-4 min-w-0", !has_response && "lg:col-span-2"]}>
        <%!-- Timing. Matching can dominate (a cold compiled-module load,
              say), so showing the parts is what makes the total
              explainable; this modal showed no timing at all. --%>
        <div
          :if={TestExecutionComponents.total_duration_us(@execution)}
          class="bg-gray-50 dark:bg-gray-700/50 rounded-lg p-4"
        >
          <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-3">
            Timing
          </h3>
          <TestExecutionComponents.timing_breakdown execution={@execution} />
        </div>

        <%!-- Failure Reason --%>
        <%= if @execution.failure_reason do %>
          <div class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500 rounded-lg p-4">
            <h3 class="text-sm font-semibold text-red-700 dark:text-red-400 mb-1">
              Failure Reason
            </h3>
            <p class="text-sm text-red-600 dark:text-red-300">
              {TestDisplayMasking.failure_reason(@execution, @masking_scope)}
            </p>
          </div>
        <% end %>

        <%!-- Assertion Results. Rendered from the masked results: the
              execution in the assigns holds what was observed, which
              the accept actions write. --%>
        <% results =
          TestDisplayMasking.assertion_results(@execution, @masking_scope)

        # Grouped assertions are counted in the header, so they have to be
        # rendered too - see AssertionHelpers.flatten_assertion_results/1.
        assertion_list = AssertionHelpers.flatten_assertion_results(results)

        summary = if is_map(results), do: results, else: nil %>
        <%= if assertion_list != [] do %>
          <div class="bg-gray-50 dark:bg-gray-700/50 rounded-lg p-4">
            <div class="flex items-center justify-between mb-3">
              <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">
                Assertion Results
              </h3>
              <%= if summary do %>
                <div class="flex items-center gap-3 text-xs">
                  <span class="text-green-600 dark:text-green-400">
                    <.icon name="hero-check-circle" class="w-4 h-4 inline" />
                    {summary["passed_count"] || 0} passed
                  </span>
                  <span class="text-red-600 dark:text-red-400">
                    <.icon name="hero-x-circle" class="w-4 h-4 inline" />
                    {summary["failed_count"] || 0} failed
                  </span>
                </div>
              <% end %>
            </div>
            <div class="space-y-3">
              <%= for item <- assertion_list do %>
                <% passed = item["passed"] == true || item[:passed] == true %>
                <% assertion_id_for_state = item["assertion_id"] || item[:assertion_id] %>
                <% assertion_state = Map.get(@assertion_states, assertion_id_for_state) %>
                <% passes_now = assertion_state == :passing %>
                <% accepted =
                  passes_now or MapSet.member?(@resolved_assertions, assertion_id_for_state)

                # `passed` is the STORED verdict and never changes — it is
                # what this execution recorded. Whether the row is still
                # open is a different question, answered by re-running the
                # current config against the observed value. Styling on
                # `passed` alone left a settled assertion wearing a red X,
                # a red border and a red reason under a banner saying
                # everything was handled.
                settled = passed or accepted %>
                <div class={[
                  "p-3 rounded-lg border",
                  accepted && "opacity-60",
                  if(settled,
                    do:
                      "bg-white dark:bg-gray-900/60 border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500",
                    else:
                      "bg-white dark:bg-gray-900/60 border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500"
                  )
                ]}>
                  <div class="flex items-center gap-2">
                    <%= if settled do %>
                      <.icon
                        name="hero-check-circle"
                        class="w-5 h-5 text-blue-600 flex-shrink-0"
                      />
                    <% else %>
                      <.icon
                        name="hero-x-circle"
                        class="w-5 h-5 text-red-600 flex-shrink-0"
                      />
                    <% end %>
                    <span class={[
                      "font-medium",
                      if(settled,
                        do: "text-green-800 dark:text-green-300",
                        else: "text-red-800 dark:text-red-300"
                      )
                    ]}>
                      {item["assertion_type"] || item[:assertion_type] || "Assertion"}
                    </span>
                    <%= if item["operator"] || item[:operator] do %>
                      <span class="text-xs text-gray-500 dark:text-gray-300">
                        ({item["operator"] || item[:operator]})
                      </span>
                    <% end %>
                    <%!-- Re-run against the value that was actually
                          observed: "passes now" is verified, "accepted"
                          only means the value was written back. --%>
                    <span
                      :if={accepted}
                      class="ap-pill ap-pill-round ap-pill-green ml-auto"
                    >
                      {if passes_now, do: "passes now", else: "accepted"}
                    </span>
                    <span
                      :if={not accepted and assertion_state == :failing}
                      class="ap-pill ap-pill-round ap-pill-red ml-auto"
                    >
                      still fails
                    </span>
                    <%!-- Nothing to re-run against: the observed value
                          for this assertion type cannot be rebuilt from
                          the execution record. Say so, rather than
                          leaving a live failure looking settled. --%>
                    <span
                      :if={not accepted and not passed and assertion_state != :failing}
                      class="ap-pill ap-pill-round ap-pill-gray ml-auto"
                      title="This assertion could not be re-checked against the recorded value"
                    >
                      not re-checked
                    </span>
                  </div>
                  <%= if !passed do %>
                    <% actual_val = item["actual"] || item[:actual] %>
                    <% expected_val = item["expected"] || item[:expected] %>
                    <% assertion_id = item["assertion_id"] || item[:assertion_id] %>
                    <div class="ml-7 mt-2 space-y-2 text-sm">
                      <%= if expected_val && actual_val do %>
                        <% expected_str =
                          if is_binary(expected_val),
                            do: expected_val,
                            else: Jason.encode!(expected_val)

                        actual_str =
                          if is_binary(actual_val),
                            do: actual_val,
                            else: Jason.encode!(actual_val)

                        diff_lines = DiffHelper.compute_diff(expected_str, actual_str) %>
                        <%= if diff_lines != [] do %>
                          <div class="rounded-md border border-gray-200 dark:border-gray-600 overflow-hidden">
                            <div class="px-3 py-1.5 bg-gray-100 dark:bg-gray-700 text-xs font-medium text-gray-600 dark:text-gray-300 flex items-center gap-1.5">
                              <.icon
                                name="hero-document-magnifying-glass"
                                class="w-3.5 h-3.5"
                              /> Diff <span class="text-red-500 ml-auto">− expected</span>
                              <span class="text-blue-500 ml-1">+ actual</span>
                            </div>
                            <pre class="font-mono text-xs leading-5 max-h-60 overflow-y-auto"><code><%= for {type, line} <- diff_lines do %><%= case type do %><% :removed -> %><span class="block bg-red-100 dark:bg-red-900/30 text-red-800 dark:text-red-300 px-3">- {line}</span><% :added -> %><span class="block bg-blue-100 dark:bg-blue-900/30 text-blue-800 dark:text-blue-300 px-3">+ {line}</span><% :equal -> %><span class="block text-gray-500 dark:text-gray-300 px-3">  {line}</span><% :separator -> %><span class="block bg-blue-50 dark:bg-blue-900/20 text-blue-400 dark:text-blue-500 px-3 text-center">{line}</span><% end %><% end %></code></pre>
                          </div>
                        <% else %>
                          <%!-- No diff after normalization = whitespace/formatting only --%>
                          <div class="text-xs text-amber-600 dark:text-amber-400">
                            Content is identical — failed due to whitespace/formatting difference only.
                          </div>
                          <%= if assertion_id && @execution.test && !passes_now do %>
                            <div class="mt-1">
                              <button
                                type="button"
                                id={"#{@id_prefix}execution-assertion-#{assertion_id}-normalize"}
                                phx-click="enable_normalize_json"
                                phx-target={@target}
                                phx-value-assertion-id={assertion_id}
                                class="inline-flex items-center gap-1.5 px-2.5 py-1 text-xs font-medium rounded-md bg-blue-100 text-blue-800 hover:bg-blue-200 dark:bg-gray-900/60 dark:text-blue-200 dark:border dark:border-blue-400/40 dark:hover:bg-gray-700 transition-colors"
                              >
                                <.icon name="hero-wrench-screwdriver" class="w-3.5 h-3.5" />
                                Enable JSON normalization
                              </button>
                            </div>
                          <% end %>
                        <% end %>
                      <% else %>
                        <%= if expected_val do %>
                          <div class="flex gap-2">
                            <span class="text-gray-500 dark:text-gray-300 flex-shrink-0">
                              Expected:
                            </span>
                            <pre class="text-gray-900 dark:text-gray-100 font-mono text-xs break-all whitespace-pre-wrap max-h-40 overflow-y-auto bg-gray-50 dark:bg-gray-800 rounded p-2 flex-1"><code>{if is_binary(expected_val), do: expected_val, else: Jason.encode!(expected_val, pretty: true)}</code></pre>
                          </div>
                        <% end %>
                        <%= if actual_val do %>
                          <div class="flex gap-2">
                            <span class="text-gray-500 dark:text-gray-300 flex-shrink-0">
                              Actual:
                            </span>
                            <pre class="text-red-700 dark:text-red-300 font-mono text-xs break-all whitespace-pre-wrap max-h-40 overflow-y-auto bg-gray-50 dark:bg-gray-800 rounded p-2 flex-1"><code>{if is_binary(actual_val), do: actual_val, else: Jason.encode!(actual_val, pretty: true)}</code></pre>
                          </div>
                        <% end %>
                      <% end %>
                      <%= if item["reason"] || item[:reason] do %>
                        <div class="flex gap-2">
                          <span class="text-gray-500 dark:text-gray-300 flex-shrink-0">
                            {if settled, do: "Was failing:", else: "Reason:"}
                          </span>
                          <span class={
                            if(settled,
                              do: "text-gray-600 dark:text-gray-300",
                              else: "text-red-600 dark:text-red-400"
                            )
                          }>
                            {AssertionHelpers.reason_text(item["reason"] || item[:reason])}
                          </span>
                        </div>
                      <% end %>
                      <%!-- Ignore fields. The suggestions come from the
                            same expected/actual pair the diff above
                            renders, emitted in the path syntax the
                            assertion's own remover strips with - so what
                            is offered here is exactly what stops being
                            compared. --%>
                      <% already_ignored =
                        if assertion_id && @execution.test,
                          do:
                            AssertionHelpers.ignored_fields_for(
                              @execution.test.assertions,
                              assertion_id
                            ),
                          else: []

                      globally_ignored = @ignore_globals || []

                      suggestions =
                        AssertionHelpers.suggested_ignore_fields(
                          item,
                          already_ignored ++ globally_ignored
                        ) %>
                      <%= if assertion_id && @execution.test && !passes_now &&
                               (suggestions != [] or already_ignored != [] or
                                  globally_ignored != []) do %>
                        <div class={[
                          "mt-2 pt-2 border-t",
                          if(settled,
                            do: "border-gray-200 dark:border-gray-700",
                            else: "border-gray-200 dark:border-gray-700"
                          )
                        ]}>
                          <p class="text-xs text-gray-600 dark:text-gray-300 mb-1.5">
                            <.icon name="hero-eye-slash" class="w-3.5 h-3.5 inline" />
                            Ignore fields — dropped from both sides before comparing, so the rest of the body still has to match.
                          </p>
                          <%!-- One row per path, actions on the right —
                                the same shape the header rules above use.
                                Listing each path once and varying the
                                SCOPE by button beats two parallel rows of
                                identical chips. --%>
                          <div class="space-y-1">
                            <div
                              :for={path <- suggestions}
                              class="flex items-center gap-2 text-xs"
                            >
                              <span class="flex-1 min-w-0 truncate font-mono text-gray-700 dark:text-gray-300">
                                {path}
                              </span>
                              <button
                                type="button"
                                phx-click="ignore_assertion_field"
                                phx-target={@target}
                                phx-value-assertion-id={assertion_id}
                                phx-value-path={path}
                                title={"Always ignore #{path} for this test"}
                                class="ap-btn ap-btn-outline ap-btn-xs shrink-0"
                              >
                                <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" />Ignore
                              </button>
                              <button
                                :if={@tenant_admin}
                                type="button"
                                phx-click="globally_ignore_assertion_field"
                                phx-target={@target}
                                phx-value-assertion-id={assertion_id}
                                phx-value-path={path}
                                title={"Ignore #{path} in every test in this tenant"}
                                class="shrink-0 inline-flex items-center px-2 py-0.5 text-xs font-medium rounded border border-orange-300 dark:border-orange-400/40 text-orange-700 dark:text-orange-200 bg-orange-50 dark:bg-gray-900/60 hover:bg-orange-100 dark:hover:bg-gray-700"
                              >
                                <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" />Ignore for all tests
                              </button>
                            </div>
                            <div
                              :if={length(suggestions) > 1}
                              class="flex items-center gap-2 text-xs pt-1 border-t border-gray-200 dark:border-gray-700"
                            >
                              <span class="flex-1 min-w-0 text-gray-500 dark:text-gray-300">
                                All {length(suggestions)} fields
                              </span>
                              <button
                                type="button"
                                phx-click="ignore_assertion_field"
                                phx-target={@target}
                                phx-value-assertion-id={assertion_id}
                                phx-value-path={Enum.join(suggestions, ",")}
                                class="ap-btn ap-btn-outline ap-btn-xs shrink-0"
                              >
                                <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" />Ignore
                              </button>
                              <button
                                :if={@tenant_admin}
                                type="button"
                                phx-click="globally_ignore_assertion_field"
                                phx-target={@target}
                                phx-value-assertion-id={assertion_id}
                                phx-value-path={Enum.join(suggestions, ",")}
                                class="shrink-0 inline-flex items-center px-2 py-0.5 text-xs font-medium rounded border border-orange-300 dark:border-orange-400/40 text-orange-700 dark:text-orange-200 bg-orange-50 dark:bg-gray-900/60 hover:bg-orange-100 dark:hover:bg-gray-700"
                              >
                                <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" />Ignore for all tests
                              </button>
                            </div>
                          </div>
                          <p
                            :if={already_ignored != [] or globally_ignored != []}
                            class="mt-1.5 text-xs text-gray-500 dark:text-gray-300 space-x-2"
                          >
                            <span :if={already_ignored != []}>
                              Ignored here:
                              <span class="font-mono">{Enum.join(already_ignored, ", ")}</span>
                            </span>
                            <span :if={globally_ignored != []}>
                              Ignored tenant-wide:
                              <span class="font-mono">{Enum.join(globally_ignored, ", ")}</span>
                            </span>
                          </p>
                        </div>
                      <% end %>
                      <%!-- Update Assertion button (only when there's an actual content diff, not just formatting) --%>
                      <% has_real_diff =
                        if expected_val && actual_val do
                          expected_s =
                            if is_binary(expected_val),
                              do: expected_val,
                              else: Jason.encode!(expected_val)

                          actual_s =
                            if is_binary(actual_val),
                              do: actual_val,
                              else: Jason.encode!(actual_val)

                          DiffHelper.compute_diff(expected_s, actual_s) != []
                        else
                          actual_val != nil
                        end %>
                      <%!-- An emptiness check has no value to copy: the
                            accept action is the opposite operator, which
                            is what the request actually did. --%>
                      <% item_operator = item["operator"] || item[:operator] %>
                      <%= if ReviewAssertions.presence_operator?(item_operator) && assertion_id &&
                               @execution.test && !passes_now do %>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <button
                            type="button"
                            id={"#{@id_prefix}execution-assertion-#{assertion_id}-accept-operator"}
                            phx-click="accept_assertion_operator"
                            phx-target={@target}
                            phx-value-assertion-id={assertion_id}
                            phx-value-operator={ReviewAssertions.flip_presence(item_operator)}
                            class="ap-btn ap-btn-primary ap-btn-xs gap-1.5"
                          >
                            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
                            {if ReviewAssertions.flip_presence(item_operator) == "is_empty",
                              do: "Expect no request body",
                              else: "Expect a request body"}
                          </button>
                        </div>
                      <% end %>
                      <%= if not ReviewAssertions.presence_operator?(item_operator) && has_real_diff &&
                               assertion_id && @execution.test && !passes_now do %>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <button
                            type="button"
                            id={"#{@id_prefix}execution-assertion-#{assertion_id}-update"}
                            phx-click="update_assertion"
                            phx-target={@target}
                            phx-value-assertion-id={assertion_id}
                            phx-value-actual={
                              if is_binary(actual_val),
                                do: actual_val,
                                else: Jason.encode!(actual_val)
                            }
                            class="ap-btn ap-btn-primary ap-btn-xs gap-1.5"
                          >
                            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
                            Update assertion to match actual
                          </button>
                        </div>
                      <% end %>
                    </div>
                  <% end %>
                </div>
              <% end %>
            </div>
          </div>
        <% end %>

        <%!-- Request Snapshot --%>
        <% req =
          TestDisplayMasking.snapshot(
            @execution.request_snapshot || %{},
            @masking_scope
          ) %>
        <%= if map_size(req) > 0 do %>
          <div class="bg-gray-50 dark:bg-gray-700/50 rounded-lg p-4">
            <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-3">
              Request
            </h3>
            <.alternera_detail_list layout="inline" label_width="w-20">
              <:item :if={req["method"] || req[:method]} label="Method:" class="font-mono">
                {req["method"] || req[:method]}
              </:item>
              <:item :if={req["host"] || req[:host]} label="Host:" class="font-mono">
                {req["host"] || req[:host]}
              </:item>
              <:item
                :if={req["path"] || req[:path]}
                label="Path:"
                class="font-mono break-all"
              >
                {req["path"] || req[:path]}
              </:item>
            </.alternera_detail_list>
          </div>
        <% end %>
      </div>

      <%!-- Response, payload included --%>
      <div :if={has_response} class="space-y-4 min-w-0">
        <div class="bg-gray-50 dark:bg-gray-700/50 rounded-lg p-4">
          <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-3">
            Response
          </h3>
          <.alternera_detail_list layout="inline" label_width="w-24">
            <:item
              :if={resp["status_code"] || resp[:status_code]}
              label="Status Code:"
              class="font-mono"
            >
              {resp["status_code"] || resp[:status_code]}
            </:item>
          </.alternera_detail_list>
          <%!-- The shared body component, so a recorded payload gets the
                same prettifying, masking and copy control it gets in the
                monitor. This was a raw <pre> of the stored snapshot. --%>
          <div
            :if={body_record}
            class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-600"
          >
            <.body_display
              record={body_record}
              tenant_id={@tenant_id}
              body_type="response"
              id={"#{@id_prefix}execution-response-body-#{@execution.id}"}
              target={@target}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp format_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
    end
  end
end
