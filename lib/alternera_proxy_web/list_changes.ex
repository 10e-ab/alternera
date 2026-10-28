defmodule AlterneraProxyWeb.ListChanges do
  @moduledoc """
  The live Tests and Pipelines lists (spec 061): what an open list does with
  the change events of its tenant (`AlterneraProxy.Changes.Meta`), whoever
  made them — another user, the assistant, MCP, the JSON:API, an import.

  1. **Gather.** `enqueue/3` folds each event into a pending batch, one
     entry per record (`fold/2`), and (re)arms the timer
     (`:apply_list_changes`): 300 ms after the latest event, but no later
     than 1 s after the first one of the batch. A run of writes (an import,
     a bulk action) is one batch however slowly the server gets through it,
     and a steady stream still reloads the page about once a second.
  2. **Reload.** On the timer the page takes the batch (`take_batch/1`) and,
     when it is not empty (a re-armed timer's earlier tick can still
     arrive), reloads its current page with its own loader: sort, filters,
     page and view mode stay as they are. Events that arrive during the
     reload go into the next batch.
  3. **Apply.** `apply_batch/3` splits the batch (`classify/2`):
       * a change the page made itself (`meta.origin == self()`) is skipped;
       * a record on the reloaded page gets a mark (`change_marks`) and a
         pulse (`"list:pulse"` to the `ListChangeMarks` hook, which pulses the
         row or, in a collapsed tree, the deepest visible group);
       * a record not on the page goes to the "not on this page" chip
         (`off_page_changes`), once per record;
       * a deleted record that was on the page is told in a toast
         (`NotificationHelpers.toast/3`, no flash), one per actor;
       * more than 20 records in a batch are one summary toast instead,
         with no marks, no chip and no pulse. The toast has a fixed id, so
         the batches of a long import replace it rather than stack.

  Marks go when the pointer has left the row's dot (`seen/2`; the hook
  removes the dot itself, since a stream row is not re-rendered) or after
  five minutes (`handle_prune/2`, once a minute while marks exist; the hook
  drops expired dots from rows the server does not re-render).
  `reset_off_page/1` empties the chip on a page, sort, filter or view
  change; `reset/1` drops everything on a tenant switch.

  The state lives in the assigns of the page that holds the list (the
  Pipelines LiveView, the Tests list component); a component's timer message
  goes to its LiveView, which hands it on.
  """

  import Phoenix.Component, only: [assign: 3]

  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxyWeb.NotificationHelpers

  @gather_ms 300
  @max_gather_ms 1_000
  @burst 20
  @summary_toast_id "list-changes-summary"
  @mark_ttl_s 5 * 60
  @prune_ms 60_000

  @type kind :: :created | :changed | :deleted
  @type entry :: %{kind: kind(), meta: Meta.t()}
  @type batch :: %{String.t() => entry()}

  # ── gathering ─────────────────────────────────────────────────────────────

  @doc """
  Folds a change event into `batch`: one entry per record. A record created
  and then changed stays `:created`; one created and deleted in the same
  batch drops out (no page showed it); a delete wins over anything else;
  the latest event's meta (who, when) is kept, except that a write made by
  the page itself (`meta.origin == me`, the folding process by default)
  does not replace another user's: Bo's change followed by the viewer's own
  toggle is still Bo's change for that viewer. The page's own delete does
  replace it — the record is gone by the viewer's hand. Other messages leave
  the batch as it is.
  """
  @spec fold(batch(), term(), pid()) :: batch()
  def fold(batch, message, me \\ self())

  def fold(batch, {tag, _tenant_id, id, %Meta{} = meta}, me)
      when tag in [:test_changed, :pipeline_changed] do
    kind = if meta.action == :created, do: :created, else: :changed
    put_entry(batch, id, kind, meta, me)
  end

  def fold(batch, {tag, _tenant_id, ids, %Meta{} = meta}, me)
      when tag in [:tests_deleted, :pipelines_deleted] do
    Enum.reduce(ids, batch, &put_entry(&2, &1, :deleted, meta, me))
  end

  def fold(batch, _message, _me), do: batch

  defp put_entry(batch, id, kind, meta, me) do
    case batch[id] do
      # Created and deleted within one batch: the page never showed it, so
      # there is nothing to mark, list in the chip or toast.
      %{kind: :created} when kind == :deleted -> Map.delete(batch, id)
      earlier -> put_entry(batch, id, kind, meta, me, earlier)
    end
  end

  defp put_entry(batch, id, kind, meta, me, earlier) do
    kind =
      case {earlier, kind} do
        {%{kind: :created}, :changed} -> :created
        _ -> kind
      end

    own? = meta.origin == me

    meta =
      case earlier do
        %{meta: %Meta{origin: origin} = theirs} when origin != me and own? and kind != :deleted ->
          theirs

        _ ->
          meta
      end

    Map.put(batch, id, %{kind: kind, meta: meta})
  end

  # ── classifying ───────────────────────────────────────────────────────────

  @doc """
  Splits a batch for the page that reloaded. Options:

    * `:self` — the page's pid; its own writes are skipped
    * `:user_id` — the viewing user, for "you (…)"
    * `:on_page` — ids on the reloaded page (MapSet)
    * `:was_on_page` — ids on the page before the reload (MapSet), to tell
      a visible delete from one elsewhere
    * `:noun` — "test" or "pipeline"

  Returns `%{marks, off_page, toasts, burst?}`.
  """
  @spec classify(batch(), keyword()) :: %{
          marks: map(),
          off_page: map(),
          toasts: [String.t()],
          burst?: boolean()
        }
  def classify(batch, opts) do
    me = Keyword.fetch!(opts, :self)
    user_id = Keyword.fetch!(opts, :user_id)
    noun = Keyword.fetch!(opts, :noun)

    entries = Enum.reject(batch, fn {_id, entry} -> entry.meta.origin == me end)

    if length(entries) > @burst do
      %{marks: %{}, off_page: %{}, toasts: [burst_toast(entries, user_id, noun)], burst?: true}
    else
      split(entries, opts, user_id, noun)
    end
  end

  defp split(entries, opts, user_id, noun) do
    on_page = Keyword.fetch!(opts, :on_page)
    was_on_page = Keyword.fetch!(opts, :was_on_page)

    acc = %{marks: %{}, off_page: %{}, deleted: []}

    acc =
      Enum.reduce(entries, acc, fn {id, entry}, acc ->
        cond do
          entry.kind == :deleted and MapSet.member?(was_on_page, id) ->
            %{acc | deleted: [entry | acc.deleted]}

          entry.kind != :deleted and MapSet.member?(on_page, id) ->
            put_in(acc, [:marks, id], mark(entry, user_id))

          true ->
            put_in(acc, [:off_page, id], off_page(entry, user_id))
        end
      end)

    %{
      marks: acc.marks,
      off_page: acc.off_page,
      toasts: delete_toasts(acc.deleted, user_id, noun),
      burst?: false
    }
  end

  defp mark(entry, user_id) do
    %{kind: entry.kind, text: change_text(entry, user_id), at: entry.meta.at}
  end

  defp off_page(entry, user_id) do
    %{
      kind: entry.kind,
      name: entry.meta.name,
      text: change_text(entry, user_id),
      at: entry.meta.at
    }
  end

  @doc ~s|"Created by Bo", "Changed by you (assistant)", "Deleted by the system".|
  @spec change_text(entry(), String.t() | nil) :: String.t()
  def change_text(%{kind: kind, meta: meta}, user_id) do
    verb =
      case kind do
        :created -> "Created"
        :changed -> "Changed"
        :deleted -> "Deleted"
      end

    "#{verb} by #{who(meta, user_id)}"
  end

  @doc """
  Who made a change, as the viewing user `user_id` reads it: their own
  writes elsewhere are "you (another tab)", "you (assistant)" or "you (API
  key)"; a write with no user is "the system".
  """
  @spec who(Meta.t(), String.t() | nil) :: String.t()
  def who(%Meta{actor_id: id, via: via}, user_id) when is_binary(id) and id == user_id do
    case via do
      :assistant -> "you (assistant)"
      :api_key -> "you (API key)"
      _ -> "you (another tab)"
    end
  end

  def who(%Meta{actor_name: name}, _user_id) when is_binary(name), do: name
  def who(%Meta{}, _user_id), do: "the system"

  defp delete_toasts(deleted, user_id, noun) do
    deleted
    |> Enum.group_by(&who(&1.meta, user_id))
    |> Enum.sort_by(fn {who, _} -> who end)
    |> Enum.map(fn
      {who, [entry]} -> "#{capitalize(who)} deleted #{quoted(entry.meta.name, noun)}"
      {who, entries} -> "#{capitalize(who)} deleted #{length(entries)} #{noun}s"
    end)
  end

  defp burst_toast(entries, user_id, noun) do
    count = "#{length(entries)} #{noun}s changed"

    case entries |> Enum.map(fn {_id, entry} -> who(entry.meta, user_id) end) |> Enum.uniq() do
      [who] -> "#{count} by #{who}"
      _ -> count
    end
  end

  defp quoted(name, _noun) when is_binary(name), do: "'#{name}'"
  defp quoted(nil, noun), do: "a #{noun}"

  # A toast starts a sentence with `who/2`'s own words ("you (assistant)",
  # "the system"); a person's or an API key's name is written as it is.
  defp capitalize("you (" <> rest), do: "You (" <> rest
  defp capitalize("the system"), do: "The system"
  defp capitalize(name), do: name

  # ── the page's state ──────────────────────────────────────────────────────

  @doc "The assigns a list page starts with."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(:list_changes_pending, %{})
    |> assign(:list_changes_first_at, nil)
    |> assign(:list_changes_timer, nil)
    |> assign(:change_marks, %{})
    |> assign(:list_changes_prune_timer, nil)
    |> assign(:off_page_changes, %{})
  end

  @doc """
  Adds a change event to the pending batch and re-arms the gathering timer:
  300 ms from now, but no later than 1 s after the batch's first event.
  `timer_message` is what the timer sends to `self()`.
  """
  @spec enqueue(Phoenix.LiveView.Socket.t(), term(), term()) :: Phoenix.LiveView.Socket.t()
  def enqueue(socket, message, timer_message \\ :apply_list_changes) do
    pending = fold(socket.assigns.list_changes_pending, message)

    cond do
      pending == socket.assigns.list_changes_pending ->
        socket

      # Folded to nothing (created and deleted in one batch): no tick is
      # needed, and the next batch starts its 1 s cap afresh.
      pending == %{} ->
        if timer = socket.assigns.list_changes_timer, do: Process.cancel_timer(timer)

        socket
        |> assign(:list_changes_pending, %{})
        |> defer()

      true ->
        now = System.monotonic_time(:millisecond)
        first = socket.assigns.list_changes_first_at || now
        delay = min(@gather_ms, max(@max_gather_ms - (now - first), 0))

        if timer = socket.assigns.list_changes_timer, do: Process.cancel_timer(timer)

        socket
        |> assign(:list_changes_pending, pending)
        |> assign(:list_changes_first_at, first)
        |> assign(:list_changes_timer, Process.send_after(self(), timer_message, delay))
    end
  end

  @doc """
  The pending batch, and the socket with none pending. The batch is empty
  when the tick is a re-armed timer's earlier one; the page then does
  nothing.
  """
  @spec take_batch(Phoenix.LiveView.Socket.t()) :: {batch(), Phoenix.LiveView.Socket.t()}
  def take_batch(socket) do
    batch = socket.assigns.list_changes_pending

    {batch,
     socket
     |> assign(:list_changes_pending, %{})
     |> assign(:list_changes_first_at, nil)
     |> assign(:list_changes_timer, nil)}
  end

  @doc """
  Keeps the pending batch for later, for a page whose list is not shown
  (the Pipelines page on its Executions tab): the timer is let go, so the
  next event re-arms it, and the page applies the batch when the list is
  shown again (`pending?/1`).
  """
  @spec defer(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def defer(socket) do
    socket
    |> assign(:list_changes_first_at, nil)
    |> assign(:list_changes_timer, nil)
  end

  @doc "Whether changes are waiting to be applied."
  @spec pending?(Phoenix.LiveView.Socket.t()) :: boolean()
  def pending?(socket), do: socket.assigns.list_changes_pending != %{}

  @doc """
  What a list page does when the gathering timer fires: takes the batch
  and, when there is one, reloads what it shows and applies the batch.
  Nothing happens for an empty batch (a re-armed timer's earlier tick).

    * `:noun` — "test" or "pipeline"
    * `:reload` — the page's own loader, socket → socket
    * `:visible_ids` — socket → the ids the page shows (MapSet), asked
      before the reload (a delete of a shown record is toasted) and after
      (a shown change is marked)
    * `:tree` — socket → the labels tree's nodes, or nil outside the tree

  The viewer is `socket.assigns.current_user`.
  """
  @spec reload_and_apply(Phoenix.LiveView.Socket.t(), keyword()) :: Phoenix.LiveView.Socket.t()
  def reload_and_apply(socket, opts) do
    case take_batch(socket) do
      {batch, socket} when batch == %{} ->
        socket

      {batch, socket} ->
        visible_ids = Keyword.fetch!(opts, :visible_ids)
        was_on_page = visible_ids.(socket)
        socket = Keyword.fetch!(opts, :reload).(socket)

        paths =
          case Keyword.fetch!(opts, :tree).(socket) do
            nil -> fn _id -> [] end
            tree -> &tree_paths(tree, &1)
          end

        apply_batch(socket, batch,
          user_id: user_id(socket.assigns[:current_user]),
          on_page: visible_ids.(socket),
          was_on_page: was_on_page,
          noun: Keyword.fetch!(opts, :noun),
          paths: paths
        )
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: nil

  @doc """
  Applies a batch to a page that has just reloaded: merges the marks and
  the chip entries, pushes the pulse and the toasts, and arms the prune
  timer while marks exist. Options are those of `classify/2` (`:self`
  defaults to `self()`), plus `:paths` — a record id → its tree group paths,
  deepest first (`[]` outside the tree; `tree_paths/2`).

  The pulse names records, not DOM ids: the hook pulses every drawn element
  with `data-change-row={id}` (the table row around it), else the deepest
  drawn `data-tree-path` of `paths`.
  """
  @spec apply_batch(Phoenix.LiveView.Socket.t(), batch(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def apply_batch(socket, batch, _opts) when batch == %{}, do: socket

  def apply_batch(socket, batch, opts) do
    opts = Keyword.put_new(opts, :self, self())
    classified = classify(batch, opts)
    paths = Keyword.fetch!(opts, :paths)

    items =
      classified.marks
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&%{row: &1, paths: paths.(&1)})

    socket =
      socket
      |> assign(:change_marks, Map.merge(socket.assigns.change_marks, classified.marks))
      |> assign(
        :off_page_changes,
        Map.merge(socket.assigns.off_page_changes, classified.off_page)
      )
      |> then(fn socket ->
        if items == [],
          do: socket,
          else: Phoenix.LiveView.push_event(socket, "list:pulse", %{items: items})
      end)

    toast_opts = if classified.burst?, do: [id: @summary_toast_id], else: []

    classified.toasts
    |> Enum.reduce(socket, &NotificationHelpers.toast(&2, :info, &1, toast_opts))
    |> arm_prune()
  end

  @doc """
  The prune timer's tick: drops expired marks at `now` and re-arms while
  marks remain. The timer sends `:prune_list_changes` to `self()`.
  """
  @spec handle_prune(Phoenix.LiveView.Socket.t(), DateTime.t()) :: Phoenix.LiveView.Socket.t()
  def handle_prune(socket, now) do
    socket
    |> assign(:list_changes_prune_timer, nil)
    |> prune(now)
    |> arm_prune()
  end

  defp arm_prune(socket) do
    if socket.assigns.change_marks != %{} and socket.assigns.list_changes_prune_timer == nil do
      timer = Process.send_after(self(), :prune_list_changes, @prune_ms)
      assign(socket, :list_changes_prune_timer, timer)
    else
      socket
    end
  end

  @doc """
  The group paths above record `id` in a labels tree (`{:group, %{path:,
  children:}}` / `{kind, item, path}` nodes), deepest first; `[]` when the
  tree does not hold it.
  """
  @spec tree_paths(list(), String.t()) :: [String.t()]
  def tree_paths(nodes, id), do: nodes |> find_paths(to_string(id), []) |> Kernel.||([])

  defp find_paths(nodes, id, above) do
    Enum.find_value(nodes, fn
      {:group, group} -> find_paths(group.children, id, [group.path | above])
      {_kind, item, _path} -> if to_string(item.id) == id, do: above
    end)
  end

  @doc "The mark of `id` goes: its row was hovered or opened."
  @spec seen(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def seen(socket, id),
    do: assign(socket, :change_marks, Map.delete(socket.assigns.change_marks, id))

  @doc "Drops marks older than five minutes at `now`."
  @spec prune(Phoenix.LiveView.Socket.t(), DateTime.t()) :: Phoenix.LiveView.Socket.t()
  def prune(socket, now) do
    marks =
      socket.assigns.change_marks
      |> Enum.reject(fn {_id, mark} -> DateTime.diff(now, mark.at) > @mark_ttl_s end)
      |> Map.new()

    assign(socket, :change_marks, marks)
  end

  @doc "Empties the \"not on this page\" chip."
  @spec reset_off_page(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset_off_page(socket), do: assign(socket, :off_page_changes, %{})

  @doc "Drops the pending batch, its timer, the marks and the chip (a tenant switch)."
  @spec reset(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset(socket) do
    for key <- [:list_changes_timer, :list_changes_prune_timer],
        timer = socket.assigns[key],
        do: Process.cancel_timer(timer)

    init(socket)
  end
end
