defmodule AlterneraProxy.Pipelines.OverLimitNotices do
  @moduledoc """
  What a pipeline whose `over_limit` is `"warn"` tells its tenant when its
  body steps ran on a body over the exchange's number, or left one over
  it (`Runner.run_body/6`).

  Each such step gets a line in the execution record as it runs (its
  summary's `over_limit`). This process adds the rest, from counts kept
  in memory: `note/5` counts a body against its pipeline, and at most once
  a minute per pipeline this node logs one warning and raises or refreshes
  one tenant notification for it (`Monitoring.SystemNotifications`,
  `pipeline_body_over_limit:<pipeline id>`), which tenant users see. The
  notification adds this node's count to the one it carries and keeps the
  largest body seen, so nodes add up rather than overwrite each other.

  It clears when a user acknowledges it, or when the pipeline's live
  settings no longer warn on that body: an `over_limit` other than
  `"warn"`, or a `body_max_bytes` of 0 or at least the largest body it
  names (an empty one stands for the tenant's body inspection cap). Where
  saves go live at once that is the save (`pipeline_saved/1`, from the
  pipeline's update); under release control it is the activation of a
  release that carries them (`release_activated/2`), since a save there
  changes only the draft. Clearing tells every node to drop what it has
  counted for the pipeline and not yet written. It does not clear by
  itself when the bodies stop.

  Counting is a cast, so a step never waits on it, and a body counts once
  per pipeline and side of an exchange. A count this process has not yet
  written is lost when it stops. `over_limit_notices: false` (the test
  configuration) leaves it unstarted; `note/5` then counts nothing.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Settings

  @flush_ms 60_000
  @topic "pipelines:over_limit_notices"

  @doc "Whether the notice process is started with the application."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:alternera_proxy, :over_limit_notices, true)

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Counts one body of `bytes` over the exchange's `number` (bytes) that a
  `"warn"` pipeline's steps took on `side` (`:request` or `:response`).
  `identity` names the pipeline: `tenant_id`, `pipeline_id`,
  `pipeline_name`. A pipeline without an id or tenant (a preview's) is not
  counted.
  """
  @spec note(map(), :request | :response, non_neg_integer(), non_neg_integer(), GenServer.name()) ::
          :ok
  def note(identity, side, bytes, number, server \\ __MODULE__)

  def note(
        %{tenant_id: tenant_id, pipeline_id: pipeline_id} = identity,
        side,
        bytes,
        number,
        server
      )
      when is_binary(tenant_id) and is_binary(pipeline_id) do
    GenServer.cast(
      server,
      {:note, {tenant_id, pipeline_id}, Map.get(identity, :pipeline_name), side, bytes, number}
    )
  end

  def note(_identity, _side, _bytes, _number, _server), do: :ok

  @doc """
  Writes what this node has counted now, rather than at the next minute.
  For tests.
  """
  @spec flush(GenServer.name()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush)

  @doc """
  Clears the pipeline's notification when `pipeline`, as saved, no longer
  warns on the largest body it names (see the moduledoc). Under release
  control a save is not live, so it clears nothing. Runs in the caller.
  """
  @spec pipeline_saved(map()) :: :ok
  def pipeline_saved(%{tenant_id: tenant_id} = pipeline) do
    unless Releases.control?(tenant_id), do: clear_if_settled(pipeline)
    :ok
  end

  @doc """
  Clears the notification of each pipeline a release made live (`items`,
  pipeline id to revision) whose revision no longer warns on the largest
  body it names. Runs in the caller.
  """
  @spec release_activated(String.t(), %{optional(String.t()) => pos_integer()} | nil) :: :ok
  def release_activated(tenant_id, items) do
    for {pipeline_id, revision} <- items || %{},
        notification = active(tenant_id, to_string(pipeline_id)),
        notification != nil do
      case Revisions.fetch_whole(tenant_id, to_string(pipeline_id), revision) do
        {:ok, pipeline, _saved_at} ->
          clear_if_settled(pipeline, notification)

        {:error, error} ->
          Logger.error(
            "[Pipelines] could not read pipeline #{pipeline_id} at revision #{revision} " <>
              "to clear its over-limit notice: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  defp clear_if_settled(pipeline),
    do: clear_if_settled(pipeline, active(pipeline.tenant_id, pipeline.id))

  defp clear_if_settled(_pipeline, nil), do: :ok

  defp clear_if_settled(%{tenant_id: tenant_id, id: pipeline_id} = pipeline, notification) do
    if settled?(pipeline, largest(notification)) do
      SystemNotifications.resolve(notification, tenant_id: tenant_id)
      Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @topic, {:forget, {tenant_id, pipeline_id}})
    end

    :ok
  end

  defp active(tenant_id, pipeline_id),
    do: SystemNotifications.fetch_active(reference(pipeline_id), tenant_id: tenant_id)

  # The pipeline's settings no longer warn on a body of `largest` bytes.
  defp settled?(pipeline, largest) do
    case {Map.get(pipeline, :over_limit), Map.get(pipeline, :body_max_bytes)} do
      {over_limit, _limit} when over_limit != "warn" -> true
      {_warn, 0} -> true
      {_warn, limit} when is_integer(limit) -> limit >= largest
      {_warn, nil} -> Settings.get_body_inspect_max_bytes(pipeline.tenant_id) >= largest
    end
  end

  @doc "The notification's reference id for a pipeline."
  @spec reference(String.t()) :: String.t()
  def reference(pipeline_id), do: "pipeline_body_over_limit:" <> pipeline_id

  # ── server ──────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    flush_ms = Keyword.get(opts, :flush_ms, @flush_ms)
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, @topic)
    Process.send_after(self(), :flush, flush_ms)
    {:ok, %{pending: %{}, flush_ms: flush_ms}}
  end

  @impl true
  def handle_cast({:note, key, name, side, bytes, number}, state) do
    entry =
      Map.get(state.pending, key, %{name: name, count: 0, largest: 0, number: number, sides: []})

    entry = %{
      entry
      | name: name || entry.name,
        count: entry.count + 1,
        largest: max(entry.largest, bytes),
        number: number,
        sides: Enum.uniq([side | entry.sides])
    }

    {:noreply, put_in(state.pending[key], entry)}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, write(state)}

  @impl true
  def handle_info(:flush, state) do
    Process.send_after(self(), :flush, state.flush_ms)
    {:noreply, write(state)}
  end

  # A notice cleared on any node: what this node counted for it is moot.
  def handle_info({:forget, key}, state),
    do: {:noreply, %{state | pending: Map.delete(state.pending, key)}}

  def handle_info(_message, state), do: {:noreply, state}

  # A write that failed keeps its counts for the next minute; one a user
  # acknowledged, or written, drops them.
  defp write(state) do
    kept =
      Enum.reduce(state.pending, %{}, fn {key, entry}, kept ->
        case raise_notice(key, entry) do
          :error -> Map.put(kept, key, entry)
          _written -> kept
        end
      end)

    %{state | pending: kept}
  end

  defp raise_notice({tenant_id, pipeline_id}, entry) do
    name = entry.name || pipeline_id
    sides = entry.sides |> Enum.sort() |> Enum.join(" and ")

    Logger.warning(
      "[Pipelines] pipeline #{name} ran its body steps on #{entry.count} #{sides} " <>
        "#{bodies(entry.count)} over the #{size(entry.number)} body limit in force in the " <>
        "last minute (largest #{size(entry.largest)}); its Over the limit setting is Warn"
    )

    reference = reference(pipeline_id)
    before = SystemNotifications.fetch_active(reference, tenant_id: tenant_id)
    count = count(before) + entry.count
    largest = max(largest(before), entry.largest)

    SystemNotifications.upsert(
      reference,
      :warning,
      "Pipeline body over its limit",
      "Pipeline #{name} ran its body steps on #{count} #{bodies(count)} over the body " <>
        "limit in force for them (lately #{size(entry.number)}: the largest Body limit of " <>
        "the pipelines reading the body, or the tenant's cap), the largest #{size(largest)}, " <>
        "because its Over the limit setting is Warn. Set its Body limit to at least " <>
        "#{largest} bytes, or Over the limit to Refuse or Bypass.",
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines/#{pipeline_id}/flow",
      link_text: "Open pipeline",
      metadata: %{
        "pipeline_id" => pipeline_id,
        "pipeline_name" => name,
        "count" => count,
        "largest_bytes" => largest,
        "limit_bytes" => entry.number,
        "last_at" => DateTime.to_iso8601(DateTime.utc_now())
      }
    )
  end

  defp bodies(1), do: "body"
  defp bodies(_count), do: "bodies"

  # A size as people read it: MiB from 1 MiB, KiB from 1 KiB.
  defp size(bytes) when bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)} MiB"
  defp size(bytes) when bytes >= 1024, do: "#{Float.round(bytes / 1024, 1)} KiB"
  defp size(bytes), do: "#{bytes} bytes"

  defp count(nil), do: 0
  defp count(notification), do: metadata_integer(notification, "count")

  defp largest(nil), do: 0
  defp largest(notification), do: metadata_integer(notification, "largest_bytes")

  defp metadata_integer(%{metadata: %{} = metadata}, key) do
    case Map.get(metadata, key) do
      value when is_integer(value) -> value
      _missing -> 0
    end
  end

  defp metadata_integer(_notification, _key), do: 0
end
