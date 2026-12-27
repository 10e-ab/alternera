defmodule Alternera.Accounts.ClientKeys do
  @moduledoc """
  A client's API keys as a person who handles them sees and changes them
  (plan 072 phase 9), or an admin: every call runs an action of
  `Accounts.ClientApiKey` with that person as the actor, so its policy
  decides (`Checks.HandlesClientKeys`), and nothing here makes, stores or
  checks a key of its own.

    * `make/4`: a new key; its text is in the result once and nowhere
      after.
    * `replace/2`: a new key of the same name, and the old one phased out:
      it keeps working for `ClientApiKey.phase_out_days/0` days.
    * `end_now/2`: stops a key at once; it stays in the list.
    * `remove/2`: deletes a key.
    * `log/4`: what happened with the client's keys, newest first, from
      the keys' versions; `makers/2`: who made each key.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ClientApiKey

  @typedoc "A key as shown: never its text."
  @type key :: ClientApiKey.t()

  @doc "The client's keys, newest first, as `actor` may read them."
  @spec list(String.t(), String.t(), term()) :: {:ok, [key()]} | {:error, term()}
  def list(tenant_id, client_id, actor) do
    ClientApiKey
    |> Ash.Query.filter(client_id == ^client_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> logged("read the keys of #{client_id}")
  end

  @doc "Makes a key called `name`; `{:ok, key, text}`, the only time the text is at hand."
  @spec make(String.t(), String.t(), String.t(), term()) ::
          {:ok, key(), String.t()} | {:error, term()}
  def make(tenant_id, client_id, name, actor) do
    ClientApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant_id, client_id: client_id, name: name},
      actor: actor,
      tenant: tenant_id
    )
    |> Ash.create()
    |> case do
      {:ok, key} -> {:ok, key, key.__metadata__.plaintext_key}
      error -> logged(error, "make a key for #{client_id}")
    end
  end

  @doc """
  Replaces `key`: a new key of the same name, and `key` phased out, in one
  transaction. `{:ok, new_key, text, old_key}`. A client ID and secret from
  another platform is not replaced (`{:error, :existing}`): a key made here
  is sent in another way, so it would not take its place.
  """
  @spec replace(key(), term()) :: {:ok, key(), String.t(), key()} | {:error, term()}
  def replace(%ClientApiKey{existing_client_id: id} = key, _actor) when is_binary(id),
    do: logged({:error, :existing}, "replace key #{key.id}")

  def replace(%ClientApiKey{} = key, actor) do
    Ash.DataLayer.transaction(
      [ClientApiKey],
      fn ->
        with {:ok, new, text} <- make(key.tenant_id, key.client_id, key.name, actor),
             {:ok, old} <- change(key, :phase_out, actor) do
          {new, text, old}
        else
          {:error, error} -> Ash.DataLayer.rollback(ClientApiKey, error)
        end
      end
    )
    |> case do
      {:ok, {new, text, old}} -> {:ok, new, text, old}
      {:error, error} -> logged({:error, error}, "replace key #{key.id}")
    end
  end

  @doc "Stops `key` at once; it stays in the list."
  @spec end_now(key(), term()) :: {:ok, key()} | {:error, term()}
  def end_now(%ClientApiKey{} = key, actor), do: change(key, :end_now, actor)

  @doc "Removes `key`: it stops at once."
  @spec remove(key(), term()) :: :ok | {:error, term()}
  def remove(%ClientApiKey{} = key, actor) do
    key
    |> Ash.destroy(actor: actor, tenant: key.tenant_id)
    |> case do
      :ok -> :ok
      error -> logged(error, "remove key #{key.id}")
    end
  end

  @doc "Whether `key` signs in now."
  @spec works?(key(), DateTime.t()) :: boolean()
  def works?(%ClientApiKey{active: active, expires_at: expires_at}, now \\ DateTime.utc_now()) do
    active and (is_nil(expires_at) or DateTime.compare(expires_at, now) == :gt)
  end

  @doc """
  What happened with the client's keys, newest first, at most `limit`:
  `%{at, who, what, name}` with `what` one of `:made`, `:phased_out`,
  `:ended`, `:removed`, `:changed`. Read only for an `actor` who may read
  the client's keys; the versions are read as the system then, as
  `Landscape.People` reads a person's.
  """
  @spec log(String.t(), String.t(), term(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def log(tenant_id, client_id, actor, limit \\ 50) do
    with {:ok, _keys} <- list(tenant_id, client_id, actor) do
      ClientApiKey.Version
      |> Ash.Query.filter(client_id == ^client_id)
      |> Ash.Query.sort(version_inserted_at: :desc)
      |> Ash.Query.limit(limit)
      |> Ash.Query.load(:actor)
      |> Ash.read(authorize?: false, tenant: tenant_id)
      |> case do
        {:ok, versions} -> {:ok, Enum.map(versions, &entry/1)}
        error -> logged(error, "read the key log of #{client_id}")
      end
    end
  end

  @doc """
  Who made each of `keys`, by key id, from the keys' versions: the log is
  cut at its newest entries, an older key's maker is not. Call it only
  with keys the actor was given by `list/3`.
  """
  @spec makers(String.t(), [key()]) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def makers(_tenant_id, []), do: {:ok, %{}}

  def makers(tenant_id, keys) do
    ids = Enum.map(keys, & &1.id)

    ClientApiKey.Version
    |> Ash.Query.filter(version_source_id in ^ids and version_action_type == :create)
    |> Ash.Query.load(:actor)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, versions} -> {:ok, Map.new(versions, &{&1.version_source_id, &1.actor})}
      error -> logged(error, "read who made the keys #{inspect(ids)}")
    end
  end

  defp entry(version) do
    %{
      at: version.version_inserted_at,
      who: version.actor,
      name: version.changes["name"],
      key_id: version.version_source_id,
      expires_at: version.changes["expires_at"],
      what:
        case {version.version_action_type, version.version_action_name} do
          {:create, _} -> :made
          {:destroy, _} -> :removed
          {:update, :phase_out} -> :phased_out
          {:update, :end_now} -> :ended
          {:update, _} -> :changed
        end
    }
  end

  defp change(key, action, actor) do
    key
    |> Ash.Changeset.for_update(action, %{}, actor: actor, tenant: key.tenant_id)
    |> Ash.update()
    |> logged("#{action} key #{key.id}")
  end

  defp logged({:ok, _} = ok, _what), do: ok

  defp logged({:error, error}, what) do
    Logger.warning("Client keys: could not #{what}: #{inspect(error)}")
    {:error, error}
  end
end
