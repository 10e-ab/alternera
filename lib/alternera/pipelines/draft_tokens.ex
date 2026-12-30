defmodule Alternera.Pipelines.DraftTokens do
  @moduledoc """
  The draft tokens (`Pipelines.DraftToken`) as a request's Pipeline drafts tab
  lists, makes and ends them. Every read and write is the acting person's own,
  under the token's policies.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.User
  alias Alternera.Pipelines.DraftToken
  alias Alternera.Proxy.ReverseSite

  # Ended and expired tokens a request's list still shows, newest first.
  @past 5

  @typedoc "One row of the list: `state` is what the token can still do."
  @type row :: %{
          token: struct(),
          state: :working | :expired | :ended,
          owner: String.t() | nil,
          mine?: boolean()
        }

  @doc """
  The tokens for request `request_id`, and the tokens for what is saved: the
  working ones newest first, then the last #{@past} that ended or expired.
  """
  @spec for_request(String.t(), String.t(), map()) :: {:ok, [row()]} | {:error, term()}
  def for_request(tenant_id, request_id, user) do
    DraftToken
    |> Ash.Query.filter(intake_id == ^request_id or kind == :saved)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(tenant: tenant_id, actor: user)
    |> case do
      {:ok, tokens} ->
        names = names(tokens)
        rows = Enum.map(tokens, &row(&1, names, user))
        {working, past} = Enum.split_with(rows, &(&1.state == :working))
        {:ok, working ++ Enum.take(past, @past)}

      {:error, error} ->
        Logger.error("Draft tokens of request #{request_id} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  defp row(token, names, user) do
    %{
      token: token,
      state: state(token),
      owner: names[token.owner_id],
      mine?: token.owner_id == user.id
    }
  end

  @doc "Whether `token` still works, as far as its own row says."
  @spec state(struct()) :: :working | :expired | :ended
  def state(%{ended_at: %DateTime{}}), do: :ended

  def state(%{expires_at: at}),
    do: if(DateTime.compare(at, DateTime.utc_now()) == :gt, do: :working, else: :expired)

  # The owners' names only: a developer may not read the other users.
  defp names(tokens) do
    ids = tokens |> Enum.map(& &1.owner_id) |> Enum.uniq()

    User
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, users} ->
        Map.new(users, &{&1.id, MemberName.shown(&1)})

      {:error, error} ->
        Logger.error("The owners of draft tokens were not read: #{inspect(error)}")
        %{}
    end
  end

  @doc """
  Makes a token of `user` (`attrs`: `:kind`, `:intake_id`, `:name`, `:days`):
  its row and the token itself, which nothing can show again.
  """
  @spec make(String.t(), map(), map()) :: {:ok, struct(), String.t()} | {:error, term()}
  def make(tenant_id, attrs, user) do
    DraftToken
    |> Ash.Changeset.for_create(:make, attrs, tenant: tenant_id, actor: user)
    |> Ash.create()
    |> case do
      {:ok, record} ->
        {:ok, record, record.__metadata__.plaintext_token}

      {:error, error} ->
        Logger.warning("No draft token was made for user #{user.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Ends token `id` at once, as `user`."
  @spec end_now(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def end_now(tenant_id, id, user) do
    with {:ok, token} <- Ash.get(DraftToken, id, tenant: tenant_id, actor: user),
         {:ok, _ended} <-
           token
           |> Ash.Changeset.for_update(:end_now, %{}, tenant: tenant_id, actor: user)
           |> Ash.update() do
      :ok
    else
      {:error, error} ->
        Logger.error("Draft token #{inspect(id)} was not ended: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  The names of the enabled reverse sites that take the header, as `user` may
  read them. One with sign-in open refuses every draft call and is left out.
  """
  @spec accepting_sites(String.t(), map()) :: [String.t()]
  def accepting_sites(tenant_id, user) do
    ReverseSite
    |> Ash.Query.filter(enabled == true and accept_draft_calls == true and sign_in != :open)
    |> Ash.Query.sort(:name)
    |> Ash.read(tenant: tenant_id, actor: user)
    |> case do
      {:ok, sites} ->
        Enum.map(sites, & &1.name)

      {:error, error} ->
        Logger.error("The sites that accept draft calls were not read: #{inspect(error)}")
        []
    end
  end
end
