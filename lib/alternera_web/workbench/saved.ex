defmodule AlterneraWeb.Workbench.Saved do
  @moduledoc """
  Named Workbenches (`Alternera.Accounts.SavedWorkbench`), as the
  Workbench (`AlterneraWeb.WorkbenchLive`) reads and writes them, and
  which browser tab shows each.

  A named Workbench belongs to one user in one tenant. Its `snapshot` is
  `Tabs.to_storage/1` as JSON (string keys, `snapshot/1`), the same copy the
  browser keeps in sessionStorage for a reload; the tabs are read again
  from their keys when it is shown.

  ## One browser tab at a time

  A named Workbench is shown in one browser tab at a time, as each saves
  its own tabs to it. The Workbench process that shows it holds it
  (`hold/1`) in `AlterneraWeb.SavedWorkbenchHolders`, a registry with
  duplicate keys; a process that exits lets go of it. Only the user's own
  choice in the switcher moves one from another browser tab
  (`take_over/1`): the process holding it is asked, synchronously, to save
  its tabs and let go (`{:workbench_release, id}`, `WorkbenchLive`), and it
  falls back to Scratch with them, so the row read next has its last
  change. A Workbench chosen for the user rather than by them (on a reload,
  a new browser tab or a tenant switch) is never one another process
  holds.

  The registry is per node: two browser tabs on two nodes of a cluster can
  both show the same named Workbench, the later save winning.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.SavedWorkbench

  @holders AlterneraWeb.SavedWorkbenchHolders

  # The identity a second Workbench of the same name breaks (the unique
  # index `ash.codegen` names after it).
  @unique_index "saved_workbenches_unique_name_per_user_index"

  # How long a take-over waits for the holder to save and let go.
  @release_timeout 2_000

  @typedoc "A named Workbench as the switcher lists it."
  @type summary :: %{
          id: String.t(),
          name: String.t(),
          tabs: non_neg_integer(),
          last_opened_at: DateTime.t()
        }

  @doc "The registry the holders register in (application supervisor)."
  def holders, do: @holders

  @doc """
  The user's named Workbenches in `tenant_id`, the latest shown first, with
  how many tabs each kept. With no tenant (a user with no current tenant,
  or one whose membership was removed: `WorkbenchLive`'s `default_tenant`)
  there are none: a named Workbench belongs to a tenant, and the read
  would only be refused.
  """
  @spec list(map(), String.t() | nil) :: [summary()]
  def list(_user, nil), do: []

  def list(user, tenant_id) do
    SavedWorkbench
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.Query.sort(last_opened_at: :desc, name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, records} ->
        Enum.map(records, &summary/1)

      {:error, error} ->
        Logger.error(
          "[Workbench] Could not list the saved Workbenches of user #{user.id} in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "The named Workbench `id` of the user in `tenant_id` (none with no tenant)."
  @spec get(map(), String.t() | nil, String.t()) ::
          {:ok, SavedWorkbench.t()} | {:error, term()}
  def get(_user, nil, _id), do: {:error, :no_tenant}

  def get(user, tenant_id, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         {:ok, %SavedWorkbench{} = record} <-
           SavedWorkbench
           |> Ash.Query.filter(id == ^id and user_id == ^user.id)
           |> Ash.read_one(actor: user, tenant: tenant_id) do
      {:ok, record}
    else
      :error -> {:error, :not_an_id}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  The latest named Workbench of the user in `tenant_id` that no browser tab
  shows, or nil.
  """
  @spec latest_free(map(), String.t() | nil) :: summary() | nil
  def latest_free(user, tenant_id) do
    user |> list(tenant_id) |> Enum.find(&(not held_elsewhere?(&1.id)))
  end

  @doc """
  A new named Workbench with `snapshot`. A name the user already has in the
  tenant, or one that is blank or too long, is `{:error, message}` to show
  under the name field, as is having no tenant to keep it in.
  """
  @spec create(map(), String.t() | nil, String.t(), map()) ::
          {:ok, SavedWorkbench.t()} | {:error, String.t()}
  def create(user, nil, name, _snapshot) do
    Logger.warning(
      "[Workbench] Could not create a saved Workbench as #{inspect(name)} for user " <>
        "#{user.id}: the page has no tenant"
    )

    {:error, "Pick a tenant to name a Workbench in"}
  end

  def create(user, tenant_id, name, snapshot) do
    SavedWorkbench
    |> Ash.Changeset.for_create(:create, %{name: name, snapshot: snapshot},
      actor: user,
      tenant: tenant_id
    )
    |> Ash.create()
    |> name_result("create", name)
  end

  @doc "Renames the named Workbench `record`."
  @spec rename(map(), SavedWorkbench.t(), String.t()) ::
          {:ok, SavedWorkbench.t()} | {:error, String.t()}
  def rename(user, %SavedWorkbench{} = record, name) do
    record
    |> Ash.Changeset.for_update(:rename, %{name: name}, actor: user, tenant: record.tenant_id)
    |> Ash.update()
    |> name_result("rename", name)
  end

  @doc """
  Keeps `snapshot` as the tabs of the named Workbench `record`:
  `{:error, :gone}` when the row is no longer there (deleted from another
  browser tab), else the error, which may pass (a database timeout).
  """
  @spec save(map(), SavedWorkbench.t(), map()) ::
          {:ok, SavedWorkbench.t()} | {:error, :gone | term()}
  def save(user, %SavedWorkbench{} = record, snapshot) do
    record
    |> Ash.Changeset.for_update(:save_snapshot, %{snapshot: snapshot},
      actor: user,
      tenant: record.tenant_id
    )
    |> Ash.update()
    |> log_error("save the tabs of", record)
    |> case do
      {:error, error} -> if gone?(error), do: {:error, :gone}, else: {:error, error}
      ok -> ok
    end
  end

  defp gone?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &gone?/1)
  defp gone?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp gone?(%Ash.Error.Query.NotFound{}), do: true
  defp gone?(_error), do: false

  @doc "Marks the named Workbench `record` as just shown."
  @spec touch(map(), SavedWorkbench.t()) :: {:ok, SavedWorkbench.t()} | {:error, term()}
  def touch(user, %SavedWorkbench{} = record) do
    record
    |> Ash.Changeset.for_update(:touch, %{}, actor: user, tenant: record.tenant_id)
    |> Ash.update()
    |> log_error("mark as shown", record)
  end

  @doc "Deletes the named Workbench `record`."
  @spec delete(map(), SavedWorkbench.t()) :: :ok | {:error, term()}
  def delete(user, %SavedWorkbench{} = record) do
    record
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: user, tenant: record.tenant_id)
    |> Ash.destroy()
    |> log_error("delete", record)
  end

  @doc """
  The Workbench's tabs as kept: `Tabs.to_storage/1` as it reads back from
  JSON, with string keys, so a snapshot compares equal to the one stored.
  """
  @spec snapshot(map()) :: map()
  def snapshot(storage), do: storage |> Jason.encode!() |> Jason.decode!()

  @doc "How many tabs a snapshot keeps."
  @spec tab_count(map()) :: non_neg_integer()
  def tab_count(%{"items" => items}) when is_list(items), do: length(items)
  def tab_count(_snapshot), do: 0

  # ---- Which browser tab shows which -------------------------------------------

  @doc "The calling process shows the named Workbench `id`."
  @spec hold(String.t()) :: :ok
  def hold(id) do
    if not held_by_self?(id), do: {:ok, _owner} = Registry.register(@holders, id, nil)
    :ok
  end

  @doc """
  Asks every other process showing the named Workbench `id` to save its
  tabs and let go (`{:workbench_release, id}`), and waits for each: the
  row read after this has their last change. A holder that does not
  answer in time is logged and passed over.
  """
  @spec take_over(String.t()) :: :ok
  def take_over(id) do
    for {pid, _value} <- Registry.lookup(@holders, id), pid != self() do
      try do
        :ok = GenServer.call(pid, {:workbench_release, id}, @release_timeout)
      catch
        :exit, reason ->
          Logger.warning(
            "[Workbench] The browser tab showing saved Workbench #{id} did not let go: " <>
              inspect(reason)
          )
      end
    end

    :ok
  end

  @doc "The calling process no longer shows the named Workbench `id`."
  @spec release(String.t() | nil) :: :ok
  def release(nil), do: :ok
  def release(id), do: Registry.unregister(@holders, id)

  @doc "Whether a process other than the caller shows the named Workbench `id`."
  @spec held_elsewhere?(String.t()) :: boolean()
  def held_elsewhere?(id),
    do: Enum.any?(Registry.lookup(@holders, id), fn {pid, _value} -> pid != self() end)

  defp held_by_self?(id),
    do: Enum.any?(Registry.lookup(@holders, id), fn {pid, _value} -> pid == self() end)

  # ---- Helpers ---------------------------------------------------------------

  defp summary(record) do
    %{
      id: record.id,
      name: record.name,
      tabs: tab_count(record.snapshot),
      last_opened_at: record.last_opened_at
    }
  end

  defp name_result({:ok, record}, _verb, _name), do: {:ok, record}

  defp name_result({:error, error}, verb, name) do
    message = name_error(error, name)

    Logger.warning(
      "[Workbench] Could not #{verb} a saved Workbench as #{inspect(name)}: #{message} " <>
        "(#{inspect(error)})"
    )

    {:error, message}
  end

  # By the errors' kind, not their wording: the unique index the identity
  # makes, a name missing (blank once trimmed) or out of its length bounds.
  defp name_error(%Ash.Error.Invalid{errors: errors}, name) do
    cond do
      Enum.any?(errors, &duplicate_name?/1) ->
        "You already have a Workbench called #{String.trim(name)}"

      Enum.any?(errors, &match?(%Ash.Error.Changes.Required{field: :name}, &1)) ->
        "Give it a name"

      error = Enum.find(errors, &match?(%Ash.Error.Changes.InvalidAttribute{field: :name}, &1)) ->
        length_message(error)

      true ->
        "Could not save the name"
    end
  end

  defp name_error(_error, _name), do: "Could not save the name"

  defp duplicate_name?(%Ash.Error.Changes.InvalidAttribute{private_vars: vars})
       when is_list(vars),
       do: vars[:constraint] == @unique_index

  defp duplicate_name?(_error), do: false

  defp length_message(%{vars: vars}) when is_list(vars) do
    cond do
      Keyword.has_key?(vars, :max) -> "Keep the name to 60 characters"
      Keyword.has_key?(vars, :min) -> "Give it a name"
      true -> "Could not save the name"
    end
  end

  defp length_message(_error), do: "Could not save the name"

  defp log_error({:ok, _} = ok, _verb, _record), do: ok
  defp log_error(:ok, _verb, _record), do: :ok

  defp log_error({:error, error} = failed, verb, record) do
    Logger.error(
      "[Workbench] Could not #{verb} the saved Workbench #{record.id} " <>
        "(#{inspect(record.name)}): #{inspect(error)}"
    )

    failed
  end
end
