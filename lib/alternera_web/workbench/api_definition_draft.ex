defmodule AlterneraWeb.Workbench.ApiDefinitionDraft do
  @moduledoc """
  The shared draft (`Editing.Session` of kind `:api_definition`) behind a
  Workbench API definition tab (`Workbench.ApiDefinitionItem`), so people
  and the assistant edit one copy: what the tab holds unsaved (the YAML
  text, the settings and the labels) is the draft's document
  (`ApiDefinitions.DraftDocument`).

  The tab keeps its own working copy in its state (`document`, `params`,
  `labels`) and this module keeps it and the draft in step, in the
  Workbench's process (the session sends `{:editing, key, message}` there,
  and the Workbench hands it to the tab whose `editing_key/1` it is):

    * `join/2` when the tab is drawn: a writer edits, a reader watches; a
      draft with unsaved changes (the user's from before, or the
      assistant's) becomes the tab's working copy;
    * `sync/1` after every change the tab makes: the fields that differ
      from the draft's copy go to the session as operations
      (`set_field`, `set_label`, `remove_label`);
    * `on_message/2`: another participant's operations, applied in order (a gap
      reads the snapshot again), a resync, who is in it, and divergence. A
      snapshot older than what this tab already sent is ignored;
    * `commit/1` and `discard/1`: Save and Discard through the session, so
      the save is the draft's own and the other participants follow it;
    * `leave/1` when the tab is no longer drawn; the draft stays;
    * `rejoin/3` when the session went down (`Editing.SessionWatch`).

  State: `draft` is nil (no session: the tab saves on its own, as before)
  or `%{key, pid, participant_id, rev, doc, mode, participants, diverged}`.
  """

  require Logger

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionWatch
  alias Alternera.Pipelines.ApiDefinitions.DraftDocument
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm

  @log "[Workbench.ApiDefinitionDraft]"
  @settings ~w(name description namespace base_path reverse_site_id hosts)

  @doc "The draft's session key for `state`'s definition."
  def key(state), do: Sessions.key(state.tenant_id, :api_definition, state.definition.id)

  @doc """
  Joins the definition's draft as `user` (edit for a writer, else watch):
  the state with `draft` set and the draft's copy taken, or unchanged with
  `draft` nil when it cannot be joined (logged).
  """
  def join(state, user) do
    key = key(state)
    mode = if state.can_write?, do: :edit, else: :watch
    unsent = unsent(state)
    left = Map.get(state, :draft_left)

    # A session that idles out as it is joined is opened again
    # (`Sessions.with_session/3`).
    case Sessions.with_session(key, [], &join_beside(&1, user, mode, left, unsent)) do
      {:ok, pid, participant_id, snapshot, mode, apart?} ->
        SessionWatch.watch(pid, {:editing, key})

        draft = %{
          key: key,
          pid: pid,
          participant_id: participant_id,
          rev: snapshot.rev,
          doc: snapshot.document,
          mode: mode,
          participants: Map.get(snapshot, :participants, []),
          diverged: snapshot.diverged,
          # The copy the tab's own changes were made on, while they are
          # apart from what others changed since (`join_beside/5`).
          apart_from: if(apart?, do: left.doc)
        }

        state = state |> Map.put(:draft, draft) |> Map.delete(:draft_left)

        # A draft with unsaved changes is what the tab shows; a clean one
        # takes what the tab already changed before it joined (an inferred
        # document handed to it as it opened).
        if snapshot.dirty or unsent != [],
          do: state |> take(snapshot.document) |> resend(unsent),
          else: state |> sync_result(true) |> elem(1)

      {:error, reason} ->
        Logger.error("#{@log} draft #{inspect(key)} not joined: #{inspect(reason)}")
        state |> Map.put(:draft, nil) |> Map.delete(:draft_left)
    end
  catch
    :exit, reason ->
      Logger.error("#{@log} draft of #{state.definition.id} not joined: #{inspect(reason)}")
      state |> Map.put(:draft, nil) |> Map.delete(:draft_left)
  end

  @doc """
  Joins the draft again after its session went down
  (`Editing.SessionWatch`, `reason` its exit): a fresh session from the
  draft row, or `draft` nil when none can be joined (logged).

  What the tab changed and had not sent yet (text held back by the
  throttle, `@text_every_ms`) is not in the row: it is taken from the
  tab's copy against the draft's copy it last had, and sent to the new
  session after the join, which takes the row's copy as the tab's.
  """
  def rejoin(state, reason, user) do
    Logger.warning(
      "#{@log} the draft session of #{state.definition.id} went down (#{inspect(reason)}), " <>
        "joining again"
    )

    unsent =
      case state.draft do
        %{mode: :edit, doc: doc} -> ops(doc, wanted(state))
        _none_or_watching -> []
      end

    state |> Map.put(:draft, nil) |> join(user) |> resend(unsent)
  end

  # The unsent changes, on the new session's copy: only what still differs
  # from it is sent (a clean draft's join has already sent the tab's copy).
  defp resend(%{draft: %{mode: :edit} = draft} = state, [_ | _] = unsent) do
    case ops(draft.doc, apply_ops(draft.doc, unsent)) do
      [] ->
        state

      ops ->
        case send_ops(draft, ops) do
          {:ok, rev} ->
            doc = apply_ops(draft.doc, ops)
            %{state | draft: %{draft | doc: doc, rev: rev}} |> take(doc, draft.doc)

          {:error, reason} ->
            Logger.error(
              "#{@log} draft #{inspect(draft.key)} refused the changes not sent before its " <>
                "session went down: #{inspect(reason)}"
            )

            state
        end
    end
  end

  # A tab that only watches keeps them as its own.
  defp resend(%{draft: %{doc: doc}} = state, [_ | _] = unsent),
    do: take(state, apply_ops(doc, unsent), doc)

  defp resend(state, _unsent), do: state

  # Joins with `unsent`, what a tab that left the draft at `left` still has
  # to send. Where someone changed the same field since, sending it would
  # write over that (the document's text is one field): the tab then only
  # watches, `apart?`, and its changes stay its own, to save or discard.
  defp join_beside(pid, user, mode, left, unsent) do
    with {:ok, pid, participant_id, snapshot, mode} <- join_as(pid, user, mode) do
      cond do
        not changed_since?(left, snapshot.document, unsent) ->
          {:ok, pid, participant_id, snapshot, mode, false}

        mode == :watch ->
          {:ok, pid, participant_id, snapshot, mode, true}

        true ->
          Session.leave(pid, participant_id)

          with {:ok, pid, participant_id, snapshot, mode} <- join_as(pid, user, :watch),
               do: {:ok, pid, participant_id, snapshot, mode, true}
      end
    end
  end

  defp changed_since?(_left, _doc, []), do: false

  defp changed_since?(%{doc: before}, doc, unsent) do
    theirs = MapSet.new(ops(before, doc), &place/1)
    # What they changed to the very same value is no conflict.
    mine = MapSet.new(ops(doc, apply_ops(doc, unsent)), &place/1)
    Enum.any?(unsent, &(place(&1) in theirs and place(&1) in mine))
  end

  # What an operation sets: a field, or a label.
  defp place(%{"type" => "set_field", "field" => field}), do: {:field, field}
  defp place(%{"key" => key}), do: {:label, key}

  defp join_as(pid, user, mode) do
    case Session.join(pid, user, mode: mode) do
      {:ok, participant_id, snapshot} ->
        {:ok, pid, participant_id, snapshot, mode}

      # One editor at a time (the licence), or a role that may not edit:
      # the tab reads along.
      {:error, reason} when mode == :edit ->
        Logger.warning("#{@log} joining to edit refused (#{inspect(reason)}); watching")
        join_as(pid, user, :watch)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Leaves the draft (it stays for the next join): the state without `draft`,
  and in `draft_left` the draft's copy as the tab last had it, which says
  what of the tab's is not in the draft (`unsent/1`) for the next join.
  """
  def leave(%{draft: %{pid: pid, participant_id: participant_id} = draft} = state) do
    left = %{doc: draft.apart_from || draft.doc, watched?: draft.mode == :watch}

    try do
      Session.leave(pid, participant_id)
    catch
      :exit, reason ->
        Logger.warning("#{@log} leaving a draft that is gone: #{inspect(reason)}")
    end

    Map.merge(state, %{draft: nil, draft_left: left})
  end

  def leave(state), do: Map.put(state, :draft, nil)

  @doc """
  Whether the draft has all the tab's changes, or gets the text held back
  (`flush/1`) as the tab goes. Not when the tab only watches it, when the
  draft refused a change, or when there is none: the tab then holds them
  alone.
  """
  def kept?(%{draft: %{doc: doc} = draft} = state),
    do: Map.get(draft, :flush_scheduled, false) or ops(doc, wanted(state)) == []

  def kept?(%{draft_left: %{}} = state), do: unsent(state) == []
  def kept?(_state), do: false

  @doc "Whether the tab's changes are kept out of the draft it joined (`join/2`)."
  def apart?(%{draft: %{apart_from: %{}}}), do: true
  def apart?(_state), do: false

  # What a tab that left the draft has and the draft did not: a tab that
  # only watches, while someone else edits, sends nothing. Of such a tab
  # only what differs from the saved definition is its own; where it shows
  # the saved one (Discard), it did not change the other's draft.
  defp unsent(%{draft_left: %{doc: doc, watched?: watched?}} = state) do
    unsent = ops(doc, wanted(state))

    if watched? do
      own = MapSet.new(ops(saved(state), wanted(state)), &place/1)
      Enum.filter(unsent, &(place(&1) in own))
    else
      unsent
    end
  end

  defp unsent(_state), do: []

  @doc """
  Sends what the tab's working copy changes against the draft's copy as
  operations; the state with the draft's copy and revision moved on.
  Nothing to send, or no draft to edit, leaves it as it is.
  """
  def sync(state) do
    {_result, state} = sync_result(state, false)
    state
  end

  # While the text is being typed it goes at most once a second
  # (`@text_every_ms`): each send is the whole text, which the session
  # checks and writes to the draft's row. A change held back is sent by
  # `flush/1`, which the Workbench calls (`{:api_definition_draft_flush,
  # key}`) a second later, and at once by Save, Discard and the join
  # (`force`). The settings and labels go at once.
  @text_every_ms 1_000

  defp sync_result(%{draft: %{mode: :edit} = draft} = state, force) do
    now = System.monotonic_time(:millisecond)
    wanted = wanted(state)
    ops = ops(draft.doc, wanted)

    {ops, held?} =
      if force or now - Map.get(draft, :text_at, 0) >= @text_every_ms,
        do: {ops, false},
        else:
          {Enum.reject(ops, &(&1["field"] == "source")),
           Enum.any?(ops, &(&1["field"] == "source"))}

    draft =
      if held? and not Map.get(draft, :flush_scheduled, false) do
        Process.send_after(self(), {:api_definition_draft_flush, draft.key}, @text_every_ms)
        Map.put(draft, :flush_scheduled, true)
      else
        draft
      end

    text_at =
      if Enum.any?(ops, &(&1["field"] == "source")), do: now, else: Map.get(draft, :text_at, 0)

    case ops do
      [] ->
        {:ok, %{state | draft: draft}}

      ops ->
        case send_ops(draft, ops) do
          {:ok, rev} ->
            draft =
              draft
              |> Map.merge(%{doc: apply_ops(draft.doc, ops), rev: rev})
              |> Map.put(:text_at, text_at)

            {:ok, %{state | draft: draft}}

          {:error, reason} ->
            Logger.error(
              "#{@log} draft #{inspect(draft.key)} refused a change: #{inspect(reason)}"
            )

            {{:error, reason}, %{state | draft: draft}}
        end
    end
  end

  defp sync_result(state, _force), do: {:ok, state}

  @doc "A held-back text sent now (`sync/1`'s throttle)."
  def flush(%{draft: %{} = draft} = state) do
    state = %{state | draft: Map.put(draft, :flush_scheduled, false)}
    {_result, state} = sync_result(state, true)
    state
  end

  def flush(state), do: state

  defp send_ops(draft, ops) do
    Enum.reduce_while(ops, {:ok, draft.rev}, fn op, {:ok, rev} ->
      case Session.apply(draft.pid, draft.participant_id, op) do
        {:ok, rev} -> {:cont, {:ok, rev}}
        # A label removed meanwhile by someone else.
        {:error, :gone} -> {:cont, {:ok, rev}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  catch
    :exit, reason -> {:error, {:session_down, reason}}
  end

  @doc "What the session told this tab: the state with it taken in."
  def on_message(%{draft: %{} = draft} = state, {:ops, rev, entries}) do
    others = Enum.reject(entries, &(Map.get(&1, :participant_id) == draft.participant_id))

    cond do
      # Our own, already in our copy.
      others == [] ->
        state

      # Right after what we have: applied in order.
      rev - length(entries) == draft.rev ->
        doc = apply_ops(draft.doc, Enum.map(entries, & &1.op))
        %{state | draft: %{draft | doc: doc, rev: rev}} |> take(doc, draft.doc)

      # Someone else's, landed between ours or after a gap: the session's
      # order decides, so its copy is read again rather than guessed at.
      true ->
        resync(state)
    end
  end

  def on_message(%{draft: %{} = draft} = state, {:resync, snapshot}) do
    if snapshot.rev <= draft.rev,
      do: state,
      else:
        %{
          state
          | draft: %{
              draft
              | doc: snapshot.document,
                rev: snapshot.rev,
                diverged: snapshot.diverged
            }
        }
        |> take(snapshot.document, draft.doc)
  end

  def on_message(%{draft: %{} = draft} = state, {:presence, participants}),
    do: %{state | draft: %{draft | participants: participants}}

  def on_message(%{draft: %{} = draft} = state, {:diverged, info}),
    do: %{state | draft: %{draft | diverged: info}}

  def on_message(%{draft: %{}} = state, :discarded) do
    Logger.info(
      "#{@log} the draft of #{state.definition.id} was discarded or its definition deleted"
    )

    Map.put(state, :draft, nil)
  end

  def on_message(state, _message), do: state

  defp resync(%{draft: draft} = state) do
    snapshot = Session.snapshot(draft.pid)

    %{
      state
      | draft: %{draft | doc: snapshot.document, rev: snapshot.rev, diverged: snapshot.diverged}
    }
    |> take(snapshot.document, draft.doc)
  catch
    :exit, reason ->
      Logger.error("#{@log} the draft is gone (#{inspect(reason)})")
      Map.put(state, :draft, nil)
  end

  @doc """
  Saves the draft as the definition (`Session.commit/3`), after sending
  what the tab holds: `{:ok, info}`, `{:error, reason}`, or `:no_draft`
  when the tab has none to save through.
  """
  def commit(%{draft: %{mode: :edit} = draft} = state) do
    # The whole working copy first; a change the draft refused stops the
    # save, so it never saves less than the tab shows.
    case sync_result(state, true) do
      {:ok, state} -> {Session.commit(draft.pid, draft.participant_id), state}
      {{:error, reason}, state} -> {{:error, {:not_in_draft, reason}}, state}
    end
  catch
    :exit, reason ->
      Logger.error("#{@log} save through the draft failed: #{inspect(reason)}")
      {{:error, {:session_down, reason}}, state}
  end

  def commit(state), do: {:no_draft, state}

  @doc """
  Drops the draft's unsaved changes (everyone in it follows): the state
  with the draft's copy at the stored one and its revision moved on, so the
  snapshot the discard sends this tab is one it already has and does not
  overwrite the tab's working copy (Save of inferred text and Re-import
  discard before they write the definition themselves, and keep the text
  when that write is refused).
  """
  def discard(%{draft: %{mode: :edit, pid: pid, participant_id: participant_id} = draft} = state) do
    case Session.discard(pid, participant_id) do
      :ok ->
        snapshot = Session.snapshot(pid)
        %{state | draft: %{draft | doc: snapshot.document, rev: snapshot.rev, diverged: nil}}

      {:error, reason} ->
        Logger.warning("#{@log} discard refused: #{inspect(reason)}")
        state
    end
  catch
    :exit, reason ->
      Logger.warning("#{@log} discard of a draft that is gone: #{inspect(reason)}")
      Map.put(state, :draft, nil)
  end

  def discard(state), do: state

  @doc """
  Resolves a divergence: `:take_theirs` drops the draft's changes for the
  saved definition (`{:ok, state}`, the tab showing it); `:overwrite`
  saves the draft over it at once (`{:saved, state}`, the tab to read the
  saved definition again). `{:error, state}` when the session refused
  (logged).
  """
  def resolve(%{draft: %{pid: pid, participant_id: participant_id} = draft} = state, choice) do
    case Session.resolve_divergence(pid, participant_id, choice) do
      {:ok, %{document: document, rev: rev}} ->
        {:ok,
         %{state | draft: %{draft | doc: document, rev: rev, diverged: nil}} |> take(document)}

      {:ok, _saved_info} ->
        {:saved, %{state | draft: %{draft | diverged: nil}}}

      {:error, reason} ->
        Logger.warning("#{@log} divergence not resolved (#{choice}): #{inspect(reason)}")
        {:error, state}
    end
  catch
    :exit, reason ->
      Logger.warning("#{@log} resolving a draft that is gone: #{inspect(reason)}")
      {:error, Map.put(state, :draft, nil)}
  end

  def resolve(state, _choice), do: {:error, state}

  @doc """
  The tab's working copy set to the draft's copy (its document, settings
  and labels), so that `sync/1` has nothing to send: what a tab shows when
  it cannot read the stored definition after the draft went back to it
  (Discard, Take theirs). `:error` without a draft.
  """
  def follow(%{draft: %{doc: %{} = doc}} = state), do: {:ok, take(state, doc)}
  def follow(_state), do: :error

  @doc "The others in the draft (not this tab), for the tab to name."
  def others(%{draft: %{participants: participants, participant_id: own}}),
    do: Enum.reject(participants || [], &(&1[:id] == own))

  def others(_state), do: []

  # ── the working copy and the draft's document ───────────────────────────

  # The draft document the tab's working copy says.
  defp wanted(state) do
    attrs = ApiDefinitionForm.attrs(state.params, state.labels)

    %{
      "source" => state.document || "",
      "name" => attrs.name,
      "description" => attrs.description,
      "namespace" => attrs.namespace,
      "base_path" => attrs.base_path,
      "reverse_site_id" => attrs.reverse_site_id,
      "hosts" => attrs.hosts,
      "labels" => state.labels || %{}
    }
  end

  # The saved definition, as the same document.
  defp saved(state) do
    wanted(%{
      document: state.saved_document,
      params: state.saved_params,
      labels: state.saved_labels
    })
  end

  defp ops(doc, wanted) do
    fields =
      for field <- ["source" | @settings], Map.get(doc, field) != Map.get(wanted, field) do
        %{"type" => "set_field", "field" => field, "value" => Map.get(wanted, field)}
      end

    from = doc["labels"] || %{}
    to = wanted["labels"] || %{}

    set =
      for {key, value} <- to,
          Map.get(from, key) != value,
          do: %{"type" => "set_label", "key" => key, "value" => value}

    removed =
      for key <- Map.keys(from),
          not Map.has_key?(to, key),
          do: %{"type" => "remove_label", "key" => key}

    fields ++ set ++ removed
  end

  defp apply_ops(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case DraftDocument.apply(doc, op) do
        {:ok, doc, _applied} ->
          doc

        {:error, reason} ->
          Logger.warning("#{@log} an operation does not apply to the copy: #{inspect(reason)}")
          doc
      end
    end)
  end

  # The draft's document as the tab's working copy. With `before` (the
  # draft's copy this one replaces), only what changed from it is taken:
  # the tab's own change not sent yet (the text, throttled while typing)
  # stays. A setting whose value the tab already means (its own text for
  # it, `"a, b"` for two hosts) is left as typed.
  defp take(state, doc, before \\ nil) do
    mine = wanted(state)
    changed? = fn field -> before == nil or Map.get(before, field) != Map.get(doc, field) end

    params =
      Enum.reduce(@settings, state.params, fn field, params ->
        if not changed?.(field) or Map.get(mine, field) == Map.get(doc, field),
          do: params,
          else: put_setting(params, field, doc)
      end)

    %{
      state
      | document: if(changed?.("source"), do: doc["source"] || "", else: state.document),
        params: params,
        labels: if(changed?.("labels"), do: doc["labels"] || %{}, else: state.labels)
    }
  end

  defp put_setting(params, "hosts", doc) do
    params
    |> Map.put("hosts", Enum.join(doc["hosts"] || [], "\n"))
    |> Map.put("hosts_mode", if(doc["reverse_site_id"], do: "site", else: "hosts"))
  end

  defp put_setting(params, "reverse_site_id", doc) do
    params
    |> Map.put("reverse_site_id", doc["reverse_site_id"] || "")
    |> Map.put("hosts_mode", if(doc["reverse_site_id"], do: "site", else: "hosts"))
  end

  defp put_setting(params, field, doc), do: Map.put(params, field, doc[field] || "")
end
