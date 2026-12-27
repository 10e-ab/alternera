defmodule Alternera.Pipelines.Changes.MakeDraftToken do
  @moduledoc """
  Makes a draft token (`Pipelines.DraftToken`): the acting person owns it,
  only its hash and first characters are stored, and the token itself goes
  in the record's metadata as `:plaintext_token`, once.

  The request is locked and must be open, in the write's own transaction
  (`Intakes.Changes.RequestOpen`, on the action), so of a token made and its
  request built at the same moment the second sees the first; a token for
  Saved needs release control on. Then the person's token for the same
  thing, if they have one, is ended.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.User
  alias Alternera.Pipelines.DraftToken
  alias Alternera.Proxy.DraftCall
  alias Alternera.Repo
  alias Ash.Changeset

  @impl true
  def change(changeset, _opts, %{actor: %User{id: owner_id}}) do
    token = DraftCall.mint()
    days = Changeset.get_argument(changeset, :days)

    changeset
    |> Changeset.force_change_attributes(%{
      owner_id: owner_id,
      token_hash: DraftCall.hash(token),
      token_hint: DraftCall.hint(token)
    })
    |> put_expiry(days)
    |> Changeset.before_action(&runnable/1)
    |> Changeset.before_action(&end_previous(&1, owner_id))
    |> Changeset.after_action(fn _changeset, record ->
      Logger.info(
        "Draft token #{record.id} (\"#{record.name}\", #{what(record)}, tenant #{record.tenant_id}) " <>
          "was made by user #{owner_id}; it works until #{record.expires_at}"
      )

      {:ok, Ash.Resource.put_metadata(record, :plaintext_token, token)}
    end)
  end

  def change(changeset, _opts, _context),
    do: Changeset.add_error(changeset, field: :owner_id, message: "only a person makes a token")

  # `days` is nil when the argument was refused, which is the error then.
  defp put_expiry(changeset, nil), do: changeset

  defp put_expiry(changeset, days) do
    Changeset.force_change_attribute(
      changeset,
      :expires_at,
      DateTime.add(DateTime.utc_now(), days * 86_400, :second)
    )
  end

  defp runnable(changeset) do
    case Changeset.get_attribute(changeset, :kind) do
      :saved -> release_control(changeset)
      :request -> changeset
    end
  end

  defp release_control(changeset) do
    case Ash.get(Tenant, changeset.tenant, authorize?: false) do
      {:ok, %{release_control: true}} ->
        changeset

      {:ok, _tenant} ->
        Changeset.add_error(changeset,
          field: :kind,
          message: "release control is off, so what is saved is what runs without a token"
        )

      {:error, error} ->
        Logger.error("Tenant #{changeset.tenant} was not read: #{inspect(error)}")
        Changeset.add_error(changeset, field: :kind, message: "could not be checked; try again")
    end
  end

  defp end_previous(%{valid?: false} = changeset, _owner_id), do: changeset

  defp end_previous(changeset, owner_id) do
    kind = Changeset.get_attribute(changeset, :kind)
    intake_id = Changeset.get_attribute(changeset, :intake_id)

    DraftToken
    |> Ash.Query.filter(owner_id == ^owner_id and kind == ^kind and is_nil(ended_at))
    |> then(fn query ->
      if intake_id,
        do: Ash.Query.filter(query, intake_id == ^intake_id),
        else: Ash.Query.filter(query, is_nil(intake_id))
    end)
    |> end_all(changeset.tenant, :replaced, owner_id)

    changeset
  end

  @doc """
  Ends every token `query` finds, in the caller's transaction; a failure
  raises, and so rolls the caller's write back.
  """
  @spec end_all(Ash.Query.t(), String.t(), atom(), String.t() | nil) :: :ok
  def end_all(query, tenant_id, reason, ended_by_id) do
    now = DateTime.utc_now()
    tokens = Ash.read!(query, tenant: tenant_id, authorize?: false)
    ids = Enum.map(tokens, & &1.id)

    if ids != [] do
      import Ecto.Query, only: [from: 2]

      Repo.update_all(
        from(t in DraftToken, where: t.id in ^ids and is_nil(t.ended_at)),
        set: [ended_at: now, ended_reason: reason, ended_by_id: ended_by_id, updated_at: now]
      )

      Logger.info(
        "Draft tokens #{Enum.join(ids, ", ")} of tenant #{tenant_id} were ended " <>
          "(#{reason}) by #{who(ended_by_id)}"
      )
    end

    :ok
  end

  defp who(nil), do: "the system"
  defp who(id), do: "user #{id}"

  defp what(%{kind: :saved}), do: "what is saved"
  defp what(%{intake_id: id}), do: "request #{id}"
end
