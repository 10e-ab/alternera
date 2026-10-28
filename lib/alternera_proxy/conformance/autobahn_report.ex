defmodule AlterneraProxy.Conformance.AutobahnReport do
  @moduledoc """
  Parser for the `index.json` master report the Autobahn|Testsuite
  (https://github.com/crossbario/autobahn-testsuite) writes after a
  `fuzzingclient` or `fuzzingserver` run.

  The document is keyed by AGENT, then by case id:

      {"UnknownServer": {"1.1.1": {"behavior": "OK",
                                   "behaviorClose": "OK",
                                   "remoteCloseCode": 1000,
                                   "duration": 2,
                                   "reportfile": "unknownserver_case_1_1_1.json"}}}

  Those five keys are the whole per-case entry (`fuzzing.py`,
  `createMasterReportJSON`) — the prose description lives in the per-case
  `reportfile`, which the caller may supply through `:describe`.

  The agent key is the peer's `Server:` header for a `fuzzingclient` run
  (`"UnknownServer"` when it sends none, which is the case for our Bandit
  echo upstream) and the testee's agent string for a `fuzzingserver` run.
  Neither is worth hard-coding, so a report with exactly one agent is read
  without being told which; `:agent` picks one out of a multi-agent report.

  ## Status mapping

  Autobahn scores each case twice: `behavior` for the case proper and
  `behaviorClose` for the closing handshake. Following the same rule
  Bandit's suite uses:

    * `behavior` `UNIMPLEMENTED` — the peer did not negotiate the feature
      the case needs (compression, typically) — is a SKIP, not a failure.
    * a pass needs `behavior` in `OK`/`NON-STRICT`/`INFORMATIONAL` AND
      `behaviorClose` in `OK`/`INFORMATIONAL`. `WRONG CODE`, `UNCLEAN` and
      `FAILED BY CLIENT` close behaviors therefore fail the case — for a
      proxy that is the interesting half, since the closing handshake is
      the only WebSocket semantics the relay owns.
  """

  alias AlterneraProxy.Conformance

  @type case_result :: %{
          id: String.t(),
          section: String.t(),
          title: String.t(),
          status: :pass | :fail | :skip,
          detail: String.t() | nil,
          duration_ms: non_neg_integer() | nil,
          behavior: String.t() | nil,
          close_behavior: String.t() | nil
        }

  @pass_behaviors ~w(OK NON-STRICT INFORMATIONAL)
  @pass_close_behaviors ~w(OK INFORMATIONAL)
  @unimplemented "UNIMPLEMENTED"

  # Autobahn's own case-group names, used as the title when the per-case
  # report file (which carries the real prose description) is unavailable.
  @group_names %{
    "1" => "Framing",
    "2" => "Pings/Pongs",
    "3" => "Reserved Bits",
    "4" => "Opcodes",
    "5" => "Fragmentation",
    "6" => "UTF-8 Handling",
    "7" => "Close Handling",
    "9" => "Limits/Performance",
    "10" => "Misc",
    "11" => "Misc",
    "12" => "Compression (different payloads)",
    "13" => "Compression (different parameters)"
  }

  @doc """
  Parses an `index.json` document (raw string or already-decoded map) into
  a flat, case-ordered list of results.

  ## Options

    * `:agent` — agent key to read. Defaults to the sole key; a report
      with several agents and no `:agent` is an error.
    * `:describe` — `(reportfile :: String.t() -> String.t() | nil)` used
      to resolve a case's prose title. Defaults to `fn _ -> nil end`, in
      which case the title is Autobahn's group name.
  """
  @spec parse(String.t() | map(), keyword()) :: {:ok, [case_result()]} | {:error, String.t()}
  def parse(json, opts \\ [])

  def parse(json, opts) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> parse(decoded, opts)
      {:error, error} -> {:error, "index.json is not valid JSON: #{Exception.message(error)}"}
    end
  end

  def parse(%{} = document, opts) do
    with {:ok, cases} <- agent_cases(document, Keyword.get(opts, :agent)) do
      describe = Keyword.get(opts, :describe, fn _ -> nil end)

      {:ok,
       cases
       |> Enum.map(fn {id, entry} -> to_case(id, entry, describe) end)
       |> Enum.sort_by(&Conformance.case_sort_key(&1.id))}
    end
  end

  def parse(other, _opts),
    do: {:error, "index.json is not an object (got #{inspect(other)})"}

  @doc "Counts by status. Same shape as the h2spec summary."
  @spec summary([case_result()]) :: %{
          total: non_neg_integer(),
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer()
        }
  def summary(cases) do
    %{
      total: length(cases),
      passed: Enum.count(cases, &(&1.status == :pass)),
      failed: Enum.count(cases, &(&1.status == :fail)),
      skipped: Enum.count(cases, &(&1.status == :skip))
    }
  end

  @doc """
  Suite-specific triage facts folded into the report's `observations`.

  Autobahn's two scores carry more than pass/fail: a wall of
  `UNIMPLEMENTED` in the 12.\* / 13.\* families means permessage-deflate
  was never negotiated — which for a verbatim relay means the handshake
  dropped `Sec-WebSocket-Extensions`, a finding the case matrix reports as
  a cheerful row of skips.
  """
  @spec observations([case_result()]) :: map()
  def observations(cases) do
    compression = Enum.filter(cases, &(&1.section =~ ~r/^1[23]\./))

    %{
      "behaviors" => tally(cases, & &1.behavior),
      "close_behaviors" => tally(cases, & &1.close_behavior),
      "compression_cases" => length(compression),
      # nil rather than false when the run had no compression cases at
      # all — "not negotiated" and "not asked" are different findings.
      "compression_negotiated" => compression_negotiated(compression),
      "skipped_sections" =>
        cases
        |> Enum.filter(&(&1.status == :skip))
        |> Enum.map(& &1.section)
        |> Enum.uniq()
        |> Enum.sort_by(&Conformance.case_sort_key/1)
    }
  end

  defp compression_negotiated([]), do: nil
  defp compression_negotiated(cases), do: Enum.any?(cases, &(&1.status != :skip))

  defp tally(cases, fun) do
    cases
    |> Enum.map(fun)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
  end

  @doc """
  The agent keys present in a decoded report, in document order. Useful for
  error messages and for callers that want to pick one explicitly.
  """
  @spec agents(map()) :: [String.t()]
  def agents(%{} = document), do: Map.keys(document)

  defp agent_cases(document, nil) do
    case Map.keys(document) do
      [only] ->
        cases(document, only)

      [] ->
        {:error, "index.json contains no agents — the suite recorded no cases"}

      many ->
        {:error,
         "index.json contains several agents (#{Enum.join(many, ", ")}); " <>
           "pass :agent to choose one"}
    end
  end

  defp agent_cases(document, agent) do
    case Map.fetch(document, agent) do
      {:ok, _} ->
        cases(document, agent)

      :error ->
        {:error,
         "index.json has no agent #{inspect(agent)} " <>
           "(has: #{document |> Map.keys() |> Enum.join(", ")})"}
    end
  end

  defp cases(document, agent) do
    case Map.fetch!(document, agent) do
      %{} = cases -> {:ok, Enum.to_list(cases)}
      other -> {:error, "agent #{inspect(agent)} maps to #{inspect(other)}, not an object"}
    end
  end

  defp to_case(id, entry, describe) when is_map(entry) do
    behavior = entry |> Map.get("behavior") |> normalize()
    close = entry |> Map.get("behaviorClose") |> normalize()

    %{
      id: id,
      section: Conformance.case_section(id),
      title: title(id, entry, describe),
      status: status(behavior, close),
      detail: detail(behavior, close, entry),
      duration_ms: duration_ms(entry),
      behavior: behavior,
      close_behavior: close
    }
  end

  defp to_case(id, other, _describe) do
    %{
      id: id,
      section: Conformance.case_section(id),
      title: group_name(id),
      status: :fail,
      detail: "malformed report entry: #{inspect(other)}",
      duration_ms: nil,
      behavior: nil,
      close_behavior: nil
    }
  end

  defp normalize(nil), do: nil
  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp normalize(value), do: value |> inspect() |> String.upcase()

  defp status(@unimplemented, _close), do: :skip

  defp status(behavior, close)
       when behavior in @pass_behaviors and close in @pass_close_behaviors,
       do: :pass

  defp status(_behavior, _close), do: :fail

  # Clean rows carry no detail (matching h2spec); anything else keeps both
  # scores and the peer's close code, which is what triage reads first.
  defp detail("OK", "OK", _entry), do: nil

  defp detail(behavior, close, entry) do
    [
      "behavior #{behavior || "?"}",
      "close #{close || "?"}",
      case Map.get(entry, "remoteCloseCode") do
        nil -> "remote code none"
        code -> "remote code #{code}"
      end
    ]
    |> Enum.join(" | ")
  end

  defp title(id, entry, describe) do
    case entry |> Map.get("reportfile") |> describe_safely(describe) do
      description when is_binary(description) and description != "" -> description
      _ -> group_name(id)
    end
  end

  defp describe_safely(nil, _describe), do: nil

  defp describe_safely(reportfile, describe) do
    describe.(reportfile)
  rescue
    _ -> nil
  end

  defp group_name(id) do
    Map.get(@group_names, id |> String.split(".") |> hd(), "Case")
  end

  # Autobahn reports a case's duration in milliseconds already.
  defp duration_ms(entry) do
    case Map.get(entry, "duration") do
      ms when is_integer(ms) and ms >= 0 -> ms
      ms when is_float(ms) and ms >= 0 -> round(ms)
      _ -> nil
    end
  end
end
