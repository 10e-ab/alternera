defmodule AlterneraProxy.Conformance.H2specReport do
  @moduledoc """
  The pure half of the h2spec suites' reporting: comparing a forward-door
  run against the reverse-door baseline, and refusing a run whose shape
  says it measured the environment rather than the proxy.

  `H2specJunit` stays a parser — it turns h2spec's XML into cases and
  counts them. Everything that needs a SECOND run, or a judgement about
  whether a run can be believed, lives here.

  ## Why "differs" is only the status

  h2spec's per-case `detail` ("expected GOAWAY … | got Timeout") is the
  best attribution the tool offers and is carried verbatim, but it is not
  compared: the same red with "got Timeout" at both doors is the same red,
  and each case's duration is dominated by a fixed per-case timeout, so
  comparing text would flag noise. A case differs when its STATUS differs
  — that is the measurement the two suites exist to produce.
  """

  alias AlterneraProxy.Conformance.H2specJunit

  @type case_result :: H2specJunit.case_result()

  # A door that stops answering makes every case time out, and h2spec
  # still writes 147 verdicts for it. The reverse baseline of 2026-08-22
  # has 22 timeouts in 147 (15 %); the F13 run had 43 in 44 (98 %). 80 %
  # sits far above anything a real matrix has produced and far below every
  # broken one measured so far.
  @timeout_share_limit 0.8

  # Below this, a legitimate selection (`http2/6.5` is 3 cases, all of
  # which CAN correctly be timeouts) would trip the gate.
  @timeout_gate_min_cases 20

  @doc """
  Annotates `cases` with what the reverse door did, returning
  `{annotated, info}` — the shape `Http11ProbeReport.annotate_with_reverse/3`
  produces, so both forward suites' reports read the same way.

  A differing case keeps h2spec's own text and gains a
  `[differs-from-reverse]` prefix naming the reverse status, because that
  text is the attribution and the prefix is only the pointer.
  """
  @spec annotate_with_reverse([case_result()], map(), Path.t() | nil) :: {[case_result()], map()}
  def annotate_with_reverse(cases, reverse, report_path \\ nil)

  def annotate_with_reverse(cases, %{"cases" => reverse_cases} = reverse, report_path)
      when is_list(reverse_cases) do
    index = Map.new(reverse_cases, &{Map.get(&1, "id"), &1})

    {annotated, differing} =
      Enum.map_reduce(cases, [], fn kase, acc ->
        case Map.fetch(index, kase.id) do
          {:ok, other} ->
            if differs?(kase, other) do
              {mark_differs(kase, other), [kase.id | acc]}
            else
              {kase, acc}
            end

          :error ->
            {kase, acc}
        end
      end)

    info = %{
      "report" => report_path,
      "started_at" => Map.get(reverse, "started_at"),
      "selection" => Map.get(reverse, "selection"),
      "cases" => length(reverse_cases),
      "compared" => Enum.count(cases, &Map.has_key?(index, &1.id)),
      "differing" => Enum.reverse(differing)
    }

    {annotated, info}
  end

  def annotate_with_reverse(cases, _reverse, _report_path), do: {cases, %{"missing" => true}}

  defp differs?(kase, other), do: Atom.to_string(kase.status) != Map.get(other, "status")

  defp mark_differs(kase, other) do
    %{
      kase
      | detail:
          "[differs-from-reverse] reverse listener: #{Map.get(other, "status")}" <>
            case kase.detail do
              nil -> ""
              detail -> "\n" <> detail
            end
    }
  end

  @doc """
  Why this run cannot be believed, as operator-facing sentences, or `[]`.

  The only shape checked here is the uniform timeout: a relay or a proxy
  that died DURING the run, or F13 regressing, leaves h2spec writing a
  full matrix of verdicts about a door that was not answering. h2spec's
  JUnit is all-or-nothing, so a run that aborted outright is already an
  error and needs no gate; a run that completed against silence does not
  look wrong from the counts alone.
  """
  @spec validity_problems([case_result()]) :: [String.t()]
  def validity_problems(cases) do
    executed = Enum.reject(cases, &(&1.status == :skip))
    timeouts = Enum.count(executed, &timeout?/1)

    if length(executed) >= @timeout_gate_min_cases and
         timeouts > @timeout_share_limit * length(executed) do
      [
        "#{timeouts} of #{length(executed)} executed case(s) timed out " <>
          "(#{percent(timeouts, length(executed))}%, over the #{round(@timeout_share_limit * 100)}% " <>
          "limit) — that is what a door which stopped answering looks like, not a matrix. " <>
          "Check that the proxy and the relay were up for the whole run, and that the " <>
          "SETTINGS ACK still precedes the first HEADERS (finding F13)"
      ]
    else
      []
    end
  end

  @doc """
  Whether h2spec gave up on this case waiting for a frame.

  h2spec words it as the ACTUAL half of the failure text, so the parser's
  "expected … | got Timeout" is the only place it survives.
  """
  @spec timeout?(case_result()) :: boolean()
  def timeout?(%{status: :fail, detail: detail}) when is_binary(detail) do
    detail |> String.trim_trailing() |> String.ends_with?("Timeout")
  end

  def timeout?(_kase), do: false

  defp percent(part, whole), do: round(part / whole * 100)
end
