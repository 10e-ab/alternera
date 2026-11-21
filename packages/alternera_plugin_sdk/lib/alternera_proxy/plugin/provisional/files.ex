defmodule AlterneraProxy.Plugin.Provisional.Files do
  @moduledoc """
  Provisional: added for the WebAssembly module plugin, the first plugin
  that keeps a file a user uploads into a step, and kept here until a
  second plugin uses it.

  Files a user uploads into a step, kept by the application, one copy per
  tenant, plugin and content: a file is named by the lower-case hex
  SHA-256 of its bytes (its digest), so the same file uploaded twice is
  stored once and a step pins exactly one file by keeping its digest in
  its settings. A pipeline revision therefore pins the file, and the
  revision history is the file's history. Stored files are never changed;
  removing those no revision refers to is later.

  A plugin whose settings pin stored files implements `pinned_files/1`:
  the application then refuses to save a pipeline whose step pins a file
  the tenant has not stored, naming the digest (a plugin's `init/1` gets
  no tenant, so it cannot).
  """

  alias AlterneraProxy.Plugin.Host

  @typedoc "What the application knows of a stored file."
  @type info :: %{
          digest: String.t(),
          size: non_neg_integer(),
          meta: map(),
          uploaded_by: String.t() | nil,
          inserted_at: DateTime.t()
        }

  @doc "The digests of the stored files a step's settings pin."
  @callback pinned_files(settings :: map()) :: [String.t()]

  @doc """
  Stores `bytes` for `tenant_id` and `plugin_id` unless the same file is
  stored already (the first upload is kept). `meta` is display data (a
  JSON-ready map). Takes `:uploaded_by` (a user id) and
  `:max_tenant_bytes`, the most the tenant's files of this plugin may
  hold together: a new file past it is `{:error, :quota, %{used:,
  limit:}}`.
  """
  @spec put(String.t(), String.t(), binary(), map(), keyword()) ::
          {:ok, %{digest: String.t(), size: non_neg_integer(), new?: boolean()}}
          | {:error, :quota, %{used: non_neg_integer(), limit: non_neg_integer()}}
          | {:error, String.t()}
  def put(tenant_id, plugin_id, bytes, meta, opts \\ []),
    do: Host.impl().plugin_file_put(tenant_id, plugin_id, bytes, meta, opts)

  @doc "What is known of the tenant's stored file, without its bytes."
  @spec info(String.t(), String.t(), String.t()) ::
          {:ok, info()} | :not_found | {:error, String.t()}
  def info(tenant_id, plugin_id, digest),
    do: Host.impl().plugin_file_get(tenant_id, plugin_id, digest, :info)

  @doc "The bytes of the tenant's stored file."
  @spec bytes(String.t(), String.t(), String.t()) ::
          {:ok, binary()} | :not_found | {:error, String.t()}
  def bytes(tenant_id, plugin_id, digest),
    do: Host.impl().plugin_file_get(tenant_id, plugin_id, digest, :bytes)

  @doc """
  The bytes of a stored file of `plugin_id` by digest alone, whichever
  tenant stored it: for checking a step's settings where no tenant is
  known (`init/1`). Running a stored file for a tenant goes through
  `bytes/3`, after `info/3` showed that the tenant stored it.
  """
  @spec any_bytes(String.t(), String.t()) :: {:ok, binary()} | :not_found | {:error, String.t()}
  def any_bytes(plugin_id, digest),
    do: Host.impl().plugin_file_get(nil, plugin_id, digest, :bytes)

  @doc """
  The bytes the tenant's stored files of `plugin_id` hold together: for
  refusing a file that cannot fit before costly work on it. `put/5`
  checks the quota again as it stores.
  """
  @spec used_bytes(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def used_bytes(tenant_id, plugin_id), do: Host.impl().plugin_files_used(tenant_id, plugin_id)
end
