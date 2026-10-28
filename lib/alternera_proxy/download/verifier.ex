defmodule AlterneraProxy.Download.Verifier do
  @moduledoc """
  Pure half of a download run (037): SHA-256 compare two Maven repositories —
  one filled straight from Maven Central, one filled through the proxy — and
  shape the JSON report the Observatory worker reads.

  A perfect match is the evidence the run exists to produce: every byte of a
  large, real artifact set survived the proxy. Anything else is named
  precisely, because "the download broke" is not actionable and
  "jruby-complete-9.4.5.0.jar differs, direct 9f2c… proxy 1ab4…" is.

  Three failure classes, all reported per artifact:

    * `:missing` — in the direct repository, absent from the proxied one
    * `:unexpected` — only in the proxied one
    * `:hash_mismatch` — in both, with different bytes

  Report contract:
  `specs/037-observatory-download-runs/contracts/download_report.md`.
  """

  require Logger

  @schema 1

  # Maven writes these to record WHERE an artifact came from, so they differ
  # between a direct and a proxied resolution by design. Comparing them would
  # report corruption on every single run.
  @excluded_patterns ["_remote.repositories", "*.lastUpdated", "resolver-status.properties"]

  @hash_chunk_bytes 65_536

  @type failure :: %{
          file: String.t(),
          reason: :missing | :unexpected | :hash_mismatch,
          direct_hash: String.t() | nil,
          proxy_hash: String.t() | nil
        }

  @type comparison :: %{
          total_files: non_neg_integer(),
          matching_files: non_neg_integer(),
          missing_files: non_neg_integer(),
          unexpected_files: non_neg_integer(),
          mismatched_files: non_neg_integer(),
          total_bytes: non_neg_integer(),
          failures: [failure()]
        }

  @doc "The bookkeeping files deliberately excluded from comparison (FR-019)."
  @spec excluded_patterns() :: [String.t()]
  def excluded_patterns, do: @excluded_patterns

  @doc """
  Compares two Maven repository trees.

  Returns `{:error, _}` rather than a verdict whenever the comparison could
  not be performed in full — a missing tree, or an artifact that would not
  read. A file we cannot hash must never be silently counted as matching:
  that is precisely the corruption this run exists to catch.
  """
  @spec compare(Path.t(), Path.t()) ::
          {:ok, comparison()}
          | {:error, {:missing_directory, Path.t()} | {:unreadable, Path.t(), term()}}
  def compare(direct_dir, proxy_dir) do
    with :ok <- check_dir(direct_dir),
         :ok <- check_dir(proxy_dir),
         {:ok, direct} <- hash_tree(direct_dir),
         {:ok, proxy} <- hash_tree(proxy_dir) do
      {:ok, build_comparison(direct, proxy)}
    end
  end

  @doc """
  Renders the report for a completed comparison.

  Options: `:protocol` (required), `:runner`, `:artifact_set`, `:target`,
  `:started_at`, `:finished_at`, `:direct_duration_ms`, `:proxy_duration_ms`.
  """
  @spec build_report(comparison(), keyword()) :: map()
  def build_report(%{} = comparison, opts) do
    direct_ms = Keyword.get(opts, :direct_duration_ms, 0)
    proxy_ms = Keyword.get(opts, :proxy_duration_ms, 0)

    base(opts)
    |> Map.merge(%{
      "status" => "completed",
      "error" => nil,
      "result" => if(comparison.failures == [], do: "pass", else: "fail"),
      "summary" => %{
        "total_files" => comparison.total_files,
        "matching_files" => comparison.matching_files,
        "missing_files" => comparison.missing_files,
        "unexpected_files" => comparison.unexpected_files,
        "mismatched_files" => comparison.mismatched_files,
        "total_bytes" => comparison.total_bytes
      },
      "performance" => %{
        "direct_duration_ms" => direct_ms,
        "proxy_duration_ms" => proxy_ms,
        "overhead_pct" => overhead_pct(direct_ms, proxy_ms)
      },
      "failures" => Enum.map(comparison.failures, &render_failure/1)
    })
  end

  @doc """
  Renders the report for a run that could NOT produce a comparison.

  Deliberately carries no `result` key: a run with no baseline is neither a
  pass nor a failure, and FR-018 turns on that distinction.
  """
  @spec error_report(keyword()) :: map()
  def error_report(opts) do
    base(opts)
    |> Map.merge(%{
      "status" => "error",
      "error" => Keyword.fetch!(opts, :error),
      "summary" => %{
        "total_files" => 0,
        "matching_files" => 0,
        "missing_files" => 0,
        "unexpected_files" => 0,
        "mismatched_files" => 0,
        "total_bytes" => 0
      },
      "performance" => %{
        "direct_duration_ms" => Keyword.get(opts, :direct_duration_ms, 0),
        "proxy_duration_ms" => Keyword.get(opts, :proxy_duration_ms, 0),
        "overhead_pct" => 0.0
      },
      "failures" => []
    })
  end

  @doc """
  The proxy's cost as a percentage of the direct run.

  May be negative — a warm proxy connection really can beat a cold direct
  resolution — and is not clamped, because a reader who sees -20% learns
  something true that a clamped 0% would hide.
  """
  @spec overhead_pct(integer(), integer()) :: float()
  def overhead_pct(direct_ms, _proxy_ms) when direct_ms <= 0, do: 0.0

  def overhead_pct(direct_ms, proxy_ms),
    do: Float.round((proxy_ms - direct_ms) / direct_ms * 100.0, 1)

  @doc "Lists the comparable files under `dir`, relative-pathed and sorted."
  @spec list_files(Path.t()) :: [String.t()]
  def list_files(dir) do
    base = String.trim_trailing(Path.expand(dir), "/")

    Path.wildcard(Path.join(base, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(&excluded?/1)
    |> Enum.map(&String.replace_prefix(&1, base <> "/", ""))
    |> Enum.sort()
  end

  # -- internals -------------------------------------------------------------

  defp base(opts) do
    %{
      "schema" => @schema,
      "protocol" => Keyword.fetch!(opts, :protocol),
      "runner" => Keyword.get(opts, :runner),
      "artifact_set" => Keyword.get(opts, :artifact_set),
      "target" => Keyword.get(opts, :target, %{}),
      "started_at" => iso8601(Keyword.get(opts, :started_at)),
      "finished_at" => iso8601(Keyword.get(opts, :finished_at)),
      "excluded_patterns" => @excluded_patterns
    }
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp render_failure(failure) do
    %{
      "file" => failure.file,
      "reason" => to_string(failure.reason),
      "direct_hash" => failure.direct_hash,
      "proxy_hash" => failure.proxy_hash
    }
  end

  defp check_dir(dir) do
    if File.dir?(dir), do: :ok, else: {:error, {:missing_directory, dir}}
  end

  # Returns %{relative_path => {hash, size}} or the first read failure.
  defp hash_tree(dir) do
    base = String.trim_trailing(Path.expand(dir), "/")

    dir
    |> list_files()
    |> Enum.reduce_while({:ok, %{}}, fn rel, {:ok, acc} ->
      path = Path.join(base, rel)

      case hash_file(path) do
        {:ok, hash} ->
          {:cont, {:ok, Map.put(acc, rel, {hash, file_size(path)})}}

        {:error, reason} ->
          Logger.error("Download verifier: could not hash #{path}: #{inspect(reason)}")
          {:halt, {:error, {:unreadable, path, reason}}}
      end
    end)
  end

  defp hash_file(path) do
    path
    |> File.stream!(@hash_chunk_bytes)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
    |> then(&{:ok, &1})
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  defp build_comparison(direct, proxy) do
    keys =
      MapSet.union(MapSet.new(Map.keys(direct)), MapSet.new(Map.keys(proxy)))
      |> Enum.sort()

    {failures, matching} =
      Enum.reduce(keys, {[], 0}, fn rel, {failures, matching} ->
        case {Map.get(direct, rel), Map.get(proxy, rel)} do
          {nil, {proxy_hash, _}} ->
            {[failure(rel, :unexpected, nil, proxy_hash) | failures], matching}

          {{direct_hash, _}, nil} ->
            {[failure(rel, :missing, direct_hash, nil) | failures], matching}

          {{hash, _}, {hash, _}} ->
            {failures, matching + 1}

          {{direct_hash, _}, {proxy_hash, _}} ->
            {[failure(rel, :hash_mismatch, direct_hash, proxy_hash) | failures], matching}
        end
      end)

    failures = Enum.reverse(failures)
    counts = Enum.frequencies_by(failures, & &1.reason)

    %{
      total_files: length(keys),
      matching_files: matching,
      missing_files: Map.get(counts, :missing, 0),
      unexpected_files: Map.get(counts, :unexpected, 0),
      mismatched_files: Map.get(counts, :hash_mismatch, 0),
      # The DIRECT set is the baseline: a proxied set that lost a file must
      # not shrink the byte total the run reports as transferred.
      total_bytes: Enum.reduce(direct, 0, fn {_rel, {_hash, size}}, acc -> acc + size end),
      failures: failures
    }
  end

  defp failure(file, reason, direct_hash, proxy_hash) do
    %{file: file, reason: reason, direct_hash: direct_hash, proxy_hash: proxy_hash}
  end

  defp excluded?(path) do
    filename = Path.basename(path)

    Enum.any?(@excluded_patterns, fn
      "*" <> ext -> String.ends_with?(filename, ext)
      exact -> filename == exact
    end)
  end
end
