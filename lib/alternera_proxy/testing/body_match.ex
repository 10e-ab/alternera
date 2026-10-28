defmodule AlterneraProxy.Testing.BodyMatch do
  @moduledoc """
  Decides, from a request's head alone, whether its body has to be read
  before a test can be matched.

  A codec has the request head long before the body. Buffering the body of
  every request so that a body condition can be evaluated costs memory and
  holds the request back from the upstream until the client has finished
  sending, so it is done only for a request where the body can change the
  outcome, and only for a tenant that turned `body_matching_enabled` on.

  ## How the question is answered

  The request is matched twice, without a body, through the ordinary
  matcher (`TestExecutor.find_match/2`), so compiled modules, version
  pinning and the runtime enabled state all apply as they do for the real
  match (`decide/3`):

    1. with every body condition assumed to match (`body_match: :assumed`).
       No match means no test matches this head whatever the body holds.
    2. with every body condition failing (`body_match: :unavailable`).

  Tests are tried in priority order and the first match wins. If both
  passes return the same test, that test matched without a body condition
  and every test before it fails on its head: it is the winner whatever the
  body holds, and the body is not needed. If they differ, the first pass
  found a test whose body condition decides, and the body has to be read.

  ## The markers

  `ConditionEvaluator.evaluate_condition/2` reads `:body_match` off the
  request. A request matched before its body was read must carry
  `:unavailable` (`unavailable/1`), or a body condition is evaluated
  against the empty placeholder body and `contains ""` matches everything.
  A request known to have no body carries no marker: its body is the empty
  string, and is matched as such.
  """

  alias AlterneraProxy.Settings
  alias AlterneraProxy.Testing.TestExecutor

  @doc """
  Whether the tenant lets tests match on the request body.
  """
  @spec enabled?(binary() | nil) :: boolean()
  def enabled?(tenant_id), do: Settings.body_matching_enabled?(tenant_id)

  @doc """
  The largest request body read before matching, in bytes.
  """
  @spec cap_bytes(binary() | nil) :: pos_integer()
  def cap_bytes(tenant_id), do: Settings.get_body_match_max_bytes(tenant_id)

  @doc """
  Marks a request whose body was not read: body conditions do not match.
  """
  @spec unavailable(map()) :: map()
  def unavailable(request) when is_map(request), do: Map.put(request, :body_match, :unavailable)

  @doc """
  Matches a request on its head and says whether its body is needed.

  `request` is the request the codec built from the head, with the empty
  placeholder body. `body?` says whether the request carries a body at all.

  Returns `{:read_body, lookup_us, mode}` when the body decides which test
  matches. The codec then reads it, up to `cap_bytes/1`, and matches again
  with the body in place of the placeholder, adding that lookup's time to
  `lookup_us`.

  Returns `{:head, request, result, lookup_us, mode}` otherwise: `result` is
  what `TestExecutor.find_match/2` answered for `request`, which now carries
  the marker it was matched under, and the codec carries on from there
  without looking the test up again. A miss has already emitted its matching
  telemetry, as `TestExecutor.find_match_timed/2` does.

  `lookup_us` is the time both passes took together, and `mode` how the
  last of them was answered (`TestExecutor.find_match_measured/3`): the
  codec records them as the exchange's `test_matching_time_us` and
  `test_matching_mode`. The second pass emits its own matching event,
  marked `pass: 2`.

  A tenant with body matching off is matched on the head with body
  conditions failing.
  """
  @spec decide(map(), binary() | nil, boolean()) ::
          {:read_body, non_neg_integer(), atom()}
          | {:head, map(), term(), non_neg_integer(), atom()}
  def decide(request, tenant_id, body?) do
    cond do
      not enabled?(tenant_id) -> head(unavailable(request), tenant_id)
      not body? -> head(request, tenant_id)
      true -> decide_with_body(request, tenant_id)
    end
  end

  defp head(request, tenant_id) do
    {result, lookup_us, mode} = TestExecutor.find_match_measured(request, tenant_id)
    {:head, request, result, lookup_us, mode}
  end

  defp decide_with_body(request, tenant_id) do
    assumed = Map.put(request, :body_match, :assumed)

    case TestExecutor.find_match_measured(assumed, tenant_id) do
      {{:ok, test, _match_info}, assumed_us, _mode} ->
        request = unavailable(request)

        {result, unavailable_us, mode} =
          TestExecutor.find_match_measured(request, tenant_id, pass: 2)

        lookup_us = assumed_us + unavailable_us

        if same_test?(result, test),
          do: {:head, request, result, lookup_us, mode},
          else: {:read_body, lookup_us, mode}

      {miss, lookup_us, mode} ->
        {:head, unavailable(request), miss, lookup_us, mode}
    end
  end

  defp same_test?({:ok, test, _match_info}, assumed_test),
    do: Map.get(test, :id) == Map.get(assumed_test, :id)

  defp same_test?(_result, _assumed_test), do: false
end
