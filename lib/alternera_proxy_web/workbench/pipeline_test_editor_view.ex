defmodule AlterneraProxyWeb.Workbench.PipelineTestEditorView do
  @moduledoc """
  What the pipeline test editor (`Workbench.PipelineTestEditorItem`) draws:
  its heading and draft line, the bodies of its tabs (Request, Answers,
  Store seed, Expectations, Ignore) and the Last run panel. Function
  components over the draft (`Testing.PipelineTestDraft`); the item's
  component holds the draft and handles every event they send.

  Each tab's fields are one form whose change event carries the whole tab
  (`request_change`, `answers_change`, `seed_change`, `ignore_change`), so
  the draft follows what is on screen row for row. Rows are added and
  removed with `add_row` / `remove_row` (`phx-value-list`, and `stub` for an
  answer's headers). Read-only, each body sits in a disabled fieldset.

  Every DOM id starts with the pane's prefix (`dom_prefix`).
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.Testing.PipelineTestDraft
  alias AlterneraProxyWeb.Components.AlterneraDetailsView
  alias AlterneraProxyWeb.Components.AssertionBuilder
  alias AlterneraProxyWeb.Components.EditorFind
  alias AlterneraProxyWeb.JsonFormatter
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.XmlFormatter

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)

  @assertion_types [
    {"Answered by", "answered_by"},
    {"Request method", "request_method"},
    {"Request URL", "request_url"},
    {"Request header", "request_header"},
    {"Request body", "request_body"},
    {"Status code", "status_code"},
    {"Response header", "response_header"},
    {"Response body", "response_body"},
    {"Store writes", "store_writes"}
  ]

  @call_assertion_types [
    {"Call outcome", "call_outcome"},
    {"Call result", "call_result"}
  ]

  @doc """
  The assertion types a pipeline test's expectations offer, as the builder
  takes them; a call test's (`draft` given) start with the call's own and
  have no Answered by, as the call answers no request of its own.
  """
  def assertion_types, do: @assertion_types

  def assertion_types(draft) do
    if PipelineTestDraft.call?(draft),
      do: @call_assertion_types ++ List.delete(@assertion_types, {"Answered by", "answered_by"}),
      else: @assertion_types
  end

  # ---- Heading ---------------------------------------------------------------

  @doc """
  The sticky heading: the name, the owner pipeline (opened in the
  Workbench), the Enabled switch, the labels, then the draft line with
  Run, Take result as expectations, Discard and Save.
  """
  attr :draft, :map, required: true
  attr :owner, :map, required: true
  attr :owner_link, :boolean, default: true, doc: "the owner's name opens it in the Workbench"
  attr :draft_line, :boolean, default: true, doc: "with `draft_line/1` under it"
  attr :read_only, :boolean, required: true
  attr :dirty, :boolean, required: true
  attr :running, :boolean, required: true
  attr :can_take, :boolean, required: true
  attr :new_label, :map, default: nil
  attr :error, :string, default: nil
  attr :changed_elsewhere, :boolean, default: false
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def heading(assigns) do
    assigns =
      assigns
      |> assign(:labels, Enum.map(assigns.draft["labels"] || [], &pair/1))

    ~H"""
    <div
      id={@dom_prefix <> "pte-heading"}
      class="sticky top-0 z-10 -mx-4 -mt-3 px-4 pt-3 pb-3 bg-white dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700"
    >
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2 pr-20">
        <%!-- Read-only (viewing on the flow, or no right to edit), the name is
             a heading that wraps: a disabled field cut it at its width. --%>
        <h3
          :if={@read_only}
          id={@dom_prefix <> "pte-name"}
          class="min-w-0 basis-full break-words text-base font-semibold text-gray-900 dark:text-white"
        >
          {@draft["name"]}
        </h3>
        <.form
          :if={not @read_only}
          for={%{}}
          id={@dom_prefix <> "pte-heading-form"}
          phx-change="heading_change"
          phx-submit="noop"
          phx-target={@target}
          class="min-w-0 flex-1 sm:flex-none"
        >
          <input
            type="text"
            name="name"
            id={@dom_prefix <> "pte-name"}
            value={@draft["name"]}
            aria-label="Test name"
            placeholder="Test name"
            phx-debounce="300"
            class="alternera-input w-full sm:w-80 text-base font-semibold"
          />
        </.form>
        <span class="text-sm text-gray-600 dark:text-gray-300">
          of
          <button
            :if={@owner_link}
            type="button"
            id={@dom_prefix <> "pte-owner"}
            data-workbench-open={
              AlterneraProxyWeb.PipelinesLive.FlowComponents.workbench_key(to_string(@owner.id))
            }
            title="Open the pipeline's flow in the Workbench"
            class="font-medium text-blue-600 hover:underline dark:text-blue-400"
          >
            {@owner.name}
          </button>
          <span :if={not @owner_link} id={@dom_prefix <> "pte-owner-name"}>{@owner.name}</span>
        </span>
        <div class="flex items-center gap-1.5">
          <.switch_button
            id={@dom_prefix <> "pte-enabled"}
            checked={@draft["enabled"] in [true, "true"]}
            phx-click="toggle_enabled"
            phx-target={@target}
            disabled={@read_only}
            aria-label="Enabled"
          />
          <span class="text-xs font-medium text-gray-700 dark:text-gray-200">Enabled</span>
        </div>
        <.help_link topic={:pipeline_test_editor} />
      </div>

      <div id={@dom_prefix <> "pte-labels"} class="mt-2 flex flex-wrap items-center gap-1.5">
        <span
          :for={{[key, value], index} <- Enum.with_index(@labels)}
          id={@dom_prefix <> "pte-label-#{index}"}
          class="alternera-pill alternera-pill-gray inline-flex items-center gap-1"
        >
          <span class="font-mono">{key}{if value != "", do: "=#{value}"}</span>
          <button
            :if={not @read_only}
            type="button"
            id={@dom_prefix <> "pte-label-#{index}-remove"}
            phx-click="label_remove"
            phx-value-index={index}
            phx-target={@target}
            aria-label={"Remove label #{key}"}
            title="Remove the label"
            class="hover:text-gray-900 dark:hover:text-white"
          >
            <.icon name="hero-x-mark" class="w-3 h-3" />
          </button>
        </span>
        <.form
          :if={@new_label}
          for={%{}}
          id={@dom_prefix <> "pte-label-new-form"}
          phx-change="label_new_change"
          phx-submit="label_add"
          phx-target={@target}
          class="inline-flex items-center gap-1"
        >
          <input
            type="text"
            name="label[key]"
            id={@dom_prefix <> "pte-label-new-key"}
            value={@new_label["key"]}
            placeholder="key"
            aria-label="Label key"
            class="alternera-input-xs w-28 font-mono"
          />
          <input
            type="text"
            name="label[value]"
            id={@dom_prefix <> "pte-label-new-value"}
            value={@new_label["value"]}
            placeholder="value"
            aria-label="Label value"
            class="alternera-input-xs w-28 font-mono"
          />
          <button
            type="submit"
            id={@dom_prefix <> "pte-label-add"}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            Add
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pte-label-cancel"}
            phx-click="label_cancel"
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            Cancel
          </button>
        </.form>
        <button
          :if={not @read_only and is_nil(@new_label)}
          type="button"
          id={@dom_prefix <> "pte-label-new"}
          phx-click="label_new"
          phx-target={@target}
          class="text-xs text-blue-600 hover:underline dark:text-blue-400"
        >
          + label
        </button>
        <span :if={@read_only and @labels == []} class="text-xs text-gray-500 dark:text-gray-300">
          No labels
        </span>
      </div>

      <.draft_line
        :if={@draft_line}
        draft={@draft}
        read_only={@read_only}
        dirty={@dirty}
        running={@running}
        can_take={@can_take}
        error={@error}
        changed_elsewhere={@changed_elsewhere}
        target={@target}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  @doc """
  The draft's line: Unsaved changes, Run, Take result as expectations,
  Discard and Save, with why a Save needs more and its last refusal. Nothing
  for a read-only test.
  """
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :dirty, :boolean, required: true
  attr :running, :boolean, required: true
  attr :can_take, :boolean, required: true
  attr :error, :string, default: nil

  attr :changed_elsewhere, :boolean,
    default: false,
    doc: "the test was stored elsewhere since it was read, with unsaved changes here"

  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true
  attr :class, :string, default: "mt-3"

  attr :save_buttons, :boolean,
    default: true,
    doc:
      "false where Discard and Save, and the note on why Save cannot save yet, are the " <>
        "footer's (`FlowTestSidebar.footer/1`)"

  def draft_line(assigns) do
    assigns = assign(assigns, :expectations?, PipelineTestDraft.expectations?(assigns.draft))

    ~H"""
    <div
      :if={not @read_only}
      id={@dom_prefix <> "pte-draft-line"}
      class={["flex flex-wrap items-center gap-2", @class]}
    >
      <span
        :if={@dirty}
        id={@dom_prefix <> "pte-dirty"}
        class="alternera-pill alternera-pill-amber"
      >
        Unsaved changes
      </span>
      <div class="ml-auto flex flex-wrap items-center gap-2">
        <button
          type="button"
          id={@dom_prefix <> "pte-run"}
          phx-click="run"
          phx-target={@target}
          disabled={@running}
          title="Run the draft, unsaved, against the pipelines"
          class="alternera-btn alternera-btn-outline alternera-btn-sm"
        >
          <.icon
            name={if @running, do: "hero-arrow-path", else: "hero-play"}
            class={["w-4 h-4 mr-1", @running && "animate-spin"]}
          /> Run
        </button>
        <button
          type="button"
          id={@dom_prefix <> "pte-take"}
          phx-click="take"
          phx-target={@target}
          disabled={not @can_take}
          title="Make what the last run observed the test's expectations"
          class="alternera-btn alternera-btn-outline alternera-btn-sm"
        >
          Take result as expectations
        </button>
        <button
          :if={@save_buttons}
          type="button"
          id={@dom_prefix <> "pte-discard"}
          phx-click="discard"
          phx-target={@target}
          disabled={not @dirty}
          class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
        >
          Discard
        </button>
        <button
          :if={@save_buttons}
          type="button"
          id={@dom_prefix <> "pte-save"}
          phx-click="save"
          phx-target={@target}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          Save
        </button>
      </div>
      <p
        :if={@save_buttons and not @expectations?}
        id={@dom_prefix <> "pte-save-note"}
        class="basis-full text-right text-xs text-gray-500 dark:text-gray-300"
      >
        Save needs expectations: run the test, then take its result as expectations.
      </p>
      <.callout
        :if={@changed_elsewhere}
        id={@dom_prefix <> "pte-changed-elsewhere"}
        kind={:warning}
        size={:sm}
        class="basis-full"
      >
        <:title>Changed elsewhere</:title>
        The test was saved elsewhere since you opened it, so your changes cannot
        be saved over it as they are.
        <div class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            id={@dom_prefix <> "pte-read-stored"}
            phx-click="read_stored"
            phx-target={@target}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
          >
            Read it again
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pte-keep-mine"}
            phx-click="keep_mine"
            phx-target={@target}
            title="Keep your changes; Save then writes them over the saved test"
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Keep my changes
          </button>
        </div>
      </.callout>
      <p
        :if={@error && !@changed_elsewhere}
        id={@dom_prefix <> "pte-error"}
        role="alert"
        class="basis-full text-right text-xs font-medium text-red-700 dark:text-red-400"
      >
        {@error}
      </p>
    </div>
    """
  end

  # ---- Request ---------------------------------------------------------------

  @doc """
  The Request tab: method, URL, headers and body of the request the test
  replays; for a call test, the parameters and context it passes first.
  """
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def request_tab(assigns) do
    input = assigns.draft["input"] || %{}
    method = input["method"] || "GET"

    assigns =
      assign(assigns,
        input: input,
        call?: PipelineTestDraft.call?(assigns.draft),
        method: method,
        methods: if(method in @methods, do: @methods, else: @methods ++ [method])
      )

    ~H"""
    <.form
      for={%{}}
      id={@dom_prefix <> "pte-request-form"}
      phx-change="request_change"
      phx-submit="noop"
      phx-target={@target}
    >
      <fieldset
        id={@dom_prefix <> "pte-request-fields"}
        disabled={@read_only}
        class="space-y-4"
      >
        <div :if={@call?} id={@dom_prefix <> "pte-call"} class="space-y-4">
          <p class="text-xs text-gray-600 dark:text-gray-300">
            A call test runs the pipeline as a step of another calls it: with these
            parameters, seeing this context, on the request below.
          </p>
          <div>
            <h5 class="mb-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Parameters</h5>
            <.pair_rows
              id={@dom_prefix <> "pte-call-inputs"}
              name="input[inputs]"
              pairs={@input["inputs"] || []}
              list="call_inputs"
              read_only={@read_only}
              target={@target}
              add_label="+ Add parameter"
              what="parameter"
            />
          </div>
          <div>
            <h5 class="mb-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Context</h5>
            <.pair_rows
              id={@dom_prefix <> "pte-call-context"}
              name="input[context]"
              pairs={@input["context"] || []}
              list="call_context"
              read_only={@read_only}
              target={@target}
              add_label="+ Add context value"
              what="context value"
            />
          </div>
          <h5 class="pt-2 text-xs font-semibold text-gray-700 dark:text-gray-200 border-t border-gray-200 dark:border-gray-700">
            Request the call runs on
          </h5>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <select
            name="input[method]"
            id={@dom_prefix <> "pte-input-method"}
            aria-label="Method"
            class="alternera-input-sm w-28"
          >
            <option :for={method <- @methods} value={method} selected={method == @method}>
              {method}
            </option>
          </select>
          <input
            type="text"
            name="input[url]"
            id={@dom_prefix <> "pte-input-url"}
            value={@input["url"]}
            aria-label="URL"
            placeholder="https://api.example.com/v1/parts/1"
            phx-debounce="300"
            class="alternera-input-sm min-w-0 flex-1 font-mono"
          />
        </div>
        <div>
          <h5 class="mb-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Headers</h5>
          <.pair_rows
            id={@dom_prefix <> "pte-input-headers"}
            name="input[headers]"
            pairs={@input["headers"] || []}
            list="input_headers"
            read_only={@read_only}
            target={@target}
            add_label="+ Add header"
          />
        </div>
        <.cut_body_note
          id={@dom_prefix <> "pte-input-body-cut"}
          cut={@draft["input_body_cut"]}
          body={@input["body"]}
          what="request body"
        />
        <.body_field
          id={@dom_prefix <> "pte-input-body"}
          name="input[body]"
          value={@input["body"]}
          headers={@input["headers"]}
          read_only={@read_only}
          rows="6"
        />
      </fieldset>
    </.form>
    """
  end

  # A body that is only the start of the recorded one (`PipelineTestDraft`'s
  # cut mark), while it is still that part: the test runs on it. A binary
  # answer (`body: :kept`) is not edited here, so it stays cut.
  attr :id, :string, required: true
  attr :cut, :any, required: true
  attr :body, :any, required: true
  attr :what, :string, required: true
  attr :class, :any, default: nil

  defp cut_body_note(assigns) do
    ~H"""
    <.callout
      :if={is_map(@cut) and (@body == :kept or PipelineTestDraft.still_cut?(@cut, @body))}
      id={@id}
      kind={:warning}
      size={:sm}
      class={@class}
    >
      <:title>Only part of the recorded {@what}</:title>
      The recording kept {kept_text(@cut, @body)} of {FormatHelpers.format_bytes(@cut["size"])}, so the test runs on that part and may not behave as the real traffic did. Replace the body with the whole one to clear this.
    </.callout>
    """
  end

  defp kept_text(_cut, body) when is_binary(body),
    do: "only the first " <> FormatHelpers.format_bytes(byte_size(body))

  defp kept_text(_cut, _kept), do: "only the start"

  # ---- Answers ---------------------------------------------------------------

  @doc """
  The Answers tab: the upstream's answer and each call's (status, headers,
  body), a call's step, ordinal, method and URL read-only, and Add call
  answer over the owner pipeline's Request steps.
  """
  attr :draft, :map, required: true
  attr :steps, :list, required: true, doc: "`PipelineTestDraft.request_steps/1` of the owner"
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true
  attr :only, :list, default: nil, doc: "the stubs' keys to show, nil for all"

  def answers_tab(assigns) do
    stubs = assigns.draft["stubs"] || []

    assigns =
      assign(
        assigns,
        :stubs,
        if(assigns.only, do: Enum.filter(stubs, &(&1["key"] in assigns.only)), else: stubs)
      )

    ~H"""
    <div class="space-y-3">
      <.form
        for={%{}}
        id={@dom_prefix <> "pte-answers-form"}
        phx-change="answers_change"
        phx-submit="noop"
        phx-target={@target}
      >
        <fieldset
          id={@dom_prefix <> "pte-answers-fields"}
          disabled={@read_only}
          class="space-y-3"
        >
          <.stub
            :for={stub <- @stubs}
            stub={stub}
            read_only={@read_only}
            target={@target}
            dom_prefix={@dom_prefix}
          />
        </fieldset>
      </.form>
      <p
        :if={@stubs == []}
        id={@dom_prefix <> "pte-answers-empty"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        No recorded answers.
      </p>
      <.form
        :if={not @read_only and @steps != []}
        for={%{}}
        id={@dom_prefix <> "pte-add-call-form"}
        phx-change="add_call_answer"
        phx-submit="noop"
        phx-target={@target}
      >
        <select
          name="step"
          id={@dom_prefix <> "pte-add-call"}
          aria-label="Add call answer"
          class="alternera-input-sm w-full sm:w-auto"
        >
          <option value="" selected>+ Add call answer…</option>
          <option :for={{step, index} <- Enum.with_index(@steps)} value={index}>
            {step["step_id"]} · {step["method"]} {step["url"]}
          </option>
        </select>
      </.form>
      <p
        :if={not @read_only and @steps == [] and is_nil(@only)}
        id={@dom_prefix <> "pte-no-calls"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        The pipeline has no Request steps, so the test answers no calls.
      </p>
    </div>
    """
  end

  attr :stub, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  defp stub(assigns) do
    assigns =
      assigns
      |> assign(:key, assigns.stub["key"])
      |> assign(:id, assigns.dom_prefix <> "pte-stub-#{assigns.stub["key"]}")
      |> assign(:call?, assigns.stub["kind"] == "call")

    ~H"""
    <div id={@id} class="alternera-card p-3">
      <div class="flex flex-wrap items-center gap-2">
        <h5 class="text-sm font-semibold text-gray-900 dark:text-gray-100">
          {if @call?, do: "Call answer", else: "Upstream answer"}
        </h5>
        <span
          :if={@call?}
          id={@id <> "-call"}
          class="min-w-0 break-all font-mono text-xs text-gray-600 dark:text-gray-300"
        >
          step {@stub["step_id"]} · {ordinal_text(@stub["ordinal"])} · {@stub["method"]} {@stub["url"]}
        </span>
        <button
          :if={@call? and not @read_only}
          type="button"
          id={@id <> "-remove"}
          phx-click="remove_stub"
          phx-value-stub={@key}
          phx-target={@target}
          title="Remove this call answer"
          aria-label="Remove this call answer"
          class="alternera-icon-btn ml-auto"
        >
          <.icon name="hero-trash" class="w-4 h-4" />
        </button>
      </div>
      <div class="mt-2 flex items-center gap-2">
        <label for={@id <> "-status"} class="text-xs font-medium text-gray-700 dark:text-gray-200">
          Status
        </label>
        <input
          type="number"
          name={"stubs[#{@key}][status_code]"}
          id={@id <> "-status"}
          value={@stub["status_code"]}
          min="100"
          max="599"
          phx-debounce="300"
          class="alternera-input-sm w-24"
        />
      </div>
      <div class="mt-2">
        <h6 class="mb-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Headers</h6>
        <.pair_rows
          id={@id <> "-headers"}
          name={"stubs[#{@key}][response_headers]"}
          pairs={@stub["response_headers"] || []}
          list="stub_headers"
          stub={@key}
          read_only={@read_only}
          target={@target}
          add_label="+ Add header"
        />
      </div>
      <.cut_body_note
        id={@id <> "-body-cut"}
        cut={@stub["response_cut"]}
        body={if(@stub["binary"] in [true, "true"], do: :kept, else: @stub["response_text_body"])}
        what="answer"
        class="mt-2"
      />
      <div :if={@stub["binary"] in [true, "true"]} class="mt-2">
        <h6 class="mb-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Body</h6>
        <p id={@id <> "-binary"} class="text-xs italic text-gray-600 dark:text-gray-300">
          binary answer, kept as recorded
        </p>
      </div>
      <.body_field
        :if={@stub["binary"] not in [true, "true"]}
        id={@id <> "-body"}
        name={"stubs[#{@key}][response_text_body]"}
        value={@stub["response_text_body"]}
        headers={@stub["response_headers"]}
        read_only={@read_only}
        rows="5"
        class="mt-2"
      />
    </div>
    """
  end

  # ---- Store seed ------------------------------------------------------------

  @doc "The Store seed tab: the store entries the run starts with."
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def seed_tab(assigns) do
    ~H"""
    <div class="space-y-3">
      <p class="text-xs text-gray-600 dark:text-gray-300">
        Entries the tenant's stores hold when the run starts. The value is JSON; the age says how long ago it was written, and the TTL how long it lives (empty: no expiry).
      </p>
      <.form
        for={%{}}
        id={@dom_prefix <> "pte-seed-form"}
        phx-change="seed_change"
        phx-submit="noop"
        phx-target={@target}
      >
        <fieldset id={@dom_prefix <> "pte-seed-fields"} disabled={@read_only} class="space-y-3">
          <div
            :for={{row, index} <- Enum.with_index(@draft["store_seed"] || [])}
            id={@dom_prefix <> "pte-seed-#{index}"}
            class="alternera-card p-3"
          >
            <div class="flex flex-wrap items-center gap-2">
              <input
                type="text"
                name={"seed[#{index}][store]"}
                value={row["store"]}
                placeholder="store"
                aria-label="Store"
                phx-debounce="300"
                class="alternera-input-sm w-40 font-mono"
              />
              <input
                type="text"
                name={"seed[#{index}][key]"}
                value={row["key"]}
                placeholder="key"
                aria-label="Key"
                phx-debounce="300"
                class="alternera-input-sm min-w-0 flex-1 font-mono"
              />
              <label class="text-xs text-gray-600 dark:text-gray-300">age ms</label>
              <input
                type="number"
                name={"seed[#{index}][age_ms]"}
                value={row["age_ms"]}
                min="0"
                aria-label="Age in milliseconds"
                class="alternera-input-sm w-24"
              />
              <label class="text-xs text-gray-600 dark:text-gray-300">ttl ms</label>
              <input
                type="number"
                name={"seed[#{index}][ttl_ms]"}
                value={row["ttl_ms"]}
                min="0"
                aria-label="TTL in milliseconds"
                class="alternera-input-sm w-24"
              />
              <button
                :if={not @read_only}
                type="button"
                id={@dom_prefix <> "pte-seed-#{index}-remove"}
                phx-click="remove_row"
                phx-value-list="seed"
                phx-value-index={index}
                phx-target={@target}
                aria-label="Remove this entry"
                title="Remove this entry"
                class="alternera-icon-btn"
              >
                <.icon name="hero-trash" class="w-4 h-4" />
              </button>
            </div>
            <textarea
              name={"seed[#{index}][value]"}
              id={@dom_prefix <> "pte-seed-#{index}-value"}
              aria-label="Value (JSON)"
              rows="3"
              phx-debounce="300"
              class="alternera-input-sm mt-2 w-full font-mono"
            >{row["value"]}</textarea>
          </div>
        </fieldset>
      </.form>
      <button
        :if={not @read_only}
        type="button"
        id={@dom_prefix <> "pte-seed-add"}
        phx-click="add_row"
        phx-value-list="seed"
        phx-target={@target}
        class="alternera-btn alternera-btn-outline alternera-btn-xs"
      >
        + Add entry
      </button>
    </div>
    """
  end

  # ---- Expectations ----------------------------------------------------------

  @doc """
  What can be added with a click (`AssertionSuggestions.suggestions/3`), each
  saying where it comes from in its title.
  """
  attr :suggested, :list, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def suggestions(assigns) do
    ~H"""
    <section :if={@suggested != []} id={@dom_prefix <> "pte-suggestions"} class="mb-3">
      <h4 class="alternera-flow-details-heading">Suggested</h4>
      <div class="flex flex-wrap gap-1.5">
        <button
          :for={{suggestion, index} <- Enum.with_index(@suggested)}
          type="button"
          id={@dom_prefix <> "pte-suggestion-#{index}"}
          phx-click="add_suggestion"
          phx-value-index={index}
          phx-target={@target}
          data-source={suggestion.source}
          title={suggestion_source(suggestion.source)}
          class="alternera-btn alternera-btn-outline alternera-btn-xs max-w-full truncate"
        >
          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> {suggestion.label}
        </button>
      </div>
    </section>
    """
  end

  defp suggestion_source(:run), do: "From the test's latest run"
  defp suggestion_source(:recorded), do: "From the test's recording"
  defp suggestion_source(:exchange), do: "From the exchange the flow previews"

  @doc "The Expectations tab: the assertion tree, in the assertion builder."
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  attr :results, :map, default: %{}, doc: "`Compare.results/1`: each assertion's by its id"
  attr :completions, :map, default: %{}, doc: "`AssertionSuggestions.completions/1`"
  attr :compact, :boolean, default: false, doc: "each row one line that opens, for a sidebar"
  attr :opened, :list, default: [], doc: "ids of rows that start open: one just added"

  def expectations_tab(assigns) do
    ~H"""
    <div>
      <p
        :if={not PipelineTestDraft.expectations?(@draft)}
        id={@dom_prefix <> "pte-expectations-empty"}
        class="mb-2 text-sm text-gray-600 dark:text-gray-300"
      >
        No expectations yet. Run the test and take its result as expectations, or add assertions here.
      </p>
      <%!-- A form because LiveView sends a select's phx-change only from
           inside one ("form events require the input to be inside a
           form"); each field names its row itself, so the form adds no
           values of its own. --%>
      <.form
        for={%{}}
        id={@dom_prefix <> "pte-expectations-form"}
        phx-submit="noop"
        phx-target={@target}
      >
        <fieldset
          id={@dom_prefix <> "pte-expectations-fields"}
          disabled={@read_only}
          class="min-w-0"
        >
          <AssertionBuilder.assertion_builder
            assertions={@draft["expectations"]}
            target={@target}
            assertion_types={assertion_types(@draft)}
            results={@results}
            exchange_data={@completions}
            dom_prefix={@dom_prefix <> "pte-"}
            compact={@compact}
            opened={@opened}
          />
        </fieldset>
      </.form>
    </div>
    """
  end

  # ---- Ignore ----------------------------------------------------------------

  @doc "The Ignore tab: header names and JSON body paths every comparison leaves out."
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def ignore_tab(assigns) do
    ~H"""
    <.form
      for={%{}}
      id={@dom_prefix <> "pte-ignore-form"}
      phx-change="ignore_change"
      phx-submit="noop"
      phx-target={@target}
    >
      <fieldset
        id={@dom_prefix <> "pte-ignore-fields"}
        disabled={@read_only}
        class="grid gap-6 md:grid-cols-2"
      >
        <.ignore_list
          id={@dom_prefix <> "pte-ignored-headers"}
          title="Ignored headers"
          hint="Header names left out of every header comparison, request and response, unless marked as one side only."
          name="ignored_headers"
          list="ignored_headers"
          placeholder="date"
          items={@draft["ignored_headers"] || []}
          sides={@draft["ignored_header_sides"] || %{}}
          read_only={@read_only}
          target={@target}
        />
        <.ignore_list
          id={@dom_prefix <> "pte-ignored-paths"}
          title="Ignored body paths"
          hint="JSON paths left out of both sides of every body comparison."
          name="ignored_paths"
          list="ignored_paths"
          placeholder="$.requestId"
          items={@draft["ignored_paths"] || []}
          read_only={@read_only}
          target={@target}
        />
      </fieldset>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :hint, :string, required: true
  attr :name, :string, required: true
  attr :list, :string, required: true
  attr :placeholder, :string, required: true
  attr :items, :list, required: true
  # Header rules for one side only, by name (`PipelineTestDraft`'s
  # `ignored_header_sides`): each says so, with Both sides to widen it.
  attr :sides, :map, default: %{}
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true

  defp ignore_list(assigns) do
    ~H"""
    <div id={@id}>
      <h5 class="text-xs font-semibold text-gray-700 dark:text-gray-200">{@title}</h5>
      <p class="mb-2 text-xs text-gray-500 dark:text-gray-300">{@hint}</p>
      <div class="space-y-1.5">
        <div
          :for={{item, index} <- Enum.with_index(@items)}
          id={"#{@id}-#{index}"}
          class="flex items-center gap-2"
        >
          <input
            type="text"
            name={"#{@name}[#{index}]"}
            value={item}
            placeholder={@placeholder}
            aria-label={@title}
            phx-debounce="300"
            class="alternera-input-sm min-w-0 flex-1 font-mono"
          />
          <span
            :if={side = @sides[item]}
            id={"#{@id}-#{index}-side"}
            title="Found changing on every run when the test was saved, on this side only: the other side's header of this name is still checked"
            class="shrink-0 text-xs text-gray-500 dark:text-gray-300"
          >
            {if side == "request_header", do: "request only", else: "response only"}
          </span>
          <button
            :if={@sides[item] && not @read_only}
            type="button"
            id={"#{@id}-#{index}-both-sides"}
            phx-click="ignore_both_sides"
            phx-value-name={item}
            phx-target={@target}
            title="Ignore this header on the request and the response"
            class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
          >
            Both sides
          </button>
          <button
            :if={not @read_only}
            type="button"
            id={"#{@id}-#{index}-remove"}
            phx-click="remove_row"
            phx-value-list={@list}
            phx-value-index={index}
            phx-target={@target}
            aria-label="Remove"
            title="Remove"
            class="alternera-icon-btn"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
        <p :if={@items == []} class="text-xs italic text-gray-500 dark:text-gray-300">None</p>
      </div>
      <button
        :if={not @read_only}
        type="button"
        id={"#{@id}-add"}
        phx-click="add_row"
        phx-value-list={@list}
        phx-target={@target}
        class="mt-2 alternera-btn alternera-btn-outline alternera-btn-xs"
      >
        + Add
      </button>
    </div>
    """
  end

  # The draft in the shape `TestsPanel.result_detail/1` reads a test in,
  # for the values it hides from a failure.
  defp draft_test(draft) do
    %{
      input: draft["input"],
      stubs: draft["stubs"] || [],
      store_seed: draft["store_seed"],
      expectations: draft["expectations"]
    }
  end

  # ---- Last run --------------------------------------------------------------

  @doc """
  The Last run panel: the outcome in words on its colour-blind-safe pill,
  how many assertions held, what it ran against, and what failed with an
  Ignore this header / path that adds it to the draft's Ignore lists.
  """
  attr :last_run, :map, default: nil, doc: "`%{result, against}`, nil before a run"
  attr :running, :boolean, required: true
  attr :owner_draft, :map, default: nil
  attr :draft, :map, required: true
  attr :read_only, :boolean, required: true
  attr :masked, :boolean, required: true
  attr :tenant_id, :string, default: nil, doc: "for a masked value's token"
  attr :target, :any, required: true
  attr :dom_prefix, :string, required: true

  def last_run(assigns) do
    result = assigns.last_run && assigns.last_run.result

    assigns =
      assigns
      |> assign(:result, result)
      |> assign(:outcome, result && result.outcome)
      |> assign(:counts, result && counts(result))
      |> assign(:call, result && get_in(result, [Access.key(:observed), Access.key(:call)]))

    ~H"""
    <aside id={@dom_prefix <> "pte-last-run"} class="alternera-card p-4 text-sm">
      <h4 class="text-sm font-semibold text-gray-900 dark:text-gray-100">Last run</h4>
      <p
        :if={@running}
        id={@dom_prefix <> "pte-running"}
        role="status"
        class="mt-2 inline-flex items-center text-xs text-gray-600 dark:text-gray-300"
      >
        <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
      </p>
      <p
        :if={is_nil(@result) and not @running}
        id={@dom_prefix <> "pte-not-run"}
        class="mt-2 text-xs text-gray-600 dark:text-gray-300"
      >
        <%= cond do %>
          <% @read_only -> %>
            Not run here.
          <% @owner_draft -> %>
            Not run yet. Run tries this test as it stands here, unsaved, against the unsaved draft of {@owner_draft.name}.
          <% true -> %>
            Not run yet. Run tries this test as it stands here, unsaved, against the saved pipelines.
        <% end %>
      </p>
      <div :if={@result} class="mt-2 space-y-2">
        <div class="flex flex-wrap items-center gap-2">
          <span
            id={@dom_prefix <> "pte-outcome"}
            data-outcome={@outcome}
            class={["alternera-pill", TestsPanel.outcome_pill(@outcome)]}
          >
            {TestsPanel.outcome_label(@outcome)}
          </span>
          <span
            :if={@counts}
            id={@dom_prefix <> "pte-counts"}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {elem(@counts, 0)} of {elem(@counts, 1)} assertions held
          </span>
        </div>
        <p id={@dom_prefix <> "pte-against"} class="text-xs text-gray-600 dark:text-gray-300">
          {against_text(@last_run.against)}
        </p>
        <div
          :if={@call}
          id={@dom_prefix <> "pte-call-outcome"}
          data-outcome={@call.outcome}
          class="text-xs text-gray-700 dark:text-gray-200"
        >
          <div class="flex items-center justify-between gap-2">
            <p>{call_text(@call)}</p>
            <EditorFind.editor_find
              :if={@call.outcome == :returned and not @masked and @call.result not in [nil, ""]}
              id={@dom_prefix <> "pte-call-result-find"}
              target_id={@dom_prefix <> "pte-call-result"}
              mode="text"
              placeholder="Find in result"
              input_class="w-36"
            />
          </div>
          <pre
            :if={@call.outcome == :returned and not @masked and @call.result not in [nil, ""]}
            id={@dom_prefix <> "pte-call-result"}
            class="mt-1 max-h-48 overflow-auto rounded bg-gray-50 dark:bg-gray-900 p-2 font-mono whitespace-pre-wrap break-all"
          >{call_result_text(@call.result)}</pre>
        </div>
        <TestsPanel.result_detail
          dom_id={@dom_prefix <> "pte-result"}
          result={@result}
          masked={@masked}
          tenant_id={@tenant_id}
          test={draft_test(@draft)}
        >
          <:failure_actions :let={failure}>
            <div :if={not @read_only and not @masked} class="flex flex-col items-start gap-1">
              <button
                :for={{kind, value} <- ignorable(failure, @draft)}
                type="button"
                phx-click={if kind == :header, do: "ignore_header", else: "ignore_path"}
                phx-value-name={value}
                phx-target={@target}
                title={if kind == :header, do: "Ignore header #{value}", else: "Ignore #{value}"}
                class="whitespace-nowrap text-xs text-blue-600 hover:underline dark:text-blue-400"
              >
                {if kind == :header, do: "Ignore this header", else: "Ignore #{value}"}
              </button>
            </div>
          </:failure_actions>
        </TestsPanel.result_detail>
      </div>
    </aside>
    """
  end

  # How a call test's call ended (`TestRun`'s observed `call`).
  defp call_text(%{outcome: :returned, result: result}) when result in [nil, ""],
    do: "The call returned nothing."

  defp call_text(%{outcome: :returned}), do: "The call returned:"
  defp call_text(%{outcome: :answered}), do: "A step of the call answered the request itself."

  defp call_text(%{outcome: :failed, error: %{} = error}) do
    case error do
      %{type: type, message: message} when is_binary(type) ->
        "The call failed (#{type}): #{message}"

      %{message: message} when is_binary(message) ->
        "The call failed: #{message}"

      _none ->
        "The call failed."
    end
  end

  defp call_text(_call), do: "The call failed."

  defp call_result_text(result) when is_binary(result), do: result
  defp call_result_text(result), do: Jason.encode!(result, pretty: true)

  # A call's ordinal counts from 0: the first call a step makes is "call 1".
  defp ordinal_text(ordinal) when is_integer(ordinal), do: "call #{ordinal + 1}"
  defp ordinal_text(_none), do: "call 1"

  defp against_text({:draft, name}), do: "Ran against the unsaved draft of #{name}."
  defp against_text(_saved), do: "Ran against the saved pipeline."

  # How many of the run's assertions held: `{passed, total}`, nil when
  # nothing was compared.
  # A group's result says whether it held (`passed`) and how many of its
  # assertions did (`passed_count`).
  defp counts(%{assertion_results: %{total: total, passed_count: passed}})
       when is_integer(total) and total > 0,
       do: {passed, total}

  defp counts(_result), do: nil

  @doc """
  What a failing assertion offers to leave out of the test (`failure`, a
  `TestRun` result's `detail.failed` entry): `{:header, name}` for a header
  (its name read from the draft's assertion), `{:path, path}` for each JSON
  path two bodies differ at, less what the draft ignores already.
  """
  @spec ignorable(map(), map()) :: [{:header | :path, String.t()}]
  def ignorable(failure, draft) do
    case to_string(failure[:type]) do
      type when type in ["request_header", "response_header"] ->
        with %{"header_name" => name} when is_binary(name) and name != "" <-
               find_assertion(draft["expectations"], failure[:id]),
             false <- String.downcase(name) in downcased(draft["ignored_headers"]) do
          [{:header, name}]
        else
          _ -> []
        end

      type when type in ["request_body", "response_body"] ->
        ignored = draft["ignored_paths"] || []

        for path <- List.wrap(failure[:paths]), path not in ignored, do: {:path, path}

      _other ->
        []
    end
  end

  defp downcased(names), do: names |> List.wrap() |> Enum.map(&String.downcase(to_string(&1)))

  @doc "The assertion with `id` anywhere in `group`, or nil."
  @spec find_assertion(term(), term()) :: map() | nil
  def find_assertion(%{} = group, id) when not is_nil(id) do
    Enum.find(List.wrap(group["assertions"]), &(&1["id"] == id)) ||
      Enum.find_value(List.wrap(group["groups"]), &find_assertion(&1, id))
  end

  def find_assertion(_group, _id), do: nil

  # ---- Pieces ----------------------------------------------------------------

  # A request's or an answer's body under its own "Body" label. Read-only it
  # is the monitor's body viewer (`body_text_display`, JSON and XML formatted
  # and coloured, without the buttons that reread a recorded body); editable
  # it is a textarea with the Tests editor's Format button (`PrettifyJson`).
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, default: nil
  attr :headers, :list, default: nil, doc: "the message's headers, for its content type"
  attr :read_only, :boolean, required: true
  attr :rows, :string, required: true
  attr :class, :string, default: nil

  defp body_field(assigns) do
    content = to_string(assigns.value || "")
    assigns = assign(assigns, :content, content)

    # Only the viewer shows it formatted: a textarea shows what is typed, so
    # an edit does not parse the body again for nothing.
    assigns =
      if assigns.read_only and content != "" do
        content_type = content_type(assigns.headers)
        json? = JsonFormatter.json_content?(content_type, content)
        xml? = not json? and XmlFormatter.xml_content?(content_type, content)
        assign(assigns, shown: formatted(content, json?, xml?), json?: json?, xml?: xml?)
      else
        assigns
      end

    ~H"""
    <div class={@class}>
      <div class="mb-1 flex items-center justify-between gap-2">
        <%!-- A label only for the textarea: read-only there is no control. --%>
        <h6
          :if={@read_only}
          id={@id <> "-label"}
          class="text-xs font-semibold text-gray-700 dark:text-gray-200"
        >
          Body
        </h6>
        <label
          :if={not @read_only}
          id={@id <> "-label"}
          for={@id}
          class="block text-xs font-semibold text-gray-700 dark:text-gray-200"
        >
          Body
        </label>
        <div class="flex items-center gap-2">
          <EditorFind.editor_find
            :if={not @read_only or @content != ""}
            id={@id <> "-find"}
            target_id={@id}
            mode={if(@read_only, do: "text", else: "textarea")}
            placeholder="Find in body"
            input_class="w-36"
          />
          <.alternera_button
            :if={not @read_only}
            id={@id <> "-format"}
            variant="secondary"
            size="xs"
            phx-click={JS.dispatch("prettify-json", to: "#" <> @id)}
            title="Format JSON, XML, or HTML"
          >
            <.icon name="hero-sparkles" class="w-3 h-3 mr-1" /> Format
          </.alternera_button>
        </div>
      </div>
      <%= cond do %>
        <% not @read_only -> %>
          <div class="relative">
            <textarea
              name={@name}
              id={@id}
              rows={@rows}
              spellcheck="false"
              phx-debounce="300"
              phx-hook="PrettifyJson"
              class="alternera-input-sm w-full font-mono text-xs"
            >{@content}</textarea>
            <EditorFind.find_mirror for={@id} />
          </div>
        <% @content == "" -> %>
          <p id={@id} class="text-xs italic text-gray-600 dark:text-gray-300">Empty.</p>
        <% true -> %>
          <AlterneraDetailsView.body_text_display
            content={@shown}
            body_id={@id}
            record_id={@id}
            record_type="pipeline_test"
            is_json={@json?}
            is_xml={@xml?}
            is_prettified={@shown != @content}
            format_controls={false}
          />
      <% end %>
    </div>
    """
  end

  defp content_type(headers) when is_list(headers) do
    Enum.find_value(headers, "", fn row ->
      case pair(row) do
        [key, value] -> if String.downcase(key) == "content-type", do: value
      end
    end)
  end

  defp content_type(_headers), do: ""

  defp formatted(content, true = _json?, _xml?) do
    case JsonFormatter.prettify_json(content) do
      {:ok, pretty} -> pretty
      :error -> content
    end
  end

  defp formatted(content, _json?, true = _xml?) do
    case XmlFormatter.prettify_xml(content) do
      {:ok, pretty} -> pretty
      :error -> content
    end
  end

  defp formatted(content, _json?, _xml?), do: content

  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "the field name the rows go under"
  attr :pairs, :list, required: true
  attr :list, :string, required: true, doc: "`add_row` / `remove_row`'s list"
  attr :stub, :string, default: nil, doc: "the answer whose headers these are"
  attr :read_only, :boolean, required: true
  attr :target, :any, required: true
  attr :add_label, :string, required: true
  attr :what, :string, default: "header", doc: "what a row is, for its labels"

  defp pair_rows(assigns) do
    assigns = assign(assigns, :rows, Enum.map(assigns.pairs, &pair/1))

    ~H"""
    <div id={@id} class="space-y-1.5">
      <p
        :if={@read_only and @rows == []}
        id={"#{@id}-none"}
        class="text-xs italic text-gray-600 dark:text-gray-300"
      >
        None.
      </p>
      <div
        :for={{[key, value], index} <- Enum.with_index(@rows)}
        id={"#{@id}-#{index}"}
        class="flex items-center gap-2"
      >
        <input
          type="text"
          name={"#{@name}[#{index}][name]"}
          value={key}
          placeholder="name"
          aria-label={String.capitalize(@what) <> " name"}
          phx-debounce="300"
          class="alternera-input-sm w-1/3 min-w-0 font-mono"
        />
        <input
          type="text"
          name={"#{@name}[#{index}][value]"}
          value={value}
          placeholder="value"
          aria-label={String.capitalize(@what) <> " value"}
          phx-debounce="300"
          class="alternera-input-sm min-w-0 flex-1 font-mono"
        />
        <button
          :if={not @read_only}
          type="button"
          id={"#{@id}-#{index}-remove"}
          phx-click="remove_row"
          phx-value-list={@list}
          phx-value-index={index}
          phx-value-stub={@stub}
          phx-target={@target}
          aria-label={"Remove this " <> @what}
          title={"Remove this " <> @what}
          class="alternera-icon-btn"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <button
        :if={not @read_only}
        type="button"
        id={"#{@id}-add"}
        phx-click="add_row"
        phx-value-list={@list}
        phx-value-stub={@stub}
        phx-target={@target}
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        {@add_label}
      </button>
    </div>
    """
  end

  @doc "A header or label row as `[name, value]`, whatever shape it was stored in."
  @spec pair(term()) :: [String.t()]
  def pair([key, value]), do: [to_string(key || ""), to_string(value || "")]
  def pair({key, value}), do: [to_string(key || ""), to_string(value || "")]
  def pair(%{"name" => key, "value" => value}), do: pair([key, value])
  def pair(other) when is_binary(other), do: [other, ""]
  def pair(other), do: [inspect(other), ""]
end
