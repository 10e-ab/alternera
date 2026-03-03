#!/usr/bin/env elixir
# verify_downloads.exs
#
# SHA-256 compares all files in the direct and proxy download directories.
# Reports differences and writes a JSON report to download_test/reports/.
#
# Usage:
#   elixir download_test/verify_downloads.exs --protocol http1
#   elixir download_test/verify_downloads.exs --protocol http2 --proxy-port 8888

# =============================================================================
# Argument parsing
# =============================================================================

defmodule Args do
  def parse(argv) do
    defaults = %{
      protocol: nil,
      proxy_host: "127.0.0.1",
      proxy_port: 8888,
      direct_dir: nil,
      proxy_dir: nil
    }

    parse_args(argv, defaults)
  end

  defp parse_args([], acc), do: acc

  defp parse_args(["--protocol", proto | rest], acc),
    do: parse_args(rest, Map.put(acc, :protocol, proto))

  defp parse_args(["--proxy-host", host | rest], acc),
    do: parse_args(rest, Map.put(acc, :proxy_host, host))

  defp parse_args(["--proxy-port", port | rest], acc),
    do: parse_args(rest, Map.put(acc, :proxy_port, String.to_integer(port)))

  defp parse_args(["--direct-dir", dir | rest], acc),
    do: parse_args(rest, Map.put(acc, :direct_dir, dir))

  defp parse_args(["--proxy-dir", dir | rest], acc),
    do: parse_args(rest, Map.put(acc, :proxy_dir, dir))

  defp parse_args(["-h" | _rest], _acc), do: show_help()
  defp parse_args(["--help" | _rest], _acc), do: show_help()

  defp parse_args([unknown | rest], acc) do
    IO.puts("Warning: unknown argument #{unknown}")
    parse_args(rest, acc)
  end

  defp show_help do
    IO.puts("""
    Usage: elixir download_test/verify_downloads.exs [options]

    Options:
      --protocol PROTO    Protocol: http1 or http2 (required)
      --proxy-host HOST   Proxy host for report (default: 127.0.0.1)
      --proxy-port PORT   Proxy port for report (default: 8888)
      --direct-dir DIR    Override direct download directory
      --proxy-dir DIR     Override proxy download directory
      -h, --help          Show this help
    """)

    System.halt(0)
  end
end

# =============================================================================
# File hashing
# =============================================================================

defmodule FileHasher do
  def hash(path) do
    :crypto.hash_init(:sha256)
    |> then(fn ctx ->
      File.stream!(path, 65_536)
      |> Enum.reduce(ctx, &:crypto.hash_update(&2, &1))
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  rescue
    e ->
      IO.puts("  Warning: could not hash #{path}: #{Exception.message(e)}")
      "<read-error>"
  end

  # Maven metadata files that legitimately differ between direct and proxy downloads
  # because they record repository source information, not artifact content.
  @excluded_patterns [
    "_remote.repositories",
    "*.lastUpdated",
    "resolver-status.properties"
  ]

  def list_files(dir) do
    Path.wildcard(Path.join(dir, "**/*"))
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(&excluded?/1)
  end

  defp excluded?(path) do
    filename = Path.basename(path)

    Enum.any?(@excluded_patterns, fn pattern ->
      if String.contains?(pattern, "*") do
        ext = pattern |> String.trim_leading("*")
        String.ends_with?(filename, ext)
      else
        filename == pattern
      end
    end)
  end

  def relative_path(file_path, base_dir) do
    base = String.trim_trailing(base_dir, "/")
    String.replace_prefix(file_path, base <> "/", "")
  end
end

# =============================================================================
# JSON encoding (hand-rolled, no deps)
# =============================================================================

defmodule SimpleJSON do
  def encode(value) do
    encode_value(value)
  end

  defp encode_value(nil), do: "null"
  defp encode_value(true), do: "true"
  defp encode_value(false), do: "false"
  defp encode_value(n) when is_integer(n), do: Integer.to_string(n)
  defp encode_value(f) when is_float(f),
    do: :erlang.float_to_binary(f, [{:decimals, 4}, :compact])

  defp encode_value(s) when is_binary(s) do
    escaped =
      s
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")
      |> String.replace(~r/[\x00-\x1f]/, fn <<c>> ->
        "\\u#{String.pad_leading(Integer.to_string(c, 16), 4, "0")}"
      end)

    "\"#{escaped}\""
  end

  defp encode_value(list) when is_list(list) do
    items = Enum.map_join(list, ", ", &encode_value/1)
    "[#{items}]"
  end

  defp encode_value(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.map_join(", ", fn {k, v} ->
        "#{encode_value(to_string(k))}: #{encode_value(v)}"
      end)

    "{#{pairs}}"
  end
end

# =============================================================================
# Timing
# =============================================================================

defmodule Timing do
  def read(timing_file) do
    if File.exists?(timing_file) do
      content = File.read!(timing_file)

      with {:ok, parsed} <- parse_timing(content) do
        direct_start = Map.get(parsed, "direct_start", 0)
        direct_end = Map.get(parsed, "direct_end", 0)
        proxy_start = Map.get(parsed, "proxy_start", 0)
        proxy_end = Map.get(parsed, "proxy_end", 0)

        direct_ms = direct_end - direct_start
        proxy_ms = proxy_end - proxy_start

        overhead_pct =
          if direct_ms > 0 do
            Float.round((proxy_ms - direct_ms) / direct_ms * 100.0, 1)
          else
            0.0
          end

        %{direct_duration_ms: direct_ms, proxy_duration_ms: proxy_ms, overhead_pct: overhead_pct}
      else
        _ -> %{direct_duration_ms: 0, proxy_duration_ms: 0, overhead_pct: 0.0}
      end
    else
      %{direct_duration_ms: 0, proxy_duration_ms: 0, overhead_pct: 0.0}
    end
  end

  # Minimal JSON number parser for timing file
  defp parse_timing(content) do
    # Extract key-value pairs like "direct_start": 1234567890
    pairs =
      Regex.scan(~r/"(\w+)":\s*(\d+)/, content)
      |> Enum.map(fn [_, key, val] -> {key, String.to_integer(val)} end)
      |> Map.new()

    {:ok, pairs}
  rescue
    _ -> {:error, :parse_failed}
  end
end

# =============================================================================
# Main
# =============================================================================

args = Args.parse(System.argv())

protocol = args.protocol

if is_nil(protocol) do
  IO.puts("ERROR: --protocol is required (http1 or http2)")
  System.halt(1)
end

unless protocol in ["http1", "http2"] do
  IO.puts("ERROR: --protocol must be http1 or http2, got: #{protocol}")
  System.halt(1)
end

script_dir = Path.dirname(__ENV__.file)
tmp_dir = Path.join(script_dir, "tmp")
reports_dir = Path.join(script_dir, "reports")

direct_dir = args.direct_dir || Path.join(tmp_dir, "direct-#{protocol}")
proxy_dir = args.proxy_dir || Path.join(tmp_dir, "proxy-#{protocol}")
timing_file = Path.join(tmp_dir, "timing-#{protocol}.json")

IO.puts("")
IO.puts("Verifying downloads for protocol: #{protocol}")
IO.puts("  Direct dir: #{direct_dir}")
IO.puts("  Proxy dir:  #{proxy_dir}")
IO.puts("")

# Check directories exist
unless File.dir?(direct_dir) do
  IO.puts("ERROR: Direct download directory not found: #{direct_dir}")
  System.halt(1)
end

unless File.dir?(proxy_dir) do
  IO.puts("ERROR: Proxy download directory not found: #{proxy_dir}")
  System.halt(1)
end

# Hash all files in both directories
IO.puts("Hashing direct files...")
direct_files = FileHasher.list_files(direct_dir)

direct_hashes =
  Map.new(direct_files, fn f ->
    rel = FileHasher.relative_path(f, direct_dir)
    {rel, FileHasher.hash(f)}
  end)

IO.puts("Hashing proxy files...")
proxy_files = FileHasher.list_files(proxy_dir)

proxy_hashes =
  Map.new(proxy_files, fn f ->
    rel = FileHasher.relative_path(f, proxy_dir)
    {rel, FileHasher.hash(f)}
  end)

all_keys = MapSet.union(MapSet.new(Map.keys(direct_hashes)), MapSet.new(Map.keys(proxy_hashes)))

# Compare
total_bytes = Enum.reduce(direct_files, 0, fn f, acc -> acc + File.stat!(f).size end)

{missing_files, unexpected_files, mismatched_files, matching_count} =
  Enum.reduce(all_keys, {[], [], [], 0}, fn rel, {missing, unexpected, mismatched, matching} ->
    direct_hash = Map.get(direct_hashes, rel)
    proxy_hash = Map.get(proxy_hashes, rel)

    cond do
      is_nil(direct_hash) ->
        {missing,
         [
           %{file: rel, reason: "unexpected", direct_hash: nil, proxy_hash: proxy_hash}
           | unexpected
         ], mismatched, matching}

      is_nil(proxy_hash) ->
        {[%{file: rel, reason: "missing", direct_hash: direct_hash, proxy_hash: nil} | missing],
         unexpected, mismatched, matching}

      direct_hash != proxy_hash ->
        {missing, unexpected,
         [
           %{file: rel, reason: "hash_mismatch", direct_hash: direct_hash, proxy_hash: proxy_hash}
           | mismatched
         ], matching}

      true ->
        {missing, unexpected, mismatched, matching + 1}
    end
  end)

failures = missing_files ++ unexpected_files ++ mismatched_files
total_files = MapSet.size(all_keys)
result = if failures == [], do: "pass", else: "fail"

# Read timing
timing = Timing.read(timing_file)

# Print summary
IO.puts("")
IO.puts("=== Verification Summary ===")
IO.puts("  Total files:    #{total_files}")
IO.puts("  Matching:       #{matching_count}")
IO.puts("  Missing:        #{length(missing_files)}")
IO.puts("  Unexpected:     #{length(unexpected_files)}")
IO.puts("  Mismatched:     #{length(mismatched_files)}")
IO.puts("  Total bytes:    #{total_bytes}")
IO.puts("  Direct time:    #{timing.direct_duration_ms}ms")
IO.puts("  Proxy time:     #{timing.proxy_duration_ms}ms")
IO.puts("  Overhead:       #{timing.overhead_pct}%")
IO.puts("  Result:         #{String.upcase(result)}")

if failures != [] do
  IO.puts("")
  IO.puts("=== Failures ===")

  Enum.each(failures, fn f ->
    IO.puts("  [#{f.reason}] #{f.file}")
  end)
end

# Write JSON report
timestamp = DateTime.utc_now()
ts_str = Calendar.strftime(timestamp, "%Y-%m-%d-%H%M%S")
report_file = Path.join(reports_dir, "verify-#{ts_str}-#{protocol}.json")

File.mkdir_p!(reports_dir)

failure_entries =
  Enum.map(failures, fn f ->
    %{
      "file" => f.file,
      "reason" => to_string(f.reason),
      "direct_hash" => f.direct_hash,
      "proxy_hash" => f.proxy_hash
    }
  end)

report = %{
  "timestamp" => DateTime.to_iso8601(timestamp),
  "protocol" => protocol,
  "proxy_host" => args.proxy_host,
  "proxy_port" => args.proxy_port,
  "result" => result,
  "summary" => %{
    "total_files" => total_files,
    "matching_files" => matching_count,
    "missing_files" => length(missing_files),
    "unexpected_files" => length(unexpected_files),
    "mismatched_files" => length(mismatched_files),
    "total_bytes" => total_bytes
  },
  "performance" => %{
    "direct_duration_ms" => timing.direct_duration_ms,
    "proxy_duration_ms" => timing.proxy_duration_ms,
    "overhead_pct" => timing.overhead_pct
  },
  "failures" => failure_entries
}

File.write!(report_file, SimpleJSON.encode(report))
IO.puts("")
IO.puts("Report written to: #{report_file}")

if result == "fail" do
  System.halt(1)
end
