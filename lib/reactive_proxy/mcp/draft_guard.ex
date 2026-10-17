defmodule ReactiveProxy.Mcp.DraftGuard do
  @moduledoc """
  What `update_pipeline` and `update_test` share about the shared editing
  draft (`ReactiveProxy.Editing.Session`, feature 055): an update while
  people or agents have the document's draft open would leave their drafts
  on a stale base, so it is refused unless forced; `expected_updated_at`
  is parsed; a stale refusal is worded the same for both.
  """

  require Logger

  alias ReactiveProxy.Editing.Sessions

  @doc """
  `:ok` when nobody has the draft of `kind`'s document `id` open (or
  `force?`), else an `editing_session_open` error naming them.
  """
  @spec check(String.t() | nil, :pipeline | :test, String.t(), boolean()) ::
          :ok | {:error, String.t()}
  def check(_tenant_id, _kind, _id, true), do: :ok
  def check(nil, _kind, _id, _force?), do: :ok

  def check(tenant_id, kind, id, false) do
    case Sessions.participants(tenant_id, kind, id) do
      [] ->
        :ok

      people ->
        names =
          Enum.map_join(people, ", ", fn person ->
            "#{person.name || "someone"} (#{person.client_kind}, #{person.mode})"
          end)

        Logger.warning("update_#{kind} #{id} refused: its draft is open (#{names})")

        {:error,
         "editing_session_open: #{names} have this #{kind}'s draft open. Work in the draft " <>
           "with join_editing_session (or list_editing_sessions), or pass force: true to save " <>
           "anyway; their drafts then show the #{kind} changed"}
    end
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
        Logger.warning("#{tool}: bad expected_updated_at #{inspect(value)}: #{reason}")
        {:error, "expected_updated_at #{inspect(value)} is not an ISO 8601 timestamp"}
    end
  end

  @doc """
  A refused stale write says `stale` and gives the current updated_at and
  who changed the document; nil for any other error.
  """
  @spec stale_message(term(), String.t()) :: String.t() | nil
  def stale_message(%{errors: errors}, noun) when is_list(errors) do
    case Enum.find(errors, &match?(%{field: :expected_updated_at}, &1)) do
      %{updated_at: updated_at, by: by} ->
        "stale: the #{noun} was changed by #{by} at #{updated_at} after you read it " <>
          "(updated_at: #{updated_at}, by: #{by}). Read it again and redo your change."

      nil ->
        nil
    end
  end

  def stale_message(_error, _noun), do: nil
end
