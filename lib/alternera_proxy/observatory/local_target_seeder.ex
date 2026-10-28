defmodule AlterneraProxy.Observatory.LocalTargetSeeder do
  @moduledoc """
  Idempotently provisions the "local" Observatory target at boot (027).

  The local target represents the running instance itself: hosts from the
  same app-env keys the pre-027 TestWorker used, test tenants resolved by
  their conventional names, and API keys imported ONCE from the legacy
  `.system_test_api_key` / `.load_test_api_key` working-directory files when
  present. An existing local target is never modified — operator edits win.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Observatory.Target

  @doc """
  Ensures a local target exists. Returns `{:ok, target}` (existing or newly
  created) or `{:error, reason}`. Options: `:key_dir` — directory holding the
  legacy API-key files (defaults to the working directory).
  """
  def seed(opts \\ []) do
    actor = AlterneraProxy.SystemActor.new()

    case existing_local_target(actor) do
      {:ok, %Target{} = target} ->
        {:ok, target}

      {:ok, nil} ->
        create_local_target(actor, opts)

      {:error, error} ->
        Logger.error("Observatory: failed to look up local target: #{inspect(error)}")
        {:error, error}
    end
  end

  defp existing_local_target(actor) do
    case Target
         |> Ash.Query.filter(is_local == true)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [target | _]} -> {:ok, target}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp create_local_target(actor, opts) do
    key_dir = Keyword.get(opts, :key_dir) || File.cwd!()

    attrs =
      %{
        name: "local",
        is_local: true,
        proxy_host: Application.get_env(:alternera_proxy, :observatory_proxy_host, "127.0.0.1"),
        proxy_port: Application.get_env(:alternera_proxy, :observatory_proxy_port, 8888),
        phoenix_scheme: :http,
        phoenix_host:
          Application.get_env(:alternera_proxy, :observatory_phoenix_host, "127.0.0.1"),
        phoenix_port: Application.get_env(:alternera_proxy, :observatory_phoenix_port, 4000),
        system_tenant_id: tenant_id_by_name("System Test", actor),
        load_tenant_id: tenant_id_by_name("Load Test", actor),
        telemetry_node: local_telemetry_node()
      }
      |> put_key(:system_api_key, read_key_file(key_dir, ".system_test_api_key"))
      |> put_key(:load_api_key, read_key_file(key_dir, ".load_test_api_key"))

    case Target
         |> Ash.Changeset.for_create(:create, attrs, actor: actor)
         |> Ash.create() do
      {:ok, target} ->
        Logger.info("Observatory: seeded local target #{target.id}")
        {:ok, target}

      {:error, error} ->
        Logger.error("Observatory: failed to seed local target: #{inspect(error)}")
        {:error, error}
    end
  end

  defp put_key(attrs, _key, nil), do: attrs
  defp put_key(attrs, key, value), do: Map.put(attrs, key, value)

  defp tenant_id_by_name(name, actor) do
    case AlterneraProxy.Accounts.Tenant
         |> Ash.Query.filter(name == ^name)
         |> Ash.Query.select([:id])
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [tenant | _]} ->
        tenant.id

      {:ok, []} ->
        Logger.warning(
          "Observatory: no '#{name}' tenant found while seeding the local target; set it on the target manually"
        )

        nil

      {:error, error} ->
        Logger.error(
          "Observatory: failed to query '#{name}' tenant while seeding local target: #{inspect(error)}"
        )

        nil
    end
  end

  defp read_key_file(dir, filename) do
    path = Path.join(dir, filename)

    case File.read(path) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> nil
          key -> key
        end

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.warning(
          "Observatory: could not import legacy key file #{filename} for the local target: #{inspect(reason)}"
        )

        nil
    end
  end

  # The local instance's own node, for server-telemetry RPC — only when the
  # BEAM runs distributed (dev via iex --name; releases usually don't).
  defp local_telemetry_node do
    case Node.self() do
      :nonode@nohost -> nil
      node -> to_string(node)
    end
  end
end
