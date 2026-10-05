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
  formatted and coloured by `ReactiveDetailsView.body_display/1`.
  """
  use Phoenix.Component

  require Logger

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Pipelines.Preview
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing.ResponseDiffer
  alias ReactiveProxyWeb.Components.DiffComponents
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents
  alias ReactiveProxyWeb.Components.ReactiveDetailsView
  alias ReactiveProxyWeb.JsonFormatter

  # How much of a body the panel shows; the rest is cut with a note.
  @body_display_max 16_384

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
        <.line_diff
          id="pipeline-preview-request-method"
          label="Method"
          old={@result.request.before.method}
          new={@result.request.after.method}
        />
        <.line_diff
          id="pipeline-preview-request-url"
          label="URL"
          old={@result.request.before.url}
          new={@result.request.after.url}
        />
        <.header_diff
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
          <.line_diff
            id="pipeline-preview-response-status"
            label="Status"
            old={@result.response.before.status}
            new={@result.response.after.status}
          />
          <.header_diff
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
  attr :label, :string, required: true
  attr :old, :any, required: true
  attr :new, :any, required: true

  defp line_diff(assigns) do
    assigns = assign(assigns, :changed?, assigns.old != assigns.new)

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class="text-xs">
      <span class="text-gray-500 dark:text-gray-400">{@label}</span>
      <%= if @changed? do %>
        <div class="font-mono break-all text-red-700 dark:text-red-400 line-through">
          {format_value(@old)}
        </div>
        <div class="font-mono break-all text-green-700 dark:text-green-400">
          {format_value(@new)}
        </div>
      <% else %>
        <span class="ml-1 font-mono break-all text-gray-800 dark:text-gray-200">
          {format_value(@old)}
        </span>
      <% end %>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :old, :map, required: true
  attr :new, :map, required: true

  defp header_diff(assigns) do
    assigns = assign(assigns, :rows, header_rows(assigns.old, assigns.new))

    ~H"""
    <div id={@id} class="text-xs">
      <span class="text-gray-500 dark:text-gray-400">Headers</span>
      <p :if={@rows == []} class="text-gray-500 dark:text-gray-300">None</p>
      <table :if={@rows != []} class="mt-1 w-full table-fixed">
        <tbody>
          <tr
            :for={row <- @rows}
            data-header={row.name}
            data-status={row.status}
            class={header_row_class(row.status)}
          >
            <td class="w-1/3 pr-2 py-0.5 align-top font-mono break-all">{row.name}</td>
            <td class="py-0.5 align-top font-mono break-all">
              <%= case row.status do %>
                <% :changed -> %>
                  <div class="line-through text-red-700 dark:text-red-400">{row.old}</div>
                  <div class="text-green-700 dark:text-green-400">{row.new}</div>
                <% :removed -> %>
                  <span class="line-through">{row.old}</span>
                <% :added -> %>
                  {row.new}
                <% :same -> %>
                  {row.old}
              <% end %>
            </td>
            <td class="w-16 py-0.5 align-top text-right">
              <span :if={row.status != :same}>{row.status}</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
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
    changed? = assigns.body.before != assigns.body.after

    {diff, cut?} =
      if changed?,
        do: body_diff(assigns.body),
        else: {nil, false}

    assigns =
      assigns
      |> assign(:before_view, body_view(assigns, assigns.body.before, "before"))
      |> assign(:after_view, body_view(assigns, assigns.body.after, "after"))
      |> assign(:changed?, changed?)
      |> assign(:diff, diff)
      |> assign(:diff_cut?, cut?)
      # A diff with no removed or added line (a binary summary, JSON that
      # differs only in formatting) is shown whole: the context filter would
      # leave nothing of it.
      |> assign(:context_lines, if(DiffComponents.changed_lines?(diff), do: 3))

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class="space-y-1 text-xs">
      <div class="flex items-center justify-between gap-2">
        <h5 class={heading_class()}>{@label}</h5>
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click={
            JS.toggle(to: "##{@id}-full")
            |> JS.toggle(to: "##{@id}-toggle-show", display: "inline")
            |> JS.toggle(to: "##{@id}-toggle-hide", display: "inline")
          }
          class="text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          <span id={"#{@id}-toggle-show"}>Show full bodies</span>
          <span id={"#{@id}-toggle-hide"} class="hidden">Hide full bodies</span>
        </button>
      </div>
      <p :if={not @changed?} id={"#{@id}-unchanged"} class="text-gray-500 dark:text-gray-300">
        Unchanged
      </p>
      <div :if={@changed?} class="max-h-80 overflow-y-auto bg-gray-900 rounded">
        <DiffComponents.colorized_diff
          id={"#{@id}-diff"}
          diff={@diff}
          context_lines={@context_lines}
        />
      </div>
      <p :if={@diff_cut?} class="text-gray-500 dark:text-gray-300">
        Lines longer than {body_display_max()} characters are cut.
      </p>
      <%!-- The full bodies through the monitor's body viewer, formatted and
           coloured. They are already masked and never come from the
           database, hence `:unmasked` (masking them again changes nothing)
           and no Prettify / Raw buttons, which re-read a stored body. --%>
      <div id={"#{@id}-full"} class="hidden">
        <div class="grid grid-cols-1 lg:grid-cols-2 gap-2">
          <div
            :for={{caption, view} <- [{"Before", @before_view}, {"After", @after_view}]}
            class="min-w-0"
          >
            <ReactiveDetailsView.body_display
              record={view.record}
              masking_scope={:unmasked}
              body_type={viewer_body_type(@side)}
              id={"#{@id}-#{String.downcase(caption)}-container"}
              body_id={"#{@id}-#{String.downcase(caption)}"}
              label={caption}
              format_controls={false}
            />
            <p :if={view.note} class="mt-1 text-gray-500 dark:text-gray-300">{view.note}</p>
          </div>
        </div>
      </div>
      <PipelineExecutionComponents.step_outcomes
        :if={Map.get(@body, :outcomes, []) != []}
        id={"#{@id}-steps"}
        steps={@body.outcomes}
      />
    </div>
    """
  end

  defp body_preview(assigns), do: ~H""

  # The staleness review's diff of a body before and after the steps, with
  # every line cut at the display cap: a one-line body (minified, not JSON)
  # would otherwise come back whole, twice. Answers the diff and whether a
  # line was cut.
  # A body that is not UTF-8 is diffed with no content type, which
  # `diff_bodies/3` answers with its hash-and-size summary rather than a line
  # diff of the raw bytes a text content type would get.
  defp body_diff(body) do
    max = body_display_max()

    content_type =
      if text_body?(body.before) and text_body?(body.after),
        do: Map.get(body, :content_type)

    body.before
    |> ResponseDiffer.diff_bodies(body.after, content_type)
    |> String.split("\n")
    |> Enum.map_reduce(false, fn line, cut? ->
      if String.length(line) > max,
        do: {String.slice(line, 0, max) <> "…", true},
        else: {line, cut?}
    end)
    |> then(fn {lines, cut?} -> {Enum.join(lines, "\n"), cut?} end)
  end

  defp body_display_max, do: @body_display_max

  defp text_body?(body), do: is_nil(body) or (is_binary(body) and String.valid?(body))

  # A body as the panel shows it, as a record-like map for
  # `ReactiveDetailsView.body_display/1` (which formats and colours it) and a
  # note: a body that is not UTF-8 goes in as binary (the viewer's hex
  # preview), text up to the display cap with a note when cut. A JSON body
  # longer than the cap is pretty-printed before it is cut, since the
  # viewer cannot format the cut half itself; anything shorter the viewer
  # formats (JSON, XML, HTML).
  defp body_view(assigns, body, pane) do
    content_type = Map.get(assigns.body, :content_type)
    record_id = "#{assigns.id}-#{pane}"

    {storage_type, text, binary, note} =
      cond do
        body in [nil, ""] ->
          {nil, nil, nil, nil}

        not is_binary(body) ->
          {:inline_text, format_value(body), nil, nil}

        not String.valid?(body) ->
          {:inline_binary, nil, body, nil}

        byte_size(body) > @body_display_max ->
          {:inline_text, body |> pretty_json() |> String.slice(0, @body_display_max), nil,
           "Showing the first #{@body_display_max} characters of #{byte_size(body)} bytes."}

        true ->
          {:inline_text, body, nil, nil}
      end

    %{
      record:
        viewer_record(assigns.side, record_id, storage_type, text, binary, content_type, body),
      note: note
    }
  end

  defp pretty_json(text) do
    case JsonFormatter.prettify_json(text) do
      {:ok, pretty} -> pretty
      :error -> text
    end
  end

  defp viewer_record(:request, id, storage_type, text, binary, content_type, body) do
    %{
      id: id,
      request_storage_type: storage_type,
      request_text_body: text,
      request_binary_body: binary,
      request_content_type: content_type,
      request_body_size: body_size(body),
      request_is_truncated: false,
      request_body_decompressed: false
    }
  end

  defp viewer_record(:response, id, storage_type, text, binary, content_type, body) do
    %{
      id: id,
      response_storage_type: storage_type,
      response_text_body: text,
      response_binary_body: binary,
      response_content_type: content_type,
      response_body_size: body_size(body),
      response_is_truncated: false,
      response_body_decompressed: false
    }
  end

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(_body), do: 0

  # `body_display/1`'s name for each side.
  defp viewer_body_type(:request), do: "probe"
  defp viewer_body_type(:response), do: "response"

  @doc false
  # Every header of either side, with what the steps did to it.
  def header_rows(before, after_headers) do
    before = if is_map(before), do: before, else: %{}
    after_headers = if is_map(after_headers), do: after_headers, else: %{}

    (Map.keys(before) ++ Map.keys(after_headers))
    |> Enum.uniq()
    |> Enum.sort_by(&String.downcase(to_string(&1)))
    |> Enum.map(fn name ->
      {old, new} = {Map.fetch(before, name), Map.fetch(after_headers, name)}

      status =
        case {old, new} do
          {:error, {:ok, _}} -> :added
          {{:ok, _}, :error} -> :removed
          {{:ok, same}, {:ok, same}} -> :same
          _ -> :changed
        end

      %{
        name: to_string(name),
        status: status,
        old: fetched(old),
        new: fetched(new)
      }
    end)
  end

  defp fetched({:ok, value}), do: format_value(value)
  defp fetched(:error), do: nil

  defp header_row_class(:added), do: "bg-green-50 dark:bg-green-900/20"
  defp header_row_class(:removed), do: "bg-red-50 dark:bg-red-900/20"
  defp header_row_class(:changed), do: "bg-amber-50 dark:bg-amber-900/20"
  defp header_row_class(:same), do: "text-gray-700 dark:text-gray-300"

  defp heading_class, do: "text-xs font-semibold text-gray-700 dark:text-gray-300"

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

  defp format_value(value) when is_binary(value), do: value
  defp format_value(value) when is_list(value), do: Enum.map_join(value, ", ", &format_value/1)
  defp format_value(nil), do: ""
  defp format_value(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp format_value(value), do: inspect(value)
end
