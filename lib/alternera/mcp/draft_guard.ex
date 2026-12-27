defmodule Alternera.Mcp.DraftGuard do
  @moduledoc """
  What `update_pipeline` and `update_test` share about the shared editing
  draft (`Alternera.Editing.Session`, feature 055): an update while
  people or agents have the document's draft open would leave their drafts
  on a stale base, so it is refused unless forced; `expected_updated_at`
  is parsed; a stale refusal is worded the same for both.
  """

  require Logger

  alias Alternera.Editing.Kind
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions

  @doc """
  `:ok` when nobody has the draft of `kind`'s document `id` open (or
  `force?`), else an `editing_session_open` error naming them. The tenant
  is the document's own, so a caller without one cannot pass the guard.
  """
  @spec check(String.t() | nil, :pipeline | :test | :api_definition, String.t(), boolean()) ::
          :ok | {:error, String.t()}
  def check(tenant_id, kind, id, force?), do: check(tenant_id, kind, id, force?, nil)

  @doc """
  `check/4`, letting the update through also when the only people in the
  draft are `actor`'s user and the draft has no unsaved changes
  (`Editing.Session.only_user_clean?/2`): the user's own open editor takes
  the saved pipeline as its new base, and nothing is lost. A draft on
  another instance is not looked into and refuses as before.
  """
  @spec check(
          String.t() | nil,
          :pipeline | :test | :api_definition | :request_draft,
          String.t(),
          boolean(),
          term()
        ) ::
          :ok | {:error, String.t()}
  def check(_tenant_id, _kind, _id, true, _actor), do: :ok

  def check(nil, kind, id, false, _actor) do
    Logger.error("update_#{kind} #{id} refused: the document has no tenant to check drafts in")
    {:error, "editing_session_unknown: could not check this #{kind}'s open drafts"}
  end

  def check(tenant_id, kind, id, false, actor) when is_binary(tenant_id) do
    case Sessions.participants(tenant_id, kind, id) do
      [] ->
        :ok

      people ->
        if own_clean_draft?({tenant_id, kind, id}, actor, Enum.map(people, & &1.id)),
          do: :ok,
          else: refuse(kind, id, people)
    end
  end

  defp own_clean_draft?(_key, nil, _participant_ids), do: false

  defp own_clean_draft?(key, actor, participant_ids) do
    case Sessions.lookup(key) do
      nil -> false
      pid -> Session.only_user_clean?(pid, actor, participant_ids)
    end
  catch
    :exit, reason ->
      Logger.warning("Editing session #{inspect(key)} not reachable: #{inspect(reason)}")
      false
  end

  defp refuse(kind, id, people) do
    names =
      Enum.map_join(people, ", ", fn person ->
        "#{person.name || "someone"} (#{person.participant_kind}, #{person.mode})"
      end)

    Logger.warning("update_#{kind} #{id} refused: it is open with #{names}")
    words(kind, names)
  end

  # No tool joins a request draft's editor: the people in it save or leave.
  defp words(:request_draft, names) do
    {:error,
     "editing_session_open: #{names} have this request draft open in the editor. Nothing was " <>
       "saved. Ask the user to save or close it there and call again; pass force: true only if " <>
       "they say in a message to save over it."}
  end

  defp words(kind, names) do
    noun = Kind.module(kind).noun()

    # An API definition's tools take no force: its draft is the way in.
    force =
      if kind == :api_definition,
        do: "",
        else:
          ", or pass force: true to save anyway; their unsaved edits then show the #{noun} changed"

    {:error,
     "editing_session_open: #{names} have this #{noun} open in the editor. Work in their " <>
       "unsaved edits with join_editing_session (kind #{kind}, or list_editing_sessions)" <> force}
  end

  @doc "`expected_updated_at` as given to an update tool: nil when omitted."
  @spec parse_expected_updated_at(String.t() | nil, String.t()) ::
          {:ok, DateTime.t() | nil} | {:error, String.t()}
  def parse_expected_updated_at(nil, _tool), do: {:ok, nil}

  def parse_expected_updated_at(value, tool) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      {:error, reason} ->
        shown = inspect(String.slice(value, 0, 64))
        Logger.warning("#{tool}: bad expected_updated_at #{shown}: #{reason}")
        {:error, "expected_updated_at #{shown} is not an ISO 8601 timestamp"}
    end
  end

  @doc """
  A refused stale write says `stale` and gives the current updated_at and
  who changed the document; nil for any other error.
  """
  @spec stale_message(term(), String.t()) :: String.t() | nil
  def stale_message(%{errors: errors}, noun) when is_list(errors) do
    # Only the stale refusal carries `updated_at` and `by`; any other error
    # on the field (a cast error) is left to the caller's own message.
    case Enum.find(errors, &match?(%{field: :expected_updated_at, updated_at: _, by: _}, &1)) do
      %{updated_at: updated_at, by: by} ->
        "stale: the #{noun} was changed by #{by} at #{updated_at} after you read it " <>
          "(updated_at: #{updated_at}, by: #{by}). Read it again and redo your change."

      nil ->
        nil
    end
  end

  def stale_message(_error, _noun), do: nil
end
