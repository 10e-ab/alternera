defmodule Alternera.Pipelines.BodyPhase do
  @moduledoc """
  One body phase of the runner on a body held in memory, run as the codecs
  run it, for a run with no connection behind it: a pipeline test
  (`Pipelines.TestRun`) and a request a pipeline prepares
  (`Pipelines.PreparedRequest`).
  """

  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.Streaming.BodyRewrite
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Settings

  @type options :: %{enabled?: boolean(), cap: pos_integer() | nil}

  @doc """
  Runs `phase` of the applied pipelines: not at all when no step runs in
  it; without the body when traffic would not hold it (no body, body
  transformations off, over the cap: `BodyRewrite.unheld/5`, a refusing
  pipeline's `refused/5`); else on the body. `{result, exchange}`, with a
  nil result when nothing ran.
  """
  @spec run([map()], :request_body | :response_body, binary(), String.t() | nil, map(), options()) ::
          {map() | nil, map()}
  def run(applied, phase, body, type, shared, opts) do
    side = if phase == :request_body, do: :request, else: :response
    hold = BodyRewrite.hold_cap(applied, side, opts.cap)

    cond do
      not Runner.needs_phase?(applied, phase) ->
        {nil, shared}

      body == "" ->
        unheld(applied, side, Unheld.no_body(side), type, shared)

      not opts.enabled? ->
        unheld(applied, side, Unheld.transformations_off(), type, shared)

      byte_size(body) <= BodyRewrite.cap_bytes(hold) ->
        result =
          Runner.run_body(applied, phase, body, type, shared, BodyRewrite.run_opts(hold, side))

        {result, result.exchange}

      hold.over_limit == :refuse ->
        {:unchanged, outcomes, new_shared} =
          BodyRewrite.refused(applied, side, hold, type, shared)

        {%{body: body, content_type: type, exchange: new_shared, outcomes: outcomes}, new_shared}

      true ->
        unheld(applied, side, Unheld.over_hold(hold, side), type, shared)
    end
  end

  defp unheld(applied, side, unheld, type, shared) do
    case BodyRewrite.unheld(applied, side, unheld, type, shared) do
      {:skip, _reason} ->
        {nil, shared}

      {:unchanged, outcomes, new_shared} ->
        {%{body: "", content_type: type, exchange: new_shared, outcomes: outcomes}, new_shared}
    end
  end

  @doc """
  Whether `body` is larger than `run/6` would hold for the steps of `phase`
  that take the body: they would be skipped, or fail.
  """
  @spec over_hold?([map()], :request_body | :response_body, binary(), options()) :: boolean()
  def over_hold?(pipelines, phase, body, opts) do
    side = if phase == :request_body, do: :request, else: :response

    Runner.holding_body_steps?(pipelines, phase) and
      byte_size(body) >
        pipelines |> BodyRewrite.hold_cap(side, opts.cap) |> BodyRewrite.cap_bytes()
  end

  @doc """
  What `run/6` holds a body by: the tenant's settings, unless `opts` gives
  `:body_transformations_enabled` or `:body_cap`.
  """
  @spec options(String.t(), keyword()) :: options()
  def options(tenant_id, opts) do
    %{
      enabled?:
        Keyword.get_lazy(opts, :body_transformations_enabled, fn ->
          Settings.body_transformations_enabled?(tenant_id)
        end),
      cap:
        Keyword.get_lazy(opts, :body_cap, fn ->
          case Settings.get_body_inspect_max_bytes(tenant_id) do
            n when is_integer(n) and n > 0 -> n
            _none -> nil
          end
        end)
    }
  end
end
