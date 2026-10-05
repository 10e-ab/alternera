defmodule ReactiveProxyWeb.PipelinesLive.PreviewPanel do
  @moduledoc """
  The pipeline editor's preview of a pipeline against the exchange it was
  made from (`source_exchange_id`).

  `load_exchange/3` reads the exchange raw, once per editor session;
  `run/4` runs `ReactiveProxy.Pipelines.Preview` on the pipeline as the
  editor holds it (saved or not) against it and masks the result for the
  viewer (`MaskingAccess.scope/2`) on every run, so the panel never shows a
  value the monitor would mask. Nothing is sent or written, which is why a member who may
  only read the pipeline can run it too.

  `panel/1` renders the header (exchange, View Exchange link, Refresh
  button, which reads the exchange again) and, once run, the result: the match with each condition, the
  request and response before and after with a per-header diff, the
  directives Configuration steps would set, each step's outcome and each
  body as the staleness review's line diff (`DiffComponents.colorized_diff/1`
  over `ResponseDiffer.diff_bodies/3`), the full bodies behind a toggle,
  formatted and coloured by `ReactiveDetailsView.body_display/1`. The
  diffs and the body views are `Components.BeforeAfterComponents`, shared
  with the Pipeline Executions modal's Changes view.
  """
  use Phoenix.Component

  require Logger

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Pipelines.Preview
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxyWeb.Components.BeforeAfterComponents
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents

  @type state :: nil | {:ok, map()} | :gone | :error

  @typedoc "The exchange a preview runs against, as `load_exchange/3` answers."
  @type exchange_state :: {:ok, struct()} | :gone | :error

  @doc """
  Reads exchange `exchange_id` raw, as `user` in `tenant_id`. Answers
  `{:ok, exchange}`, `:gone` when the exchange is no longer stored, or
  `:error` when it could not be read. The editor reads it once per session
  and hands it to every `run/4`; the values it holds are masked at run
  time, never stored masked.
  """
  @spec load_exchange(String.t(), term(), String.t()) :: exchange_state()
  def load_exchange(exchange_id, user, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        if not_found?(error) do
          Logger.info("Pipeline preview: exchange #{exchange_id} is no longer stored")
          :gone
        else
          Logger.error(
            "Pipeline preview: failed to read exchange #{exchange_id}: #{inspect(error)}"
          )

          :error
        end
    end
  end

  @doc """
  Previews `pipeline` (the map `Preview.run/3` takes) against the exchange
  `load_exchange/3` answered, masked for `user` in `tenant_id`. Answers
  `{:ok, result}` with the masked result plus the `:host_pattern` it ran
  with, `:error` when the preview failed, and passes `:gone` and `:error`
  from the load through.
  """
  @spec run(map(), exchange_state(), term(), String.t()) :: state()
  def run(pipeline, {:ok, exchange}, user, tenant_id),
    do: preview(pipeline, exchange, user, tenant_id)

  def run(_pipeline, state, _user, _tenant_id) when state in [:gone, :error], do: state

  # A preview that raises must not take the editor, and its unsaved work,
  # down with it.
  defp preview(pipeline, exchange, user, tenant_id) do
    result =
      pipeline
      |> Preview.run(exchange)
      |> Preview.mask(MaskingAccess.scope(user, tenant_id))

    {:ok, Map.put(result, :host_pattern, Map.get(pipeline, :host_pattern))}
  rescue
    error ->
      Logger.error(
        "Pipeline preview failed for exchange #{exchange.id}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  @doc "The preview panel."
  attr :exchange_id, :string, required: true
  attr :preview, :any, required: true, doc: "`t:state/0`"
  attr :target, :any, required: true

  def panel(assigns) do
    ~H"""
    <section
      id="pipeline-preview"
      class="p-4 rounded-md border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="min-w-0">
          <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
            Preview against the recorded exchange
          </h4>
          <p
            :if={match?({:ok, _}, @preview)}
            id="pipeline-preview-exchange"
            class="mt-1 text-xs font-mono text-gray-600 dark:text-gray-300 break-all"
          >
            {elem(@preview, 1).request.before.method} {elem(@preview, 1).request.before.url}
          </p>
        </div>
        <div class="flex items-center gap-2">
          <.link
            id="pipeline-preview-view-exchange"
            navigate={"/search?exchange_id=#{@exchange_id}"}
            class="inline-flex items-center px-2 py-1 text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-600 rounded-md hover:bg-blue-50 dark:hover:bg-blue-900/20"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 mr-1" /> View Exchange
          </.link>
          <button
            type="button"
            id="pipeline-preview-run"
            phx-click="run_preview"
            phx-target={@target}
            title="Read the exchange again and re-run the preview"
            class="inline-flex items-center px-2 py-1 text-xs font-medium rounded-md bg-gray-100 text-gray-700 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
          </button>
        </div>
      </div>

      <p class="mt-2 text-xs text-gray-500 dark:text-gray-300">
        Runs this pipeline as it stands in the editor, saved or not, against the exchange it was made from, and again after every change. Nothing is sent or stored.
      </p>

      <p
        :if={@preview == :gone}
        id="pipeline-preview-gone"
        class="mt-3 text-sm text-gray-600 dark:text-gray-300"
      >
        The exchange this pipeline was made from is no longer stored.
      </p>

      <p
        :if={@preview == :error}
        id="pipeline-preview-error"
        role="alert"
        class="mt-3 text-sm text-red-600 dark:text-red-400"
      >
        Could not read the exchange.
      </p>

      <.result :if={match?({:ok, _}, @preview)} result={elem(@preview, 1)} />
    </section>
    """
  end

  attr :result, :map, required: true

  defp result(assigns) do
    ~H"""
    <div id="pipeline-preview-result" class="mt-3 space-y-4">
      <.match match={@result.match} host_pattern={@result.host_pattern} />

      <div id="pipeline-preview-request" class="space-y-2">
        <h5 class={heading_class()}>Request</h5>
        <BeforeAfterComponents.line_diff
          id="pipeline-preview-request-method"
          label="Method"
          old={@result.request.before.method}
          new={@result.request.after.method}
        />
        <BeforeAfterComponents.line_diff
          id="pipeline-preview-request-url"
          label="URL"
          old={@result.request.before.url}
          new={@result.request.after.url}
        />
        <BeforeAfterComponents.header_diff
          id="pipeline-preview-request-headers"
          old={@result.request.before.headers}
          new={@result.request.after.headers}
        />
      </div>

      <div
        :if={map_size(@result.directives) > 0}
        id="pipeline-preview-directives"
        class="space-y-1"
      >
        <h5 class={heading_class()}>Directives</h5>
        <ul class="text-xs font-mono text-gray-700 dark:text-gray-300 space-y-0.5">
          <li
            :for={{key, value} <- Enum.sort_by(@result.directives, &to_string(elem(&1, 0)))}
            data-directive={key}
          >
            {key} {format_value(value)}
          </li>
        </ul>
      </div>

      <div :if={@result.request_outcomes != []} class="space-y-1">
        <h5 class={heading_class()}>Request steps</h5>
        <PipelineExecutionComponents.step_outcomes
          id="pipeline-preview-request-steps"
          steps={@result.request_outcomes}
        />
      </div>

      <div id="pipeline-preview-response" class="space-y-2">
        <h5 class={heading_class()}>Response</h5>
        <%= if @result.response do %>
          <BeforeAfterComponents.line_diff
            id="pipeline-preview-response-status"
            label="Status"
            old={@result.response.before.status}
            new={@result.response.after.status}
          />
          <BeforeAfterComponents.header_diff
            id="pipeline-preview-response-headers"
            old={@result.response.before.headers}
            new={@result.response.after.headers}
          />
          <PipelineExecutionComponents.step_outcomes
            :if={@result.response.outcomes != []}
            id="pipeline-preview-response-steps"
            steps={@result.response.outcomes}
          />
        <% else %>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            The exchange has no recorded response.
          </p>
        <% end %>
      </div>

      <.body_preview
        id="pipeline-preview-body-request"
        side={:request}
        label="Request body"
        body={@result.bodies.request}
      />
      <.body_preview
        id="pipeline-preview-body-response"
        side={:response}
        label="Response body"
        body={@result.bodies.response}
      />
    </div>
    """
  end

  attr :match, :map, required: true
  attr :host_pattern, :string, default: nil

  defp match(assigns) do
    ~H"""
    <div
      id="pipeline-preview-match"
      data-matched={to_string(@match.matched?)}
      class="space-y-1"
    >
      <div class="flex items-center gap-2">
        <h5 class={heading_class()}>Match</h5>
        <span class={[
          "px-1.5 py-0.5 rounded text-xs font-medium",
          if(@match.matched?,
            do: "bg-green-100 text-green-800 dark:bg-green-900/40 dark:text-green-300",
            else: "bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300"
          )
        ]}>
          {if @match.matched?, do: "matched", else: "not matched"}
        </span>
      </div>
      <ul class="text-xs text-gray-700 dark:text-gray-300 space-y-0.5">
        <li id="pipeline-preview-host" data-holds={to_string(@match.host?)} class="flex gap-1">
          <.holds holds?={@match.host?} />
          <span>host pattern <code class="font-mono">{@host_pattern}</code></span>
        </li>
        <li
          :for={{entry, index} <- Enum.with_index(@match.conditions)}
          id={"pipeline-preview-condition-#{index}"}
          data-holds={to_string(entry.holds?)}
          class="flex gap-1"
        >
          <.holds holds?={entry.holds?} />
          <span class="font-mono break-all">{condition_label(entry.condition)}</span>
        </li>
      </ul>
    </div>
    """
  end

  attr :holds?, :boolean, required: true

  defp holds(assigns) do
    ~H"""
    <.icon
      :if={@holds?}
      name="hero-check-circle"
      class="w-4 h-4 flex-shrink-0 text-green-600 dark:text-green-400"
    />
    <.icon
      :if={not @holds?}
      name="hero-x-circle"
      class="w-4 h-4 flex-shrink-0 text-red-600 dark:text-red-400"
    />
    """
  end

  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :label, :string, required: true
  attr :body, :any, required: true

  defp body_preview(%{body: nil} = assigns), do: ~H""

  defp body_preview(%{body: {:skipped, _reason}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <h5 class={heading_class()}>{@label}</h5>
      <p class="text-amber-700 dark:text-amber-400">Not previewed: {elem(@body, 1)}.</p>
    </div>
    """
  end

  defp body_preview(%{body: %{before: _, after: _}} = assigns) do
    ~H"""
    <BeforeAfterComponents.body_change id={@id} side={@side} label={@label} body={@body}>
      <PipelineExecutionComponents.step_outcomes
        :if={Map.get(@body, :outcomes, []) != []}
        id={"#{@id}-steps"}
        steps={@body.outcomes}
      />
    </BeforeAfterComponents.body_change>
    """
  end

  defp body_preview(assigns), do: ~H""

  @doc false
  # Every header of either side, with what the steps did to it.
  defdelegate header_rows(before, after_headers), to: BeforeAfterComponents

  defp heading_class, do: BeforeAfterComponents.heading_class()

  # One condition as a line: its type, operator and what it compares.
  defp condition_label(condition) when is_map(condition) do
    [
      condition["type"],
      condition["operator"],
      condition["json_path"] || condition["xpath"],
      condition["pattern"],
      condition["value"],
      condition["expected_value"]
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join(" ", &format_value/1)
  end

  defp condition_label(condition), do: format_value(condition)

  defp format_value(value), do: BeforeAfterComponents.format_value(value)
end
