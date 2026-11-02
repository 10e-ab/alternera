defmodule AlterneraProxyWeb.Components.ExchangeChanges do
  @moduledoc """
  What the pipelines changed on a recorded exchange, for the Pipeline
  Executions modal: the request and the response before and after, drawn
  with the pipeline editor's preview components (`BeforeAfterComponents`).

  It is the net effect of every pipeline that ran on the exchange, read from
  what was recorded, never re-run:

    * **request head** — the head as the client sent it
      (`http_exchanges.original_request`, kept only when a pipeline changed
      it) against the head as forwarded. The exchange records the forwarded
      `method` and `request_headers`, but its `url` and `Host` header keep
      the client's identity on purpose (the codecs record, and mocks match,
      the address the client asked for). Where it was sent is recorded
      apart: `forwarded_url` and `forwarded_host` (`Proxy.ForwardedTarget`),
      set when a pipeline moved the request; with `forwarded_url` the
      forwarded `Host` is `forwarded_host`, or the recorded one when that is
      nil. An exchange recorded before those columns falls back: the
      forwarded URL is the last execution's `transformed_url` in cascade
      order, and the forwarded `Host` that URL's authority when the URL
      moved. Such an exchange with no executions (not written yet, or a
      compiled version that does not record them) takes the scheme, host
      and port from the upstream connection it was sent on
      (`outbound_connection_id`), with the path and query as recorded; a
      reverse-proxied one, whose connection dials the site's upstream
      whatever the pipelines did, or one without a connection, reports the
      forwarded URL as not recorded. Without an original head, the
      executions' `original_url` / `transformed_url` still give the URL;
    * **response headers** — the headers as the upstream sent them
      (`http_exchanges.original_response`, kept only when a response step
      changed them) against the headers as returned (`response_headers`).
      An exchange recorded before that column has only the returned head;
      its rows then come from the header transformations the steps'
      response phase applied (`summary.steps[].response`), with the value
      as returned. The framing headers the proxy writes itself
      (`Connection`, `Keep-Alive`, `Content-Length`, `Transfer-Encoding`)
      are left out: no step sets them;
    * **who answered** — when the response is not the upstream's as it
      came back, a line above its diff says who made it: a response
      cache's hit, a pipeline's own answer or a mock's in its place
      (`http_exchanges.answered_by`, the step from the executions' stop), or
      the proxy's error answer to
      a pipeline failure nothing answered (an error stop on the executions,
      the exchange answered rather than cut off). Such a response counts as
      changed even with no header or body row: no upstream sent it;
    * **bodies** — the body as sent (the exchange's own body columns, read
      by `Proxy.RecordedBody`) against the body after the pipelines
      (`rewritten_bodies`, `Proxy.RewrittenBodies`). A body the pipelines
      rewrote but whose before or after was not kept (recorded in part,
      stored compressed, a storage failure, an exchange recorded before
      bodies were kept) is reported as such, with the rewritten body alone.

  Every value goes through the shared masking code the pipeline editor's
  preview uses (`AlterneraProxy.DataMasker.shown_headers/3`, `shown_url/3`,
  `shown_body/3`): redacted by the tenant's redaction lists (a no-op on
  what the recording already redacted, but not on a forwarded URL taken
  from an execution or a rewritten body) and masked by its mask lists, for
  every viewer: the monitor and the search page keep a row only in its
  masked form, and a viewer `AlterneraProxy.MaskingAccess.unmasked?/2`
  allows reveals one value at a time with a peek
  (`AlterneraProxyWeb.Live.Shared.MaskingReveal`), which this panel does not
  offer. The answer is cached with the row, so an unmasked one would
  outlive the viewer's permission. What changed is judged on the values
  before masking (`DataMasker.changed_keys/2`), so a masked value a
  pipeline replaced reads as the mask token on both sides and as changed.
  """
  use Phoenix.Component

  require Ash.Query
  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Pipelines.DeletedNames
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Proxy.OriginalRequest
  alias AlterneraProxy.Proxy.OriginalResponse
  alias AlterneraProxy.Proxy.OutboundConnection
  alias AlterneraProxy.Proxy.RecordedBody
  alias AlterneraProxy.Proxy.RewrittenBodies
  alias AlterneraProxyWeb.Components.BeforeAfterComponents

  @type body_change ::
          nil
          | :unchanged
          | {:diff, %{before: binary(), after: binary(), content_type: String.t() | nil}}
          | {:after_only, binary(), String.t() | nil, String.t()}
          | {:not_shown, String.t()}
          | {:failed, String.t() | nil}
          | {:skipped, [String.t()]}

  @typedoc """
  Where the forwarded URL of a request head diff comes from: the
  exchange's `forwarded_url` (`:forwarded`), the last pipeline execution
  (`:executions`), the exchange's own `url` when it is not the client's
  (`:recorded`), the upstream connection the request was sent on
  (`:connection`, scheme, host and port only), or nowhere (`:unknown`).
  """
  @type url_source :: :forwarded | :executions | :recorded | :connection | :unknown

  @type t :: %{
          required(:state) => :ok | :gone | :error,
          required(:pipeline_count) => non_neg_integer(),
          optional(:skipped_entries) => non_neg_integer(),
          optional(:request) => map(),
          optional(:response) => map(),
          optional(:provisional?) => boolean()
        }

  @doc """
  The changes for the Pipeline Executions modal from what
  `AlterneraProxy.Pipelines.ExchangeExecutions.load/3` read: `build/4` on the
  exchange, masked by the tenant's lists, or `%{state: :gone}` /
  `%{state: :error}` when it is no longer stored or could not be read.
  """
  @spec from_read(ExchangeExecutions.exchange_read(), [map()], term(), String.t()) :: t()
  def from_read(exchange, executions, _user, _tenant_id) when exchange in [:gone, :error],
    do: unread(exchange, executions)

  def from_read(exchange, executions, user, tenant_id),
    do: build(exchange, executions, tenant_id, actor: user)

  defp unread(state, executions) do
    %{
      state: state,
      pipeline_count: length(executions),
      skipped_entries: skipped_entry_count(executions)
    }
  end

  @doc """
  How many entries of the executions' steps their plugins could not use
  (`skipped_entries` on a step, `AlterneraProxy.Plugin.load/1`): the step
  ran without them. The steps list each one (`PipelineExecutionComponents.step_outcomes/1`);
  an expanded exchange, which lists no steps, says how many there were.
  """
  @spec skipped_entry_count([map()]) :: non_neg_integer()
  def skipped_entry_count(executions) do
    executions
    |> Enum.flat_map(&steps/1)
    |> Enum.map(&(&1 |> detail(:skipped_entries) |> List.wrap() |> length()))
    |> Enum.sum()
  end

  @doc """
  The changes on `exchange` from its pipeline `executions`, masked under
  `scope` (a `t:AlterneraProxy.DataMasker.scope/0`). The monitor, the search
  page and the Executions tab always pass the tenant id, never `:unmasked`
  (see the moduledoc).

  `executions` may be empty: the request head, the response headers and the
  bodies come from the exchange itself (`original_request`,
  `original_response`, `rewritten_bodies`); the executions add the steps'
  outcomes, the forwarded URL, the URL of an exchange without
  `original_request` and the response-header rows of one without
  `original_response`.

  `opts`:

    * `:actor` — reads the upstream connection the request was sent on, as
      this actor in the exchange's tenant, when `executions` is empty and
      the forwarded URL has no other source (see the moduledoc). Without
      it the forwarded URL of such an exchange is reported as not recorded.
  """
  @spec build(map(), [map()], :unmasked | String.t() | nil, keyword()) :: t()
  def build(exchange, executions, scope, opts \\ []) do
    executions = ExchangeExecutions.in_chain_order(executions)

    # The tenant whose redaction applies, and the masking scope.
    shown = %{
      tenant_id: Map.get(exchange, :tenant_id) || if(is_binary(scope), do: scope),
      scope: scope
    }

    %{
      state: :ok,
      pipeline_count: length(executions),
      skipped_entries: skipped_entry_count(executions),
      request: request_changes(exchange, executions, shown, opts),
      response: response_changes(exchange, executions, shown)
    }
  end

  # -- the request ------------------------------------------------------------

  defp request_changes(exchange, executions, shown, opts) do
    {head, head_changed} =
      case OriginalRequest.of_exchange(exchange) do
        %{} = original ->
          original = %{original | method: upcase(original.method)}
          {forwarded, url_source} = forwarded_head(exchange, original, executions, opts)

          {{:diff, shown_head(original, shown), shown_head(forwarded, shown), url_source},
           head_changed(original, forwarded)}

        nil ->
          case url_change(executions) do
            {before, after_url} ->
              {{:url_only, DataMasker.shown_url(before, shown.tenant_id, shown.scope),
                DataMasker.shown_url(after_url, shown.tenant_id, shown.scope)},
               %{method: false, url: true, headers: []}}

            nil ->
              {:unchanged, nil}
          end
      end

    %{
      head: head,
      head_changed: head_changed,
      head_step_applied?: request_head_step_applied?(executions),
      body: body_change(exchange, :request, executions, shown)
    }
  end

  # What changed between the two heads, judged before masking. An unknown
  # forwarded URL is no change of its own.
  defp head_changed(before, after_head) do
    %{
      method: before.method != after_head.method,
      url: not is_nil(after_head.url) and before.url != after_head.url,
      headers: DataMasker.changed_keys(before.headers || %{}, after_head.headers || %{})
    }
  end

  # The head as forwarded: the recorded method and headers, with the URL
  # (and the Host it implies) the request was actually sent to. The recorded
  # `url` and `Host` are the client's (see the moduledoc).
  defp forwarded_head(exchange, original, executions, opts) do
    recorded_url = Map.get(exchange, :url)

    recorded = %{
      method: upcase(Map.get(exchange, :method)),
      url: recorded_url,
      headers: Map.get(exchange, :request_headers) || %{}
    }

    case forwarded_url(exchange, original, executions, opts) do
      {url, source} ->
        url = if same_target?(url, recorded_url), do: recorded_url, else: url

        headers =
          case {Map.get(exchange, :forwarded_host), source} do
            # Recorded where it went: the Host sent, or the recorded
            # (client's) one when the recording kept none.
            {host, _source} when is_binary(host) ->
              put_host(recorded.headers, host)

            {nil, :forwarded} ->
              recorded.headers

            {nil, _source} ->
              forwarded_host(
                recorded.headers,
                original.headers,
                original.url || recorded_url,
                url
              )
          end

        {%{recorded | url: url, headers: headers}, source}

      nil ->
        {%{recorded | url: nil}, :unknown}
    end
  end

  # The URL the exchange records it was sent to; else, for an exchange
  # recorded before `forwarded_url` or one no pipeline moved, the last
  # execution's output; else a recorded URL that is not the client's, which
  # can only be the forwarded one; else the upstream connection's address.
  defp forwarded_url(exchange, original, executions, opts) do
    recorded_url = Map.get(exchange, :url)

    case Map.get(exchange, :forwarded_url) do
      url when is_binary(url) and url != "" ->
        {url, :forwarded}

      _ ->
        case executions |> List.last() |> then(&(&1 && Map.get(&1, :transformed_url))) do
          url when is_binary(url) ->
            {url, :executions}

          _ ->
            if is_binary(recorded_url) and is_binary(original.url) and
                 not same_target?(recorded_url, original.url),
               do: {recorded_url, :recorded},
               else: dialed_url(exchange, Keyword.get(opts, :actor))
        end
    end
  end

  # The recorded Host replaced by the one sent, under the name it was
  # recorded with (never another case); added as `host` when none was.
  defp put_host(headers, host) do
    case find_header(headers, "host") do
      {name, _value} -> Map.put(headers, name, host)
      nil -> Map.put(headers, "host", host)
    end
  end

  # The scheme, host and port of the upstream connection the request was
  # sent on, with the recorded path and query. A reverse-proxied exchange
  # is left out: its connection dials the site's upstream, which is no
  # pipeline's doing.
  defp dialed_url(_exchange, nil), do: nil

  defp dialed_url(exchange, actor) do
    connection_id = Map.get(exchange, :outbound_connection_id)
    tenant_id = Map.get(exchange, :tenant_id)

    if is_binary(connection_id) and is_binary(tenant_id) and
         is_nil(Map.get(exchange, :reverse_site_id)) do
      case read_connection(connection_id, actor, tenant_id) do
        %{host: host, port: port, connection_type: type} when is_binary(host) ->
          scheme = if String.starts_with?(to_string(type), "https"), do: "https", else: "http"
          uri = URI.parse(Map.get(exchange, :url) || "")

          path =
            (uri.path || "/") <> if(uri.query in [nil, ""], do: "", else: "?" <> uri.query)

          {"#{scheme}://#{authority_host(host)}:#{port}#{path}", :connection}

        _ ->
          nil
      end
    end
  end

  defp read_connection(connection_id, actor, tenant_id) do
    OutboundConnection
    |> Ash.Query.filter(id == ^connection_id)
    |> Ash.Query.select([:id, :tenant_id, :host, :port, :connection_type])
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, connection} ->
        connection

      {:error, error} ->
        Logger.error(
          "Pipeline changes: failed to read outbound connection #{connection_id}: " <>
            inspect(error)
        )

        nil
    end
  end

  # The Host the forwarded URL implies, when the URL moved to another
  # authority and the recorded Host is still the client's. A `rewrite_host`
  # sets Host to its target; the recording keeps the client's.
  defp forwarded_host(headers, original_headers, before_url, after_url) do
    with false <- authority(before_url) == authority(after_url),
         {name, value} <- find_header(headers, "host"),
         {_name, ^value} <- find_header(original_headers, "host"),
         %URI{host: host} = uri when is_binary(host) <- URI.parse(after_url) do
      Map.put(headers, name, authority_value(uri))
    else
      _ -> headers
    end
  end

  defp find_header(headers, wanted) when is_map(headers) do
    Enum.find(headers, fn {name, _value} -> String.downcase(to_string(name)) == wanted end)
  end

  defp find_header(_headers, _wanted), do: nil

  # Scheme, host and port, with the scheme's default port filled in.
  defp authority(url) when is_binary(url) do
    uri = URI.parse(url)
    {uri.scheme && String.downcase(uri.scheme), uri.host && String.downcase(uri.host), uri.port}
  end

  defp authority(_url), do: nil

  # The same scheme, host, port, path and query: `https://h/p` and
  # `https://h:443/p` are one target.
  defp same_target?(url, other) when is_binary(url) and is_binary(other) do
    {uri, other_uri} = {URI.parse(url), URI.parse(other)}

    authority(url) == authority(other) and (uri.path || "/") == (other_uri.path || "/") and
      (uri.query || "") == (other_uri.query || "")
  end

  defp same_target?(_url, _other), do: false

  # A Host value, port elided when it is the scheme's default.
  defp authority_value(%URI{host: host, port: port, scheme: scheme}) do
    if port in [nil, URI.default_port(scheme || "http")],
      do: authority_host(host),
      else: "#{authority_host(host)}:#{port}"
  end

  defp authority_host(host) do
    if String.contains?(host, ":") and not String.starts_with?(host, "["),
      do: "[#{host}]",
      else: host
  end

  defp upcase(nil), do: nil
  defp upcase(method), do: method |> to_string() |> String.upcase()

  defp shown_head(head, shown) do
    %{
      head
      | headers: DataMasker.shown_headers(head.headers || %{}, shown.tenant_id, shown.scope),
        url: head.url && DataMasker.shown_url(head.url, shown.tenant_id, shown.scope)
    }
  end

  # The executions' URLs are the cascade's input and output, the same on
  # every execution of the exchange.
  defp url_change(executions) do
    Enum.find_value(executions, fn execution ->
      before = Map.get(execution, :original_url)
      after_url = Map.get(execution, :transformed_url)

      if is_binary(before) and is_binary(after_url) and before != after_url,
        do: {before, after_url}
    end)
  end

  # A request Rewrite step that applied a transformation. A response Rewrite
  # step does not run in the request phase, so its request outcome is
  # never `applied`.
  defp request_head_step_applied?(executions) do
    executions
    |> Enum.flat_map(&steps/1)
    |> Enum.any?(fn step ->
      to_string(detail(step, :plugin)) == "rewrite" and
        to_string(detail(step, :outcome)) == "applied" and
        step |> detail(:summary) |> transformations() |> Enum.any?()
    end)
  end

  # -- the response -------------------------------------------------------------

  defp response_changes(exchange, executions, shown) do
    case Map.get(exchange, :status_code) do
      nil ->
        %{recorded?: false}

      _status ->
        recorded = Map.get(exchange, :response_headers) || %{}
        returned = DataMasker.shown_headers(recorded, shown.tenant_id, shown.scope)

        {header_rows, original_kept?} =
          case OriginalResponse.headers_of_exchange(exchange) do
            %{} = original ->
              rows =
                original
                |> DataMasker.shown_headers(shown.tenant_id, shown.scope)
                |> BeforeAfterComponents.header_rows(
                  returned,
                  DataMasker.changed_keys(original, recorded)
                )
                |> Enum.reject(&framing_header?(&1.name))

              {if(Enum.all?(rows, &(&1.status == :same)), do: [], else: rows), true}

            nil ->
              rows =
                returned
                |> response_header_rows(executions)
                |> Enum.reject(&framing_header?(&1.name))

              {rows, false}
          end

        %{
          recorded?: true,
          answered: answered(exchange, executions),
          header_rows: header_rows,
          original_kept?: original_kept?,
          body: body_change(exchange, :response, executions, shown)
        }
    end
  end

  # Who made the response the client got when it is not the upstream's as
  # it came back, or nil: a response cache's hit (`answered_by: "cache"`),
  # a pipeline's own answer, a Respond or an On error that answered
  # (`answered_by: "pipeline"`, the step from the executions' stop), or the
  # proxy's error answer to a pipeline failure nothing answered (an error
  # stop, with the exchange answered rather than cut off: a failure after
  # the response head closed the connection or reset the stream, and its
  # termination says so). Without it the panel would read "No changes" for
  # a response no upstream sent.
  defp answered(exchange, executions) do
    stop = stop(executions)

    case Map.get(exchange, :answered_by) do
      "cache" ->
        %{by: :cache}

      "pipeline" ->
        answered_by = detail(stop, :answered_by) || %{}
        pipeline_id = detail(answered_by, :pipeline_id)

        %{
          by: :pipeline,
          pipeline: pipeline_name(executions, pipeline_id),
          step_id: detail(answered_by, :step_id),
          upstream: Map.get(exchange, :upstream)
        }

      # A mock with `answer_over_pipeline` on, in place of a pipeline's
      # answer (spec 067 FR-061).
      "mock" ->
        replaced = detail(stop, :replaced_answer_of) || %{}

        %{
          by: :mock,
          pipeline: pipeline_name(executions, detail(replaced, :pipeline_id)),
          step_id: detail(replaced, :step_id)
        }

      _none ->
        error_answer(exchange, detail(stop, :error))
    end
  end

  defp error_answer(exchange, %{} = error) do
    if is_nil(Map.get(exchange, :termination)) and is_integer(Map.get(exchange, :status_code)) do
      step = detail(error, :step) || %{}

      %{
        by: :error_answer,
        status: exchange.status_code,
        type: detail(error, :type),
        step_id: detail(error, :step_id),
        pipeline: detail(step, :pipeline_name)
      }
    end
  end

  defp error_answer(_exchange, _error), do: nil

  # The stop the executions recorded (`Pipelines.StepOutcomes.record_stop/2`):
  # each execution of the exchange carries the same one.
  defp stop(executions) do
    Enum.find_value(executions, %{}, fn execution ->
      summary = Map.get(execution, :summary) || %{}
      if detail(summary, :answered_by) || detail(summary, :error), do: summary
    end)
  end

  # The pipeline's name when its execution carries the pipeline loaded, or
  # the name it last had when it was deleted since (`DeletedNames`); else
  # nil.
  defp pipeline_name(_executions, nil), do: nil

  defp pipeline_name(executions, pipeline_id) do
    Enum.find_value(executions, fn execution ->
      if Map.get(execution, :pipeline_id) == pipeline_id do
        case Map.get(execution, :pipeline) do
          %{name: name} when is_binary(name) -> name
          _ -> DeletedNames.deleted_name(execution)
        end
      end
    end)
  end

  # The headers the proxy writes for the connection and the body's framing,
  # never a step: a step may not set `Content-Length` or
  # `Transfer-Encoding`, and the codec writes `Connection` and `Keep-Alive`.
  # On a pipeline's own answer they read as added, and on a rewritten body
  # `Content-Length` as changed, which no pipeline did; they are left out.
  @framing_headers ~w(connection keep-alive content-length transfer-encoding)

  defp framing_header?(name), do: String.downcase(to_string(name)) in @framing_headers

  # What the steps' response phase did to each header, last step wins, as
  # rows for `BeforeAfterComponents.header_diff/1`. The value is the one
  # returned; the one before is not recorded (`old: nil`). A transformation
  # the returned head does not bear out (a modify of a header that was not
  # there, a removal a later step undid) has no row.
  defp response_header_rows(returned, executions) do
    returned_by_name =
      Map.new(returned, fn {name, value} -> {String.downcase(to_string(name)), {name, value}} end)

    executions
    |> Enum.flat_map(&steps/1)
    |> Enum.flat_map(fn step ->
      response = detail(step, :response)

      if is_map(response) and to_string(detail(response, :outcome)) == "applied",
        do: response |> detail(:summary) |> transformations() |> Enum.filter(&headers?/1),
        else: []
    end)
    |> Enum.reduce(%{}, &fold_header_ops/2)
    |> Enum.sort_by(fn {name, _op} -> name end)
    |> Enum.flat_map(fn {name, op} ->
      case {op, Map.get(returned_by_name, name)} do
        {{:set, _}, {recorded, value}} ->
          [%{name: to_string(recorded), status: :set, old: nil, new: format(value)}]

        {{:modify, _}, {recorded, value}} ->
          [%{name: to_string(recorded), status: :changed, old: nil, new: format(value)}]

        {{:removed, original}, nil} ->
          [%{name: original, status: :removed, old: nil, new: nil}]

        _ ->
          []
      end
    end)
  end

  defp fold_header_ops(transformation, acc) do
    acc =
      Enum.reduce(header_map(transformation, :add) ++ header_map(transformation, :set), acc, fn
        name, acc -> Map.put(acc, String.downcase(name), {:set, name})
      end)

    acc =
      Enum.reduce(header_list(transformation, :remove), acc, fn name, acc ->
        Map.put(acc, String.downcase(name), {:removed, name})
      end)

    Enum.reduce(header_map(transformation, :modify), acc, fn name, acc ->
      Map.update(acc, String.downcase(name), {:modify, name}, fn
        {:set, _} = set -> set
        _ -> {:modify, name}
      end)
    end)
  end

  defp header_map(transformation, key) do
    case detail(transformation, key) do
      %{} = map -> map |> Map.keys() |> Enum.map(&to_string/1)
      _ -> []
    end
  end

  defp header_list(transformation, key) do
    case detail(transformation, key) do
      names when is_list(names) -> Enum.map(names, &to_string/1)
      name when is_binary(name) -> [name]
      _ -> []
    end
  end

  defp format(value), do: BeforeAfterComponents.format_value(value)

  # -- bodies -------------------------------------------------------------------

  defp body_change(exchange, side, executions, shown) do
    case RewrittenBodies.read(exchange, side) do
      {:ok, after_body, content_type} ->
        content_type = content_type || Map.get(exchange, :"#{side}_content_type")

        case recorded_body(exchange, side) do
          {:ok, before} ->
            {:diff,
             %{
               before: DataMasker.shown_body(before, shown.tenant_id, shown.scope),
               after: DataMasker.shown_body(after_body, shown.tenant_id, shown.scope),
               content_type: content_type,
               changed?: before != after_body
             }}

          {:error, reason} ->
            {:after_only, DataMasker.shown_body(after_body, shown.tenant_id, shown.scope),
             content_type, reason}
        end

      # Kept only in part (its host is not on the tenant's large-payload
      # file storage list): the starts are diffed, and the view says so.
      {:error, :truncated} ->
        partial_body_change(exchange, side, shown)

      {:error, reason} ->
        {:not_shown,
         "the body after the pipelines could not be read (#{RewrittenBodies.error_text(reason)})"}

      :none ->
        body_outcome_change(body_outcomes(executions, side))
    end
  end

  # The start of the body after the pipelines against the start of the
  # recorded one (or all of it, when it was kept whole). Each start is the
  # first 64 KB of its own body, and a rewrite that grew or shrank the body
  # moves where the cut falls, so the end of the diff marks the cuts, not a
  # change; `partial?` puts that under the diff.
  defp partial_body_change(exchange, side, shown) do
    {:ok, after_start, content_type, true} = RewrittenBodies.read_shown(exchange, side)
    content_type = content_type || Map.get(exchange, :"#{side}_content_type")

    case recorded_start(exchange, side) do
      {:ok, before} ->
        {:diff,
         %{
           before:
             before
             |> complete_json_start()
             |> DataMasker.shown_body(shown.tenant_id, shown.scope),
           after:
             after_start
             |> complete_json_start()
             |> DataMasker.shown_body(shown.tenant_id, shown.scope),
           content_type: content_type,
           changed?: true,
           partial?: true,
           cut_because: RewrittenBodies.truncation_text(exchange, side)
         }}

      {:error, reason} ->
        {:after_only, DataMasker.shown_body(after_start, shown.tenant_id, shown.scope),
         content_type, reason}
    end
  end

  @doc false
  # The start of a JSON array or object cut mid-element, cut back to its last
  # complete element and closed, so it is valid JSON again: the diff
  # pretty-prints it and pairs its elements line by line, where the cut text
  # was one line. A body that ends where its outermost value does (one kept
  # whole), anything else, or a start with no complete element, is returned
  # as it is.
  @spec complete_json_start(binary()) :: binary()
  def complete_json_start(<<open, _::binary>> = start) when open in [?[, ?{] do
    case last_top_level_comma(start, 0, 0, false, false, nil) do
      {at, depth} when is_integer(at) and depth > 0 ->
        binary_part(start, 0, at) <> if(open == ?[, do: "]", else: "}")

      _complete_or_no_element ->
        start
    end
  end

  def complete_json_start(start), do: start

  # The offset of the last comma between two elements of the outermost
  # array or object, skipping strings and their escapes, and the depth the
  # text ends at (0 when the outermost value is closed).
  defp last_top_level_comma(<<>>, _at, depth, _string?, _escape?, last), do: {last, depth}

  defp last_top_level_comma(<<_c, rest::binary>>, at, depth, true, true, last),
    do: last_top_level_comma(rest, at + 1, depth, true, false, last)

  defp last_top_level_comma(<<?\\, rest::binary>>, at, depth, true, false, last),
    do: last_top_level_comma(rest, at + 1, depth, true, true, last)

  defp last_top_level_comma(<<?", rest::binary>>, at, depth, string?, false, last),
    do: last_top_level_comma(rest, at + 1, depth, not string?, false, last)

  defp last_top_level_comma(<<_c, rest::binary>>, at, depth, true, false, last),
    do: last_top_level_comma(rest, at + 1, depth, true, false, last)

  defp last_top_level_comma(<<c, rest::binary>>, at, depth, false, false, last)
       when c in [?[, ?{],
       do: last_top_level_comma(rest, at + 1, depth + 1, false, false, last)

  defp last_top_level_comma(<<c, rest::binary>>, at, depth, false, false, last)
       when c in [?], ?}],
       do: last_top_level_comma(rest, at + 1, depth - 1, false, false, last)

  defp last_top_level_comma(<<?,, rest::binary>>, at, 1, false, false, _last),
    do: last_top_level_comma(rest, at + 1, 1, false, false, at)

  defp last_top_level_comma(<<_c, rest::binary>>, at, depth, false, false, last),
    do: last_top_level_comma(rest, at + 1, depth, false, false, last)

  defp recorded_start(exchange, side) do
    if (Map.get(exchange, :"#{side}_body_size") || 0) == 0 do
      {:ok, ""}
    else
      case RecordedBody.read_start(exchange, side) do
        {:ok, body, _truncated?} ->
          {:ok, body}

        {:error, reason} ->
          {:error, "the body before the pipelines " <> RecordedBody.describe(reason)}
      end
    end
  end

  # Nothing kept as rewritten: what the body phases recorded says why.
  defp body_outcome_change([]), do: nil

  defp body_outcome_change(outcomes) do
    statuses = Enum.map(outcomes, & &1.status)

    cond do
      "failed" in statuses ->
        {:failed, outcomes |> Enum.find(&(&1.status == "failed")) |> Map.get(:error)}

      "applied" in statuses ->
        {:not_shown,
         "a pipeline rewrote this body, but the body after the pipelines was not kept with this exchange"}

      "skipped" in statuses ->
        {:skipped,
         outcomes
         |> Enum.filter(&(&1.status == "skipped"))
         |> Enum.map(& &1.reason)
         |> Enum.reject(&is_nil/1)
         |> Enum.uniq()}

      true ->
        :unchanged
    end
  end

  # What the body phases recorded for `side` on each execution: the
  # pipeline's `summary.body.<side>`, or a step's own body outcome.
  defp body_outcomes(executions, side) do
    Enum.flat_map(executions, fn execution ->
      pipeline_level =
        case execution |> summary_value(:body) |> side_value(side) do
          %{} = outcome -> [outcome]
          _ -> []
        end

      step_level =
        execution
        |> steps()
        |> Enum.map(&step_body_outcome(&1, side))
        |> Enum.reject(&is_nil/1)
        |> without_applied(pipeline_level)

      Enum.map(pipeline_level ++ step_level, fn outcome ->
        %{
          status: to_string(detail(outcome, :status) || detail(outcome, :outcome)),
          reason: detail(outcome, :reason),
          error: detail(outcome, :error)
        }
      end)
    end)
  end

  # A step that ran in the body phase is `applied` whatever it did to the
  # body (a Request may only read it). The pipeline's outcome says what
  # became of the body: `unchanged`, and no step of it rewrote anything.
  defp without_applied(step_level, [outcome]) do
    if to_string(detail(outcome, :status)) == "unchanged",
      do:
        Enum.reject(
          step_level,
          &(to_string(detail(&1, :status) || detail(&1, :outcome)) == "applied")
        ),
      else: step_level
  end

  defp without_applied(step_level, []), do: step_level

  @doc false
  # A step's own body outcome on `side`, when the recording keeps one: the
  # `<side>_body` phase entry, or `body.<side>`.
  def step_body_outcome(step, side) when is_map(step) do
    case detail(step, :"#{side}_body") do
      %{} = outcome -> outcome
      _ -> step |> detail(:body) |> side_value(side)
    end
  end

  def step_body_outcome(_step, _side), do: nil

  defp side_value(%{} = map, side) do
    case detail(map, side) do
      %{} = value -> value
      _ -> nil
    end
  end

  defp side_value(_value, _side), do: nil

  # The body as the client or the upstream sent it, in full
  # (`Proxy.RecordedBody`), or why not. An exchange that sent no body is
  # compared against an empty one.
  defp recorded_body(exchange, side) do
    if (Map.get(exchange, :"#{side}_body_size") || 0) == 0 do
      {:ok, ""}
    else
      case RecordedBody.read(exchange, side) do
        {:ok, body} ->
          {:ok, body}

        {:error, reason} ->
          {:error, "the body before the pipelines " <> RecordedBody.describe(reason)}
      end
    end
  end

  # -- execution data -------------------------------------------------------------

  defp steps(execution) do
    case summary_value(execution, :steps) do
      steps when is_list(steps) -> Enum.filter(steps, &is_map/1)
      _ -> []
    end
  end

  defp summary_value(execution, key) do
    case Map.get(execution, :summary) do
      %{} = summary -> detail(summary, key)
      _ -> nil
    end
  end

  # A Rewrite step records its `rewrites`; an execution recorded before the
  # Rewrite plugin holds `transformations`.
  defp transformations(%{} = summary) do
    case detail(summary, :rewrites) || detail(summary, :transformations) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp transformations(_summary), do: []

  defp headers?(transformation), do: to_string(detail(transformation, :type)) == "headers"

  defp detail(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp detail(_map, _key), do: nil

  # -- rendering ------------------------------------------------------------------

  @doc """
  The Changes view: a heading naming how many pipelines it covers, then the
  request and the response (side by side from `lg`, stacked again from `xl`
  where the modal puts the view in a column of its own). `stacked` keeps
  them one above the other at every width, for a view drawn in half a row
  (an expanded exchange's Response column).

  `heading` sets how the view is titled: `:section` (the default) is the
  underlined section heading of the modal and the Executions tab; `:plain`
  is a field label ("Changes:"), for a view drawn inside a collapsible
  group of an expanded exchange, whose group header is the section title.

  `full_bodies={false}` leaves out the full bodies behind a changed body's
  diff, for a view whose page shows them already (the expanded exchange's
  After/Before pipelines switch).
  """
  attr :id, :string, default: "pipeline-changes"
  attr :changes, :map, required: true
  attr :stacked, :boolean, default: false
  attr :heading, :atom, default: :section, values: [:section, :plain]
  attr :full_bodies, :boolean, default: true

  def changes(assigns) do
    ~H"""
    <section id={@id} data-state={@changes.state} class="space-y-4">
      <div>
        <h2
          :if={@heading == :section}
          class="inline-block font-semibold text-gray-900 dark:text-white border-b pb-2"
        >
          Changes on this exchange<span
            :if={@changes.pipeline_count > 1}
            id={"#{@id}-scope"}
            class="ml-1 font-normal text-gray-600 dark:text-gray-300"
          >(all {@changes.pipeline_count} pipelines)</span>
        </h2>
        <span
          :if={@heading == :plain}
          id={"#{@id}-label"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Changes<span
            :if={@changes.pipeline_count > 1}
            id={"#{@id}-scope"}
            class="ml-1 font-normal text-gray-600 dark:text-gray-300"
          >(all {@changes.pipeline_count} pipelines)</span>:
        </span>
        <p class={[
          "text-xs text-gray-500 dark:text-gray-300",
          if(@heading == :section, do: "mt-2", else: "mt-1")
        ]}>
          <%= if @changes.pipeline_count > 1 do %>
            The net effect of every pipeline that ran, as recorded. Each pipeline's steps are listed with it.
          <% else %>
            What the pipeline changed, as recorded.
          <% end %>
        </p>
      </div>

      <p
        :if={@changes.state == :gone}
        id={"#{@id}-gone"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        The exchange is no longer stored, so its changes cannot be shown.
      </p>
      <p
        :if={@changes.state == :error}
        id={"#{@id}-error"}
        role="alert"
        class="text-sm text-red-600 dark:text-red-400"
      >
        Could not read the exchange.
      </p>

      <div
        :if={@changes.state == :ok}
        class={["grid grid-cols-1 gap-4", !@stacked && "lg:grid-cols-2 xl:grid-cols-1"]}
      >
        <.request_changes
          id={"#{@id}-request"}
          request={@changes.request}
          full_bodies={@full_bodies}
        />
        <.response_changes
          id={"#{@id}-response"}
          response={@changes.response}
          full_bodies={@full_bodies}
        />
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :request, :map, required: true
  attr :full_bodies, :boolean, default: true

  defp request_changes(assigns) do
    # What changed is judged before masking (`head_changed/2`); a masked
    # value a pipeline replaced shows the same mask token on both sides.
    changed = Map.get(assigns.request, :head_changed) || %{}

    {head_changed?, before, after_head, url_source} =
      case assigns.request.head do
        {:diff, before, after_head, url_source} ->
          # An unknown forwarded URL is no change of its own; the note says so.
          comparable =
            if is_nil(after_head.url), do: %{after_head | url: before.url}, else: after_head

          {before != comparable or changed_any?(changed), before, after_head, url_source}

        {:url_only, before, after_url} ->
          {before != after_url or changed_any?(changed), before, after_url, :executions}

        :unchanged ->
          {false, nil, nil, nil}
      end

    assigns =
      assigns
      |> assign(:head_changed?, head_changed?)
      |> assign(:before, before)
      |> assign(:after_head, after_head)
      |> assign(:url_source, url_source)
      |> assign(:changed, changed)
      |> assign(:changed?, head_changed? or body_changed?(assigns.request.body))

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Request</h5>

      <%= cond do %>
        <% match?({:diff, _, _, _}, @request.head) -> %>
          <BeforeAfterComponents.line_diff
            :if={@before.method != @after_head.method or @changed[:method] == true}
            id={"#{@id}-method"}
            label="Method"
            old={@before.method}
            new={@after_head.method}
            changed
          />
          <.url_diff
            :if={@after_head.url && (@before.url != @after_head.url or @changed[:url] == true)}
            id={"#{@id}-url"}
            old={@before.url}
            new={@after_head.url}
          />
          <p
            :if={@url_source == :connection}
            id={"#{@id}-url-from-connection"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            The forwarded address is the upstream connection's; whether a pipeline changed the path or query is not recorded for this exchange.
          </p>
          <p
            :if={@url_source == :unknown}
            id={"#{@id}-url-unknown"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            The URL the request was forwarded to is not recorded for this exchange: it keeps the URL and Host the client sent.
          </p>
          <BeforeAfterComponents.header_diff
            :if={@head_changed?}
            id={"#{@id}-headers"}
            old={@before.headers}
            new={@after_head.headers}
            changed={@changed[:headers] || []}
            only_changed
          />
        <% match?({:url_only, _, _}, @request.head) -> %>
          <.url_diff id={"#{@id}-url"} old={@before} new={@after_head} />
          <p id={"#{@id}-headers-not-kept"} class="text-xs text-gray-500 dark:text-gray-300">
            The request headers before the pipelines are not recorded for this exchange.
          </p>
        <% true -> %>
          <p
            :if={@request.head_step_applied?}
            id={"#{@id}-head-not-kept"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No change to the request head is recorded: the head before the pipelines is kept only when one changes it.
          </p>
      <% end %>

      <.body_section
        id={"#{@id}-body"}
        side={:request}
        label="Request body"
        body={@request.body}
        full_bodies={@full_bodies}
      />

      <p
        :if={not @changed? and @url_source != :unknown}
        id={"#{@id}-none"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        No changes
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :response, :map, required: true
  attr :full_bodies, :boolean, default: true

  defp response_changes(%{response: %{recorded?: false}} = assigns) do
    ~H"""
    <div id={@id} data-changed="false" class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Response</h5>
      <p id={"#{@id}-not-recorded"} class="text-xs text-gray-500 dark:text-gray-300">
        The exchange has no recorded response.
      </p>
    </div>
    """
  end

  defp response_changes(assigns) do
    answered = Map.get(assigns.response, :answered)

    assigns =
      assigns
      |> assign(:answered, answered)
      |> assign(
        :changed?,
        not is_nil(answered) or assigns.response.header_rows != [] or
          body_changed?(assigns.response.body)
      )

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Response</h5>

      <p
        :if={@answered}
        id={"#{@id}-answered"}
        data-answered-by={@answered.by}
        class="text-xs text-gray-700 dark:text-gray-200"
      >
        {answered_text(@answered)}
      </p>

      <div :if={@response.header_rows != []}>
        <BeforeAfterComponents.header_diff
          id={"#{@id}-headers"}
          rows={@response.header_rows}
          only_changed={@response.original_kept?}
        />
        <p
          :if={not @response.original_kept?}
          id={"#{@id}-headers-not-kept"}
          class="mt-1 text-xs text-gray-500 dark:text-gray-300"
        >
          This exchange was recorded as returned to the client; header values from before the pipelines are not kept.
        </p>
      </div>

      <.body_section
        id={"#{@id}-body"}
        side={:response}
        label="Response body"
        body={@response.body}
        full_bodies={@full_bodies}
      />

      <p :if={not @changed?} id={"#{@id}-none"} class="text-xs text-gray-500 dark:text-gray-300">
        No changes
      </p>
    </div>
    """
  end

  # The sentence above the response's diff saying who made it.
  defp answered_text(%{by: :cache}),
    do: "Answered from the response cache: the upstream was not called."

  defp answered_text(%{by: :pipeline} = answered) do
    upstream =
      case answered.upstream do
        "not_called" -> ", without calling the upstream"
        "replaced" -> ", in place of the upstream's response"
        _other -> ""
      end

    "Answered by #{step_name(answered)}#{upstream}."
  end

  defp answered_text(%{by: :mock} = answered),
    do: "Answered by a mock in place of #{step_name(answered)}, without calling the upstream."

  defp answered_text(%{by: :error_answer} = answered) do
    failure = if answered.type, do: " failed with #{answered.type}", else: " failed"

    "Answered by the proxy with the pipeline error answer (#{answered.status}): " <>
      "#{step_name(answered)}#{failure} and nothing answered it."
  end

  defp step_name(%{step_id: step_id, pipeline: pipeline}) when is_binary(step_id) do
    if is_binary(pipeline),
      do: "step #{step_id} of #{pipeline}",
      else: "step #{step_id}"
  end

  defp step_name(%{pipeline: pipeline}) when is_binary(pipeline), do: pipeline
  defp step_name(_answered), do: "a pipeline"

  attr :id, :string, required: true
  attr :old, :string, required: true
  attr :new, :string, required: true

  # The URL, and under it the parts that changed. Shown only when the URL
  # changed, which is judged before masking: one that differs only in a
  # masked query value shows the same text on both sides, as changed.
  defp url_diff(assigns) do
    assigns = assign(assigns, :parts, url_parts(assigns.old, assigns.new))

    ~H"""
    <div class="space-y-1">
      <BeforeAfterComponents.line_diff id={@id} label="URL" old={@old} new={@new} changed />
      <div :if={@parts != []} class="ml-3 space-y-1">
        <BeforeAfterComponents.line_diff
          :for={{label, old, new} <- @parts}
          id={"#{@id}-#{String.downcase(label)}"}
          label={label}
          old={old}
          new={new}
        />
      </div>
    </div>
    """
  end

  defp url_parts(old, new) do
    {old_uri, new_uri} = {URI.parse(old || ""), URI.parse(new || "")}

    [
      {"Scheme", old_uri.scheme, new_uri.scheme},
      {"Host", host_port(old_uri), host_port(new_uri)},
      {"Path", old_uri.path || "/", new_uri.path || "/"},
      {"Query", old_uri.query || "", new_uri.query || ""}
    ]
    |> Enum.reject(fn {_label, old, new} -> old == new end)
  end

  defp host_port(%URI{host: host, port: port, scheme: scheme}) do
    if port in [nil, URI.default_port(scheme || "http")],
      do: host,
      else: "#{host}:#{port}"
  end

  attr :id, :string, required: true
  attr :side, :atom, required: true
  attr :label, :string, required: true
  attr :body, :any, required: true
  attr :full_bodies, :boolean, default: true

  defp body_section(%{body: nil} = assigns), do: ~H""

  defp body_section(%{body: {:diff, _}} = assigns) do
    ~H"""
    <div>
      <BeforeAfterComponents.body_change
        id={@id}
        side={@side}
        label={@label}
        body={elem(@body, 1)}
        full_bodies={@full_bodies}
      />
      <p
        :if={Map.get(elem(@body, 1), :partial?, false)}
        id={"#{@id}-partial"}
        class="mt-1 text-xs text-amber-700 dark:text-amber-400"
      >
        Only the start of the body after the pipelines was kept ({Map.get(
          elem(@body, 1),
          :cut_because
        )}), so this compares what was kept: at most the first 64 KB of each body. A rewrite
        that changed the body's length moves where the cut falls, so the end of the diff
        marks the cuts, not a change.
      </p>
    </div>
    """
  end

  defp body_section(%{body: {:after_only, _, _, _}} = assigns) do
    {_, after_body, content_type, reason} = assigns.body

    assigns =
      assign(assigns, after_body: after_body, content_type: content_type, reason: reason)

    ~H"""
    <div id={@id} data-changed="true" class="space-y-1 text-xs">
      <h5 class={BeforeAfterComponents.heading_class()}>{@label}</h5>
      <p id={"#{@id}-no-diff"} class="text-amber-700 dark:text-amber-400">
        Rewritten. No diff: {@reason}.
      </p>
      <BeforeAfterComponents.body_pane
        id={"#{@id}-after"}
        side={@side}
        caption="After pipelines"
        body={@after_body}
        content_type={@content_type}
      />
    </div>
    """
  end

  defp body_section(assigns) do
    ~H"""
    <div id={@id} data-changed={to_string(body_changed?(@body))} class="space-y-1 text-xs">
      <h5 class={BeforeAfterComponents.heading_class()}>{@label}</h5>
      <%= case @body do %>
        <% :unchanged -> %>
          <p id={"#{@id}-unchanged"} class="text-gray-500 dark:text-gray-300">Unchanged</p>
        <% {:not_shown, reason} -> %>
          <p id={"#{@id}-not-shown"} class="text-amber-700 dark:text-amber-400">
            Not shown: {reason}.
          </p>
        <% {:failed, error} -> %>
          <p id={"#{@id}-failed"} class="text-red-700 dark:text-red-400 break-all">
            A body step failed{if error, do: ": #{error}"}.
          </p>
        <% {:skipped, reasons} -> %>
          <p id={"#{@id}-skipped"} class="text-amber-700 dark:text-amber-400">
            Not rewritten{if reasons != [], do: ": #{Enum.join(reasons, "; ")}"}.
          </p>
      <% end %>
    </div>
    """
  end

  defp body_changed?({:diff, %{before: before, after: after_body} = body}),
    do: Map.get(body, :changed?, before != after_body)

  defp body_changed?({:after_only, _, _, _}), do: true
  defp body_changed?({:not_shown, _}), do: true
  defp body_changed?(_body), do: false

  defp changed_any?(changed),
    do: changed[:method] == true or changed[:url] == true or (changed[:headers] || []) != []

  defp panel_class,
    do:
      "p-3 space-y-2 rounded-md border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900/40 min-w-0"
end
