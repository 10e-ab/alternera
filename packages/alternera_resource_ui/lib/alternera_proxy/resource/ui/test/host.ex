defmodule AlterneraProxy.Resource.UI.Test.Host do
  @moduledoc """
  The host a package's own UI tests run against: records through Ash
  directly, with the context's tenant and actor, and messages between
  components within the test node. It is the default of
  `config :alternera_resource_ui, :host`, so a package needs no setting.
  Searching, sorting and paging happen in memory: a test's data is small.
  """

  @behaviour AlterneraProxy.Resource.UI.Host

  require Logger

  alias AlterneraProxy.Resource.UI

  @scope :alternera_resource_ui_test

  @impl true
  def list(ctx, resource, opts) do
    with {:ok, records} <- read(ctx, resource) do
      search = Keyword.get(opts, :search)
      fields = Keyword.get(opts, :search_in) || AlterneraProxy.Resource.Info.list_fields(resource)

      records =
        records
        |> Enum.filter(fn record ->
          Enum.all?(Keyword.get(opts, :filter, %{}), fn {k, v} -> Map.get(record, k) == v end) and
            (search in [nil, ""] or
               Enum.any?(fields, fn f ->
                 record
                 |> Map.get(f)
                 |> to_string()
                 |> String.downcase()
                 |> String.contains?(String.downcase(search))
               end))
        end)
        |> sort(Keyword.get(opts, :sort, []))

      limit = min(Keyword.get(opts, :limit, 50), 200)

      {:ok,
       %{
         records: records |> Enum.drop(Keyword.get(opts, :offset, 0)) |> Enum.take(limit),
         count: length(records)
       }}
    end
  end

  defp sort(records, []), do: records

  defp sort(records, [{field, dir} | _]),
    do: Enum.sort_by(records, &Map.get(&1, field), if(dir == :desc, do: :desc, else: :asc))

  @impl true
  def get(ctx, resource, {:id, id}) do
    case Ash.get(resource, id, UI.opts(ctx) ++ [error?: false]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, record} -> {:ok, record}
      {:error, error} -> logged("get #{inspect(resource)} #{id}", error)
    end
  end

  def get(ctx, resource, {:key, value}) do
    key = AlterneraProxy.Resource.Info.lookup_key(resource)

    with {:ok, records} <- read(ctx, resource) do
      case Enum.find(records, &(to_string(Map.get(&1, key)) == to_string(value))) do
        nil -> {:error, :not_found}
        record -> {:ok, record}
      end
    end
  end

  @impl true
  def create(ctx, resource, params) do
    resource
    |> Ash.Changeset.for_create(primary(resource, :create), params, UI.opts(ctx))
    |> Ash.create()
    |> or_log("create #{inspect(resource)}")
  end

  @impl true
  def update(ctx, resource, record, params) do
    record
    |> Ash.Changeset.for_update(primary(resource, :update), params, UI.opts(ctx))
    |> Ash.update()
    |> or_log("update #{inspect(resource)}")
  end

  @impl true
  def delete(ctx, resource, record) do
    record
    |> Ash.Changeset.for_destroy(primary(resource, :destroy), %{}, UI.opts(ctx))
    |> Ash.destroy()
    |> or_log("delete #{inspect(resource)}")
  end

  @impl true
  def versions(ctx, resource, id) do
    version = Module.concat(resource, Version)

    with {:ok, rows} <- read(ctx, version) do
      {:ok,
       rows
       |> Enum.filter(&(&1.version_source_id == id))
       |> Enum.sort_by(& &1.version_inserted_at, {:desc, DateTime})}
    end
  end

  @impl true
  def restore(_ctx, resource, _version) do
    Logger.warning("The test host does not restore versions of #{inspect(resource)}")
    {:error, :not_supported}
  end

  @impl true
  def field_errors(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.map(fn e ->
      %{
        field: e |> Map.get(:field) |> then(&(&1 && to_string(&1))),
        message: interpolate(Exception.message(e), Map.get(e, :vars) || [])
      }
    end)
  end

  defp interpolate(message, vars) do
    Enum.reduce(vars, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  @impl true
  def broadcast(topic, message) do
    ensure_scope()

    for pid <- :pg.get_members(@scope, topic),
        do: send(pid, {:alternera_resource_ui_broadcast, topic, message})

    :ok
  end

  @doc false
  def join(topic) do
    ensure_scope()
    :pg.join(@scope, topic, self())
  end

  defp ensure_scope do
    case :pg.start(@scope) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  defp read(ctx, resource) do
    resource |> Ash.read(UI.opts(ctx)) |> or_log("read #{inspect(resource)}")
  end

  defp primary(resource, type), do: Ash.Resource.Info.primary_action!(resource, type).name

  defp or_log({:error, error}, what), do: logged(what, error)
  defp or_log(ok, _what), do: ok

  defp logged(what, error) do
    Logger.warning("Resource UI test host: #{what} failed: #{inspect(error)}")
    {:error, error}
  end
end
