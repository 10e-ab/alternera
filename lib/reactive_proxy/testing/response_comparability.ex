defmodule ReactiveProxy.Testing.ResponseComparability do
  @moduledoc """
  Decides whether two responses are the same *kind* of thing.

  Staleness answers one narrow question: is my recorded response out of date?
  An exchange can only answer it if it is the same interaction. Two guards,
  applied in order.

  ## Status class (selection)

  An exchange whose status class differs from the test's — 2xx vs 4xx vs 5xx —
  is never an update source. Two reasons:

    * A 500 is an incident, not a contract change. Adopting its body into a
      200 mock is never what anyone wants, and liveness is what probes and
      request-test assertions are for.

    * More often it is a *matching* failure. `SimilarityMatcher` scores method,
      path, domain, query params, headers and status — but not the request
      body. For a `POST` whose outcome depends on its payload, a call that
      failed validation (400) and a call that succeeded (200) look identical to
      it, so it pairs two genuinely different requests.

  This gate is absolute and is not overridable by ignore rules: rules express
  what to do about a *diff*, and a cross-class exchange should not have been
  diffed against this test in the first place.

  ## Comparable statuses (within a class)

  Inside a class, a difference (200 vs 201) is a real question for the
  operator: has the endpoint moved, or are both outcomes the same to you?
  Until they answer, bodies and headers are not compared — a 201 payload may
  be a different shape, and proposing it as an update to a 200 mock silently
  mixes two response shapes into one mock.

  Answering "both are the same" is the existing `allowed_status_codes` /
  `ignored_transitions` / `ignore_changes` rule set, which already means
  "changes between these are OK". Once it covers the pair, the responses are
  compared normally.

  ## Body kind

  A body diff between `application/json` and `text/html` — an upstream login
  page or a WAF block — is noise, so the body is not diffed across kinds. The
  comparison is deliberately coarse (family, not exact string), so
  `application/json` and `application/json; charset=utf-8` still diff. The
  change itself is not hidden: `content-type` is not a volatile header, so it
  still shows in the headers section.
  """

  alias ReactiveProxy.Proxy.Streaming.Disposition

  alias ReactiveProxy.Testing.IgnoreRuleMatcher

  @doc """
  The status class — `2` for 2xx, `4` for 4xx, and so on. `nil` passes through.
  """
  @spec status_class(integer() | nil) :: integer() | nil
  def status_class(nil), do: nil
  def status_class(code) when is_integer(code), do: div(code, 100)
  def status_class(_), do: nil

  @doc """
  Whether an exchange was actually delivered to its client (feature 038).

  A non-delivered exchange — the client gave up, the upstream cut off, the
  proxy refused — is never a reference response, whatever its status. `nil`
  is a row recorded before dispositions existed and passes.
  """
  @spec deliverable?(atom() | nil) :: boolean()
  def deliverable?(disposition), do: Disposition.delivered?(disposition)

  @doc """
  Whether an exchange may serve as an update source for a test at all.

  Unknown statuses on either side pass — there is nothing to judge on.
  """
  @spec sourceable?(integer() | nil, integer() | nil) :: boolean()
  def sourceable?(nil, _exchange_status), do: true
  def sourceable?(_test_status, nil), do: true

  def sourceable?(test_status, exchange_status),
    do: status_class(test_status) == status_class(exchange_status)

  @doc """
  Whether the two responses' bodies and headers may be compared.

  True when the statuses are equal, or when the test's and tenant's merged
  ignore rules already declare the pair equivalent.
  """
  @spec statuses_comparable?(integer() | nil, integer() | nil, map()) :: boolean()
  def statuses_comparable?(status, status, _rules), do: true
  def statuses_comparable?(nil, _exchange_status, _rules), do: true
  def statuses_comparable?(_test_status, nil, _rules), do: true

  def statuses_comparable?(test_status, exchange_status, rules) do
    IgnoreRuleMatcher.status_diff_ignored?(rules, %{
      status_code_changed: true,
      status_code_old: test_status,
      status_code_new: exchange_status
    })
  end

  @doc """
  Coarse body family for a content type.

  Deliberately independent of `ResponseDiffer`'s diff dispatch: this answers
  "would diffing these two say anything", not "which differ to use".
  """
  @spec body_kind(binary() | nil) :: :json | :xml | :text | :binary | :unknown
  def body_kind(nil), do: :unknown
  def body_kind(""), do: :unknown

  def body_kind(content_type) when is_binary(content_type) do
    lower = String.downcase(content_type)

    cond do
      String.contains?(lower, "json") -> :json
      String.contains?(lower, "xml") -> :xml
      String.contains?(lower, ["text", "html", "javascript", "csv"]) -> :text
      true -> :binary
    end
  end

  def body_kind(_), do: :unknown

  @doc """
  Whether the two bodies are worth diffing against each other.

  An unknown content type on either side passes — a missing recording is not
  evidence of a change.
  """
  @spec bodies_comparable?(binary() | nil, binary() | nil) :: boolean()
  def bodies_comparable?(test_content_type, exchange_content_type) do
    case {body_kind(test_content_type), body_kind(exchange_content_type)} do
      {:unknown, _} -> true
      {_, :unknown} -> true
      {kind, kind} -> true
      _ -> false
    end
  end
end
