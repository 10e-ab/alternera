defmodule AlterneraProxyWeb.Components.BeforeAfterComponents do
  @moduledoc """
  A request or response before and after pipelines: a value that changed
  (`line_diff/1`), a header list with what happened to each header
  (`header_diff/1`) and a body as the staleness review's line diff with the
  full bodies behind a toggle (`body_change/1`, `body_pane/1`).

  Two surfaces use it: the pipeline editor's preview
  (`PipelinesLive.PreviewPanel`), which runs a pipeline against a recorded
  exchange, and the Pipeline Executions modal's Changes view
  (`ExchangeChanges`), which shows what the pipelines did to an exchange as
  it was recorded.

  Every value comes in already redacted and masked for the viewer
  (`AlterneraProxy.DataMasker.shown_headers/3`, `shown_url/3`,
  `shown_body/3`): the bodies are shown through
  `AlterneraDetailsView.body_display/1` with `masking_scope: :unmasked`
  (masking them again changes nothing) and without the Prettify / Raw
  buttons, which re-read a stored body.

  Whether a value changed is decided by the caller on the values as they
  are, before masking, and passed in (`changed` on `line_diff/1`, the
  changed header names on `header_diff/1`, `:changed?` in a body): a
  masked value a pipeline replaced reads as the mask token on both sides,
  and is still shown as changed, with the mask token struck through and
  again as the new value.
  """
  use Phoenix.Component

  alias AlterneraProxy.Testing.ResponseDiffer
  alias AlterneraProxyWeb.Components.AlterneraDetailsView
  alias AlterneraProxyWeb.Components.CopyButton
  alias AlterneraProxyWeb.Components.DiffComponents
  alias AlterneraProxyWeb.Components.HttpExchangeComponents
  alias AlterneraProxyWeb.JsonFormatter
  alias AlterneraProxyWeb.XmlFormatter
  alias Phoenix.LiveView.JS

  # How much of a body is shown; the rest is cut with a note.
  @body_display_max 16_384

  # Above this, a JSON body is diffed and shown from its start only,
  # pretty-printed without being decoded (`Jason.Formatter`): decoding and
  # re-encoding a 760 KB body for a diff and two panes took ~400 ms, and
  # the pipeline editor's preview renders them on every change. The diff
  # takes the first lines `ResponseDiffer` still diffs line by line (it
  # summarises a longer body), less one for the line the cut leaves open.
  @large_body_bytes 262_144

  # A sampled body (the pipeline editor's preview, `body.sampled`) is shown
  # whole up to this, rather than cut at `@body_display_max`: it is the
  # part of the body the steps ran on, and small by construction.
  @sampled_display_max 65_536

  @doc "The class of a section heading (Request, Response, a body)."
  def heading_class, do: "text-xs font-semibold text-gray-700 dark:text-gray-300"

  @doc """
  One value before and after: struck through and new when it changed, the
  value alone when it did not.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :old, :any, required: true
  attr :new, :any, required: true

  attr :changed, :boolean,
    default: nil,
    doc: "whether the value changed, judged before masking; `old != new` when nil"

  def line_diff(assigns) do
    changed? = if is_nil(assigns.changed), do: assigns.old != assigns.new, else: assigns.changed
    assigns = assign(assigns, :changed?, changed?)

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

  @doc """
  A header list with what happened to each header, in the expanded
  exchange's key/value box (`AlterneraDetailsView.details_kv_list/1`'s
  look: bordered, scrolling past `max-h-48`, one line per value of a
  repeated header, and its copy button). Either `old` and `new` (every
  header of either side, `header_rows/2`) or ready `rows` (`%{name,
  status, old, new}`, status `:same`, `:added`, `:removed`, `:changed` or
  `:set`; a nil `old` on a changed or removed row is a value that was not
  recorded). With `only_changed`, unchanged headers are counted instead of
  listed. `changed` names the headers whose values differ before masking
  (`AlterneraProxy.DataMasker.changed_keys/2`), so one masked on both sides
  still reads as changed.

  A header that is not `:same` gets a coloured stripe and its status as a
  badge; the value it had before is struck through. The copy button
  copies the headers after the change, as shown (masked), one
  `name: value` line per value: the lines that carry `data-kv-key`, which
  a removed header and a struck value do not.
  """
  attr :id, :string, required: true
  attr :old, :map, default: nil
  attr :new, :map, default: nil
  attr :changed, :list, default: []
  attr :rows, :list, default: nil
  attr :only_changed, :boolean, default: false
  attr :label, :string, default: "Headers"

  attr :region_label, :string,
    default: nil,
    doc: "The scroll region's accessible name, when several lists share one label."

  def header_diff(assigns) do
    rows = assigns.rows || header_rows(assigns.old, assigns.new, assigns.changed)

    {shown, same} =
      if assigns.only_changed,
        do: Enum.split_with(rows, &(&1.status != :same)),
        else: {rows, []}

    assigns =
      assigns
      |> assign(:shown, Enum.map(shown, &with_lines/1))
      |> assign(:same_count, length(same))
      |> assign(:empty?, rows == [])

    ~H"""
    <div id={@id} class="text-xs" data-kv-list data-copy-pair-sep=": " data-copy-line-sep="&#10;">
      <div class="flex items-center justify-between">
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
        <CopyButton.copy_button
          :if={Enum.any?(@shown, &(&1.new_lines != []))}
          id={"copy-all-#{@id}"}
          copy_kv={true}
          title={
            if @only_changed,
              do: "Copy the changed #{String.downcase(@label)} to clipboard",
              else: "Copy all #{String.downcase(@label)} after the change to clipboard"
          }
        />
      </div>
      <p :if={@empty?} class="text-gray-500 dark:text-gray-300">None</p>
      <div
        :if={@shown != []}
        tabindex="0"
        role="region"
        aria-label={@region_label || @label}
        class="mt-1 min-w-0 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 overflow-y-auto overflow-x-auto max-h-48"
      >
        <div class="space-y-1">
          <div
            :for={row <- @shown}
            data-header={row.name}
            data-status={row.status}
            class={["flex items-start gap-2", header_row_class(row.status)]}
          >
            <div class="flex-1 min-w-0 space-y-0.5">
              <%!-- The value before: struck through, not copied (no data-kv-key). --%>
              <div :for={value <- row.old_lines} class="flex items-start gap-2">
                <span class="font-medium text-gray-700 dark:text-gray-300 mr-2 break-all">
                  {row.name}:
                </span>
                <span class="break-all flex-1 min-w-0 line-through text-red-700 dark:text-red-400">
                  {value}
                </span>
              </div>
              <%!-- Tight against their tags, as in details_kv_list/1: CopyContent
                   rebuilds the clipboard text from these nodes' textContent. --%>
              <div :for={value <- row.new_lines} class="flex items-start gap-2">
                <span
                  class="font-medium text-gray-700 dark:text-gray-300 mr-2 break-all"
                  data-kv-key
                  phx-no-format
                >{row.name}</span>
                <span
                  data-kv-value
                  phx-no-format
                  class={[
                    "break-all flex-1 min-w-0",
                    new_value_class(row.status),
                    HttpExchangeComponents.masked_value_class(value)
                  ]}
                >{value}</span>
              </div>
            </div>
            <span
              :if={row.status != :same}
              class={["shrink-0 px-1.5 py-0.5 rounded text-[11px]", status_badge_class(row.status)]}
            >
              {row.status}
            </span>
          </div>
        </div>
      </div>
      <p
        :if={@only_changed and @shown == [] and not @empty?}
        id={"#{@id}-unchanged"}
        class="text-gray-500 dark:text-gray-300"
      >
        No header changed.
      </p>
      <p
        :if={@only_changed and @shown != [] and @same_count > 0}
        class="mt-1 text-gray-500 dark:text-gray-300"
      >
        {@same_count} other {if @same_count == 1, do: "header", else: "headers"} unchanged.
      </p>
    </div>
    """
  end

  # The lines a row shows: the value before (struck through) for a changed
  # or removed header, the value after (copied) for the rest, one line per
  # value of a repeated header. A removed header whose value was not
  # recorded still shows its name.
  defp with_lines(row) do
    old_values = Map.get(row, :old_values) || List.wrap(row.old)
    new_values = Map.get(row, :new_values) || List.wrap(row.new)

    {old_lines, new_lines} =
      case row.status do
        :changed -> {old_values, new_values}
        :removed -> {if(old_values == [], do: [""], else: old_values), []}
        :same -> {[], old_values}
        _added_or_set -> {[], new_values}
      end

    Map.merge(row, %{old_lines: old_lines, new_lines: new_lines})
  end

  @doc """
  Every header of either side, with what happened to it. `before` and
  `after_headers` are the headers as shown (masked); `changed` names the
  headers whose values differ before masking, which are `:changed` even
  when both sides show the same mask token.
  """
  def header_rows(before, after_headers, changed \\ []) do
    before = if is_map(before), do: before, else: %{}
    after_headers = if is_map(after_headers), do: after_headers, else: %{}
    changed = MapSet.new(changed, &to_string/1)

    (Map.keys(before) ++ Map.keys(after_headers))
    |> Enum.uniq()
    |> Enum.sort_by(&String.downcase(to_string(&1)))
    |> Enum.map(fn name ->
      {old, new} = {Map.fetch(before, name), Map.fetch(after_headers, name)}

      status =
        case {old, new} do
          {:error, {:ok, _}} ->
            :added

          {{:ok, _}, :error} ->
            :removed

          {{:ok, same}, {:ok, same}} ->
            if MapSet.member?(changed, to_string(name)), do: :changed, else: :same

          _ ->
            :changed
        end

      %{
        name: to_string(name),
        status: status,
        old: fetched(old),
        new: fetched(new),
        old_values: fetched_values(old),
        new_values: fetched_values(new)
      }
    end)
  end

  defp fetched({:ok, value}), do: format_value(value)
  defp fetched(:error), do: nil

  # A repeated header's values, one per line, as the expanded exchange lists them.
  defp fetched_values({:ok, values}) when is_list(values), do: Enum.map(values, &format_value/1)
  defp fetched_values({:ok, value}), do: [format_value(value)]
  defp fetched_values(:error), do: []

  # Neutral rows with a coloured stripe, as in the staleness review: a
  # tinted row background read as brown in dark mode. The negative margin
  # puts the stripe on the box's edge and keeps the text in line with the
  # unchanged rows.
  defp header_row_class(status) when status in [:added, :set],
    do: "-ml-3 pl-2 border-l-4 border-green-500"

  defp header_row_class(:removed), do: "-ml-3 pl-2 border-l-4 border-red-500"
  defp header_row_class(:changed), do: "-ml-3 pl-2 border-l-4 border-amber-500"
  defp header_row_class(:same), do: nil

  # The value after: green when it replaced another, the list's grey else.
  defp new_value_class(:changed), do: "text-green-700 dark:text-green-400"
  defp new_value_class(_status), do: "text-gray-600 dark:text-gray-300"

  defp status_badge_class(status) when status in [:added, :set],
    do: "alternera-pill-green"

  defp status_badge_class(:removed),
    do: "alternera-pill-red"

  defp status_badge_class(:changed),
    do: "alternera-pill-yellow"

  @doc """
  A body before and after: the line diff when it changed ("Unchanged"
  otherwise) and the two full bodies behind a Show / Hide toggle. `body`
  is `%{before: binary, after: binary, content_type: …}`, masked, with
  `:changed?` when the bodies differ before masking (`before != after`
  without it). A body whose change lies wholly in masked or redacted text
  says so in place of a diff with nothing in it. The inner block renders
  last, inside the container. `full_bodies={false}` leaves out the toggle
  and the full bodies, for a surface that shows them already (the expanded
  exchange's After/Before pipelines switch). `show_label={false}` leaves
  out the heading, for a surface whose own heading names the body (the
  pipeline editor's preview, which puts it in a collapsible section).
  """
  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :label, :string, required: true
  attr :body, :map, required: true
  attr :full_bodies, :boolean, default: true
  attr :show_label, :boolean, default: true
  slot :inner_block

  def body_change(assigns) do
    shown_changed? = assigns.body.before != assigns.body.after
    changed? = Map.get(assigns.body, :changed?, shown_changed?)

    {diff, cut?, past_prefix?} =
      if shown_changed?,
        do: body_diff(assigns.body),
        else: {nil, false, false}

    large? = large_json?(assigns.body)

    assigns =
      assigns
      |> assign(:raw_diff, if(shown_changed? and not large?, do: raw_diff(assigns.body, diff)))
      |> assign(:content_type, Map.get(assigns.body, :content_type))
      |> assign(:changed?, changed?)
      |> assign(:masked_change?, changed? and not shown_changed?)
      |> assign(:diff, diff)
      |> assign(:diff_cut?, cut?)
      |> assign(:diff_prefix?, shown_changed? and large? and not past_prefix?)
      |> assign(:diff_past_prefix?, past_prefix?)
      |> assign(:sampled?, is_map(Map.get(assigns.body, :sampled)))
      |> assign(:display_max, display_max(assigns.body))
      # A diff with no removed or added line (a binary summary, JSON that
      # differs only in formatting) is shown whole: the context filter would
      # leave nothing of it.
      |> assign(:context_lines, if(DiffComponents.changed_lines?(diff), do: 3))

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class="space-y-1 text-xs">
      <div
        :if={@show_label or @full_bodies}
        class={[
          "flex items-center gap-2",
          if(@show_label, do: "justify-between", else: "justify-end")
        ]}
      >
        <h5 :if={@show_label} class={heading_class()}>{@label}</h5>
        <%!-- A JSON or XML diff is pretty-printed; the raw one compares the
             bodies as they were sent (key order, spacing, escapes). --%>
        <button
          :if={@raw_diff}
          type="button"
          id={"#{@id}-raw-toggle"}
          phx-click={
            JS.toggle(to: "##{@id}-formatted")
            |> JS.toggle(to: "##{@id}-raw")
            |> JS.toggle(to: "##{@id}-raw-toggle-show", display: "inline")
            |> JS.toggle(to: "##{@id}-raw-toggle-hide", display: "inline")
          }
          class="text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          <span id={"#{@id}-raw-toggle-show"}>Show raw diff</span>
          <span id={"#{@id}-raw-toggle-hide"} class="hidden">Show formatted diff</span>
        </button>
        <button
          :if={@full_bodies}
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
      <p
        :if={@masked_change?}
        id={"#{@id}-masked-change"}
        class="text-gray-500 dark:text-gray-300"
      >
        Changed in masked or redacted text only.
      </p>
      <p
        :if={@diff_past_prefix?}
        id={"#{@id}-diff-past-prefix"}
        class="text-gray-500 dark:text-gray-300"
      >
        The change lies past the first {diff_prefix_lines()} lines, which are the same on both sides; Show full bodies shows the start of each.
      </p>
      <div
        :if={@changed? and not @masked_change? and not @diff_past_prefix?}
        id={"#{@id}-formatted"}
        class="max-h-80 overflow-y-auto bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-700 rounded"
      >
        <DiffComponents.colorized_diff
          id={"#{@id}-diff"}
          diff={@diff}
          context_lines={@context_lines}
        />
      </div>
      <div
        :if={@raw_diff && not @masked_change?}
        id={"#{@id}-raw"}
        class="hidden max-h-80 overflow-y-auto bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-700 rounded"
      >
        <DiffComponents.colorized_diff
          id={"#{@id}-raw-diff"}
          diff={@raw_diff}
          context_lines={if(DiffComponents.changed_lines?(@raw_diff), do: 3)}
        />
      </div>
      <p :if={@diff_cut?} class="text-gray-500 dark:text-gray-300">
        Lines longer than {body_display_max()} characters are cut.
      </p>
      <p :if={@diff_prefix?} id={"#{@id}-diff-prefix"} class="text-gray-500 dark:text-gray-300">
        The diff compares the first {diff_prefix_lines()} lines of each body, pretty-printed.
      </p>
      <div :if={@full_bodies} id={"#{@id}-full"} class="hidden">
        <div class="grid grid-cols-1 lg:grid-cols-2 gap-2">
          <.body_pane
            id={"#{@id}-before"}
            side={@side}
            caption={if(@sampled?, do: "Before (sample)", else: "Before")}
            body={@body.before}
            content_type={@content_type}
            display_max={@display_max}
          />
          <.body_pane
            id={"#{@id}-after"}
            side={@side}
            caption={if(@sampled?, do: "After (sample)", else: "After")}
            body={@body.after}
            content_type={@content_type}
            display_max={@display_max}
          />
        </div>
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  One full body, already masked, through the monitor's body viewer
  (formatted and coloured), cut at the display cap with a note. The viewer's
  container is `<id>-container`, the body itself `<id>`.
  """
  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :caption, :string, required: true
  attr :body, :any, required: true
  attr :content_type, :string, default: nil

  attr :display_max, :integer,
    default: @body_display_max,
    doc: "how much of the body is shown before it is cut with a note"

  def body_pane(assigns) do
    assigns = assign(assigns, :view, body_view(assigns))

    ~H"""
    <div class="min-w-0">
      <AlterneraDetailsView.body_display
        record={@view.record}
        masking_scope={:unmasked}
        body_type={viewer_body_type(@side)}
        id={"#{@id}-container"}
        body_id={@id}
        label={@caption}
        format_controls={false}
      />
      <p :if={@view.note} class="mt-1 text-gray-500 dark:text-gray-300">{@view.note}</p>
    </div>
    """
  end

  # The staleness review's diff of a body before and after, with every line
  # cut at the display cap: a one-line body (minified, not JSON) would
  # otherwise come back whole, twice. Answers the diff and whether a line was
  # cut. A body that is not UTF-8 is diffed with no content type, which
  # `diff_bodies/3` answers with its hash-and-size summary rather than a line
  # diff of the raw bytes a text content type would get.
  # Answers `{diff, cut?, past_prefix?}`: a large JSON body whose first
  # lines are the same on both sides has its change past them, and no diff
  # (one of 4999 unchanged lines would say nothing, at a cost).
  defp body_diff(body) do
    max = body_display_max()

    content_type =
      if text_body?(body.before) and text_body?(body.after),
        do: Map.get(body, :content_type)

    {before, after_body, content_type} =
      if large_json?(body),
        do: {diff_prefix(body.before), diff_prefix(body.after), "text/plain"},
        else: comparable(body.before, body.after, content_type)

    if large_json?(body) and before == after_body do
      {nil, false, true}
    else
      before
      |> ResponseDiffer.diff_bodies(after_body, content_type)
      |> cut_lines(max)
      |> then(fn {diff, cut?} -> {diff, cut?, false} end)
    end
  end

  defp cut_lines(diff, max) do
    diff
    |> String.split("\n")
    |> Enum.map_reduce(false, fn line, cut? ->
      if String.length(line) > max,
        do: {String.slice(line, 0, max) <> "…", true},
        else: {line, cut?}
    end)
    |> then(fn {lines, cut?} -> {Enum.join(lines, "\n"), cut?} end)
  end

  # The diff of the bodies as they were sent, line by line, for a JSON or
  # XML body the formatted diff pretty-printed: nil for any other body, and
  # when the raw diff reads the same as the formatted one.
  defp raw_diff(%{before: before, after: after_body} = body, formatted)
       when is_binary(before) and is_binary(after_body) do
    content_type = Map.get(body, :content_type)

    if (json_text?(content_type, before) and json_text?(content_type, after_body)) or
         (xml?(content_type, before) and xml?(content_type, after_body)) do
      {raw, _cut?} =
        before
        |> ResponseDiffer.diff_bodies(after_body, "text/plain")
        |> cut_lines(body_display_max())

      if raw != formatted, do: raw
    end
  end

  defp raw_diff(_body, _formatted), do: nil

  # XML on both sides is diffed as the panes show it, pretty-printed one
  # element per line (`XmlFormatter`, which drops comments and keeps each
  # side's own declaration, so adding or dropping one shows): a raw line diff of an indented body against the
  # compact XML a script writes marks every line changed. Anything else, or
  # XML that does not parse, is diffed as it is.
  defp comparable(before, after_body, content_type) do
    with true <- xml?(content_type, before) and xml?(content_type, after_body),
         {:ok, pretty_before} <- XmlFormatter.prettify_xml(before),
         {:ok, pretty_after} <- XmlFormatter.prettify_xml(after_body) do
      {pretty_before, pretty_after, "text/plain"}
    else
      _not_xml -> {before, after_body, content_type}
    end
  end

  defp xml?(content_type, body) when is_binary(body),
    do: XmlFormatter.xml_content?(content_type || "", body)

  defp xml?(_content_type, _body), do: false

  defp body_display_max, do: @body_display_max

  defp diff_prefix_lines, do: ResponseDiffer.max_diff_lines() - 1

  # The first `diff_prefix_lines/0` lines of a large JSON body,
  # pretty-printed from enough of its start to fill them.
  defp diff_prefix(text) do
    text
    |> pretty_prefix()
    |> String.split("\n", parts: diff_prefix_lines() + 1)
    |> Enum.take(diff_prefix_lines())
    |> Enum.join("\n")
  end

  # Both sides JSON text, and one of them over `@large_body_bytes`.
  defp large_json?(%{before: before, after: after_body} = body)
       when is_binary(before) and is_binary(after_body) do
    (byte_size(before) > @large_body_bytes or byte_size(after_body) > @large_body_bytes) and
      json_text?(Map.get(body, :content_type), before) and
      json_text?(Map.get(body, :content_type), after_body)
  end

  defp large_json?(_body), do: false

  defp json_text?(content_type, body),
    do: String.valid?(body) and JsonFormatter.json_content?(content_type || "", body)

  # The first `bytes` of a JSON text, pretty-printed as it is: the
  # formatter indents by token, so a cut document formats up to its cut.
  # A cut inside a character is dropped.
  defp pretty_prefix(text, bytes \\ @large_body_bytes) do
    text
    |> binary_part(0, min(byte_size(text), bytes))
    |> String.replace_invalid("")
    |> Jason.Formatter.pretty_print()
  end

  defp text_body?(body), do: is_nil(body) or (is_binary(body) and String.valid?(body))

  # A body as a record-like map for `AlterneraDetailsView.body_display/1` and a
  # note: a body that is not UTF-8 goes in as binary (the viewer's hex
  # preview), text up to the display cap with a note when cut. A JSON body
  # longer than the cap is pretty-printed before it is cut, since the viewer
  # cannot format the cut half itself; anything shorter the viewer formats
  # (JSON, XML, HTML).
  defp body_view(assigns) do
    body = assigns.body

    {storage_type, text, binary, note} =
      cond do
        body in [nil, ""] ->
          {nil, nil, nil, nil}

        not is_binary(body) ->
          {:inline_text, format_value(body), nil, nil}

        not String.valid?(body) ->
          {:inline_binary, nil, body, nil}

        byte_size(body) > assigns.display_max ->
          max = assigns.display_max

          {:inline_text, body |> shown_pretty(assigns.content_type, max) |> String.slice(0, max),
           nil, "Showing the first #{max} characters of #{byte_size(body)} bytes."}

        true ->
          {:inline_text, body, nil, nil}
      end

    %{
      record:
        viewer_record(
          assigns.side,
          assigns.id,
          storage_type,
          text,
          binary,
          assigns.content_type,
          body
        ),
      note: note
    }
  end

  # Only the start of a body is shown: a JSON one is pretty-printed from
  # a prefix enough to fill the cap (`pretty_prefix/2`, never decoding the
  # whole body); other text as it is.
  defp shown_pretty(text, content_type, max) do
    if JsonFormatter.json_content?(content_type || "", text),
      do: pretty_prefix(text, max * 2),
      else: text
  end

  @doc "How much of `body` the panes show: more of a sampled one."
  @spec display_max(map()) :: pos_integer()
  def display_max(%{sampled: %{}}), do: @sampled_display_max
  def display_max(_body), do: @body_display_max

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

  @doc """
  The content type of a text worth `body_pane/1`: a JSON object or array
  with something in it, or well-formed XML. Nil for anything else, a mask
  token such as `[REDACTED]` among them, which stays a line of text.
  """
  @spec structured_content_type(String.t()) :: String.t() | nil
  def structured_content_type(text) when is_binary(text) do
    cond do
      json_collection?(text) -> "application/json"
      XmlFormatter.xml_content?("", text) -> "application/xml"
      true -> nil
    end
  end

  defp json_collection?(text) do
    case Jason.decode(text) do
      {:ok, value} when is_map(value) or is_list(value) -> value not in [%{}, []]
      _not_a_collection -> false
    end
  end

  @doc "A value as one line of text."
  def format_value(value) when is_binary(value), do: value
  def format_value(value) when is_list(value), do: Enum.map_join(value, ", ", &format_value/1)
  def format_value(nil), do: ""
  def format_value(value) when is_atom(value) or is_number(value), do: to_string(value)
  def format_value(value), do: inspect(value)
end
