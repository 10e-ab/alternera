defmodule AlterneraWeb.EditingFeedback do
  @moduledoc """
  What a person sees when someone else changes the draft they are editing
  (feature 055), in the pipeline editor and the tests editor alike.

    * Every change another participant makes flashes what it changed:
      `editing:flash` `{targets: [%{node, field}], name, color}` to the
      `EditingFocus` hook, which rings the field (or the node's card) and
      labels it with who changed it for a few seconds.
    * An agent's changes also raise a toast through the page's
      notification system (`"notification"`, the `Notification` hook) —
      except the page's user's own assistant while their assistant sidebar
      is open (spec 057), which reports in the sidebar instead —
      one per agent: "mcp-test-055 changed the status code, the response
      body", with **Show**, which scrolls to the first of them. Changes
      that follow within `@merge_ms` join the same toast (it has an `id`
      and is replaced in place). A person's changes raise none: they are
      seen as they are typed, and a toast per keystroke would bury the
      page.
    * An agent that says what it is about to do (`Session.working_on/5`,
      the MCP tool `focus_editing_session`) shows a toast that stays,
      "mcp-test-055 is working on script-1 settings: translating the
      output", with **Show**, until its note goes (its next change, or it
      leaves): then `"notification-dismiss"` takes it away.

    * What an agent changed stays marked until this page's user has seen
      it (`collab/6`, drawn by `EditingPresence`): the agent's own pill
      where it changed something (a step's heading, a field) turns into
      "<agent> changed", with a robot, pulsing for a while, and opens what
      the place was and is now (the draft's change items,
      `Editing.DraftDiff`) with **Seen** (`editing_mark_seen`). A mark
      comes from the draft's changes, so it survives a reload and goes
      with a save; a newer change by an agent to the same place marks it
      again.

  The socket keeps `:editing_feedback`: per agent the places its last
  toast named and when, the notes on show, and the change items this
  page's user has seen (`"<item key>@<at>"`).

  Two editors can be on one page (the Workbench's panes, each with its own
  `EditingFocus` hook, and a hook hears every event its LiveView pushes),
  so each event to the hook names the editor's form, `scope`, from the
  socket's `:editing_scope` (`push/3`), and a toast's **Show** looks only
  inside that form.
  """

  require Logger

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias Alternera.Editing.Document
  alias Alternera.Editing.Fields
  alias AlterneraWeb.Live.Hooks.AssistantHook
  alias AlterneraWeb.PipelinesLive.EditingPresence

  @merge_ms 6_000
  @toast_ms 8_000
  @max_places 4

  @doc """
  After another participant's operations (`{:ops, rev, entries}`, none of them
  this page's): the flash, and for an agent's the toast. `doc` is the
  document after them, for naming what changed.
  """
  @spec after_ops(Phoenix.LiveView.Socket.t(), [map()], map(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def after_ops(socket, entries, doc, before \\ nil) do
    entries
    |> Enum.group_by(&Map.get(&1, :participant_id))
    |> Enum.reduce(socket, fn {participant_id, entries}, socket ->
      places =
        entries
        |> Enum.map(&Fields.place(&1.op))
        |> Enum.reject(&match?({nil, _}, &1))
        |> Enum.uniq()

      name = List.last(entries).by || "Someone"

      kind =
        if own_assistant?(socket, List.last(entries)[:assistant_of]),
          do: :own_assistant,
          else: List.last(entries)[:participant_kind]

      keys = setting_keys(entries, before)

      toast_places =
        entries
        |> Enum.map(&toast_place(&1.op))
        |> Enum.reject(&match?({nil, _}, unwrap(&1)))
        |> Enum.uniq()

      socket
      |> flash(participant_id, name, places, kind in [:agent, "agent", :own_assistant], keys)
      |> maybe_toast(participant_id, name, kind, toast_places, doc)
    end)
  end

  # What a toast names: an inserted node as added to its list, anything
  # else by its place.
  defp toast_place(%{"type" => "insert_node"} = op), do: {:added, Fields.place(op)}
  defp toast_place(op), do: Fields.place(op)

  defp unwrap({:added, place}), do: place
  defp unwrap(place), do: place

  # Which settings a step's `set_settings` changed, by step id: the flash
  # goes on those (a script's code editor, not the whole settings).
  defp setting_keys(_entries, nil), do: %{}

  defp setting_keys(entries, before) do
    for %{op: %{"type" => "set_settings", "id" => id, "settings" => settings}} <- entries,
        is_map(settings),
        into: %{} do
      old = (Document.find(before, id) || %{})["settings"] || %{}
      changed = for {key, value} <- settings, Map.get(old, key) != value, do: key
      removed = for {key, _value} <- old, not Map.has_key?(settings, key), do: key
      {id, changed ++ removed}
    end
  rescue
    error ->
      Logger.warning("EditingFeedback: settings of a change not compared: #{inspect(error)}")
      %{}
  end

  @doc """
  After a presence change: a toast that stays for each agent's new note,
  and the dismissal of each note that went (or whose agent left).
  """
  @spec after_presence(Phoenix.LiveView.Socket.t(), [map()], map()) ::
          Phoenix.LiveView.Socket.t()
  def after_presence(socket, participants, doc) do
    feedback = feedback(socket)
    shown = feedback.notes

    now =
      for %{participant_kind: kind, note: note} = participant <- participants,
          to_string(kind) == "agent" and is_binary(note) and note != "",
          not own_assistant?(socket, Map.get(participant, :assistant_of)),
          into: %{},
          do: {participant.id, participant}

    socket =
      Enum.reduce(now, socket, fn {id, participant}, socket ->
        if Map.get(shown, id) == {participant.note, participant.focus, participant.field},
          do: socket,
          else: note_toast(socket, participant, doc)
      end)

    socket =
      shown
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(now, &1))
      |> Enum.reduce(socket, fn id, socket ->
        push_event(socket, "notification-dismiss", %{id: note_id(id)})
      end)

    notes =
      Map.new(now, fn {id, participant} ->
        {id, {participant.note, participant.focus, participant.field}}
      end)

    assign(socket, :editing_feedback, %{feedback | notes: notes})
  end

  # ── marks: what an agent changed, until seen ────────────────────────────

  @pulse_ms 15_000

  @doc """
  What the editor's chips read (`EditingPresence`): who is here (`me`,
  `participants`), what an agent changed and this page's user has not seen
  (`marks`), the component the marks' events go to (`target`) and the
  mark whose before and after is open (`open`).

  A mark is one place an agent changed: `%{key, node, field, agent,
  color, recent, keys, changes}`, `recent` for a change of the last
  `@pulse_ms` (its pill pulses), `changes` each item's `what`, `from` and
  `to`. Marks come from the draft's change items, so a save clears them.

  `id_prefix` is what the chips' DOM ids start with (`"editing"`, the test
  editor's `"test-editing"`), so two editors' chips can be on one page.
  """
  @spec collab(
          map() | nil,
          [map()] | nil,
          [map()] | nil,
          map() | nil,
          term(),
          String.t() | nil,
          String.t()
        ) :: map()
  def collab(editing, participants, changes, feedback, target, open, id_prefix \\ "editing") do
    participants = participants || []
    seen = Map.get(feedback || %{}, :seen, MapSet.new())
    now = DateTime.utc_now()

    marks =
      (changes || [])
      |> Enum.filter(&(is_binary(Map.get(&1, :agent)) and not MapSet.member?(seen, seen_key(&1))))
      |> Enum.map(&{place_of(&1), &1})
      |> Enum.reject(&is_nil(elem(&1, 0)))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{node, field}, items} ->
        agent = List.last(items).agent
        keys = Enum.map(items, &seen_key/1)
        at = items |> Enum.map(& &1.at) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

        %{
          key: Enum.join(keys, "|"),
          node: node,
          field: field,
          agent: agent,
          color: EditingPresence.name_solid_color(agent, participants),
          recent: recent?(at, now),
          keys: keys,
          changes:
            Enum.map(items, fn item ->
              %{what: item_label(item), from: item.from, to: item.to}
            end)
        }
      end)

    %{
      me: editing && editing.participant_id,
      participants: participants,
      marks: marks,
      target: target,
      open: open,
      id_prefix: id_prefix
    }
  end

  defp recent?(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> DateTime.diff(now, at, :millisecond) < @pulse_ms
      _ -> false
    end
  end

  defp recent?(_at, _now), do: false

  @doc "The page's user has seen these marks (`editing_mark_seen`)."
  @spec seen(Phoenix.LiveView.Socket.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def seen(socket, keys) when is_list(keys) do
    feedback = feedback(socket)
    seen = MapSet.union(feedback.seen, MapSet.new(Enum.filter(keys, &is_binary/1)))

    socket
    |> assign(:editing_feedback, %{feedback | seen: seen})
    |> assign(:editing_mark_open, nil)
  end

  defp seen_key(item), do: "#{item.key}@#{item.at}"

  # The place a change item belongs to, as the chips address it
  # (`{node, field}`); nil for a removed node.
  defp place_of(%{kind: :removed, node: node}) when node not in ["meta", "labels"], do: nil
  defp place_of(%{node: "match"}), do: {"match", nil}
  defp place_of(%{node: "meta", field: field}), do: {"meta", field}
  defp place_of(%{node: "labels", field: key}), do: {"labels", key}

  defp place_of(%{node: "response_headers", key: key}) do
    case String.split(key, ":") do
      [_kind, "response_headers", id | _] -> {id, "header"}
      _ -> nil
    end
  end

  defp place_of(%{node: list, field: name}) when list in ["request_headers", "query_params"],
    do: {list, name}

  defp place_of(%{node: node, field: "settings." <> _}), do: {node, "settings"}

  defp place_of(%{kind: :changed, node: node, field: field}) when is_binary(field),
    do: {node, field}

  defp place_of(%{node: node}) when is_binary(node), do: {node, nil}
  defp place_of(_item), do: nil

  defp item_label(%{node: "match"}), do: "the conditions"
  defp item_label(%{node: node, field: "settings." <> setting}), do: "#{node}: #{setting}"

  defp item_label(%{kind: kind, node: node, field: nil}) when kind != :changed,
    do: "#{node} (#{kind})"

  defp item_label(%{node: "response_headers", field: name}), do: "the response header #{name}"
  defp item_label(%{node: node, field: field}), do: label({node, field}, %{})

  @doc """
  Pushes `event` to the editor's `EditingFocus` hook with the editor's
  form's DOM id as `scope` (the socket's `:editing_scope`): the hook of
  another editor on the page ignores it.
  """
  @spec push(Phoenix.LiveView.Socket.t(), String.t(), map()) :: Phoenix.LiveView.Socket.t()
  def push(socket, event, payload),
    do: push_event(socket, event, Map.put(payload, :scope, socket.assigns[:editing_scope]))

  # ── the flash ───────────────────────────────────────────────────────────

  defp flash(socket, _participant_id, _name, [], _agent?, _keys), do: socket

  # An agent's change is labelled by its pill (`collab/6`): the flash only
  # rings it. A step's settings carry the keys that changed, for the hook
  # to find their controls.
  defp flash(socket, participant_id, name, places, agent?, keys) do
    push(socket, "editing:flash", %{
      targets:
        Enum.map(places, fn
          {node, "settings"} -> %{node: node, field: "settings", keys: Map.get(keys, node, [])}
          {node, field} -> %{node: node, field: field}
        end),
      participant_id: participant_id,
      name: name,
      color: EditingPresence.solid_color(participant_id),
      label: not agent?
    })
  end

  # ── an agent's changes ──────────────────────────────────────────────────

  # The page's user's own assistant (spec 057) while their sidebar is open:
  # the sidebar already says what it is doing, so its changes and notes
  # raise no toast here (they still flash and stay marked). Any other
  # agent's do, the same user's other agents and other people's
  # assistants included.
  defp own_assistant?(socket, assistant_of) when is_binary(assistant_of) do
    case socket.assigns[:current_user] do
      %{id: ^assistant_of, assistant_sidebar_open: true} = user ->
        AssistantHook.offered?(user)

      _ ->
        false
    end
  end

  defp own_assistant?(_socket, _assistant_of), do: false

  defp maybe_toast(socket, participant_id, name, kind, places, doc)
       when kind in [:agent, "agent"] and places != [] do
    feedback = feedback(socket)
    now = System.monotonic_time(:millisecond)

    places =
      case Map.get(feedback.changed, participant_id) do
        {earlier, at} when now - at < @merge_ms -> Enum.uniq(earlier ++ places)
        _ -> places
      end

    named =
      places
      |> Enum.take(-@max_places)
      |> Enum.map(&phrase(&1, doc))
      |> Enum.uniq()

    more = length(places) - @max_places
    what = Enum.join(named, ", ") <> if(more > 0, do: " and #{more} more", else: "")

    socket
    |> push_event("notification", %{
      type: "info",
      id: "editing-changed-#{participant_id}",
      message: "#{name} #{what}",
      duration: @toast_ms,
      action: %{label: "Show", selector: selector(socket, unwrap(List.last(places)))}
    })
    |> assign(:editing_feedback, %{
      feedback
      | changed: Map.put(feedback.changed, participant_id, {places, now})
    })
  end

  defp maybe_toast(socket, _participant_id, _name, _kind, _places, _doc), do: socket

  # ── an agent's note ─────────────────────────────────────────────────────

  defp note_toast(socket, participant, doc) do
    where =
      case participant.focus do
        nil -> ""
        node -> " on " <> label({node, participant.field}, doc)
      end

    payload = %{
      type: "info",
      id: note_id(participant.id),
      persist: true,
      message: "#{participant.name} is working#{where}: #{participant.note}"
    }

    payload =
      if participant.focus,
        do:
          Map.put(payload, :action, %{
            label: "Show",
            selector: selector(socket, {participant.focus, participant.field})
          }),
        else: payload

    push_event(socket, "notification", payload)
  end

  defp note_id(participant_id), do: "editing-note-#{participant_id}"

  # ── naming a place ──────────────────────────────────────────────────────

  @section_titles %{
    "before" => "Before",
    "implementation" => "Implementation",
    "after" => "After",
    "on_error" => "On error"
  }

  @doc """
  What a participant did at a place, for a toast: "added a step to Before" for
  an inserted node, else "changed" and the place (`label/2`).
  """
  @spec phrase({:added, {String.t(), nil}} | {String.t() | nil, String.t() | nil}, map()) ::
          String.t()
  def phrase({:added, {list, _field}}, _doc) do
    case Map.fetch(@section_titles, list) do
      {:ok, title} -> "added a step to " <> title
      :error -> "added a step to " <> (list |> to_string() |> String.split("/") |> hd())
    end
  end

  def phrase(place, doc), do: "changed " <> label(place, doc)

  @doc "A place (`{node, field}`) in words, for a toast."
  @spec label({String.t() | nil, String.t() | nil}, map()) :: String.t()
  def label({"meta", field}, _doc), do: "the " <> field_name(field)
  def label({"labels", key}, _doc), do: "the label #{key}"

  def label({"request_headers", name}, _doc) when is_binary(name),
    do: "the request header #{name}"

  def label({"query_params", name}, _doc) when is_binary(name), do: "the query parameter #{name}"

  def label({id, "header"}, doc) do
    case Enum.find((doc || %{})["response_headers"] || [], &(&1["id"] == id)) do
      %{"name" => name} when name != "" -> "the response header #{name}"
      _ -> "a response header"
    end
  end

  # A step added to a section names the section, as the editor titles it.
  def label({section, nil}, _doc) when is_map_key(@section_titles, section),
    do: "a step in " <> Map.fetch!(@section_titles, section)

  def label({_eid, "condition"}, _doc), do: "a condition"
  def label({node, "settings"}, _doc), do: "the settings of #{node}"
  def label({node, nil}, _doc), do: to_string(node)
  def label({node, field}, _doc), do: "the #{field_name(field)} of #{node}"

  defp field_name("step_id"), do: "id"
  defp field_name("response_text_body"), do: "response body"
  defp field_name("request_text_body"), do: "request body"
  defp field_name("timeout_ms"), do: "timeout"
  defp field_name("deadline_ms"), do: "deadline"
  defp field_name("response_delay_ms"), do: "response delay"
  defp field_name("queue_timeout_ms"), do: "queue timeout"
  defp field_name(field), do: String.replace(to_string(field), "_", " ")

  # A place inside the editor's form (`:editing_scope`): another editor on
  # the page has nodes of the same names ("meta").
  defp selector(socket, place) do
    case socket.assigns[:editing_scope] do
      nil -> place_selector(place)
      scope -> "#" <> scope <> " " <> place_selector(place)
    end
  end

  defp place_selector({node, nil}), do: ~s([data-editing-node="#{escape(node)}"])

  defp place_selector({node, field}),
    do: ~s([data-editing-node="#{escape(node)}"][data-editing-field="#{escape(field)}"])

  defp escape(text), do: text |> to_string() |> String.replace(~s("), ~s(\\"))

  defp feedback(socket) do
    Map.merge(
      %{changed: %{}, notes: %{}, seen: MapSet.new()},
      socket.assigns[:editing_feedback] || %{}
    )
  end

  @doc """
  When a document was saved outside the editor (`HH:MM`), in the viewer's
  own timezone (`User.timezone`, UTC when unset); `nil` when unknown. The
  draft row keeps the time as an ISO string, the session as a `DateTime`.
  """
  @spec saved_at(DateTime.t() | String.t() | nil, map() | nil) :: String.t() | nil
  def saved_at(at, user) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        saved_at(at, user)

      {:error, reason} ->
        Logger.warning("EditingFeedback: save time #{inspect(at)} not read: #{inspect(reason)}")
        nil
    end
  end

  def saved_at(%DateTime{} = at, user) do
    timezone = (user && Map.get(user, :timezone)) || "Etc/UTC"

    case DateTime.shift_zone(at, timezone) do
      {:ok, local} ->
        Calendar.strftime(local, "%H:%M")

      {:error, reason} ->
        Logger.warning(
          "EditingFeedback: timezone #{inspect(timezone)} not usable: #{inspect(reason)}"
        )

        Calendar.strftime(at, "%H:%M UTC")
    end
  end

  def saved_at(_at, _user), do: nil

  @doc """
  Who saved the document outside the editor (an `Editing.Session`
  divergence), as the subject of a sentence for this viewer: "You" when
  the viewer saved it themself on another page, the saver's display name
  with a capital (an email address as written), "Someone" when unknown.
  """
  @spec diverged_saver(map() | nil, map() | nil) :: String.t()
  def diverged_saver(info, user) do
    cond do
      own_save?(info, user) -> "You"
      is_binary(info[:by]) and info[:by] not in ["", "someone"] -> sentence_name(info[:by])
      true -> "Someone"
    end
  end

  @doc "Whether the viewer made the save outside the editor (`diverged_saver/2`)."
  @spec own_save?(map() | nil, map() | nil) :: boolean()
  def own_save?(%{by_user_id: id}, %{id: id}) when is_binary(id), do: true
  def own_save?(_info, _user), do: false

  @doc """
  A saver's name at the start of a sentence: a display name with a capital,
  an email address as it is written.
  """
  @spec sentence_name(String.t()) :: String.t()
  def sentence_name(name) do
    if String.contains?(name, "@") do
      name
    else
      {first, rest} = String.split_at(name, 1)
      String.upcase(first) <> rest
    end
  end
end
