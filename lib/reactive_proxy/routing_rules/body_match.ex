defmodule ReactiveProxy.RoutingRules.BodyMatch do
  @moduledoc """
  Decides, from a request's head alone, whether its body has to be read
  before the routing rules can be applied.

  Rules run on the request head, before the upstream is dialled, because a
  rule may retarget the request. A rule condition of type `request_body`,
  `request_body_json` or `request_body_xml` needs the body, and reading it
  first holds the request back until the client has sent all of it. That is
  done only for a tenant that turned `body_matching_enabled` on (the same
  setting tests use, `Testing.BodyMatch`), only for a request that carries a
  body, and only when the body can change which rules fire.

  ## How the question is answered

  The rules are applied once with every body condition assumed to hold
  (`body_match: :assumed`, negation included, see
  `RoutingRuleMatcher.conditions_match?/2`). If no rule that fired carries a
  body condition, every rule with one failed on its head, so it fails
  whatever the body holds; the rules before and after it saw the same
  request either way, and the result stands. The request then carries
  `:unavailable` for the test match that follows.

  If a rule that fired carries a body condition, the body decides:
  `decide/4` answers `:read_body` and the codec reads it, up to
  `Testing.BodyMatch.cap_bytes/1`, and applies the rules again with it
  (`with_body/4`).

  A compiled module built before its payload said which rules carry a body
  condition cannot answer from the fired rules; for those the rules are
  applied a second time with body conditions failing, and the two results
  are compared (`body_needed?/2`).
  """

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.Testing.BodyMatch, as: TestBodyMatch

  @type decision :: {:unchanged | :transformed, map(), [map()]}

  @doc """
  Applies the rules to a request matched on its head, or says the body
  decides.

  `request` is the rule request the codec built from the head, with the
  empty placeholder body. `body?` says whether the request carries a body.
  `opts` are passed on to `RoutingRuleEngine.apply_with_decision/3`.

  Returns `{:head, decision}`, the engine's answer for the head, or
  `:read_body`.
  """
  @spec decide(map(), binary() | nil, boolean(), keyword()) :: {:head, decision()} | :read_body
  def decide(request, tenant_id, body?, opts \\ []) do
    cond do
      not TestBodyMatch.enabled?(tenant_id) ->
        {:head, apply_rules(TestBodyMatch.unavailable(request), tenant_id, opts)}

      not body? ->
        {:head, apply_rules(request, tenant_id, opts)}

      true ->
        decide_with_body(request, tenant_id, opts)
    end
  end

  @doc """
  Applies the rules once the body has been read: `{:ok, decoded}` with the
  decoded body, or `:unavailable` when it could not be (over the cap, an
  unsupported coding), in which case body conditions fail.
  """
  @spec with_body(map(), binary() | nil, {:ok, binary()} | :unavailable, keyword()) ::
          decision()
  def with_body(request, tenant_id, {:ok, decoded}, opts) do
    request |> Map.delete(:body_match) |> Map.put(:body, decoded) |> apply_rules(tenant_id, opts)
  end

  def with_body(request, tenant_id, :unavailable, opts) do
    request |> TestBodyMatch.unavailable() |> apply_rules(tenant_id, opts)
  end

  @doc """
  Whether a rule, as `RoutingRuleEngine` returns it in the fired list,
  carries a body condition.

  An interpreted rule carries its conditions; a compiled one carries
  `body_conditions` in its payload. A rule from a module compiled before the
  payload carried it answers `:unknown`.
  """
  @spec body_conditions?(map()) :: boolean() | :unknown
  def body_conditions?(%{body_conditions: answer}) when is_boolean(answer), do: answer

  def body_conditions?(%{conditions: conditions}) when is_list(conditions),
    do: Enum.any?(conditions, &RoutingRuleMatcher.body_condition?/1)

  def body_conditions?(%{conditions: nil}), do: false
  def body_conditions?(_rule), do: :unknown

  @doc """
  Whether the body decides which rules fire, given the rules that fired
  with every body condition assumed to hold.

  `unavailable_ids` is called only when a fired rule cannot say whether it
  carries a body condition: it applies the rules with body conditions
  failing and returns the ids that fired. The body is needed when that list
  differs from the assumed one.
  """
  @spec body_needed?([map()], (-> [term()])) :: boolean()
  def body_needed?(fired, unavailable_ids) do
    answers = Enum.map(fired, &body_conditions?/1)

    cond do
      true in answers -> true
      :unknown in answers -> unavailable_ids.() != Enum.map(fired, &rule_id/1)
      true -> false
    end
  end

  defp decide_with_body(request, tenant_id, opts) do
    assumed = Map.put(request, :body_match, :assumed)
    {_tag, _request, fired} = decision = apply_rules(assumed, tenant_id, opts)

    unavailable_ids = fn ->
      {_tag, _request, fired} =
        request |> TestBodyMatch.unavailable() |> apply_rules(tenant_id, opts)

      Enum.map(fired, &rule_id/1)
    end

    if body_needed?(fired, unavailable_ids),
      do: :read_body,
      else: {:head, mark_unavailable(decision)}
  end

  # The decision stands for any body, and the test match that follows sees
  # the body as not read.
  defp mark_unavailable({tag, request, fired}),
    do: {tag, TestBodyMatch.unavailable(request), fired}

  defp apply_rules(request, tenant_id, opts),
    do: RoutingRuleEngine.apply_with_decision(request, tenant_id, opts)

  defp rule_id(rule), do: Map.get(rule, :id)
end
