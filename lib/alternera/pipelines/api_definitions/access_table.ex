defmodule Alternera.Pipelines.ApiDefinitions.AccessTable do
  @moduledoc """
  The APIs that check access (`ApiDefinition.access_check`), as the
  request's environment serves them, for the engine's check before any
  pipeline runs (`ApiDefinitions.Access.decide/2`, `Pipelines.Engine`).

  Each API is read as that traffic reads its definition:

    * Live (`:live`): without release control, as stored; with it, at the
      revision the active release pinned (`ApiDefinitions.pinned/1`,
      `PipelineRelease.pinned_definitions`), so a change to an API's
      access goes live with the next release, as a pipeline's block does;
      a definition the release did not pin is not served;
    * an environment that follows saves (`:saved`): as stored;
    * an environment with releases of its own (`{:environment, id}`): at
      the revisions its active release pinned, or Live's while it has
      none.

  The table is kept in the pipelines cache under `{tenant_id, :api_access,
  served}` and dropped with the tenant's pipelines (`Pipelines.Cache.clear/2`:
  a definition saved, a release activated); a table read while a clear came
  in never counts (`kept/2`). A table that cannot be read
  (logged) is answered with the last one this node served, under
  `{tenant_id, :api_access_served, served}`, and without one the request
  is refused: serving it unchecked would open the API.
  """

  require Logger

  alias Alternera.KeptReads
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.Access
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Repo
  alias Alternera.SystemActor

  @table :pipelines_cache

  @typedoc "Which traffic: Live, an environment that follows saves, or one with releases."
  @type served :: :live | :saved | {:environment, String.t()}

  @doc """
  The APIs that check access for `served` traffic of `tenant_id`:
  `{:ok, entries}` (`Access.entry/2`) or `:error` (logged) when they could
  not be read and none were served before.
  """
  @spec entries(String.t() | nil, served()) :: {:ok, [Access.entry()]} | :error
  def entries(tenant_id, served) do
    # No API definition can name a tenant id that is not a UUID in its text
    # form, so there is nothing to read, and a failed read must not turn
    # into a 503. (`Ecto.UUID.cast/1` alone would take any 16 bytes as a
    # raw UUID.)
    if is_binary(tenant_id) and byte_size(tenant_id) == 36 and
         match?({:ok, _uuid}, Ecto.UUID.cast(tenant_id)),
       do: entries_of_tenant(tenant_id, served),
       else: {:ok, []}
  end

  defp entries_of_tenant(tenant_id, served) do
    case kept(tenant_id, served) do
      {:ok, entries} ->
        {:ok, entries}

      :none ->
        claim = claim(tenant_id, served)

        case KeptReads.read({:api_access, tenant_id, served}, fn -> read(tenant_id, served) end) do
          {:ok, entries} ->
            store(tenant_id, served, entries, claim)
            {:ok, entries}

          :error ->
            case :ets.lookup(@table, {tenant_id, :api_access_served, served}) do
              [{_key, entries}] -> {:ok, entries}
              [] -> :error
            end
        end
    end
  end

  # A read is claimed before it starts, under a key `Pipelines.Cache.clear/2`
  # deletes with the table (`{tenant_id, :api_access, _}`), and the table
  # it read is stored stamped with that claim. A stored table counts only
  # while its claim is the one standing: a clear that came in during the
  # read (a save, a release) deleted the claim, and a table read before it
  # must never be seen after it, however late it is stored. No window: the
  # check is on every lookup, not once at the store.
  #
  # Reads that overlap share the standing claim. When each put its own over
  # the last, a table was stale as soon as another read had started, so after
  # a clear under load every request read the database and none ever counted.
  # Sharing is as safe: a clear after a read took the claim deletes it, and
  # the next claim is a new one.
  defp kept(tenant_id, served) do
    key = {tenant_id, :api_access, served}
    claim_key = {tenant_id, :api_access, {:claim, served}}

    with [{^key, {claim, entries}}] <- :ets.lookup(@table, key),
         [{^claim_key, ^claim}] <- :ets.lookup(@table, claim_key) do
      {:ok, entries}
    else
      _none_or_stale -> :none
    end
  end

  defp claim(tenant_id, served) do
    key = {tenant_id, :api_access, {:claim, served}}
    claim = make_ref()

    if :ets.insert_new(@table, {key, claim}) do
      claim
    else
      case :ets.lookup(@table, key) do
        [{^key, standing}] -> standing
        # A clear took it in between.
        [] -> claim(tenant_id, served)
      end
    end
  end

  # The last served copy is the fallback for a failed read: kept only for
  # a read no clear overtook.
  defp store(tenant_id, served, entries, claim) do
    :ets.insert(@table, {{tenant_id, :api_access, served}, {claim, entries}})

    if match?({:ok, _}, kept(tenant_id, served)),
      do: :ets.insert(@table, {{tenant_id, :api_access_served, served}, entries})

    :ok
  end

  @doc """
  How the saved APIs that check access cover `pipeline` (`Access.coverage/2`),
  for the pipeline's editor and flow: `{:all, entry}`, `{:some, entry}` or
  nil (also when they could not be read, logged). A whole cover's entry
  carries `:documented?` (`Access.documented?/2`), `:decides?`
  (`Access.decides?/2`: the pipeline's block never applies) and `:live?`
  (the traffic of every release is covered the same way already: Live's
  and that of each environment with releases of its own; false while a
  release in force there has yet to hold the API's change, or when the
  environments could not be read).
  """
  @spec coverage(String.t() | nil, map()) ::
          {:all, Access.entry()} | {:some, Access.entry()} | nil
  def coverage(nil, _pipeline), do: nil

  def coverage(tenant_id, pipeline) do
    case entries(tenant_id, :saved) do
      {:ok, entries} ->
        case Access.coverage(entries, pipeline) do
          {:all, entry} ->
            {:all,
             Map.merge(entry, %{
               documented?: Access.documented?(entry, pipeline),
               decides?: Access.decides?(entry, pipeline),
               live?:
                 Enum.all?(
                   [:live | release_environments(tenant_id)],
                   &served_cover?(tenant_id, &1, entry, pipeline)
                 )
             })}

          other ->
            other
        end

      :error ->
        nil
    end
  end

  # Whether `served` traffic meets the same API deciding for `pipeline`.
  # An environment that could not be listed counts as one that does not.
  defp served_cover?(_tenant_id, :unknown, _entry, _pipeline), do: false

  defp served_cover?(tenant_id, served, entry, pipeline) do
    case entries(tenant_id, served) do
      {:ok, live} ->
        case Access.coverage(live, pipeline) do
          {:all, %{id: id} = at} -> id == entry.id and Access.decides?(at, pipeline)
          _other -> false
        end

      :error ->
        false
    end
  end

  # The environments that serve releases of their own (`{:environment,
  # id}`), kept with the tables (dropped by `Pipelines.Cache.clear/2` and
  # by `forget_environments/1` when an environment changes), so that a
  # render that asks for coverage reads ETS, not the database.
  defp release_environments(tenant_id) do
    key = {tenant_id, :api_access, :environments}

    case :ets.lookup(@table, key) do
      [{^key, environments}] ->
        environments

      [] ->
        case read_release_environments(tenant_id) do
          {:ok, environments} ->
            :ets.insert(@table, {key, environments})
            environments

          :error ->
            [:unknown]
        end
    end
  end

  # Read as `EnvironmentReleases` reads them: the resource is the Testing
  # domain's, which Pipelines does not reach. A source other than saves is
  # releases, its default.
  defp read_release_environments(tenant_id) do
    case Repo.read_sql(
           "SELECT id::text FROM environments WHERE tenant_id = $1 AND source <> 'saves'",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, for([id] <- rows, do: {:environment, id})}

      {:error, error} ->
        Logger.error(
          "Failed to read the environments of tenant #{tenant_id} for their API access: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc """
  Drops the environments kept for `tenant_id`'s coverage: an environment
  was added, changed or removed (`Testing.Environment`).
  """
  @spec forget_environments(String.t()) :: :ok
  def forget_environments(tenant_id) do
    :ets.delete(@table, {tenant_id, :api_access, :environments})
    :ok
  end

  @doc "Drops what is kept for deleted tenant `tenant_id`, the last served tables too."
  @spec forget(String.t()) :: :ok
  def forget(tenant_id) do
    :ets.match_delete(@table, {{tenant_id, :api_access_served, :_}, :_})
    forget_environments(tenant_id)
    :ok
  end

  @doc """
  The APIs that check access for `served` traffic, read now:
  `{:ok, entries}` or `:error` (logged).
  """
  @spec read(String.t(), served()) :: {:ok, [Access.entry()]} | :error
  def read(tenant_id, :saved), do: stored(tenant_id)

  def read(tenant_id, :live) do
    case ApiDefinitions.pinned(tenant_id) do
      {:ok, nil} -> stored(tenant_id)
      {:ok, pins} -> at_pins(tenant_id, pins)
      :error -> :error
    end
  end

  def read(tenant_id, {:environment, environment_id}) do
    case EnvironmentReleases.active(tenant_id, environment_id) do
      {:ok, nil} -> read(tenant_id, :live)
      {:ok, %{release: %{pinned_definitions: nil}}} -> stored(tenant_id)
      {:ok, %{release: %{pinned_definitions: pins}}} -> at_pins(tenant_id, pins)
      :error -> :error
    end
  end

  defp stored(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definitions} ->
        definitions
        |> Enum.filter(& &1.access_check)
        |> entries_of()

      {:error, error} ->
        Logger.error(
          "Failed to read the API definitions of tenant #{tenant_id} for their access: " <>
            inspect(error)
        )

        :error
    end
  end

  defp at_pins(tenant_id, pins) do
    Enum.reduce_while(pins, {:ok, []}, fn {id, revision}, {:ok, acc} ->
      case ApiDefinitions.revision_snapshot(tenant_id, id, revision) do
        {:ok, %{"access_check" => true} = snapshot} ->
          {:cont, {:ok, [from_snapshot(tenant_id, id, snapshot) | acc]}}

        {:ok, _not_checked} ->
          {:cont, {:ok, acc}}

        # Logged by `revision_snapshot/3`.
        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, definitions} -> entries_of(definitions)
      :error -> :error
    end
  end

  defp from_snapshot(tenant_id, id, snapshot) do
    %{
      id: id,
      tenant_id: tenant_id,
      name: snapshot["name"],
      hosts: snapshot["hosts"] || [],
      reverse_site_id: snapshot["reverse_site_id"],
      base_path: snapshot["base_path"],
      document: snapshot["document"] || %{},
      scope_holders: snapshot["scope_holders"] || %{}
    }
  end

  defp entries_of(definitions) do
    Enum.reduce_while(definitions, {:ok, []}, fn definition, {:ok, acc} ->
      case ApiDefinitions.hosts(definition) do
        {:ok, hosts} -> {:cont, {:ok, [Access.entry(definition, hosts) | acc]}}
        # Logged by `hosts/2`.
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.sort_by(entries, & &1.name)}
      :error -> :error
    end
  end
end
