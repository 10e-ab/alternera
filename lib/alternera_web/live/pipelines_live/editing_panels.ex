defmodule AlterneraWeb.PipelinesLive.EditingPanels do
  @moduledoc """
  The two panels under the pipeline editor, and the tests editor, while
  it is in an editing session (`Alternera.Editing.Session`):

    * *Changes in this draft* (`changes/1`, `#editing-draft-changes`):
      what the draft changes against the stored pipeline, item by item
      (`Editing.DraftDiff`), with the old and the new value and who
      changed it. Shown only while there is something; a save, *Take
      theirs* or a discard empties it.
    * *Activity* (`activity/1`, `#editing-activity`): the session's log,
      newest first, with back-to-back repeats of one person's edit to one
      field as one line (`ActivityText.condense/1`), the newest eight
      lines unless *Show all* is asked for.

  Both name people with the colours of their chips
  (`EditingPresence.name_color/2`).
  """

  use Phoenix.Component

  require Logger

  alias AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.PipelinesLive.ActivityText
  alias AlterneraWeb.PipelinesLive.EditingPresence

  # The Activity lines shown until *Show all*.
  @activity_shown 8

  @id_prefix_doc "what the panel's DOM ids start with: \"editing\", or the test " <>
                   "editor's \"test-editing\", so its panels and the pipeline editor's " <>
                   "can be on one page (the Workbench's panes)"

  # A value longer than this, or on more than one line, or a map or a
  # list, goes behind *Show diff*.
  @inline_max 60

  # The names of who changed an item shown as chips; the rest are counted.
  @names_shown 2

  @section_titles %{
    "before" => "Before",
    "implementation" => "Implementation",
    "after" => "After",
    "on_error" => "On error"
  }

  @meta_labels %{
    "name" => "Name",
    "description" => "Description",
    "host_pattern" => "Host pattern",
    "priority" => "Priority",
    "enabled" => "Enabled",
    "private" => "Private",
    "deadline_ms" => "Deadline (ms)",
    "body_max_bytes" => "Body limit (bytes)",
    "over_limit" => "Over the limit",
    "failure_log_level" => "Log failures",
    "request_body_index" => "Request body index",
    "response_body_index" => "Response body index",
    "access_groups" => "Access groups",
    "access_clients" => "Access clients",
    "access_scopes" => "Access scopes",
    "source_exchange_id" => "Connected exchange",
    # A test's (`Testing.TestDocument`).
    "type" => "Type",
    "use_host_auth" => "Use host auth",
    "response_delay_ms" => "Response delay (ms)",
    "concurrency_limit" => "Concurrency limit",
    "queue_size" => "Queue size",
    "queue_timeout_ms" => "Queue timeout (ms)",
    "over_limit_status" => "Over-limit status",
    "answer_over_pipeline" => "Also answer requests a pipeline answers itself",
    "status_code" => "Status code",
    "response_content_type" => "Response content type",
    "response_content_encoding" => "Serve compressed as",
    "target_url" => "Target URL",
    "target_method" => "HTTP method",
    "timeout_ms" => "Timeout (ms)",
    "cron_schedule" => "Schedule",
    "schedule_enabled" => "Schedule enabled",
    "environment_id" => "Environment",
    "request_text_body" => "Request body",
    "response_text_body" => "Response body",
    "response_binary_body" => "Response body (binary)",
    "request_binary_body" => "Request body (binary)",
    "response_body_file_path" => "Response body file",
    "request_body_file_path" => "Request body file",
    "created_from_request_id" => "Connected exchange",
    "ignored_diff_patterns" => "Diff ignore rules",
    "assertions" => "Assertions"
  }

  @node_fields %{
    "description" => "description",
    "enabled" => "enabled",
    "on_error" => "error handling",
    "timeout_ms" => "timeout",
    "branches" => "branches",
    "otherwise" => "otherwise",
    "catches" => "catches",
    "settings" => "settings"
  }

  @doc "How many Activity lines show until *Show all*."
  @spec activity_shown() :: pos_integer()
  def activity_shown, do: @activity_shown

  # ── Changes in this draft ───────────────────────────────────────────────

  @doc """
  The draft's changes. `open` is the set of item keys whose diff is
  shown; `target` the editor (`toggle_change_diff` with `key`).
  """
  attr :items, :list, required: true
  attr :participants, :list, default: []
  attr :open, :any, required: true
  attr :target, :any, required: true
  attr :id_prefix, :string, default: "editing", doc: @id_prefix_doc

  def changes(assigns) do
    ~H"""
    <section
      :if={@items != []}
      id={"#{@id_prefix}-draft-changes"}
      data-palette-section="Draft changes"
      class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <AlterneraDetailsView.details_subsection
        id={"#{@id_prefix}-draft-changes-list"}
        title="Changes in this draft"
        remember="editingDraftChanges"
        class=""
      >
        <:aside>
          <span
            id={"#{@id_prefix}-draft-changes-count"}
            class="alternera-pill alternera-pill-gray"
          >
            {length(@items)}
          </span>
        </:aside>
        <ol class="divide-y divide-gray-100 dark:divide-gray-800">
          <.change_row
            :for={item <- @items}
            item={item}
            participants={@participants}
            open?={MapSet.member?(@open, item.key)}
            target={@target}
            id_prefix={@id_prefix}
          />
        </ol>
      </AlterneraDetailsView.details_subsection>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :participants, :list, required: true
  attr :open?, :boolean, required: true
  attr :target, :any, required: true
  attr :id_prefix, :string, required: true

  @doc "One change (a `DraftDiff` item) as a list row; `toggle_change_diff` with its `key` opens its diff."
  def change_row(assigns) do
    item = assigns.item

    assigns =
      assigns
      |> assign(:dom, "#{assigns.id_prefix}-change-" <> EditingPresence.safe(item.key))
      |> assign(:what, what(item))
      |> assign(:values?, item.kind == :changed)
      |> assign(:inline?, inline?(item.from) and inline?(item.to))
      |> assign(:shown, Enum.take(item.by, -@names_shown))
      |> assign(:others, max(length(item.by) - @names_shown, 0))

    ~H"""
    <li
      id={@dom}
      data-change-kind={@item.kind}
      class="py-1.5 text-xs text-gray-700 dark:text-gray-300"
    >
      <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
        <span id={"#{@dom}-what"} class="min-w-0">
          <%= for {kind, text} <- @what do %>
            <code
              :if={kind == :code}
              class="font-mono px-1 rounded bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-200"
            >{text}</code><span :if={kind == :text}>{text}</span>
          <% end %>
        </span>
        <span :if={@values? and @inline?} id={"#{@dom}-values"} class="inline-flex items-center gap-1">
          <span class="font-mono px-1 rounded line-through bg-red-50 text-red-700 dark:bg-red-900/20 dark:text-red-300">
            {show_value(@item.from)}
          </span>
          <span class="text-gray-400" aria-hidden="true">&rarr;</span>
          <span class="font-mono px-1 rounded bg-green-50 text-green-700 dark:bg-green-900/20 dark:text-green-300">
            {show_value(@item.to)}
          </span>
        </span>
        <button
          :if={@values? and not @inline?}
          type="button"
          id={"#{@dom}-toggle"}
          phx-click="toggle_change_diff"
          phx-value-key={@item.key}
          phx-target={@target}
          aria-expanded={to_string(@open?)}
          aria-controls={"#{@dom}-diff"}
          class="text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          {if @open?, do: "Hide diff", else: "Show diff"}
        </button>
        <span class="ml-auto inline-flex items-center gap-1">
          <span
            :for={name <- @shown}
            data-change-by={name}
            class={[
              "inline-flex h-4 items-center px-1.5 rounded-full text-[11px] leading-none font-semibold text-white whitespace-nowrap",
              EditingPresence.name_solid_color(name, @participants)
            ]}
          >
            {name}
          </span>
          <span :if={@others > 0} class="text-gray-500 dark:text-gray-400">
            and {@others} {if @others == 1, do: "other", else: "others"}
          </span>
          <time :if={@item.at} datetime={@item.at} class="text-gray-500 dark:text-gray-400">
            {ago(@item.at)}
          </time>
        </span>
      </div>
      <div :if={@values? and not @inline? and @open?} id={"#{@dom}-diff"} class="mt-2">
        <%!-- The row above already names what changed: no header; the
             panel scrolls already, so no box of its own. --%>
        <VersionDiff.version_changes
          changes={%{label(@item) => diff_values(@item)}}
          header={false}
          max_height={nil}
        />
      </div>
    </li>
    """
  end

  @doc """
  What an item changes, as text and code segments: "Host pattern",
  "Label `team`", "`script-2` added to Before", "`tag` setting
  `url`".
  """
  @spec what(map()) :: [{:text | :code, String.t()}]
  def what(%{node: "meta", field: field}), do: [text: meta_label(field)]
  def what(%{node: "labels", field: key}), do: [text: "Label ", code: key]
  def what(%{node: "match"}), do: [text: "Match conditions"]

  # A test's response header row (by its name), request header and query
  # parameter (`Editing.TestDraftDiff`).
  def what(%{node: "response_headers", kind: kind, field: name}),
    do: [text: "Response header ", code: blank_name(name)] ++ header_change(kind)

  def what(%{node: "request_headers", field: name}), do: [text: "Request header ", code: name]
  def what(%{node: "query_params", field: name}), do: [text: "Query parameter ", code: name]
  def what(%{kind: :added, node: id, to: to}), do: [code: id, text: " added to " <> where(to)]

  def what(%{kind: :removed, node: id, from: from}),
    do: [code: id, text: " removed from " <> where(from)]

  def what(%{kind: :moved, node: id, from: from, to: to}),
    do: [code: id, text: " moved from #{where(from)} to #{where(to)}"]

  def what(%{kind: :renamed, from: from, to: to}),
    do: [code: to_string(from), text: " renamed to ", code: to_string(to)]

  def what(%{node: id, field: "settings." <> key}), do: [code: id, text: " setting ", code: key]
  def what(%{node: id, field: nil}), do: [code: id, text: " changed"]
  def what(%{node: id, field: field}), do: [code: id, text: " " <> node_field(field)]

  defp blank_name(name) when is_binary(name) and name != "", do: name
  defp blank_name(_name), do: "(no name)"

  defp header_change(:added), do: [text: " added"]
  defp header_change(:removed), do: [text: " removed"]
  defp header_change(_kind), do: []

  # The label of the diff box behind *Show diff*.
  defp label(item), do: item |> what() |> Enum.map_join(&elem(&1, 1))

  @doc "A pipeline field as the screens name it."
  @spec meta_label(String.t()) :: String.t()
  def meta_label(field), do: Map.get(@meta_labels, field) || humanize(field)

  @doc "A step's field as the screens name it; a setting by its own name."
  @spec field_label(String.t()) :: String.t()
  def field_label("settings." <> key), do: key
  def field_label(field), do: node_field(field)

  defp node_field(field), do: Map.get(@node_fields, field) || humanize(field)

  defp humanize(field), do: field |> to_string() |> String.replace("_", " ")

  @doc "A step or a list as `Editing.DraftMerge` names it (`before`, `choice-1/branch:0`), in words."
  @spec place(String.t()) :: String.t()
  def place(name), do: name |> String.replace("/", " / ", global: false) |> where()

  # A section by its title; a list in a container as "<id> / <list>".
  defp where(nil), do: "(none)"

  defp where(place) when is_binary(place) do
    case Map.fetch(@section_titles, place) do
      {:ok, title} ->
        title

      :error ->
        case String.split(place, " / ", parts: 2) do
          [container, list] -> "#{container} / #{list_name(list)}"
          _other -> place
        end
    end
  end

  defp where(place), do: inspect(place)

  defp list_name("branch:" <> index), do: "branch #{ordinal(index)}"
  defp list_name("catch:" <> index), do: "catch #{ordinal(index)}"
  defp list_name("try"), do: "steps"
  defp list_name("cache"), do: "steps"
  defp list_name("each"), do: "steps"
  defp list_name("async"), do: "steps"
  defp list_name(list), do: list

  defp ordinal(index) do
    case Integer.parse(index) do
      {n, ""} -> to_string(n + 1)
      _other -> index
    end
  end

  # Short enough to show on the line itself.
  defp inline?(nil), do: true
  defp inline?(value) when is_number(value) or is_boolean(value) or is_atom(value), do: true

  defp inline?(value) when is_binary(value),
    do: String.length(value) <= @inline_max and not String.contains?(value, "\n")

  defp inline?(_value), do: false

  defp show_value(nil), do: "(none)"
  defp show_value(""), do: "(empty)"
  defp show_value(value) when is_binary(value), do: value
  defp show_value(value), do: to_string(value)

  # Maps and lists as indented JSON, so the diff goes line by line.
  @doc "The two values of a change as `VersionDiff` compares them line by line."
  @spec diff_values(%{from: term(), to: term()}) :: %{from: term(), to: term()}
  def diff_values(%{from: from, to: to}), do: %{from: diff_text(from), to: diff_text(to)}

  defp diff_text(nil), do: ""

  defp diff_text(value) when is_map(value) or is_list(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Logger.warning("EditingPanels: a change's value is not JSON: #{inspect(reason)}")
        inspect(value, pretty: true)
    end
  end

  defp diff_text(value) when is_binary(value), do: value
  defp diff_text(value), do: to_string(value)

  # ── Activity ────────────────────────────────────────────────────────────

  @doc """
  The session's log, newest first, back-to-back repeats as one line with
  `×n`. `all?` shows every line, else the newest `activity_shown/0`;
  `target` the editor (`toggle_activity_all`); `noun` names the document.
  """
  attr :activity, :list, required: true
  attr :participants, :list, required: true
  attr :all?, :boolean, default: false
  attr :target, :any, required: true
  attr :noun, :string, default: "pipeline"
  attr :id_prefix, :string, default: "editing", doc: @id_prefix_doc

  def activity(assigns) do
    groups = assigns.activity |> groups(assigns.id_prefix) |> Enum.reverse()

    assigns =
      assigns
      |> assign(:groups, if(assigns.all?, do: groups, else: Enum.take(groups, @activity_shown)))
      |> assign(:more?, length(groups) > @activity_shown)

    ~H"""
    <section
      id={"#{@id_prefix}-activity"}
      data-palette-section="Activity"
      class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <%!-- Not "editing-activity": its toggle id is the Show all button's. --%>
      <AlterneraDetailsView.details_subsection
        id={"#{@id_prefix}-activity-list"}
        title="Activity"
        remember="editingActivity"
        class=""
      >
        <p :if={@groups == []} class="text-xs text-gray-500 dark:text-gray-400">
          No changes since the editor opened this {@noun}'s draft.
        </p>
        <ol class="space-y-1">
          <li
            :for={group <- @groups}
            id={group.id}
            data-activity-count={group.count}
            class="flex items-center gap-2 text-xs text-gray-700 dark:text-gray-300"
          >
            <span
              class={[
                "inline-block w-2 h-2 shrink-0 rounded-full",
                EditingPresence.name_color(group.entry["by"], @participants)
              ]}
              aria-hidden="true"
            ></span>
            <span class="min-w-0 flex-1 truncate">
              {ActivityText.describe(group.entry)}<span
                :if={group.count > 1}
                id={group.id <> "-count"}
                class="ml-1 font-medium text-gray-500 dark:text-gray-400"
              >×{group.count}</span>
            </span>
            <time
              :if={group.entry["at"]}
              datetime={group.entry["at"]}
              class="shrink-0 text-gray-500 dark:text-gray-400"
            >
              {ago(group.entry["at"])}
            </time>
          </li>
        </ol>
        <button
          :if={@more?}
          type="button"
          id={"#{@id_prefix}-activity-toggle"}
          phx-click="toggle_activity_all"
          phx-target={@target}
          class="mt-2 text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          {if @all?, do: "Show fewer", else: "Show all"}
        </button>
      </AlterneraDetailsView.details_subsection>
    </section>
    """
  end

  @doc """
  The log condensed (`ActivityText.condense/1`), oldest first, each group
  with an `id` from its first entry, which stays while the group grows.
  """
  @spec groups([map()], String.t()) :: [%{id: String.t(), entry: map(), count: pos_integer()}]
  def groups(entries, id_prefix \\ "editing") do
    entries
    |> ActivityText.condense()
    |> Enum.map_reduce(entries, fn group, rest ->
      {[first | _], rest} = Enum.split(rest, group.count)
      {Map.put(group, :id, "#{id_prefix}-activity-#{row_id(first)}"), rest}
    end)
    |> elem(0)
  end

  defp row_id(entry) do
    rev = EditingPresence.safe(to_string(entry["rev"]))
    "#{rev}-#{:erlang.phash2({entry["type"], entry["at"], entry["by"], entry["target"]})}"
  end

  # ── time ────────────────────────────────────────────────────────────────

  @doc ~s{An ISO 8601 time as "just now", "5 min ago", "2 h ago" or a date.}
  @spec ago(String.t()) :: String.t()
  def ago(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        seconds = DateTime.diff(DateTime.utc_now(), at)

        cond do
          seconds < 60 -> "just now"
          seconds < 3600 -> "#{div(seconds, 60)} min ago"
          seconds < 86_400 -> "#{div(seconds, 3600)} h ago"
          true -> Calendar.strftime(at, "%Y-%m-%d %H:%M")
        end

      {:error, reason} ->
        Logger.warning(
          "EditingPanels: an entry with a bad time #{inspect(at)}: #{inspect(reason)}"
        )

        ""
    end
  end

  def ago(_at), do: ""
end
