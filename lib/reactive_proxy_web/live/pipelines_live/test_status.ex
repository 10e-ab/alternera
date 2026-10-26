defmodule ReactiveProxyWeb.PipelinesLive.TestStatus do
  @moduledoc """
  The pipeline tests' stored status on the Pipelines page (spec 067
  FR-033, FR-040): per pipeline, how its enabled tests fared in their
  latest STORED run (`PipelineTests.latest_results/2`), and per tree node
  the failures under it. Draft runs in the editor are never stored, so
  they never show here (FR-037).

  A pipeline's status counts its enabled tests in buckets: `:passed`,
  `:failed` (failed, stopped matching, answered by another pipeline),
  `:error`, `:not_run` (no stored result yet) and `:disabled`. The tests
  of a disabled pipeline all count as `:disabled`, whatever their last
  result said: neither a pass nor a failure (P5), so they never turn a
  node's count up. A node's failure count is its pipelines' `:failed` plus
  `:error`. A pipeline without enabled tests has no status and shows
  nothing.

  The pills take their colours from `TestsPanel.outcome_pill/1`, as the
  editor's do, and say their outcome in words.

  A node runs as a label group (`{:labels, pairs}`, P6): the key/value
  pairs from the tree's root to the node (`node_pairs/2`), a "(no key)"
  group as `{key, nil}`, after the page's label filters.
  """

  use Phoenix.Component

  require Ash.Query
  require Logger

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias ReactiveProxy.Testing.PipelineTest
  alias ReactiveProxy.Testing.PipelineTests
  alias ReactiveProxyWeb.PipelinesLive.TestsPanel

  @buckets [:passed, :failed, :error, :not_run, :disabled]

  @doc """
  The status of each of `pipelines` that has enabled tests, by pipeline
  id (a string): `%{passed: 3, failed: 1}`, zero buckets left out.
  """
  @spec load([map()], String.t() | nil, term()) :: %{String.t() => map()}
  def load(_pipelines, nil, _user), do: %{}
  def load([], _tenant_id, _user), do: %{}

  def load(pipelines, tenant_id, user) do
    ids = Enum.map(pipelines, &to_string(&1.id))

    case enabled_tests(ids, tenant_id, user) do
      [] ->
        %{}

      tests ->
        owners = tests |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq()
        latest = PipelineTests.latest_results(owners, tenant_id)
        disabled = for p <- pipelines, p.enabled == false, into: MapSet.new(), do: to_string(p.id)

        tests
        |> Enum.group_by(&to_string(&1.pipeline_id))
        |> Map.new(fn {pipeline_id, owned} ->
          {pipeline_id, summarize(owned, latest, MapSet.member?(disabled, pipeline_id))}
        end)
    end
  end

  defp enabled_tests(ids, tenant_id, user) do
    PipelineTest
    |> Ash.Query.filter(pipeline_id in ^ids and enabled == true)
    |> Ash.Query.select([:id, :pipeline_id, :enabled])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestStatus: could not read the pipeline tests of #{tenant_id}: " <>
            inspect(error)
        )

        []
    end
  end

  defp summarize(tests, _latest, true = _pipeline_disabled), do: %{disabled: length(tests)}

  defp summarize(tests, latest, false) do
    Enum.frequencies_by(tests, fn test -> bucket(latest[to_string(test.id)]) end)
  end

  defp bucket(nil), do: :not_run
  defp bucket(%{outcome: :passed}), do: :passed
  defp bucket(%{outcome: :error}), do: :error
  defp bucket(%{outcome: :disabled}), do: :disabled
  defp bucket(%{outcome: _failed}), do: :failed

  @doc "How many tests of a status fail: failed and error."
  @spec failing(map() | nil) :: non_neg_integer()
  def failing(nil), do: 0
  def failing(status), do: Map.get(status, :failed, 0) + Map.get(status, :error, 0)

  @doc "The failing tests of every pipeline under a tree group's `children`."
  @spec failing_under([tuple()], map()) :: non_neg_integer()
  def failing_under(children, statuses) do
    Enum.reduce(children, 0, fn
      {:group, group}, acc -> acc + failing_under(group.children, statuses)
      {_kind, item, _path}, acc -> acc + failing(statuses[to_string(item.id)])
    end)
  end

  @doc """
  The label pairs from the tree's root down to the group at `path`, nil
  when no group has that path. A "(no key)" group (`missing?`) is
  `{key, nil}`.
  """
  @spec node_pairs([tuple()], String.t()) :: [{String.t(), String.t() | nil}] | nil
  def node_pairs(nodes, path) do
    Enum.find_value(nodes, fn
      {:group, group} ->
        pair = {group.key, if(group[:missing?], do: nil, else: group.value)}

        cond do
          group.path == path ->
            [pair]

          String.starts_with?(path, group.path <> ".") ->
            case node_pairs(group.children, path) do
              nil -> nil
              rest -> [pair | rest]
            end

          true ->
            nil
        end

      _leaf ->
        nil
    end)
  end

  @doc "A finished run's results as words: \"3 passed, 1 failed\"."
  @spec summary([map()]) :: String.t()
  def summary(results) do
    results
    |> Enum.frequencies_by(fn result -> bucket(%{outcome: result.outcome}) end)
    |> words()
  end

  defp words(counts) do
    @buckets
    |> Enum.filter(&(Map.get(counts, &1, 0) > 0))
    |> Enum.map_join(", ", &label(&1, Map.fetch!(counts, &1)))
  end

  # ── rendering ──────────────────────────────────────────────────────────

  @doc """
  A pipeline's stored test status: one pill per non-empty bucket, nothing
  for a pipeline without enabled tests.
  """
  attr :id, :string, required: true
  attr :status, :map, default: nil
  attr :class, :string, default: nil, doc: "layout only, such as a margin"

  def pipeline_status(assigns) do
    assigns =
      assign(
        assigns,
        :pills,
        for(
          bucket <- @buckets,
          (n = Map.get(assigns.status || %{}, bucket, 0)) > 0,
          do: {bucket, n}
        )
      )

    ~H"""
    <span
      :if={@pills != []}
      id={@id}
      class={["inline-flex flex-shrink-0 items-center gap-1", @class]}
      title="Latest stored run of this pipeline's tests"
    >
      <span
        :for={{bucket, n} <- @pills}
        data-tests={bucket}
        class={["rp-pill text-[10px]", pill(bucket)]}
      >
        {label(bucket, n)}
      </span>
    </span>
    """
  end

  @doc "A tree node's failure count, and a spinner while its tests run."
  attr :path, :string, required: true
  attr :failing, :integer, default: 0
  attr :running, :boolean, default: false

  def node_badge(assigns) do
    ~H"""
    <span
      :if={@running}
      id={"pipelines-tree-node-tests-running-#{@path}"}
      role="status"
      class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300"
    >
      <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running tests…
    </span>
    <span
      :if={@failing > 0}
      id={"pipelines-tree-node-tests-#{@path}"}
      data-failing={@failing}
      title="Tests failing in their latest stored run, in the pipelines of this group"
      class={["rp-pill text-[10px]", pill(:failed)]}
    >
      {@failing} failing
    </span>
    """
  end

  defp pill(:not_run), do: TestsPanel.outcome_pill(nil)
  defp pill(bucket), do: TestsPanel.outcome_pill(bucket)

  defp label(:passed, n), do: "#{n} passed"
  defp label(:failed, n), do: "#{n} failed"
  defp label(:error, 1), do: "1 error"
  defp label(:error, n), do: "#{n} errors"
  defp label(:not_run, n), do: "#{n} not run"
  defp label(:disabled, 1), do: "1 test: pipeline disabled"
  defp label(:disabled, n), do: "#{n} tests: pipeline disabled"
end
