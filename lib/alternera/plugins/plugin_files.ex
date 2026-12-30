defmodule Alternera.Plugins.PluginFiles do
  @moduledoc """
  The application's side of `Alternera.Plugin.Provisional.Files`:
  files a user uploads into a step, kept in `Pipelines.PluginFile`.

  A write is the uploading user's (`:uploaded_by`), so the resource's
  policy decides whether that user may edit the tenant's pipelines; a
  write with no user is refused. Reads are the system's: a run reads the
  file its step pins, and the step checked that its tenant stored it.
  A read for no tenant (`tenant_id` nil) finds a file by digest alone,
  for checking a step's settings where no tenant is known.

  Each tenant's files of a plugin are held to `:max_tenant_bytes` when
  the plugin gives one: a new file past it is refused with what is used.
  Files nothing refers to are removed by `Alternera.PluginFileCleanup`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Pipelines.PluginFile
  alias Alternera.Repo
  alias Alternera.SystemActor

  @doc "`Plugin.Host.plugin_file_put/5`."
  def put(tenant_id, plugin_id, bytes, meta, opts) do
    digest = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    with {:ok, user} <- uploader(Keyword.get(opts, :uploaded_by)),
         :ok <- may_store(user, tenant_id) do
      # A lookup outside the lock, so a file stored before takes no lock;
      # `create/7` looks again under it.
      case find(tenant_id, plugin_id, digest, :info) do
        {:ok, _file} -> {:ok, %{digest: digest, size: byte_size(bytes), new?: false}}
        :not_found -> create(tenant_id, plugin_id, digest, bytes, meta, user, opts)
        {:error, message} -> {:error, message}
      end
    end
  end

  # The create policy, asked before the file is looked for: a user who
  # may not store files learns nothing of which ones are stored.
  defp may_store(user, tenant_id) do
    case Ash.can({PluginFile, :create, %{tenant_id: tenant_id}}, user, tenant: tenant_id) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        Logger.warning("User #{user.id} may not store a file for tenant #{tenant_id}")
        {:error, "you may not edit this tenant's pipelines"}

      {:error, error} ->
        Logger.error(
          "Could not check whether user #{user.id} may store a file for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the file could not be stored"}
    end
  end

  # The quota's sum and the insert run under a lock on the tenant's files
  # of the plugin, so two uploads at once cannot both fit in the room
  # left for one.
  defp create(tenant_id, plugin_id, digest, bytes, meta, user, opts) do
    limit = Keyword.get(opts, :max_tenant_bytes)

    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
        "plugin_files:#{tenant_id}:#{plugin_id}"
      ])

      # A refusal is the transaction's value, not a rollback: the caller
      # gets `{:error, :quota, used}` as it is, through `{:ok, result}`.
      # The file is looked for again under the lock, so a second upload
      # of the same file at once is told it was stored before.
      with :not_found <- find(tenant_id, plugin_id, digest, :info),
           :ok <- within_quota(tenant_id, plugin_id, byte_size(bytes), limit) do
        insert(tenant_id, plugin_id, digest, bytes, meta, user)
      else
        {:ok, _file} -> {:ok, %{digest: digest, size: byte_size(bytes), new?: false}}
        refused -> refused
      end
    end)
    |> case do
      {:ok, result} ->
        result

      {:error, error} ->
        Logger.error(
          "Could not store a #{plugin_id} file for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the file could not be stored"}
    end
  end

  defp within_quota(_tenant_id, _plugin_id, _size, nil), do: :ok

  defp within_quota(tenant_id, plugin_id, size, limit) do
    case used_bytes(tenant_id, plugin_id) do
      {:ok, used} when used + size > limit -> {:error, :quota, %{used: used, limit: limit}}
      {:ok, _used} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp insert(tenant_id, plugin_id, digest, bytes, meta, user) do
    PluginFile
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        plugin_id: plugin_id,
        digest: digest,
        bytes: bytes,
        size: byte_size(bytes),
        meta: meta,
        uploaded_by_id: user.id
      },
      actor: user,
      tenant: tenant_id
    )
    |> Ash.create()
    |> case do
      {:ok, _file} ->
        {:ok, %{digest: digest, size: byte_size(bytes), new?: true}}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "User #{user.id} may not store a file for tenant #{tenant_id}: #{Exception.message(error)}"
        )

        {:error, "you may not edit this tenant's pipelines"}

      {:error, error} ->
        Logger.error(
          "Could not store a #{plugin_id} file for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the file could not be stored"}
    end
  end

  defp uploader(nil), do: {:error, "no user is signed in to store the file"}

  defp uploader(user_id) do
    case Ash.get(Alternera.Accounts.User, user_id, authorize?: false) do
      {:ok, user} ->
        {:ok, user}

      {:error, error} ->
        Logger.error("Could not read the uploading user #{user_id}: #{inspect(error)}")
        {:error, "the uploading user could not be read"}
    end
  end

  @doc "`Plugin.Host.plugin_files_used/2`: the bytes the tenant's files of the plugin hold."
  def used_bytes(tenant_id, plugin_id) do
    PluginFile
    |> Ash.Query.filter(plugin_id == ^plugin_id)
    |> Ash.sum(:size, actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, 0}

      {:ok, sum} ->
        {:ok, sum}

      # The quota is not skipped when the sum fails: the file is refused.
      {:error, error} ->
        Logger.error("Could not sum the stored files of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "the tenant's stored files could not be counted"}
    end
  end

  @doc """
  `Plugin.Host.plugin_files_list/2`: the tenant's files of the plugin,
  newest first, each with `used_in`, the names of the pipelines whose
  steps pin it now.
  """
  def list(tenant_id, plugin_id) do
    PluginFile
    |> Ash.Query.filter(plugin_id == ^plugin_id)
    |> Ash.Query.select([:digest, :size, :meta, :inserted_at, :uploaded_by_id])
    |> Ash.Query.load(uploaded_by: [:name, :email])
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, files} ->
        used_in = used_in(tenant_id, plugin_id)

        {:ok,
         Enum.map(files, fn file ->
           file |> shape(:info) |> Map.put(:used_in, Map.get(used_in, file.digest, []))
         end)}

      {:error, error} ->
        Logger.error("Could not list tenant #{tenant_id}'s #{plugin_id} files: #{inspect(error)}")
        {:error, "the stored files could not be listed"}
    end
  end

  # The names of the tenant's pipelines whose rows hold each file's
  # digest, as `Alternera.PluginFileCleanup` matches them: what uses
  # it now, not its history. A failed read lists no uses (logged).
  @used_in_sql """
  SELECT f.digest, array_agg(p.name ORDER BY p.name)
  FROM plugin_files f
  JOIN pipelines p ON p.tenant_id = f.tenant_id AND p::text LIKE '%' || f.digest || '%'
  WHERE f.tenant_id = $1 AND f.plugin_id = $2
  GROUP BY f.digest
  """

  defp used_in(tenant_id, plugin_id) do
    case Repo.query(@used_in_sql, [Ecto.UUID.dump!(tenant_id), plugin_id]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [digest, names] -> {digest, names} end)

      {:error, error} ->
        Logger.error(
          "Could not read which pipelines use tenant #{tenant_id}'s files: #{inspect(error)}"
        )

        %{}
    end
  end

  @doc "`Plugin.Host.plugin_file_get/4`."
  def get(tenant_id, plugin_id, digest, what), do: find(tenant_id, plugin_id, digest, what)

  defp find(tenant_id, plugin_id, digest, what) do
    fields =
      if what == :bytes,
        do: [:digest, :bytes],
        else: [:digest, :size, :meta, :inserted_at, :uploaded_by_id]

    query =
      PluginFile
      |> Ash.Query.filter(plugin_id == ^plugin_id and digest == ^digest)
      |> Ash.Query.select(fields)
      |> Ash.Query.limit(1)
      |> then(fn query ->
        if what == :info, do: Ash.Query.load(query, uploaded_by: [:name, :email]), else: query
      end)

    # No tenant: the file by digest alone (`Files.any_bytes/2`).
    opts =
      if tenant_id,
        do: [actor: SystemActor.new(), tenant: tenant_id],
        else: [actor: SystemActor.new()]

    case Ash.read(query, opts) do
      {:ok, [file]} ->
        {:ok, shape(file, what)}

      {:ok, []} ->
        :not_found

      {:error, error} ->
        Logger.error("Could not read #{plugin_id} file #{digest}: #{inspect(error)}")
        {:error, "the stored file could not be read"}
    end
  end

  defp shape(file, :bytes), do: file.bytes

  defp shape(file, :info) do
    %{
      digest: file.digest,
      size: file.size,
      meta: file.meta || %{},
      uploaded_by: uploaded_by(file.uploaded_by),
      inserted_at: file.inserted_at
    }
  end

  defp uploaded_by(%{email: _} = user), do: MemberName.shown(user)
  defp uploaded_by(_none), do: nil
end
