defmodule AlterneraProxy.Pipelines.BodyMatch do
  @moduledoc """
  Decides, from a request's head alone, whether its body has to be read
  before the pipelines can be applied.

  Pipelines run on the request head, before the upstream is dialled,
  because a step may retarget the request. A condition of type
  `request_body`, `request_body_json` or `request_body_xml` needs the body,
  and reading it first holds the request back until the client has sent
  all of it. That is done only for a tenant that turned
  `body_matching_enabled` on (the same setting tests use,
  `Testing.BodyMatch`), only for a request that carries a body, and only
  when the body can change which pipelines match.

  ## How the question is answered

  The pipelines are applied once with every body condition assumed to hold
  (`body_match: :assumed`, negation included, see
  `Pipelines.Matcher.conditions_match?/2`). If no pipeline that matched
  carries a body condition, every pipeline with one failed on its head, so
  it fails whatever the body holds; the pipelines before and after it saw
  the same request either way, and the result stands. The request then
  carries `:unavailable` for the test match that follows.

  If a pipeline that matched carries a body condition, the body decides:
  `decide/4` answers `:read_body` and the codec reads it, up to
  `Testing.BodyMatch.cap_bytes/1`, and applies the pipelines again with it
  (`with_body/4`).
  """

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Interceptors.TestHook
  alias AlterneraProxy.Settings

  @type decision :: {:unchanged | :transformed, map(), [map()]}

  @doc """
  Applies the pipelines to a request matched on its head, or says the body
  decides.

  `request` is the pipeline request the codec built from the head, with the
  empty placeholder body. `body?` says whether the request carries a body.
  `opts` are passed on to `Pipelines.Engine.apply_with_decision/3`.

  Returns `{:head, decision}`, the engine's answer for the head, or
  `:read_body`.
  """
  @spec decide(map(), binary() | nil, boolean(), keyword()) :: {:head, decision()} | :read_body
  def decide(request, tenant_id, body?, opts \\ []) do
    cond do
      not Settings.body_matching_enabled?(tenant_id) ->
        {:head, apply_pipelines(TestHook.unavailable(request), tenant_id, opts)}

      not body? ->
        {:head, apply_pipelines(request, tenant_id, opts)}

      true ->
        decide_with_body(request, tenant_id, opts)
    end
  end

  @doc """
  `decide/4` for a request no pipeline can run a step for, made without
  matching any: `{:ok, decision}`, what `decide/4` returns, when the
  request ends on the engine's host check (no pipeline of the tenant names
  its host); `:steps` when a pipeline may match, and then nothing was
  matched or run and the caller decides with `decide/4`
  (`Pipelines.Engine.no_steps_option/0`).
  """
  @spec decide_without_steps(map(), binary() | nil, boolean(), keyword()) ::
          {:ok, {:head, decision()} | :read_body} | :steps
  def decide_without_steps(request, tenant_id, body?, opts \\ []) do
    {:ok, decide(request, tenant_id, body?, [Pipelines.Engine.no_steps_option() | opts])}
  catch
    :throw, :pipelines_may_run -> :steps
  end

  @doc """
  Applies the pipelines once the body has been read: `{:ok, decoded}` with the
  decoded body, or `:unavailable` when it could not be (over the cap, an
  unsupported coding), in which case body conditions fail.
  """
  @spec with_body(map(), binary() | nil, {:ok, binary()} | :unavailable, keyword()) ::
          decision()
  def with_body(request, tenant_id, {:ok, decoded}, opts) do
    request
    |> Map.delete(:body_match)
    |> Map.put(:body, decoded)
    |> apply_pipelines(tenant_id, opts)
  end

  def with_body(request, tenant_id, :unavailable, opts) do
    request |> TestHook.unavailable() |> apply_pipelines(tenant_id, opts)
  end

  @doc """
  Whether a pipeline, as `Pipelines.Engine` returns it in the fired list,
  carries a body condition. An interpreted pipeline carries its conditions;
  a compiled one carries `body_conditions` in its payload.
  """
  @spec body_conditions?(map()) :: boolean()
  def body_conditions?(%{body_conditions: answer}) when is_boolean(answer), do: answer

  def body_conditions?(%{conditions: conditions}) when is_list(conditions),
    do: Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1)

  def body_conditions?(_pipeline), do: false

  @doc """
  Whether the body decides which pipelines fire, given the pipelines that
  fired with every body condition assumed to hold, or a step of theirs
  deferred to the deciding pass: a step that must not act on an assumed
  body (a Request step, FR-057) sees `provisional?: true` in its context
  and returns `needs_body: true` in its summary, and the body is read so
  the pass that decides runs it.
  """
  @spec body_needed?([map()]) :: boolean()
  def body_needed?(fired), do: Enum.any?(fired, &(body_conditions?(&1) or deferred_step?(&1)))

  defp deferred_step?(pipeline) do
    pipeline
    |> Map.get(:step_outcomes, [])
    |> Enum.any?(&match?(%{summary: %{needs_body: true}}, &1))
  end

  defp decide_with_body(request, tenant_id, opts) do
    assumed = Map.put(request, :body_match, :assumed)
    {_tag, _request, fired} = decision = apply_pipelines(assumed, tenant_id, opts)

    if body_needed?(fired),
      do: :read_body,
      else: {:head, mark_unavailable(decision)}
  end

  # The decision stands for any body, and the test match that follows sees
  # the body as not read.
  defp mark_unavailable({tag, request, fired}),
    do: {tag, TestHook.unavailable(request), fired}

  defp apply_pipelines(request, tenant_id, opts),
    do: Pipelines.Engine.apply_with_decision(request, tenant_id, opts)
end
