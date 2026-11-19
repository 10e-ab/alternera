defmodule AlterneraProxy.Testing.DismissedChanges do
  @moduledoc """
  Remembers what an operator has dismissed, so the staleness checker does not
  offer the same change again.

  A candidate is tied to one exchange, but the change it shows is not: every
  newer exchange of the same endpoint carries it too. Deduplicating on the
  exchange id, or on a byte-identical `diff_summary`, therefore lets a
  dismissed change come straight back on the next run from the next exchange.

  Every candidate the checker creates carries a `"fingerprint"` in its
  `diff_summary`, plus a digest of the mock it was compared against. A new
  change is *covered* by a dismissed one when it compares against the same
  mock and says nothing the dismissed one did not already say. Editing the
  mock's response ends every dismissal, because the digest no longer matches.

  Three kinds, one per question the checker asks:

    * `"exchange"` — a per-exchange body/header candidate. `"paths"` are the
      key-paths one side has and the other lacks; `"values"` maps each path
      whose value changed to a hash of the new value, or to `nil` when the
      path is volatile (its value differs between the live responses
      themselves). A dismissal covers a later change only if that change
      touches no new path and, on every path that is not volatile, arrives at
      the same value — `version: 2` stays dismissed, `version: 3` comes back,
      a timestamp never does. Headers work the same way, by name and value.
      When the bodies are not JSON, `"paths"` and `"values"` are `nil` and
      `"shape"` (the summary counts without the size delta) stands in.
      A structure-only diff (`Testing.StubDiff`) holds no value: its
      `"paths"` are the added (`+$.a`) and removed (`-$.b`) key paths,
      `"values"` is empty, and a header is its presence (`"added"`,
      `"removed"`), the content type its family; the same added path is
      the same change from every exchange.
    * `"status_only"` — the status finding: the drifted codes and their share
      of the matching traffic.
    * `"body_drift"` — the drift finding: the added paths with their share of
      the witnessing samples, and the removed paths.

  A finding's counts carry the decision: "1 of 60" and "55 of 60" ask for
  different answers. A dismissed finding returns once a share has grown by
  25 percentage points or has become the majority.

  Dismissals stamped by `CandidateSweeper` because the test's own settings
  cover them (ignore rules, a stub's structure-only comparison:
  `CandidateSweeper.covered_reasons/0`) do not count: that was the
  settings' decision, and changing the setting must bring the change back.

  A dismissal is taken back with `Review.restore_candidate/2`, which makes the
  candidate pending again; `Review.dismissed_candidates/2` lists the ones that
  currently hide something, for the Tests page to offer that.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias AlterneraProxy.Repo

  alias AlterneraProxy.Testing.{
    BodyPaths,
    CandidateSweeper,
    ResponseComparability,
    StalenessOwner,
    TestUpdateCandidate
  }

  # Newest dismissals against the current mock only.
  @load_limit 200

  @doc """
  The most dismissals of one mock that are ever consulted: `load/3` reads no
  more, so `Review.dismissed_candidates/2` lists no more.
  """
  @spec load_limit() :: pos_integer()
  def load_limit, do: @load_limit

  # How far a finding's share may grow before a dismissal stops covering it.
  @share_growth 0.25

  # Summary keys that differ per exchange without the change being different.
  @shape_noise ~w(match volatile_paths size_change_bytes fingerprint)

  @doc """
  A digest of the mock's response as compared: status, body and headers.

  A file-backed body is identified by its path rather than read: every write
  of a mock body goes to a freshly named file, so the
  path changes exactly when the bytes do (see `Test`'s body-file storage).
  """
  @spec mock_digest(map()) :: String.t()
  def mock_digest(test) do
    body =
      cond do
        is_binary(test.response_text_body) -> ["bytes", sha256(test.response_text_body)]
        is_binary(test.response_binary_body) -> ["bytes", sha256(test.response_binary_body)]
        is_binary(test.response_body_file_path) -> ["file", test.response_body_file_path]
        true -> nil
      end

    hash([test.status_code, body, test.response_headers])
  end

  @doc """
  Fingerprint of a per-exchange candidate.

  `differing` is the checker's `%{presence: [...], value: [...]}` split, or
  `nil` when the bodies were not comparable as JSON; `exchange_json` is the
  decoded exchange body and `volatile` the run's live-vs-live volatile paths.
  """
  @spec exchange_fingerprint(String.t(), map() | nil, term(), [String.t()], map()) ::
          map()
  def exchange_fingerprint(
        digest,
        _differing,
        _exchange_json,
        _volatile,
        %{diff_summary: %{"comparison" => "structure"} = summary} = diff_result
      ) do
    %{
      "kind" => "exchange",
      "mock" => digest,
      "paths" =>
        Enum.sort(
          Enum.map(summary["paths_added"] || [], &("+" <> &1)) ++
            Enum.map(summary["paths_removed"] || [], &("-" <> &1))
        ),
      "values" => %{},
      "shape" => nil,
      "headers" => header_presence(diff_result.headers_diff),
      "status" => if(diff_result.status_code_changed == true, do: diff_result.status_code_new)
    }
  end

  def exchange_fingerprint(digest, differing, exchange_json, volatile, diff_result) do
    body =
      case differing do
        %{presence: presence, value: value} ->
          leaves = BodyPaths.leaf_values(exchange_json)

          %{
            "paths" => Enum.sort(presence),
            "values" =>
              Map.new(value, fn path ->
                {path, if(path not in volatile, do: hash(Map.get(leaves, path)))}
              end),
            "shape" => nil
          }

        nil ->
          %{"paths" => nil, "values" => nil, "shape" => shape(diff_result.diff_summary)}
      end

    Map.merge(body, %{
      "kind" => "exchange",
      "mock" => digest,
      "headers" => header_values(diff_result.headers_diff),
      "status" => if(diff_result.status_code_changed == true, do: diff_result.status_code_new)
    })
  end

  @doc """
  Fingerprint of a status finding. `drifted` is `[{status, count}]`, `total`
  the matching traffic it was counted against.
  """
  @spec status_fingerprint(String.t(), [{integer(), pos_integer()}], non_neg_integer()) ::
          map()
  def status_fingerprint(digest, drifted, total) do
    drifted_count = drifted |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    %{
      "kind" => "status_only",
      "mock" => digest,
      "statuses" => drifted |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
      "share" => share(drifted_count, total)
    }
  end

  @doc """
  Fingerprint of a body-drift finding: `added` and `removed` as returned by
  `BodyPaths.drifted_paths/2`, `observed` its per-path denominators.
  """
  @spec drift_fingerprint(String.t(), map(), map(), map()) :: map()
  def drift_fingerprint(digest, added, removed, observed) do
    %{
      "kind" => "body_drift",
      "mock" => digest,
      "added" =>
        Map.new(added, fn {path, count} -> {path, share(count, Map.get(observed, path, 0))} end),
      "removed" => removed |> Map.keys() |> Enum.sort()
    }
  end

  @doc """
  The fingerprints of `owner`'s operator-dismissed candidates (a mock, or
  a pipeline test's stub: `StalenessOwner`) against the answer with
  `digest`, newest first. The digest is matched in the query, before
  the limit: dismissals against earlier versions of the mock cover nothing and
  must not crowd the ones that do out of the window. A failing query is logged
  and read as "nothing dismissed": the cost is one repeated suggestion, not a
  lost one.
  """
  @spec load(map(), Ecto.UUID.t(), String.t()) :: [map()]
  def load(owner, tenant_id, digest) do
    swept = CandidateSweeper.covered_reasons()
    {field, owner_id} = {StalenessOwner.field(owner), owner.id}

    Repo.all(
      from(c in TestUpdateCandidate,
        where:
          field(c, ^field) == ^owner_id and c.tenant_id == ^tenant_id and
            not is_nil(c.dismissed_at) and is_nil(c.applied_at) and
            (is_nil(c.dismissed_reason) or c.dismissed_reason not in ^swept) and
            fragment("(? -> 'fingerprint' ->> 'mock') = ?", c.diff_summary, ^digest),
        order_by: [desc: c.dismissed_at],
        limit: @load_limit,
        select: fragment("? -> 'fingerprint'", c.diff_summary)
      )
    )
  rescue
    error ->
      Logger.error(
        "Failed to load dismissed candidates for #{owner.id}: #{Exception.message(error)}"
      )

      []
  end

  @doc "Whether any dismissed fingerprint already covers `fingerprint`."
  @spec covered?(map(), [map()]) :: boolean()
  def covered?(fingerprint, dismissed) do
    Enum.any?(dismissed, &covers?(&1, fingerprint))
  end

  defp covers?(%{"kind" => kind, "mock" => mock} = old, %{"kind" => kind, "mock" => mock} = new) do
    covers_kind?(kind, old, new)
  end

  defp covers?(_old, _new), do: false

  defp covers_kind?("exchange", old, new) do
    old["status"] == new["status"] and
      same_values?(new["headers"], old["headers"]) and
      same_body_change?(old, new)
  end

  defp covers_kind?("status_only", old, new) do
    subset?(new["statuses"], old["statuses"]) and not grown?(old["share"], new["share"])
  end

  defp covers_kind?("body_drift", old, new) do
    subset?(new["removed"], old["removed"]) and shares_covered?(new["added"], old["added"])
  end

  defp covers_kind?(_kind, _old, _new), do: false

  defp same_body_change?(%{"paths" => old_paths} = old, %{"paths" => new_paths} = new)
       when is_list(old_paths) and is_list(new_paths) do
    subset?(new_paths, old_paths) and same_values?(new["values"], old["values"])
  end

  defp same_body_change?(%{"paths" => nil, "shape" => shape}, %{"paths" => nil, "shape" => shape}),
       do: true

  defp same_body_change?(_old, _new), do: false

  # Every changed path or header of the new change was part of the old one,
  # with the same new value. `nil` on either side means "volatile, value not
  # judged".
  defp same_values?(new, old) when is_map(new) and is_map(old) do
    Enum.all?(new, fn {key, value} ->
      case Map.fetch(old, key) do
        {:ok, old_value} -> is_nil(value) or is_nil(old_value) or value == old_value
        :error -> false
      end
    end)
  end

  defp same_values?(_new, _old), do: false

  defp shares_covered?(new, old) when is_map(new) and is_map(old) do
    Enum.all?(new, fn {path, share} ->
      case Map.fetch(old, path) do
        {:ok, old_share} -> not grown?(old_share, share)
        :error -> false
      end
    end)
  end

  defp shares_covered?(_new, _old), do: false

  defp grown?(old, new) when is_number(old) and is_number(new) do
    new - old >= @share_growth or (old <= 0.5 and new > 0.5)
  end

  defp grown?(_old, _new), do: true

  defp subset?(new, old) when is_list(new) and is_list(old),
    do: MapSet.subset?(MapSet.new(new), MapSet.new(old))

  defp subset?(_new, _old), do: false

  defp share(_count, 0), do: 0.0
  defp share(count, total), do: Float.round(count / total, 4)

  defp header_values(headers) when is_map(headers) do
    Map.new(headers, fn {name, change} ->
      {String.downcase(to_string(name)), hash(new_header_value(change))}
    end)
  end

  defp header_values(_), do: %{}

  # A structure diff's headers: a watched header's presence, and the
  # content type's family, never a value.
  defp header_presence(headers) when is_map(headers) do
    Map.new(headers, fn {name, change} ->
      name = String.downcase(to_string(name))
      {name, hash(presence(name, change))}
    end)
  end

  defp header_presence(_), do: %{}

  defp presence("content-type", change),
    do: change |> new_header_value() |> ResponseComparability.body_kind() |> to_string()

  defp presence(_name, change), do: change_kind(change)

  defp change_kind(%{change: kind}), do: kind
  defp change_kind(%{"change" => kind}), do: kind
  defp change_kind(other), do: other

  # `ResponseDiffer.diff_headers/2` entries; atom keys fresh from the differ.
  defp new_header_value(%{change: "removed"}), do: %{"removed" => true}
  defp new_header_value(%{change: "added", value: value}), do: value
  defp new_header_value(%{new: value}), do: value
  defp new_header_value(other), do: other

  # 128 bits of SHA-256 over a canonical JSON form. A collision here is
  # silent - a new value would read as one already dismissed - so this is no
  # 32-bit `phash2`; and it is JSON rather than `term_to_binary/2`, whose
  # encoding OTP only keeps stable within a release, so stored fingerprints
  # survive an upgrade.
  defp hash(term) do
    case term |> canonical() |> Jason.encode() do
      {:ok, json} ->
        sha256(json)

      # Not reachable from decoded JSON and header strings today; a term Jason
      # cannot encode must not abort the candidate, so it hashes its inspect
      # form instead (stable for the same term within a release).
      {:error, error} ->
        Logger.warning(
          "Fingerprint value is not JSON-encodable, hashing its inspect form: " <>
            Exception.message(error)
        )

        term |> inspect(limit: :infinity, printable_limit: :infinity) |> sha256()
    end
  end

  defp sha256(bytes),
    do: :sha256 |> :crypto.hash(bytes) |> binary_part(0, 16) |> Base.encode16(case: :lower)

  # A struct is left to its own `Jason.Encoder` (`DateTime`, `Decimal`, ...);
  # `Enum.map/2` over one would raise.
  defp canonical(%_{} = struct), do: struct

  # Map keys sorted, so equal maps encode equally; wrapped so a map never
  # encodes like the list of its pairs.
  defp canonical(map) when is_map(map) do
    pairs = map |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()
    %{"{}" => pairs}
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other

  # String keys: the fingerprint is compared against copies read back from
  # JSONB, where `ResponseDiffer`'s atom keys have become strings.
  defp shape(summary) when is_map(summary) do
    summary
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.drop(@shape_noise)
  end

  defp shape(_), do: %{}
end
