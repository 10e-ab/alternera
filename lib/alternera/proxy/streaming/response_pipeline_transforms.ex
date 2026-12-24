defmodule Alternera.Proxy.Streaming.ResponsePipelineTransforms do
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.Interceptors.PipelineHook

  @moduledoc """
  Duplicate-preserving, casing-preserving application of the pipelines'
  response phase (`Pipelines.Runner.run_response/2`) to an H1 response
  header LIST.

  Plugin response phases operate on a scalar header MAP, which can't represent duplicate header names.
  Naively collapsing the list into a map and back would silently drop
  every repeated header after the first — `Set-Cookie` being the common
  victim (a session-handling bug) — and rewrite header-name casing.

  This module avoids both: it feeds the transformer a (first-wins,
  downcased-key) scalar map but only ADOPTS the transformer's output for
  keys it actually changed, added, or removed. Every original header the
  pipelines left alone is preserved verbatim — duplicates and original
  casing included. For a CHANGED key the new value is applied to the
  FIRST occurrence only (under its original-cased name — the transformer
  saw the first-wins value) and any further duplicate instances pass
  through verbatim. Removed keys drop all instances; pure additions are
  appended at the end under their downcased names.

  A value a step wrote goes with its secret references unstamped
  (`Pipelines.WireSecrets.unstamp/1`): the head goes to the client, which
  gets `{{secret.NAME}}` as the setting writes it, never the exchange's
  token.

  `Content-Length` and `Transfer-Encoding` are not a step's to change: the
  body is relayed with the framing the upstream announced, so both keep the
  upstream's value, or stay absent.

  Shared by the streaming response paths (H1→H1 pool forwarder, the
  bridge translators, and the holder codec) so they can't drift.
  """

  import Kernel, except: [apply: 2]

  require Logger

  @type h1_headers :: [{String.t(), String.t()}]

  @framing_headers ["content-length", "transfer-encoding"]

  @doc """
  Run the response phase of `applied_pipelines`' steps on `h1_headers`.

  * `h1_headers` — `[{name, value}]` with original casing and possible
    duplicate names.
  * `applied_pipelines` — the pipelines that matched the request, with
    prepared steps. Only steps whose `StepKinds.requirements/3` name `:response` run;
    when there are none the list comes back verbatim.

  Returns the transformed header list. A transformer crash is logged and
  the original list is returned unchanged (fail-open, matching the
  in-translator behavior this was extracted from).
  """
  @spec apply(h1_headers(), [map()]) :: h1_headers()
  def apply(h1_headers, applied_pipelines),
    do: h1_headers |> apply_recorded(applied_pipelines) |> elem(0)

  @doc """
  `apply/2`, plus the steps' outcomes keyed by pipeline
  (`Pipelines.StepOutcomes.key/1`), for `Pipelines.StepOutcomes.record/3`.
  The outcomes are `%{}` when no step ran or the phase crashed.
  """
  @spec apply_recorded(h1_headers(), [map()]) :: {h1_headers(), %{optional(term()) => [map()]}}
  def apply_recorded(h1_headers, applied_pipelines) do
    {headers, outcomes, _exchange} =
      apply_recorded(h1_headers, applied_pipelines, PipelineHook.exchange(nil))

    {headers, outcomes}
  end

  @doc """
  `apply_recorded/2` within the exchange (`Pipelines.Runner.exchange/1`)
  the codec holds for the request: the steps see it and may set its
  variables. Returns the exchange too, with the variables after the phase
  and the response head after it (its headers as the steps saw them,
  first value wins, names in lower case), for the response body phase.

  When a step answered (a Respond step) or failed under the `fail` policy
  and On error did not answer, the exchange comes back with a `stop`
  (`Pipelines.Runner.stop/1`): the codec serves the answer in place of the
  upstream's response, or fails closed (`Streaming.LocalAnswer`). The
  headers returned are then the ones the steps left before stopping.
  """
  #
  # `status` is the response's status: the steps read it (a
  # `response_status` condition, the `response_status` location) and may
  # write it; `status/2` reads the one to send from the exchange.
  #
  # `opts`: `lower_names: true` when every name of `h1_headers` is lower
  # case already (a parsed head's list, HTTP/2's), so none is lower-cased
  # here; a list in any case (a mock's headers) leaves it out.
  # `step_spelling: true` sends a header a step added as the step spelled
  # it (an HTTP/1.1 head); without it the name goes lower case, as an
  # HTTP/2 head must carry it.
  @spec apply_recorded(h1_headers(), [map()], PipelineHook.exchange(), integer() | nil, keyword()) ::
          {h1_headers(), %{optional(term()) => [map()]}, PipelineHook.exchange()}
  def apply_recorded(h1_headers, applied_pipelines, exchange, status \\ nil, opts \\ [])

  def apply_recorded(h1_headers, applied_pipelines, exchange, _status, _opts)
      when applied_pipelines == [],
      do: {h1_headers, %{}, exchange}

  def apply_recorded(h1_headers, applied_pipelines, exchange, status, opts)
      when is_list(applied_pipelines) do
    lower? = Keyword.get(opts, :lower_names, false)

    cond do
      PipelineHook.needs_phase?(applied_pipelines, :response) ->
        started = System.monotonic_time(:microsecond)

        {headers, outcomes, exchange} =
          run(h1_headers, applied_pipelines, exchange, status, opts)

        # What the phase cost the door, the steps and the header views
        # around them (`Pipelines.Runner.charge_phase/3`).
        {headers, outcomes,
         PipelineHook.charge_phase(
           exchange,
           :response,
           System.monotonic_time(:microsecond) - started
         )}

      PipelineHook.uses_exchange?(applied_pipelines) ->
        {_triples, orig_map} = header_views(h1_headers, lower?)

        {h1_headers, %{},
         %{exchange | response: %{headers: orig_map, status: status, body: <<>>}}}

      true ->
        {h1_headers, %{}, exchange}
    end
  end

  # `{name, lower-case name, value}` for each header, values stringified,
  # plus a first-wins scalar map by lower-case name, the only view the
  # transformer can consume. A list whose names are lower case already
  # (`lower?`: a parsed head's, HTTP/2's) is taken as it is; another (a
  # mock's headers, spelled as written) has each name lower-cased here
  # once, and the walk in `run/5` reuses it.
  defp header_views(h1_headers, lower?) do
    triples =
      Enum.map(h1_headers, fn {k, v} ->
        name = to_string(k)
        lower = if lower?, do: name, else: HeaderUtils.entering_name(name)
        {name, lower, header_value_to_string(v)}
      end)

    orig_map =
      Enum.reduce(triples, %{}, fn {_name, lower, v}, acc -> Map.put_new(acc, lower, v) end)

    {triples, orig_map}
  end

  @doc """
  The exchange with the upstream connection's key exchange on its request
  (`:upstream_key_exchange`, as `SSL.KeyExchange.condition_value/1` words
  it), for a `key_exchange` condition on the `upstream` connection in the
  response phases. A codec calls it when the upstream's response head
  arrives, before the response steps; an exchange with no request (no step
  uses it) is left as it is.
  """
  @spec with_upstream_key_exchange(PipelineHook.exchange() | nil, String.t() | nil) ::
          PipelineHook.exchange() | nil
  def with_upstream_key_exchange(%{request: %{} = request} = exchange, value),
    do: %{exchange | request: Map.put(request, :upstream_key_exchange, value)}

  def with_upstream_key_exchange(exchange, _value), do: exchange

  @doc """
  The status to send after the response steps: the one a step wrote
  (`response_status` location) in the exchange's response, or `status`.
  """
  @spec status(PipelineHook.exchange() | nil, integer()) :: integer()
  def status(%{response: %{status: written}}, _status) when is_integer(written), do: written
  def status(_exchange, status), do: status

  defp run(h1_headers, applied_pipelines, exchange, status, opts) do
    {orig_triples, orig_map} = header_views(h1_headers, Keyword.get(opts, :lower_names, false))

    # The body is not in memory in the head phase.
    response_map = %{headers: orig_map, status: status, body: <<>>}

    {transformed, outcomes, exchange, names} =
      run_steps(applied_pipelines, response_map, exchange)

    {tmap, spelled} = written_map(transformed.headers || %{}, orig_map, names)

    tmap =
      tmap
      |> pin_framing_headers(orig_map)
      |> unstamp_written(orig_map)

    spelled = if Keyword.get(opts, :step_spelling, false), do: spelled, else: %{}

    # Keys the transform added or whose value it changed (vs the first-wins
    # `orig_map` value).
    changed = tmap |> Enum.filter(fn {k, v} -> Map.get(orig_map, k) != v end) |> Map.new()
    # Keys present originally but removed by the transform.
    removed_keys = Map.keys(orig_map) -- Map.keys(tmap)
    # Changed keys that did NOT exist originally — pure additions.
    added_keys = Map.keys(changed) -- Map.keys(orig_map)

    # Walk the original pairs once, preserving order, duplicates, and the
    # original casing. For a CHANGED key we apply the new value to the FIRST
    # occurrence only (the transformer saw the first-wins value) and keep any
    # further duplicate instances verbatim — otherwise a rule touching a
    # repeated header like `Set-Cookie` would collapse all of its values to
    # one, breaking session management. Removed keys drop all instances;
    # untouched keys pass through.
    {rebuilt, _applied} =
      Enum.flat_map_reduce(orig_triples, MapSet.new(), fn {k, dk, v}, applied ->
        cond do
          dk in removed_keys ->
            {[], applied}

          Map.has_key?(changed, dk) and not MapSet.member?(applied, dk) ->
            {[{k, Map.fetch!(changed, dk)}], MapSet.put(applied, dk)}

          true ->
            {[{k, v}], applied}
        end
      end)

    # A header a step added goes out as the step spelled it, when the head
    # keeps spellings (`step_spelling`).
    added_pairs =
      Enum.map(added_keys, fn k -> {Map.get(spelled, k, k), Map.fetch!(changed, k)} end)

    {rebuilt ++ added_pairs, outcomes, exchange}
  end

  # The response steps, with their outcomes by pipeline and the runner's
  # index of the spelled header names (`Result`'s `header_names`). A crash
  # leaves the response as it was.
  defp run_steps(applied_pipelines, response_map, exchange) do
    %{message: transformed, outcomes: per_pipeline, exchange: exchange} =
      result = PipelineHook.run_response(applied_pipelines, response_map, exchange)

    outcomes =
      applied_pipelines
      |> Enum.zip(per_pipeline)
      |> Enum.reject(fn {_pipeline, outs} -> outs == [] end)
      |> Map.new(fn {pipeline, outs} -> {PipelineHook.key(pipeline), outs} end)

    {transformed, outcomes, exchange, Map.get(result, :header_names) || %{}}
  rescue
    e ->
      Logger.warning(
        "[ResponsePipelineTransforms] response transformation error: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      {response_map, %{}, exchange, %{}}
  end

  # The steps hand back the map they were given, with their changes: a key
  # of `orig_map` is lower case already and is taken as it is. A name a step
  # wrote its own way has the lower-case form its location worked out when
  # the step was prepared, in the runner's index (`names`); only a name from
  # neither is lower-cased here. Returns the map by lower-case name and the
  # steps' spelling of each name they wrote otherwise.
  defp written_map(headers, orig_map, names) do
    known = Map.new(names, fn {lower, name} -> {name, lower} end)

    Enum.reduce(headers, {%{}, %{}}, fn {k, v}, {acc, spelled} ->
      name = to_string(k)
      lower = written_lower(name, orig_map, known)
      spelled = if lower == name, do: spelled, else: Map.put_new(spelled, lower, name)
      {Map.put(acc, lower, header_value_to_string(v)), spelled}
    end)
  end

  defp written_lower(name, orig_map, _known) when is_map_key(orig_map, name), do: name
  defp written_lower(name, _orig_map, known) when is_map_key(known, name), do: known[name]
  defp written_lower(name, _orig_map, _known), do: HeaderUtils.entering_name(name)

  # The body is relayed with the framing the upstream's head announced. A
  # step that changed, removed or added `Content-Length` or
  # `Transfer-Encoding` in the head the client receives would make the head
  # and the body disagree, so both keep the upstream's value, or stay absent,
  # whatever a step says. The request side does the same
  # (`H1PoolForwarder.refuse_framing_header_mutations/2`).
  defp pin_framing_headers(tmap, orig_map) do
    Enum.reduce(@framing_headers, tmap, fn key, acc ->
      original = Map.get(orig_map, key)

      if Map.get(acc, key) != original do
        Logger.warning(
          "[ResponsePipelineTransforms] a pipeline step changed framing header #{key}; " <>
            "kept the upstream's (framing cannot be changed by a pipeline)"
        )
      end

      if is_nil(original), do: Map.delete(acc, key), else: Map.put(acc, key, original)
    end)
  end

  # The head goes to the client: a secret reference a step stamped into a
  # value goes as the setting writes it, `{{secret.NAME}}`, without the
  # exchange's token (`Pipelines.WireSecrets`). Only the values a step
  # wrote are touched; the upstream's own go as they came.
  defp unstamp_written(tmap, orig_map) do
    Map.new(tmap, fn {key, value} ->
      if Map.get(orig_map, key) == value,
        do: {key, value},
        else: {key, PipelineHook.unstamp(value)}
    end)
  end

  defp header_value_to_string([v]) when is_binary(v), do: v
  defp header_value_to_string([v]), do: to_string(v)
  defp header_value_to_string(v) when is_binary(v), do: v
  defp header_value_to_string(vs) when is_list(vs), do: Enum.map_join(vs, ", ", &to_string/1)
  defp header_value_to_string(v), do: to_string(v)
end
