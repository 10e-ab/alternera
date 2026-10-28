defmodule AlterneraProxy.Conformance.HttpGardenReport do
  @moduledoc """
  Turns the HTTP Garden driver's raw results into conformance cases.

  The driver (`conformance/http_garden/driver.py`) does only what needs
  Python: it sends each corpus payload through every transducer, reads back
  what each one *emitted* (the garden's echo answers with the raw received
  bytes), and records upstream's own `diff.categorize_discrepancy` for every
  pair. The verdict is computed here, where it is pure and unit-testable.

  ## Why the verdict is not just `categorize_discrepancy`

  `Transducer.parsed_roundtrip` returns `[]` in two unrelated situations:
  the transducer REFUSED (its 4xx response does not parse as a request
  stream) and the transducer FORWARDED bytes the garden's parser cannot
  read as HTTP. `categorize_discrepancy([], [])` iterates `zip_longest`
  over two empty lists, never enters its loop, and returns `OK`.

  So — measured, 2026-08-22 — "we forwarded a `+5` chunk-size verbatim" and
  "haproxy correctly answered 400" scored as AGREEMENT. Two of the loudest
  findings the suite exists to catch came out green.

  The fix, and the reason this module exists:

    1. Each transducer's result is classified from its RAW EMITTED BYTES —
       `refused` (the bytes start with `HTTP/`), `forwarded` (≥ 1 request
       parsed), `unparseable` (bytes emitted, zero requests parsed),
       `silent` (nothing came back).
    2. Grouping for the largest-cluster rule happens by that classification
       FIRST: all `refused` share a group, each `unparseable` groups by its
       emitted bytes, and only `forwarded` results are partitioned using
       the garden's (quirk-normalised) pairwise verdicts.
    3. `unparseable` on our side, when no reference did the same, is its
       own red — it means we handed the upstream bytes that no compliant
       parser will agree with us about.

  ## The verdict

  Evaluated in this order — the first four are facts about US and survive a
  missing comparison; only then does the cluster get a say.

  | outcome | rule |
  |---|---|
  | `fail [transport]` | WE could not be reached at all |
  | `fail [poisoned]` | the canary after this case did not round-trip — the case left a connection or pooled upstream broken |
  | `fail [invalid]` | a request we emitted violates the garden's own validity rule (tchar-only names and method, no CR/LF/NUL in values) |
  | `fail [unparseable]` | we emitted bytes the garden cannot parse, and no reference did |
  | `fail [alone-lenient]` | we forwarded what EVERY reference refused — the smuggling shape |
  | `fail [alone-strict]` | we refused what EVERY reference forwarded — an interop difference |
  | `fail [alone]` / `[minority]` | our cluster is not one of the largest, in neither direction |
  | `skip` | a reference could not be reached — environment, not evidence |
  | `pass` | we are in a largest cluster; annotated `[tied]` and/or `[lenient]` |

  `[lenient]` (we forwarded while some reference refused, but we are still
  in a largest cluster) is an ANNOTATION, not a failure: with three
  references, siding with one strict proxy against two lenient ones — or
  vice versa — is information, not a defect. Being ALONE is the defect.

  A deliberate consequence: refusing a malformed request while lenient
  references forward it can never be red. Siding with haproxy is never a
  finding.
  """

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.HttpGardenCorpus

  @agreeing_verdicts ~w(OK RESPONSE_DISCREPANCY)
  @raw_detail_bytes 220

  @type case_result :: %{
          id: String.t(),
          section: String.t(),
          title: String.t(),
          status: :pass | :fail | :skip,
          detail: String.t() | nil,
          duration_ms: nil,
          tags: [String.t()]
        }

  @doc """
  Parses a driver results document into case results.

  Accepts the raw JSON string or an already-decoded map. Cases are ordered
  with `Conformance.case_sort_key/1` like every other suite.
  """
  @spec parse(String.t() | map(), keyword()) :: {:ok, [case_result()]} | {:error, String.t()}
  def parse(json, opts \\ [])

  def parse(json, opts) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} ->
        parse(decoded, opts)

      {:error, error} ->
        {:error, "driver results are not valid JSON: #{Exception.message(error)}"}
    end
  end

  def parse(%{"cases" => cases} = doc, opts) when is_list(cases) do
    us = Map.get(doc, "us", "alternera_proxy")
    refs = Map.get(doc, "refs", [])
    titles = Keyword.get(opts, :titles, corpus_titles())

    {:ok,
     cases
     |> Enum.map(&to_case(&1, us, refs, titles))
     |> Enum.sort_by(&Conformance.case_sort_key(&1.id))}
  end

  def parse(%{}, _opts), do: {:error, "driver results have no \"cases\" list"}

  def parse(other, _opts),
    do: {:error, "driver results are not an object (got #{inspect(other)})"}

  @doc "Counts by status. Same shape as every other suite's summary."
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

  @min_canary_sample 3

  @doc """
  Reasons this run cannot be believed, as operator-readable sentences —
  empty when it can.

  A garden case is a COMPARISON, so a reference with no working backend
  does not produce a weaker measurement, it produces none at all: every
  case it is in becomes "we answered, they 5xx'd", which reads exactly like
  a fresh regression on our side. That is what the 2026-08-25 scheduled run
  recorded (38 / 53, every case canary-failed, zero reference
  disagreements) before this gate existed — CONFORMANCE_FINDINGS.md F29.

  The rule is deliberately narrow: a server is only called broken when its
  canary failed on EVERY case it was asked about. One poisoned case is a
  finding about that payload and belongs in the matrix; all of them is a
  fixture that was never up.

  That narrowness is what lets the same rule cover US as well as the
  references. A payload that poisons us is a result — the `fail [poisoned]`
  verdict — but our canary failing on every single case is not a statement
  about any payload, it is the same "no working backend" fixture failure,
  and it is strictly worse than a broken reference: every case becomes a
  red attributed to us. The 2026-08-29 scheduled sweep recorded exactly
  that (0 / 53 passed, 51 `[poisoned]` failures, our canary failed from
  case 1) while the per-case answers underneath AGREED with all three
  references — `trophy/01-cl-0x10` had us and haproxy and nginx and pound
  all refusing, which is a pass. Reporting that run as 51 findings rather
  than as one invalid run is what this half of the gate prevents.

  `@min_canary_sample` is what keeps those two apart when the run is short.
  `execute/4` deliberately KEEPS partial results when the driver times out,
  and a one- or two-case run where the reference happened to be poisoned by
  exactly those payloads satisfies "failed on every case it was asked
  about" while saying nothing at all about the fixture. Below the floor the
  evidence is a finding about the payloads, so the run is diffed rather
  than thrown away — the same reasoning as the narrowness above, applied to
  sample size. A deliberately tiny `CONFORMANCE_CASES` slice therefore
  cannot be invalidated by this gate; a full run has ~53 cases.
  """
  @spec validity_problems(map(), [String.t()]) :: [String.t()]
  def validity_problems(%{"cases" => [_ | _] = cases} = doc, refs) do
    us = Map.get(doc, "us", "alternera_proxy")

    [us | refs]
    |> Enum.uniq()
    |> Enum.flat_map(fn server ->
      asked = Enum.count(cases, &Map.has_key?(Map.get(&1, "canary", %{}), server))
      failed = Enum.count(cases, &(Map.get(&1, "canary", %{})[server] == false))

      if asked >= @min_canary_sample and failed == asked do
        [broken_backend_problem(server, us, asked)]
      else
        []
      end
    end)
  end

  def validity_problems(_doc, _refs), do: []

  defp broken_backend_problem(server, us, asked) when server == us do
    "OUR canary failed on all #{asked} case(s) — the proxy had no working backend for the " <>
      "whole run, so every case scored `[poisoned]` against a fixture that was never up " <>
      "rather than against the references' answers"
  end

  defp broken_backend_problem(server, _us, asked) do
    "#{server}'s canary failed on all #{asked} case(s) — it had no working backend for " <>
      "the whole run, so every case it took part in compared us against nothing"
  end

  @doc """
  Suite-specific observations.

  `quirks` is the point of this map: it is a machine-written description of
  how lenient each proxy's parser is, probed rather than guessed, and it is
  where findings live that the case matrix CANNOT show. The `Connection`
  header is the worked example — every reference removes it, we forward it,
  and the case that tests it is green because the quirk normalisation
  absorbs exactly that difference.
  """
  @spec observations(map(), [case_result()]) :: map()
  def observations(%{} = doc, cases) do
    us = Map.get(doc, "us", "alternera_proxy")

    %{
      "garden_sha" => Map.get(doc, "garden_sha"),
      "references" => Map.get(doc, "refs", []),
      "quirks" => Map.get(doc, "quirks", %{}),
      "quirks_degraded" => Map.get(doc, "quirks_degraded", %{}),
      "our_quirks" => doc |> Map.get("quirks", %{}) |> Map.get(us),
      "tags" => tally_tags(cases),
      "reference_disagreements" => reference_disagreements(doc),
      "canary_failures" => canary_failures(doc),
      "cases_by_group" => tally_groups(cases)
    }
  end

  @doc """
  Tags every case whose verdict differs from the reverse listener's.

  `reverse` is a completed `http-garden-reverse` report (the JSON the
  runner writes). A case differs when its status differs, or when both
  are failures with a different leading tag — `alone-lenient` on one door
  and `alone-strict` on the other is the most interesting row the two
  suites can produce. Tags on PASSES are not compared (`tied` and
  `lenient` describe the references' clustering, not us).

  Returns `{cases, info}`; `info` is the `observations.reverse_baseline`
  map. Verdicts never change — the annotation is a tag plus a detail
  suffix naming what the other door did.
  """
  @spec annotate_with_reverse([case_result()], map(), Path.t() | nil) :: {[case_result()], map()}
  def annotate_with_reverse(cases, %{"cases" => reverse_cases} = reverse, report_path \\ nil)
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

  defp differs?(kase, other) do
    other_status = Map.get(other, "status")

    cond do
      Atom.to_string(kase.status) != other_status -> true
      kase.status == :fail -> List.first(kase.tags) != leading_tag(other)
      true -> false
    end
  end

  defp mark_differs(kase, other) do
    summary =
      case leading_tag(other) do
        nil -> Map.get(other, "status")
        tag -> "#{Map.get(other, "status")} [#{tag}]"
      end

    %{
      kase
      | tags: ["differs-from-reverse" | kase.tags],
        detail: "[differs-from-reverse] #{kase.detail || ""} | reverse listener: #{summary}"
    }
  end

  # Reports written before `tags` was carried per case only have the
  # `[tag] …` prefix in `detail`.
  defp leading_tag(%{"tags" => [tag | _]}) when is_binary(tag), do: tag

  defp leading_tag(%{"detail" => detail}) when is_binary(detail) do
    case Regex.run(~r/^\[([a-z-]+)\]/, detail) do
      [_, tag] -> tag
      nil -> nil
    end
  end

  defp leading_tag(_other), do: nil

  # How often the references disagreed with EACH OTHER. A high number means
  # "we agree with haproxy" is a weak green on those cases, and the reader
  # should look at the raw bytes rather than the verdict.
  defp reference_disagreements(%{"cases" => cases} = doc) do
    refs = Map.get(doc, "refs", [])

    pairs = for a <- refs, b <- refs, a < b, do: {a, b}

    Enum.count(cases, fn kase ->
      pairwise = Map.get(kase, "pairwise", %{})

      Enum.any?(pairs, fn {a, b} ->
        verdict = pairwise[key(a, b)] || pairwise[key(b, a)]
        verdict != nil and verdict not in @agreeing_verdicts
      end)
    end)
  end

  defp reference_disagreements(_doc), do: 0

  defp canary_failures(%{"cases" => cases}) do
    cases
    |> Enum.filter(fn kase ->
      kase |> Map.get("canary", %{}) |> Enum.any?(fn {_server, ok} -> ok == false end)
    end)
    |> Enum.map(&Map.get(&1, "id"))
  end

  defp canary_failures(_doc), do: []

  defp tally_tags(cases) do
    cases
    |> Enum.flat_map(& &1.tags)
    |> Enum.frequencies()
  end

  defp tally_groups(cases) do
    cases
    |> Enum.group_by(& &1.section)
    |> Map.new(fn {section, group} ->
      {section,
       %{
         "total" => length(group),
         "failed" => Enum.count(group, &(&1.status == :fail))
       }}
    end)
  end

  # ── per-case verdict ──────────────────────────────────────────────────

  defp to_case(kase, us, refs, titles) do
    id = Map.get(kase, "id", "?")
    servers = Map.get(kase, "servers", %{})
    ours = Map.get(servers, us, %{})
    title = Map.get(kase, "title") || Map.get(titles, id) || id

    {status, tags, note} = verdict(kase, servers, ours, us, refs)

    %{
      id: id,
      section: Conformance.case_section(id),
      title: title,
      status: status,
      detail: detail(note, tags, servers, us, refs),
      duration_ms: nil,
      tags: tags
    }
  end

  defp verdict(kase, servers, ours, us, refs) do
    unreachable = Enum.filter(refs, &(Map.get(servers, &1, %{})["error"] != nil))
    poisoned? = Map.get(kase, "canary", %{})[us] == false

    # Order matters. Our own transport error and a poisoned connection are
    # facts about US and survive a missing comparison, so they outrank the
    # skip; an unreachable REFERENCE is weather and only invalidates the
    # comparison.
    cond do
      ours["error"] != nil ->
        {:fail, ["transport"], "we could not be reached: #{ours["error"]}"}

      poisoned? ->
        {:fail, ["poisoned"],
         "the canary after this case did not round-trip — this payload left the connection " <>
           "or a pooled upstream in a broken state"}

      unreachable != [] ->
        {:skip, ["unreachable"],
         "reference(s) unreachable: #{Enum.join(unreachable, ", ")} — not compared"}

      ours["valid"] == false ->
        {:fail, ["invalid"],
         "a request we emitted is not valid HTTP by the garden's own rule " <>
           "(tchar-only names/method, no CR/LF/NUL in values)"}

      kind(ours) == "unparseable" and
          Enum.all?(refs, &(kind(Map.get(servers, &1, %{})) != "unparseable")) ->
        {:fail, ["unparseable"],
         "we emitted bytes the garden's parser cannot read as an HTTP request stream, " <>
           "and no reference did"}

      true ->
        cluster_verdict(kase, servers, us, refs)
    end
  end

  defp cluster_verdict(kase, servers, us, refs) do
    groups = group(kase, servers, [us | refs])
    our_group = Enum.find_value(groups, fn {key, members} -> if us in members, do: key end)
    sizes = Enum.map(groups, fn {_key, members} -> length(members) end)
    biggest = Enum.max(sizes, fn -> 0 end)
    our_size = length(groups[our_group] || [])
    tied? = Enum.count(sizes, &(&1 == biggest)) > 1

    our_kind = kind(Map.get(servers, us, %{}))
    ref_kinds = Enum.map(refs, &kind(Map.get(servers, &1, %{})))
    lenient? = our_kind == "forwarded" and "refused" in ref_kinds

    cond do
      our_size < biggest and our_size == 1 ->
        {:fail, [alone_tag(our_kind, ref_kinds)],
         "every other proxy did something else: " <> group_summary(groups)}

      our_size < biggest ->
        {:fail, ["minority"], "we are in a minority cluster: " <> group_summary(groups)}

      true ->
        tags = if(tied?, do: ["tied"], else: []) ++ if(lenient?, do: ["lenient"], else: [])
        {:pass, tags, nil}
    end
  end

  # Which DIRECTION we are alone in. Both are worth a red, but they are
  # different findings and triage should not have to re-read the bytes to
  # tell them apart:
  #
  #   * `alone-lenient` — we forwarded what every reference refused. This is
  #     the request-smuggling shape: an upstream that disagrees with us
  #     about the framing is the whole attack.
  #   * `alone-strict`  — we refused what every reference forwarded. An
  #     interop difference: real clients that other proxies serve get a 400
  #     from us.
  #   * `alone`         — everyone forwarded, and we emitted something no
  #     one else did.
  defp alone_tag("forwarded", ref_kinds) do
    if Enum.all?(ref_kinds, &(&1 == "refused")), do: "alone-lenient", else: "alone"
  end

  defp alone_tag("refused", ref_kinds) do
    if Enum.all?(ref_kinds, &(&1 == "forwarded")), do: "alone-strict", else: "alone"
  end

  defp alone_tag(_our_kind, _ref_kinds), do: "alone"

  # Grouping is classification-first: `refused` results all agree with each
  # other (their status codes differ and the garden already treats that as
  # agreement), each `unparseable` result groups by the bytes it emitted,
  # and only `forwarded` results are compared with the garden's pairwise
  # verdicts. Without this an `unparseable` result silently joins the
  # `refused` group, because both parse to zero requests.
  defp group(kase, servers, names) do
    pairwise = Map.get(kase, "pairwise", %{})

    Enum.reduce(names, %{}, fn name, groups ->
      entry = Map.get(servers, name, %{})

      key =
        case kind(entry) do
          "refused" -> "refused"
          "silent" -> "silent"
          "error" -> "error:" <> to_string(entry["error"])
          "unparseable" -> "unparseable:" <> to_string(entry["raw"])
          _forwarded -> forwarded_key(name, groups, pairwise)
        end

      Map.update(groups, key, [name], &(&1 ++ [name]))
    end)
  end

  defp forwarded_key(name, groups, pairwise) do
    existing =
      Enum.find_value(groups, fn
        {"forwarded:" <> _ = key, [representative | _]} ->
          verdict = pairwise[key(name, representative)] || pairwise[key(representative, name)]
          if verdict in @agreeing_verdicts, do: key

        _other ->
          nil
      end)

    existing || "forwarded:#{name}"
  end

  defp key(a, b), do: "#{a}|#{b}"

  defp kind(%{"kind" => kind}) when is_binary(kind), do: String.downcase(kind)
  defp kind(_entry), do: "unknown"

  defp group_summary(groups) do
    groups
    |> Enum.map(fn {key, members} ->
      "#{Enum.join(members, "+")} #{key |> String.split(":") |> hd()}"
    end)
    |> Enum.sort()
    |> Enum.join(" | ")
  end

  # The raw bytes each proxy put on the wire ARE the evidence — a red row
  # has to be triageable in the expanded view without re-running anything.
  defp detail(note, tags, servers, us, refs) do
    prefix = Enum.map_join(tags, "", &"[#{&1}] ")

    lines =
      Enum.map([us | refs], fn name ->
        entry = Map.get(servers, name, %{})
        marker = if name == us, do: "*", else: " "
        "#{marker}#{name}: #{kind(entry)} #{decoded_raw(entry)}"
      end)

    [prefix <> (note || ""), Enum.join(lines, "\n")]
    |> Enum.reject(&(&1 in ["", nil]))
    |> Enum.join("\n")
  end

  defp decoded_raw(%{"raw" => raw}) when is_binary(raw) do
    case Base.decode64(raw) do
      {:ok, bytes} ->
        bytes |> binary_part(0, min(byte_size(bytes), @raw_detail_bytes)) |> inspect()

      :error ->
        inspect(String.slice(raw, 0, @raw_detail_bytes))
    end
  end

  defp decoded_raw(%{"error" => error}) when is_binary(error), do: "(#{error})"
  defp decoded_raw(_entry), do: "(no bytes)"

  defp corpus_titles do
    HttpGardenCorpus.cases() |> Map.new(&{&1.id, &1.title})
  end
end
