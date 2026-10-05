defmodule ReactiveProxy.Pipelines.Preview do
  @moduledoc """
  Runs a pipeline, saved or not, against a recorded exchange without
  sending anything: the pipeline editor's preview.

  `run/3` takes the pipeline as the editor holds it (host pattern,
  conditions, steps in their stored form) and the exchange read raw, and
  answers four questions with the same code live traffic uses, starting
  from the request as the client sent it (`Proxy.OriginalRequest` when a
  pipeline changed the recorded head):

    * **match** — whether the host pattern and each condition hold for the
      recorded request (`Pipelines.Matcher`), with the request body
      available to body conditions;
    * **request** — the request before and after the request phase
      (`Pipelines.Runner.run_request/2`), the directives its Configuration
      steps would set, and each step's outcome. It runs whether or not the
      pipeline matches, so a pipeline still being written shows its effect;
    * **response** — the recorded response head before and after the
      response phase (`Runner.run_response/2`), when the exchange has one;
      it starts from the headers as the upstream sent them
      (`Proxy.OriginalResponse`) when a response step changed them;
    * **bodies** — per side, the recorded body before and after the body
      phase (`Runner.run_body/3`) when a step asks for it, under the same
      gate (`body_transformations_enabled`) and cap
      (`body_inspect_max_bytes`) the codecs apply. A body the exchange did
      not store, stored still compressed, or over the cap is reported as
      skipped with the reason.

  Nothing is forwarded, recorded or written; a step that raises is caught
  by the runner as on live traffic. The result holds raw values: `mask/2`
  masks it for the viewer as the monitor would (`DataMasker`, scoped by
  `MaskingAccess.scope/2`).
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Pipelines.{Matcher, Runner}
  alias ReactiveProxy.Proxy.OriginalRequest
  alias ReactiveProxy.Proxy.OriginalResponse
  alias ReactiveProxy.Settings

  @type body_result ::
          nil
          | {:skipped, String.t()}
          | %{
              before: binary(),
              after: binary(),
              outcomes: [Runner.outcome()],
              content_type: String.t() | nil
            }

  @type result :: %{
          match: %{matched?: boolean(), host?: boolean(), conditions: [map()]},
          request: %{before: map(), after: map()},
          directives: map(),
          request_outcomes: [Runner.outcome()],
          response: nil | %{before: map(), after: map(), outcomes: [Runner.outcome()]},
          bodies: %{request: body_result(), response: body_result()}
        }

  @doc """
  Previews `pipeline` against `exchange`.

  `pipeline` needs `:host_pattern`, `:conditions` and `:steps` (stored
  form); `:id`, `:name` and `:tenant_id` go into the step contexts.
  Options: `:body_transformations_enabled` and `:body_cap` replace the
  tenant's settings (tests use them).
  """
  @spec run(map(), map(), keyword()) :: result()
  def run(pipeline, exchange, opts \\ []) do
    tenant_id = Map.get(pipeline, :tenant_id) || Map.get(exchange, :tenant_id)

    prepared = %{
      id: Map.get(pipeline, :id),
      name: Map.get(pipeline, :name),
      tenant_id: tenant_id,
      steps:
        Runner.prepare(Map.get(pipeline, :steps) || [], %{
          tenant_id: tenant_id,
          pipeline_id: Map.get(pipeline, :id),
          pipeline_name: Map.get(pipeline, :name)
        })
    }

    request_body = stored_body(exchange, :request)
    request = request_from_exchange(exchange, tenant_id, request_body)
    {after_request, directives, request_outcomes} = Runner.run_request(prepared, request)

    body_opts = body_options(tenant_id, opts)

    %{
      match: match(pipeline, request),
      request: %{before: request_view(request), after: request_view(after_request)},
      directives: directives,
      request_outcomes: in_phase(request_outcomes, prepared.steps, :request),
      response: response(prepared, exchange),
      bodies: %{
        request:
          prepared
          |> body(:request_body, request_body, body_opts)
          |> with_content_type(Map.get(exchange, :request_content_type)),
        response:
          prepared
          |> body(:response_body, stored_body(exchange, :response), body_opts)
          |> with_content_type(Map.get(exchange, :response_content_type))
      }
    }
  end

  @doc """
  Masks a result for the viewer: `scope` is `MaskingAccess.scope/2`'s
  answer, `:unmasked` or the tenant id whose masking settings apply.
  """
  @spec mask(result(), :unmasked | String.t()) :: result()
  def mask(result, scope) do
    result
    |> update_in([:request, :before], &mask_request(&1, scope))
    |> update_in([:request, :after], &mask_request(&1, scope))
    |> Map.update!(:response, fn
      nil ->
        nil

      response ->
        %{
          response
          | before: mask_response(response.before, scope),
            after: mask_response(response.after, scope)
        }
    end)
    |> Map.update!(:bodies, fn bodies ->
      Map.new(bodies, fn
        {side, %{before: before, after: after_body} = body} ->
          {side,
           %{
             body
             | before: DataMasker.mask_body(before, scope),
               after: DataMasker.mask_body(after_body, scope)
           }}

        other ->
          other
      end)
    end)
  end

  # -- the request -----------------------------------------------------------

  # The request as the codecs build it for the engine
  # (`H1PoolForwarder.build_pipeline_request/2`), from what the exchange
  # recorded: the head as the client sent it when a pipeline changed it
  # (`Proxy.OriginalRequest`), so the preview does not run on top of the
  # pipelines' own effect; otherwise the recorded head, which then is the
  # original.
  defp request_from_exchange(exchange, tenant_id, body) do
    head =
      OriginalRequest.of_exchange(exchange) ||
        %{
          method: Map.get(exchange, :method),
          url: Map.get(exchange, :url),
          headers: Map.get(exchange, :request_headers)
        }

    url = head.url || ""
    uri = URI.parse(url)
    query_string = uri.query || ""

    %{
      method: head.method |> to_string() |> String.upcase(),
      url: url,
      headers: head.headers || %{},
      host: uri.host || "",
      path: if(uri.path in [nil, ""], do: "/", else: uri.path),
      query_string: query_string,
      query_params: decode_query(query_string),
      scheme: uri.scheme || "http",
      port: uri.port,
      client_ip: Map.get(exchange, :client_ip),
      tenant_id: tenant_id,
      auth_info: %{proxy_user_id: Map.get(exchange, :proxy_user_id)},
      body: body_or_empty(body),
      has_body: (Map.get(exchange, :request_body_size) || 0) > 0 or body_or_empty(body) != ""
    }
  end

  defp decode_query(""), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    error ->
      Logger.warning(
        "Preview: query string #{inspect(query)} could not be decoded: #{inspect(error)}"
      )

      %{}
  end

  defp body_or_empty({:ok, body}), do: body
  defp body_or_empty(_), do: ""

  defp request_view(request),
    do: %{method: request.method, url: request_url(request), headers: request.headers}

  # The URL after the steps: a step may change host, port, path, scheme or
  # query without touching `url`, so it is rebuilt from the parts.
  defp request_url(request) do
    port =
      case {request[:scheme], request[:port]} do
        {_, nil} -> ""
        {"http", 80} -> ""
        {"https", 443} -> ""
        {_, port} -> ":#{port}"
      end

    query = if request[:query_string] in [nil, ""], do: "", else: "?" <> request.query_string
    "#{request[:scheme]}://#{request[:host]}#{port}#{request[:path]}#{query}"
  end

  # The outcomes of the steps that take part in `phase`: a step whose plugin
  # has no such phase (a Response Transform in the request phase) runs as
  # `:skipped` and would only clutter the list. A step that cannot run
  # (`:unavailable`) stays, with its reason.
  defp in_phase(outcomes, steps, phase) do
    Enum.filter(outcomes, fn outcome ->
      case Enum.at(steps, outcome.step) do
        %{error: [_ | _]} -> true
        %{contexts: contexts} -> Map.has_key?(contexts, phase)
        _ -> true
      end
    end)
  end

  # -- the match ---------------------------------------------------------------

  defp match(pipeline, request) do
    conditions = Map.get(pipeline, :conditions) || []
    conditions = if is_list(conditions), do: conditions, else: []

    host? =
      case Map.get(pipeline, :host_pattern) do
        pattern when is_binary(pattern) and pattern != "" ->
          Matcher.host_matches?(%{host_pattern: pattern}, request)

        _ ->
          false
      end

    results =
      Enum.map(conditions, fn condition ->
        %{
          condition: condition,
          holds?: Matcher.conditions_match?(%{conditions: [condition]}, request)
        }
      end)

    %{matched?: host? and Enum.all?(results, & &1.holds?), host?: host?, conditions: results}
  end

  # -- the response head -------------------------------------------------------

  defp response(prepared, exchange) do
    case Map.get(exchange, :status_code) do
      nil ->
        nil

      status ->
        # The headers as the upstream sent them when a response step changed
        # them (`Proxy.OriginalResponse`), so the preview does not run on top
        # of the pipelines' own effect; otherwise the recorded headers, which
        # then are the original.
        headers =
          OriginalResponse.headers_of_exchange(exchange) ||
            Map.get(exchange, :response_headers) || %{}

        before = %{status: status, headers: headers}

        {after_response, [outcomes]} =
          Runner.run_response([prepared], Map.put(before, :body, <<>>))

        %{
          before: before,
          after: Map.take(after_response, [:status, :headers]),
          outcomes: outcomes
        }
    end
  end

  # -- bodies ---------------------------------------------------------------

  # The recorded content type rides along so the editor can diff the body
  # as JSON or text (`ResponseDiffer.diff_bodies/3`).
  defp with_content_type(%{before: _} = result, content_type),
    do: Map.put(result, :content_type, content_type)

  defp with_content_type(result, _content_type), do: result

  defp body_options(tenant_id, opts) do
    %{
      enabled?:
        Keyword.get_lazy(opts, :body_transformations_enabled, fn ->
          Settings.body_transformations_enabled?(tenant_id)
        end),
      cap:
        Keyword.get_lazy(opts, :body_cap, fn ->
          case tenant_id && Settings.get_body_inspect_max_bytes(tenant_id) do
            n when is_integer(n) and n > 0 -> n
            _ -> BodyStorage.inline_threshold()
          end
        end)
    }
  end

  defp body(prepared, phase, stored, opts) do
    cond do
      not Runner.needs_phase?([prepared], phase) -> nil
      not opts.enabled? -> {:skipped, "body transformations are off for this tenant"}
      true -> run_body(prepared, phase, stored, opts.cap)
    end
  end

  defp run_body(_prepared, _phase, {:error, reason}, _cap), do: {:skipped, reason}

  defp run_body(_prepared, _phase, {:ok, body}, cap) when byte_size(body) > cap,
    do: {:skipped, "the recorded body is over the #{cap}-byte cap"}

  defp run_body(prepared, phase, {:ok, body}, cap) do
    case Runner.run_body([prepared], phase, body) do
      {new_body, _outcomes} when byte_size(new_body) > cap ->
        {:skipped, "the rewritten body would be over the #{cap}-byte cap"}

      {new_body, [outcomes]} ->
        %{before: body, after: new_body, outcomes: outcomes}
    end
  end

  # The body as recorded, decoded: inline text, or the stored file. A body
  # stored still content-encoded cannot be previewed without decoding it the
  # way the codec would, so it is reported rather than guessed at.
  defp stored_body(exchange, side) do
    {text, file, decompressed, headers} =
      case side do
        :request ->
          {Map.get(exchange, :request_text_body), Map.get(exchange, :request_body_file_path),
           Map.get(exchange, :request_body_decompressed), Map.get(exchange, :request_headers)}

        :response ->
          {Map.get(exchange, :response_text_body), Map.get(exchange, :response_body_file_path),
           Map.get(exchange, :response_body_decompressed), Map.get(exchange, :response_headers)}
      end

    cond do
      encoded?(headers) and decompressed != true ->
        {:error, "the recorded body is stored compressed"}

      is_binary(text) ->
        {:ok, text}

      is_binary(file) ->
        read_file(file)

      true ->
        {:error, "the exchange has no recorded body"}
    end
  end

  defp read_file(file) do
    case BodyStorage.retrieve_body(%{storage_type: :file, file_path: file}) do
      {:ok, body} ->
        {:ok, body}

      {:error, reason} ->
        Logger.warning("Preview: body file #{file} could not be read: #{inspect(reason)}")
        {:error, "the recorded body file could not be read"}
    end
  end

  defp encoded?(headers) when is_map(headers) do
    Enum.any?(headers, fn {name, value} ->
      String.downcase(to_string(name)) == "content-encoding" and
        String.downcase(String.trim(to_string(value))) not in ["", "identity"]
    end)
  end

  defp encoded?(_headers), do: false

  # -- masking --------------------------------------------------------------

  defp mask_request(view, scope) do
    %{
      view
      | headers: DataMasker.mask_headers(view.headers, scope),
        url: mask_url(view.url, scope)
    }
  end

  defp mask_response(view, scope),
    do: %{view | headers: DataMasker.mask_headers(view.headers, scope)}

  defp mask_url(url, scope) do
    case URI.parse(url) do
      %URI{query: query} = uri when is_binary(query) and query != "" ->
        masked =
          query |> decode_query() |> DataMasker.mask_query_params(scope) |> URI.encode_query()

        URI.to_string(%{uri | query: masked})

      _ ->
        url
    end
  end
end
