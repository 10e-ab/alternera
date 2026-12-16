defmodule Alternera.Pipelines.MatchTest do
  @moduledoc """
  The match tester: a request built from a method, a URL and headers, run
  through the tenant's enabled, saved pipelines as live traffic runs them
  (`Pipelines.Engine.apply_pipelines/2`, request head only), reporting
  which pipelines matched and what their steps did. Nothing is sent: the
  request runs as a dry run (`pipeline_dry_run`, read by
  `Runner.exchange/1`), as the editor's preview runs, so a step that
  reaches outside (a Request step, in a called pipeline too) says what it
  would call (`would_call`, the client, a fingerprint) instead of
  calling, and the steps after it run on what it left: no response. The pipeline
  editor's Test tab (`PipelinesLive.Test`), the MCP tool
  `match_test_pipelines` and the JSON:API route
  `POST /tenants/:tenant_id/pipelines/match-test` share it, and each shows
  its result through `shown/3`: `run/3` alone answers the values the
  steps left, unmasked.

  `allowed_methods` lists the methods of the pipelines that match the
  request but for their method condition (`Pipelines.AllowedMethods`,
  read against the pipeline set that evaluated it): what a step reading
  `${allowed_methods}` or `req.allowed_methods` gets, so a 404 pipeline
  that answers 405 with `Allow` can be checked here.

  The request comes from `127.0.0.1` with no client, so a condition on
  either reads that.

  Each matched pipeline says what its Implementation is
  (`Pipelines.Flow`), as `implementation`: `continues` (a Continue: the
  next matched pipeline runs inside it), `calls_upstream` (an Upstream: the
  upstream now, and the matched set ends) or `ends_here` (its own steps
  make the response and the set ends).
  """

  require Logger

  alias Alternera.DataMasker
  alias Alternera.Pipelines.AllowedMethods
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.WireSecrets
  alias Ash.Error.Action.InvalidArgument

  @type view :: %{method: String.t(), url: String.t(), headers: map()}

  @type result :: %{
          original: view(),
          transformed: view(),
          changes: [String.t()],
          matched: boolean() | nil,
          allowed_methods: [String.t()],
          pipelines: [
            %{
              id: String.t(),
              name: String.t(),
              implementation: :continues | :calls_upstream | :ends_here,
              context: [String.t()],
              steps: [map()]
            }
          ],
          inner_parameters: [map()]
        }

  @doc """
  Runs `request` (`:method`, an absolute `:url`, percent-encoded here where
  it has to be, optional `:headers` as a map; a `Host` header wins over the
  URL's host) through `tenant_id`'s
  pipelines. With `pipeline_id:` the result's `matched` says whether that
  pipeline matched (nil without one).
  """
  @spec run(String.t(), map(), keyword()) :: {:ok, result()} | {:error, Exception.t()}
  def run(tenant_id, request, opts \\ []) do
    with {:ok, built} <- build(request) do
      # The tenant, as a codec puts it on the request: a condition's
      # `{{NAME}}` reads its variables (`Pipelines.Matcher`).
      built = Map.put(built, :tenant_id, tenant_id)
      {:ok, transformed, applied} = Engine.apply_pipelines(built, tenant_id)

      shown = transformed
      pipelines = Enum.map(applied, &applied_pipeline/1)
      pipeline_id = Keyword.get(opts, :pipeline_id)

      {:ok,
       %{
         original: view(built),
         transformed: view(shown),
         changes: changes(built, shown),
         matched: if(pipeline_id, do: Enum.any?(pipelines, &(&1.id == to_string(pipeline_id)))),
         allowed_methods: allowed_methods(built, transformed),
         pipelines: pipelines,
         inner_parameters: inner_parameters(applied)
       }}
    end
  end

  @doc """
  A result as a viewer is shown it: `scope` is `MaskingAccess.scope/2`'s
  answer for the viewer. `run/3` answers what the steps left, as live
  traffic would carry it: a header a step wrote from a store or a
  variable, the variables after each step. Shown, the requests' headers
  and URLs are redacted by the tenant and masked under `scope`
  (`DataMasker.shown_headers/3`), and each step's outcome is shown as the
  preview shows one (`Preview.shown_outcomes/3`): a variable read from a
  store marked secret as the placeholder, one under a masked or redacted
  name or written from such a header masked. Every surface that answers
  a person or a key passes its result through here.
  """
  @spec shown(result(), String.t(), :unmasked | String.t()) :: result()
  def shown(result, tenant_id, scope) do
    # One set of marks for the whole run: a variable an outer pipeline's
    # step marked is still marked where an inner one's outcome carries it.
    outcomes = Enum.flat_map(result.pipelines, & &1.steps)
    shown = Preview.shown_outcomes(outcomes, tenant_id, scope)

    {pipelines, []} =
      Enum.map_reduce(result.pipelines, shown, fn pipeline, rest ->
        {steps, rest} = Enum.split(rest, length(pipeline.steps))
        {%{pipeline | steps: steps}, rest}
      end)

    WireSecrets.unstamp_term(%{
      result
      | original: shown_view(result.original, tenant_id, scope),
        transformed: shown_view(result.transformed, tenant_id, scope),
        pipelines: pipelines
    })
  end

  defp shown_view(view, tenant_id, scope) do
    view
    |> Map.update(:headers, %{}, &DataMasker.shown_headers(&1, tenant_id, scope))
    |> Map.update(:url, nil, &DataMasker.shown_url(&1, tenant_id, scope))
  end

  # For each matched wrapper's inner parameter (spec 059 part 2, Q10):
  # whether the endpoint the request reaches, the innermost matched
  # pipeline when its Implementation is its own steps or an Upstream, fills
  # it (its To rows write it). The request side only: whether a step that
  # writes it runs on this request is the run time's to say.
  defp inner_parameters(applied) do
    endpoint =
      case List.last(applied) do
        nil -> nil
        last -> if implementation_kind(last) == :continues, do: nil, else: last
      end

    fills = (endpoint && Map.get(endpoint, :outer_fills)) || []

    for wrapper <- applied,
        wrapper != endpoint,
        implementation_kind(wrapper) == :continues,
        entry <- Nesting.inner_parameters(wrapper) do
      Map.merge(
        %{
          wrapper_id: wrapper |> Map.get(:id) |> to_string(),
          wrapper_name: Map.get(wrapper, :name),
          name: entry["name"],
          required: entry["required"] == true,
          type: entry["type"] || "text",
          fills: entry["name"] in fills
        },
        endpoint_fields(endpoint)
      )
    end
  end

  defp endpoint_fields(nil), do: %{endpoint_id: nil, endpoint_name: nil}

  defp endpoint_fields(endpoint),
    do: %{
      endpoint_id: endpoint |> Map.get(:id) |> to_string(),
      endpoint_name: Map.get(endpoint, :name)
    }

  defp build(request) do
    method = request |> Map.get(:method, "GET") |> to_string() |> String.upcase()
    url = request |> Map.get(:url) |> encode_url()

    headers =
      Map.new(Map.get(request, :headers) || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)

    case is_binary(url) && URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok,
         %{
           method: method,
           url: url,
           headers: headers,
           path: uri.path || "/",
           host: headers["Host"] || uri.host,
           scheme: scheme,
           query_string: uri.query || "",
           client_ip: Map.get(request, :client_ip) || "127.0.0.1",
           request_id: "test-#{System.unique_integer([:positive])}",
           # Nothing leaves the proxy: a step that reaches outside says
           # what it would do (`Runner.exchange/1`'s `dry_run?`).
           pipeline_dry_run: true
         }}

      _not_absolute ->
        Logger.info("Pipeline match test refused URL #{inspect(url)}")

        {:error,
         InvalidArgument.exception(
           field: :url,
           value: url,
           message: "must be an absolute http or https URL with a host"
         )}
    end
  end

  # The URL as a client sends it: what cannot appear in one is
  # percent-encoded, so the tester's Path, pre-filled with a template's
  # `/orders/{id}`, is a request and not a refusal. Keeps `%`, so a URL
  # already encoded stays as it is.
  defp encode_url(url) when is_binary(url),
    do: URI.encode(url, &(&1 == ?% or URI.char_unescaped?(&1)))

  defp encode_url(url), do: url

  defp view(request), do: Map.take(request, [:method, :url, :headers])

  # For the request as sent, against the set that evaluated it.
  defp allowed_methods(built, transformed) do
    built
    |> Map.put(:pipeline_set, Map.get(transformed, :pipeline_set))
    |> AllowedMethods.for_request()
  end

  # The URL and header diff between the request as built and the request
  # after every matching pipeline, in words.
  defp changes(original, transformed) do
    url =
      if original.url != transformed.url,
        do: ["URL changed from #{original.url} to #{transformed.url}"],
        else: []

    added = Map.keys(transformed.headers) -- Map.keys(original.headers)
    removed = Map.keys(original.headers) -- Map.keys(transformed.headers)

    changed =
      for {name, value} <- transformed.headers,
          Map.has_key?(original.headers, name),
          Map.fetch!(original.headers, name) != value,
          do: name

    lines =
      url ++
        if(added != [], do: ["Headers added: #{Enum.join(added, ", ")}"], else: []) ++
        if(changed != [], do: ["Headers changed: #{Enum.join(changed, ", ")}"], else: []) ++
        if(removed != [], do: ["Headers removed: #{Enum.join(removed, ", ")}"], else: [])

    if lines == [], do: ["The request was not changed"], else: lines
  end

  # One matching pipeline: its id and name, what its Implementation does with the
  # request, the context names it declares (spec 063; a step's outcome lists
  # what it wrote) and one outcome per step (`Pipelines.Runner`). Applied
  # pipelines carry `:id` on both evaluation paths; the name is absent only
  # on a compiled module that did not record it.
  defp applied_pipeline(applied) do
    id = applied |> Map.get(:id) |> to_string()

    %{
      id: id,
      name: Map.get(applied, :name) || "Pipeline #{String.slice(id, 0, 8)}",
      implementation: implementation_kind(applied),
      context: Nesting.context_names(applied),
      steps: applied |> Map.get(:step_outcomes) |> List.wrap()
    }
  end

  defp implementation_kind(applied) do
    case Runner.pivot(applied) do
      %{kind: :continue} -> :continues
      %{kind: :upstream} -> :calls_upstream
      nil -> :ends_here
    end
  end
end
