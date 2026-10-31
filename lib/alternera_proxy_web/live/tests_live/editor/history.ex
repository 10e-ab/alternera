defmodule AlterneraProxyWeb.TestsLive.Editor.History do
  @moduledoc """
  The test editor's History tab, as the pipeline flow's History
  (`PipelinesLive.FlowHistory`): the versions in a column
  (`Components.VersionList`), a click drawing one read only and two ticked
  comparing them. Text draws a version as its text and a comparison as a
  line diff of the two texts, both as the Text layout writes them, masked
  as there (`TextMode.text/2`). A mock or spy has the other layouts too: the
  canvas and Parallel's columns (`Editor.FlowMode`) draw a version, and of a
  comparison the newer one with the nodes that changed marked. A probe has
  Text alone. Restore saves a version's whole state as the test
  (`Testing.TestVersions.restore/4`).

  The versions come 20 a page. Ticks are held by revision, so they stay
  across pages and two on different pages compare; the version drawn may be
  off the page.

  The assign `editor_history` holds the page's `versions` (without their
  states, which are read again when something is drawn, since they carry
  whole bodies), `current`, `page`, `has_next?`, `drawn`, `compare`, `text`,
  `lines`, `changed`, `doc` and `nodes`; nil while the tab has not been opened, or `:error`
  when the versions could not be read.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Testing.TestVersions
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.Components.VersionList
  alias AlterneraProxyWeb.DiffHelper
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutions
  alias AlterneraProxyWeb.TestsLive.Editor.FlowMode
  alias AlterneraProxyWeb.TestsLive.Editor.TextMode

  @per_page 20

  @doc "Reads the versions and draws the newest."
  @spec enter(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def enter(socket) do
    with_versions(socket, fn socket, versions ->
      newest = List.first(versions)

      history =
        paged(
          %{
            current: newest && newest.revision,
            drawn: newest && newest.revision,
            compare: [],
            text: nil,
            lines: nil,
            changed: [],
            doc: nil,
            nodes: []
          },
          versions,
          1
        )

      draw(socket, history, versions)
    end)
  end

  @doc "Shows a page of the versions; what is ticked and drawn stays."
  @spec change_page(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def change_page(socket, page) do
    with_versions(socket, fn socket, versions ->
      history = paged(socket.assigns.editor_history, versions, FlowExecutions.parse_page(page))
      assign(socket, :editor_history, history)
    end)
  end

  # A page past the end shows the last.
  defp paged(history, versions, page) do
    last = max(ceil(length(versions) / @per_page), 1)
    page = min(page, last)

    shown =
      versions
      |> Enum.drop((page - 1) * @per_page)
      |> Enum.take(@per_page)
      |> Enum.map(&Map.delete(&1, :state))

    Map.merge(history, %{versions: shown, page: page, has_next?: page < last})
  end

  @doc "Draws a version; a comparison under way stops."
  @spec pick(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def pick(socket, revision) do
    with_versions(socket, fn socket, versions ->
      history = %{socket.assigns.editor_history | drawn: number(revision), compare: []}
      draw(socket, history, versions)
    end)
  end

  @doc "Ticks or unticks a version; of three ticked the oldest tick goes."
  @spec compare(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def compare(socket, revision) do
    with_versions(socket, fn socket, versions ->
      history = socket.assigns.editor_history
      revision = number(revision)

      ticked =
        if revision in history.compare,
          do: List.delete(history.compare, revision),
          else: Enum.take(history.compare ++ [revision], -2)

      # A tick only stands on a version that exists: a comparison draws both.
      draw(socket, %{history | compare: Enum.filter(ticked, &version(versions, &1))}, versions)
    end)
  end

  @doc "Saves a version as the test, and reads the versions again."
  @spec restore(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def restore(%{assigns: %{read_only: true}} = socket, _revision) do
    Logger.warning("TestsLive.Editor: a restore asked for by a read-only viewer")
    socket
  end

  def restore(socket, revision) do
    %{test: test, current_user: user, tenant_id: tenant_id} = socket.assigns

    with_versions(socket, fn socket, versions ->
      version = Enum.find(versions, &(&1.revision == number(revision)))

      case version && TestVersions.restore(test, version.state, user, tenant_id) do
        {:ok, _test} ->
          send(self(), {:version_restored, test.id})
          enter(socket)

        nil ->
          Logger.warning("TestsLive.Editor: no version #{inspect(revision)} of #{test.id}")
          socket

        {:error, error} ->
          Logger.error("Failed to restore a version of test #{test.id}: #{inspect(error)}")
          send(self(), {:version_restore_failed, test.id})
          socket
      end
    end)
  end

  defp with_versions(socket, fun) do
    %{test: test, tenant_id: tenant_id} = socket.assigns

    case TestVersions.read(test.id, tenant_id) do
      {:ok, versions} ->
        fun.(socket, versions)

      {:error, error} ->
        Logger.error("Failed to read the versions of test #{test.id}: #{inspect(error)}")
        assign(socket, :editor_history, :error)
    end
  end

  defp draw(socket, %{compare: [_one, _other] = compare} = history, versions) do
    [older, newer] = compare |> Enum.sort() |> Enum.map(&version(versions, &1))
    masking = socket.assigns.masking

    assign(socket, :editor_history, %{
      history
      | drawn: newer.revision,
        text: nil,
        lines: DiffHelper.numbered_diff(text(older, masking), text(newer, masking)),
        changed: TestVersions.changed_fields(older.state, newer.state),
        doc: doc(newer, masking),
        nodes: FlowMode.changed_nodes(doc(older, masking), doc(newer, masking))
    })
  end

  defp draw(socket, history, versions) do
    drawn = version(versions, history.drawn)
    text = drawn && text(drawn, socket.assigns.masking)
    doc = drawn && doc(drawn, socket.assigns.masking)

    assign(socket, :editor_history, %{
      history
      | text: text,
        lines: nil,
        changed: [],
        doc: doc,
        nodes: []
    })
  end

  defp version(versions, revision), do: Enum.find(versions, &(&1.revision == revision))

  defp text(version, masking),
    do: version.state |> TestVersions.document() |> TextMode.text(masking)

  defp doc(version, masking),
    do: version.state |> TestVersions.document() |> TextMode.display(masking)

  defp number(revision) when is_integer(revision), do: revision

  defp number(revision) when is_binary(revision) do
    case Integer.parse(revision) do
      {number, ""} -> number
      _other -> nil
    end
  end

  defp number(_other), do: nil

  attr :history, :any, required: true
  attr :current_user, :any, required: true
  attr :can_restore, :boolean, required: true
  attr :layout, :atom, default: :text, doc: "the layout picked; a probe's stays Text"
  attr :selected, :string, default: nil
  attr :user, :any, default: nil
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  @doc "The tab: the versions, and what is drawn beside them."
  def tab(%{history: :error} = assigns) do
    ~H"""
    <.callout kind={:error}>The versions could not be read.</.callout>
    """
  end

  def tab(%{history: nil} = assigns), do: ~H""

  def tab(assigns) do
    assigns =
      assigns
      |> assign(:id, assigns.dom_prefix <> "test")
      |> assign(:compared, Enum.sort(assigns.history.compare))

    ~H"""
    <div class="alternera-card flex flex-col overflow-hidden sm:flex-row">
      <VersionList.list
        id={@id}
        versions={@history.versions}
        drawn={@history.drawn}
        current={@history.current}
        compare={@history.compare}
        pick_event="test_history_pick"
        compare_event="test_history_compare"
        target={@myself}
        current_user={@current_user}
        label="rev"
        hint="Click one to show it. Tick two to compare them."
      >
        <:footer>
          <.alternera_pagination
            id={@id <> "-history-pager"}
            current_page={@history.page}
            has_next_page={@history.has_next?}
            per_page={per_page()}
            page_event="test_history_page"
            target={@myself}
          />
        </:footer>
      </VersionList.list>
      <div id={@id <> "-history"} class="min-w-0 flex-1 space-y-3 p-4">
        <%= if @history.lines do %>
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">
            Revision {hd(@compared)} → {List.last(@compared)}
          </h2>
          <.alternera_button
            id={@id <> "-history-clear"}
            variant="secondary"
            size="xs"
            phx-click="test_history_pick"
            phx-value-revision={List.last(@compared)}
            phx-target={@myself}
          >
            Clear
          </.alternera_button>
          <p :if={@history.changed != []} id={@id <> "-history-changed"} class="text-xs">
            <span class="text-gray-500 dark:text-gray-400">Changed:</span>
            <span class="font-mono text-gray-700 dark:text-gray-200">
              {Enum.join(@history.changed, ", ")}
            </span>
          </p>
          <p :if={@history.lines == []} class="text-sm text-gray-500 dark:text-gray-400">
            The two revisions read the same.
          </p>
          <div :if={@layout == :text} id={@id <> "-history-diff"}>
            <VersionDiff.diff_lines :if={@history.lines != []} lines={@history.lines} />
          </div>
          <.drawn :if={@layout != :text} {assigns} />
        <% else %>
          <div class="flex flex-wrap items-start justify-between gap-2">
            <div class="min-w-0">
              <h2 class="text-base font-semibold text-gray-900 dark:text-white">
                Revision {@history.drawn}
              </h2>
              <p class="text-xs text-gray-500 dark:text-gray-400">
                {if @history.drawn == @history.current,
                  do: "The test as it is saved now.",
                  else: "The test as it was saved then: read only."}
              </p>
            </div>
            <.alternera_button
              :if={@can_restore and @history.drawn != @history.current}
              id={@id <> "-history-restore"}
              variant="warning"
              size="sm"
              phx-click="test_history_restore"
              phx-value-revision={@history.drawn}
              phx-target={@myself}
              data-confirm={"Save revision #{@history.drawn} as the test? It becomes a new revision; nothing is lost."}
            >
              <.icon name="hero-arrow-uturn-left" class="w-4 h-4 mr-1" />
              Restore revision {@history.drawn}
            </.alternera_button>
          </div>
          <.code_block
            :if={@history.text && @layout == :text}
            id={@id <> "-history-text"}
            phx-no-format
          >{@history.text}</.code_block>
          <.drawn :if={@history.doc && @layout != :text} {assigns} />
        <% end %>
      </div>
    </div>
    """
  end

  # What a mock's or spy's version is drawn as, off the Text layout.
  defp drawn(%{layout: :parallel} = assigns) do
    ~H"""
    <FlowMode.columns
      id={@id <> "-history-columns"}
      doc={@history.doc}
      run={nil}
      changed={@history.nodes}
      run_label={nil}
      user={@user}
    />
    """
  end

  defp drawn(assigns) do
    ~H"""
    <FlowMode.canvas
      scope="history-"
      doc={@history.doc}
      layout={@layout}
      run={nil}
      selected={@selected}
      changed={@history.nodes}
      run_label={nil}
      user={@user}
      myself={@myself}
      dom_prefix={@dom_prefix}
    />
    """
  end

  defp per_page, do: @per_page
end
