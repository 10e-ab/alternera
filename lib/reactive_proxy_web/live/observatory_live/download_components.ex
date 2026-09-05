defmodule ReactiveProxyWeb.ObservatoryLive.DownloadComponents do
  @moduledoc """
  Rendering for download runs (037) on the run detail page.

  A download run's interesting output is a verdict plus a cost: how many
  artifacts were compared, how many bytes moved, and what the proxy added to
  the wall clock — followed, only when something went wrong, by the artifacts
  that differed. That is deliberately unlike a conformance run's per-case
  matrix: a passing run compares ~1200 artifacts and listing them all would
  bury the one number that matters.
  """
  use ReactiveProxyWeb, :html

  @doc "The `config[\"download\"]` figures a run stored, or nil."
  def figures(%{config: %{"download" => %{} = download}}), do: download
  def figures(_run), do: nil

  attr :figures, :map, required: true
  attr :id, :string, required: true

  def download_summary_block(assigns) do
    ~H"""
    <div
      id={@id}
      class="bg-white dark:bg-gray-800 rounded-lg p-6 shadow-sm border border-gray-200 dark:border-gray-700 mb-6"
    >
      <div class="grid grid-cols-2 md:grid-cols-4 gap-4 text-sm">
        <div>
          <div class="text-gray-500">Artifacts compared</div>
          <div>{summary(@figures, "total_files")}</div>
        </div>
        <div>
          <div class="text-gray-500">Matching</div>
          <div>{summary(@figures, "matching_files")}</div>
        </div>
        <div>
          <div class="text-gray-500">Differing</div>
          <div>
            {summary(@figures, "missing_files") + summary(@figures, "unexpected_files") +
              summary(@figures, "mismatched_files")}
          </div>
        </div>
        <div>
          <div class="text-gray-500">Bytes</div>
          <div>{format_bytes(summary(@figures, "total_bytes"))}</div>
        </div>
      </div>

      <div class="grid grid-cols-2 md:grid-cols-3 gap-4 text-sm mt-4 pt-4 border-t border-gray-200 dark:border-gray-700">
        <div>
          <div class="text-gray-500">Direct</div>
          <div>{format_ms(performance(@figures, "direct_duration_ms"))}</div>
        </div>
        <div>
          <div class="text-gray-500">Through the proxy</div>
          <div>{format_ms(performance(@figures, "proxy_duration_ms"))}</div>
        </div>
        <div>
          <div class="text-gray-500">Proxy overhead</div>
          <div>{format_overhead(performance(@figures, "overhead_pct"))}</div>
        </div>
      </div>

      <p
        :if={excluded(@figures) != []}
        class="mt-4 text-xs text-gray-500 dark:text-gray-300"
      >
        Not compared: {Enum.join(excluded(@figures), ", ")} — Maven writes these to
        record where an artifact came from, so they differ between a direct and a
        proxied resolution by design.
      </p>
    </div>
    """
  end

  attr :results, :list, required: true
  attr :id, :string, required: true

  def download_failure_table(assigns) do
    ~H"""
    <div id={@id} class="overflow-x-auto">
      <table class="min-w-full text-sm">
        <thead class="bg-gray-50 dark:bg-gray-900/40">
          <tr>
            <th class="px-4 py-2 text-left font-medium text-gray-500">Artifact</th>
            <th class="px-4 py-2 text-left font-medium text-gray-500 w-36">Reason</th>
            <th class="px-4 py-2 text-left font-medium text-gray-500 w-96">Hashes</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
          <tr :for={result <- @results}>
            <td class="px-4 py-2 font-mono text-xs break-all">{result.test_file}</td>
            <td class="px-4 py-2">
              <.reason_badge reason={result.test_name} />
            </td>
            <td class="px-4 py-2 font-mono text-xs break-all text-gray-500 dark:text-gray-300">
              {result.error_message}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :reason, :string, required: true

  defp reason_badge(assigns) do
    ~H"""
    <span class={[
      "px-2 py-0.5 rounded text-xs font-medium",
      case @reason do
        "hash_mismatch" -> "bg-red-100 text-red-800 dark:bg-red-900/40 dark:text-red-300"
        "missing" -> "bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-300"
        _ -> "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200"
      end
    ]}>
      {@reason}
    </span>
    """
  end

  defp summary(figures, key), do: get_in(figures, ["summary", key]) || 0
  defp performance(figures, key), do: get_in(figures, ["performance", key])
  defp excluded(figures), do: Map.get(figures, "excluded_patterns") || []

  defp format_ms(nil), do: "—"
  defp format_ms(ms) when ms < 1000, do: "#{ms} ms"
  defp format_ms(ms), do: "#{Float.round(ms / 1000, 1)} s"

  # The sign is kept: a negative overhead means the proxied resolution beat
  # the direct one, which happens and is worth seeing.
  defp format_overhead(nil), do: "—"

  defp format_overhead(pct) when is_number(pct) do
    sign = if pct > 0, do: "+", else: ""
    "#{sign}#{:erlang.float_to_binary(pct / 1, decimals: 1)}%"
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp format_bytes(_bytes), do: "—"
end
