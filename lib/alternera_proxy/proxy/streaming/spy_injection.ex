defmodule AlterneraProxy.Proxy.Streaming.SpyInjection do
  @moduledoc """
  Pure-function helpers for evaluating a spy's assertions against an upstream
  response and serializing the result into the `alternera-proxy-test-*` header
  lines that get injected into the response head.

  Used by:

    * `AlterneraProxy.Proxy.Streaming.H1PoolForwarder` (H1→H1 path) — splices
      result lines into the raw HTTP/1.1 head bytes before forwarding.
    * `AlterneraProxy.Proxy.Streaming.Bridge.H1ToH2Translator` (H1→H2 path) —
      appends result lines onto the decoded H1 header list before serializing
      the H1 response head built from the H2 :headers event.
    * `AlterneraProxy.Proxy.Streaming.H2HolderCodec` (H2 inbound path) — its
      own `inject_spy_result_headers/4` keeps the H2 wire-format injection;
      both paths share the assertion eval here so spy result semantics stay
      identical regardless of forwarding mode.

  All functions are stateless. The forwarder still owns telemetry +
  `Process.put`-based stashing of the result for `test_executions`
  persistence; this module only computes the headers + result triple.
  """

  require Logger

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Proxy.Interceptors.TestHook
  alias AlterneraProxy.Proxy.Streaming.InspectionBuffer

  @doc """
  Evaluate the spy's assertions against the response — the single shared
  evaluation path for the H1 pool forwarder, the H2 holder codec, and the
  H1→H2 bridge translator: same `TestExecutor` call, same `environment_id`
  threading, same crash fallback (a crashed evaluation reports `:failure`
  with the crash reason — never a false `:success`).

  `resp_headers_list` is a `[{name, value}]` list from either
  `H1Connection.recv_response_head/2` (H1) or `Bridge.HeaderTranslator.response_h2_to_h1/1`
  (bridge). Callers MUST prepend `{":status", Integer.to_string(status)}` so
  `status_code` assertions see the integer status — `recv_response_head` and
  the bridge both return status separately.

  `body_bin` is `<<>>` for spies that assert only on URL/headers and for the
  bridge MVP path (no body buffering yet); spies with response-body
  assertions on H1→H1 buffer via `recv_spy_buffered_body/6` and pass the real
  bytes here (or `<<>>` when the body exceeds the per-tenant cap).

  `body_bin` carries the WIRE bytes (transfer framing already stripped by
  the buffering path, `Content-Encoding` still applied). A compressed body
  is decompressed here via `decode_body_for_eval/3` so body assertions see
  the decoded text — the same view the request-side matchers get. A body
  that can't be decoded (unknown/multi coding, corrupt stream, decoded size
  over the per-tenant cap) evaluates against `<<>>` (partial eval, matching
  the buffer-overflow leg) rather than against compressed bytes.

  A spy on a request that carries credentials (`spy_info.redact_credentials`,
  stamped by `TestExecutor.execute_spy/3`) is evaluated the same way, but the
  results come back without the values that were compared — they go into
  response headers and the `test_executions` row from here.

  Returns `{spy_status, assertion_results}` where `spy_status` is
  `:success | :failure` and `assertion_results` is a map carrying the
  per-assertion outcomes plus `:evaluation_duration_us`.
  """
  @spec evaluate(map(), [{String.t(), String.t()}], non_neg_integer(), binary()) ::
          {:success | :failure, map()}
  def evaluate(spy_info, resp_headers_list, response_time_us, body_bin) do
    request = Map.get(spy_info, :pipeline_request) || %{}
    tenant_id = Map.get(spy_info, :tenant_id)
    body_bin = decode_body_for_eval(body_bin, resp_headers_list, tenant_id)
    response = build_response_for_spy(resp_headers_list, response_time_us, body_bin)

    test = %{
      id: Map.get(spy_info, :test_id),
      name: Map.get(spy_info, :test_name),
      assertions: Map.get(spy_info, :assertions),
      environment_id: Map.get(spy_info, :environment_id)
    }

    {status, assertion_results, evaluation_duration, _t, _req, _resp, _tid} =
      TestHook.evaluate_assertions_post_response(
        test,
        request,
        response,
        response_time_us,
        tenant_id,
        redact_credentials: carries_credentials?(spy_info)
      )

    results =
      case assertion_results do
        %{} = m -> Map.put(m, :evaluation_duration_us, evaluation_duration)
        other -> other
      end

    {status, results}
  rescue
    e ->
      credentials? = carries_credentials?(spy_info)

      Logger.error(
        "[SpyInjection] spy evaluation error: " <>
          TestHook.format_crash(e, __STACKTRACE__, credentials?)
      )

      # A crashed evaluation must not report success: the client would see
      # `alternera-proxy-test-result: success` (and a :success
      # test_executions row) for assertions that never ran. Report a
      # failure carrying the crash reason instead — it flows into the
      # `alternera-proxy-test-failure-reason` header and the persisted
      # assertion_results.
      crashed = %{
        assertions: [
          %{
            passed: false,
            reason: "spy evaluation crashed in the proxy: " <> Exception.message(e)
          }
        ]
      }

      # An exception message can quote the value it was raised over.
      if credentials? do
        {:failure, TestHook.redact_assertion_results(crashed)}
      else
        {:failure, crashed}
      end
  end

  @doc """
  Decode `body_bin` per the response's `Content-Encoding` so body
  assertions evaluate against the same decoded view the request-side
  matchers get (W7.1). Header-name lookup is case-insensitive (project
  convention — header keys are stored original-case).

  Decompression is bounded: it runs through `InspectionBuffer` (slice-fed,
  decoded-size cap = `body_cap(tenant_id)`), so a decompression bomb trips
  the cap instead of inflating unbounded. Any non-decodable body — unknown
  or layered codings, corrupt stream, over-cap decoded size — returns
  `<<>>` (partial eval, same semantics as the buffer-overflow leg); it is
  never evaluated as compressed bytes.
  """
  @spec decode_body_for_eval(binary(), [{String.t(), String.t()}], binary() | nil) :: binary()
  def decode_body_for_eval(<<>>, _resp_headers_list, _tenant_id), do: <<>>

  def decode_body_for_eval(body_bin, resp_headers_list, tenant_id) do
    case response_content_encoding(resp_headers_list) do
      :identity ->
        body_bin

      encoding ->
        buf = InspectionBuffer.allocate(body_cap(tenant_id), encoding, tenant_id: tenant_id)
        {_tag, buf} = InspectionBuffer.feed(buf, body_bin)

        case InspectionBuffer.complete(buf) do
          {:ok, decoded} ->
            decoded

          {:skip, reason} ->
            Logger.warning(
              "[SpyInjection] response body not decodable for spy eval " <>
                "(encoding=#{inspect(encoding)}, reason=#{inspect(reason)}); " <>
                "evaluating body assertions against an empty body"
            )

            <<>>
        end
    end
  end

  @doc """
  The response headers a spy evaluates when a pipeline rewrote the body:
  the upstream's framing (`Content-Length`, `Transfer-Encoding`) replaced by
  the `content-length` of the rewritten body, which is how every codec
  frames a rewritten body to the client. Pipelines' response steps run
  before the spy, so the spy sees the response the client receives.
  """
  @spec with_content_length([{String.t(), String.t()}], non_neg_integer()) ::
          [{String.t(), String.t()}]
  def with_content_length(headers, length) do
    headers
    |> Enum.reject(fn {k, _} ->
      HeaderUtils.downcase(to_string(k)) in ["content-length", "transfer-encoding"]
    end)
    |> Kernel.++([{"content-length", Integer.to_string(length)}])
  end

  @doc """
  Build the `[{name, value}]` list of `alternera-proxy-test-*` headers
  describing the spy result.

    * `alternera-proxy-test-executed: true`
    * `alternera-proxy-test-type: spy`
    * `alternera-proxy-test-id: <id>`
    * `alternera-proxy-test-result: success | failure`
    * `alternera-proxy-test-seq: <seq>` (when the request carried a seq)
    * `alternera-proxy-test-failure-reason: <"; "-joined reasons>` (failures only)
  """
  @spec build_header_lines(map(), :success | :failure, map(), binary() | nil) ::
          [{String.t(), String.t()}]
  def build_header_lines(spy_info, status, assertion_results, seq) do
    test_id = Map.get(spy_info, :test_id)
    status_str = if status == :success, do: "success", else: "failure"

    base = [
      {"alternera-proxy-test-executed", "true"},
      {"alternera-proxy-test-type", "spy"},
      {"alternera-proxy-test-id", to_string(test_id)},
      {"alternera-proxy-test-result", status_str}
    ]

    base =
      case seq do
        s when is_binary(s) and s != "" -> base ++ [{"alternera-proxy-test-seq", s}]
        _ -> base
      end

    lines =
      case extract_failure_reasons(assertion_results) do
        "" -> base
        reasons -> base ++ [{"alternera-proxy-test-failure-reason", reasons}]
      end

    # Strip CR/LF from every value: these pairs are spliced verbatim into the
    # raw HTTP/1.1 head (`splice_into_raw/2` and the bridge head serializer).
    # A failure `reason` can embed raw upstream response bytes (e.g. a failed
    # body assertion's body preview), so an unsanitized CRLF would terminate
    # the header line early and inject arbitrary headers/body into the
    # client-visible response (HTTP response splitting). Sanitizing at this
    # single choke point covers all downstream sinks.
    Enum.map(lines, fn {k, v} ->
      {k, v |> to_string() |> String.replace(["\r", "\n"], " ")}
    end)
  end

  @report_header "alternera-proxy-test-report"
  @entry_call_key "0"

  @doc """
  THE entry point for putting a spy verdict on a response: folds the entry
  verdict into an upstream `Alternera-Proxy-Test-Report` (see
  `fold_entry_into_report/2`) and appends the `alternera-proxy-test-*` lines
  (`build_header_lines/4`). Every codec goes through here (or
  `finalize_raw_head/5` for raw H1 bytes) so a spy-visible change is made
  once, never per call site.
  """
  @spec finalize_response_headers(
          [{String.t(), String.t()}],
          map(),
          :success | :failure,
          map(),
          binary() | nil
        ) :: [{String.t(), String.t()}]
  def finalize_response_headers(headers, spy_info, status, assertion_results, seq \\ nil) do
    fold_entry_into_report(headers, status) ++
      build_header_lines(spy_info, status, assertion_results, seq)
  end

  @doc """
  `finalize_response_headers/5` for the raw HTTP/1.1 head bytes of the H1→H1
  splice path, which must stay byte-verbatim apart from the two edits.
  """
  @spec finalize_raw_head(binary(), map(), :success | :failure, map(), binary() | nil) ::
          binary()
  def finalize_raw_head(raw, spy_info, status, assertion_results, seq) do
    raw
    |> fold_entry_into_raw(status)
    |> splice_into_raw(build_header_lines(spy_info, status, assertion_results, seq))
  end

  @doc """
  Fold the entry spy's verdict into an aggregated `Alternera-Proxy-Test-Report`
  the upstream already put on its response.

  The report is written by the app under test (the instrumenting policy) from the
  results of ITS outbound calls, before the proxy has evaluated the spy on
  the entry request itself — so that verdict can only ever be added here, on
  the way back to the client. The entry becomes `calls["0"] = "spy:<result>"`
  and `summary.count/matched/success|failure` count it, so a client that
  asserts on the report alone sees an entry-spy failure.

  The header is replaced under its existing key (original casing kept). A
  response without the header, or with one that is not a JSON object, comes
  back unchanged — the latter is logged, since a malformed report means the
  policy and the proxy disagree about the contract.
  """
  @spec fold_entry_into_report([{String.t(), String.t()}], :success | :failure) ::
          [{String.t(), String.t()}]
  def fold_entry_into_report(headers, status) do
    # Only the FIRST occurrence is folded: a duplicated header (policy plus a
    # gateway echo) must not count the entry once per copy.
    {folded, _} =
      Enum.map_reduce(headers, false, fn
        {name, value} = header, false ->
          if HeaderUtils.downcase(to_string(name)) == @report_header do
            case fold_report_value(value, status) do
              {:ok, folded} -> {{name, folded}, true}
              :error -> {header, true}
            end
          else
            {header, false}
          end

        header, done ->
          {header, done}
      end)

    folded
  end

  @doc """
  `fold_entry_into_report/2` for the raw HTTP/1.1 head bytes of the H1→H1
  splice path: rewrites the `Alternera-Proxy-Test-Report:` line in place.
  """
  @spec fold_entry_into_raw(binary(), :success | :failure) :: binary()
  # Cheap pre-scan: most spy-matched responses come from uninstrumented
  # upstreams and carry no report, so the split/rebuild below must not run
  # for them.
  @report_line_re ~r/^alternera-proxy-test-report[ \t]*:/im

  def fold_entry_into_raw(raw, status) do
    with {pos, 4} <- :binary.match(raw, "\r\n\r\n"),
         head = binary_part(raw, 0, pos),
         true <- Regex.match?(@report_line_re, head) do
      rest = binary_part(raw, pos, byte_size(raw) - pos)

      {lines, _} =
        head
        |> :binary.split(HeaderUtils.crlf(), [:global])
        |> Enum.map_reduce(false, fn
          line, false -> fold_raw_line(line, status)
          line, true -> {line, true}
        end)

      Enum.join(lines, "\r\n") <> rest
    else
      _ -> raw
    end
  end

  # `{rewritten_line, done?}` — done? is true once the report line was seen,
  # so a duplicated header is folded only on its first occurrence. The name
  # is compared trimmed, as `H1Connection.parse_headers/1` does, so the raw
  # and the tuple path fold the same bytes.
  defp fold_raw_line(line, status) do
    with [name, value] <- :binary.split(line, HeaderUtils.colon()),
         true <- name |> HeaderUtils.trim() |> HeaderUtils.downcase() == @report_header do
      case fold_report_value(String.trim_leading(value), status) do
        {:ok, folded} -> {name <> ": " <> folded, true}
        :error -> {line, true}
      end
    else
      _ -> {line, false}
    end
  end

  defp fold_report_value(value, status) do
    result = if status == :success, do: "success", else: "failure"

    case Jason.decode(to_string(value)) do
      {:ok, %{"calls" => calls}} when not is_map(calls) ->
        warn_unfoldable("its \"calls\" is not an object", value)
        :error

      {:ok, %{} = report} ->
        summary =
          report
          |> Map.get("summary", %{})
          |> bump("count")
          |> bump("matched")
          |> bump(result)

        calls = report |> Map.get("calls", %{}) |> Map.put(@entry_call_key, "spy:" <> result)

        {:ok, Jason.encode!(Map.merge(report, %{"summary" => summary, "calls" => calls}))}

      other ->
        warn_unfoldable("not a JSON object (#{describe_report_shape(other)})", value)
        :error
    end
  end

  # Never log the value itself: a policy emitting a large report would cost
  # kilobytes of warning per spy-matched response.
  defp warn_unfoldable(what, value) do
    Logger.warning(
      "[SpyInjection] #{@report_header} on the upstream response is #{what} " <>
        "(#{byte_size(to_string(value))} bytes); entry spy verdict not folded in"
    )
  end

  defp describe_report_shape({:ok, list}) when is_list(list), do: "JSON array"
  defp describe_report_shape({:ok, _scalar}), do: "JSON scalar"
  defp describe_report_shape({:error, %{position: pos}}), do: "invalid JSON at byte #{pos}"
  defp describe_report_shape({:error, _}), do: "invalid JSON"

  defp bump(%{} = summary, key) do
    Map.update(summary, key, 1, fn
      n when is_integer(n) -> n + 1
      other -> other
    end)
  end

  defp bump(summary, _key), do: summary

  @doc """
  Splice the spy header key-value pairs into the raw HTTP/1.1 head bytes
  immediately before the terminating `\\r\\n\\r\\n`. Each pair becomes one
  `Name: value\\r\\n` wire line. Returns `raw` unchanged on empty list or
  when the double-CRLF terminator is not found (defensive — caller is
  expected to pass output from `H1Connection.recv_response_head/2` which
  always carries the terminator).

  Used only by the raw-byte H1→H1 path. The bridge path appends headers to
  the decoded list before re-serializing the head, so it doesn't need a
  splice step.
  """
  @spec splice_into_raw(binary(), [{String.t(), String.t()}]) :: binary()
  def splice_into_raw(raw, []), do: raw

  def splice_into_raw(raw, spy_kv_pairs) do
    case :binary.match(raw, "\r\n\r\n") do
      {pos, 4} ->
        before = binary_part(raw, 0, pos + 2)
        after_part = binary_part(raw, pos + 2, byte_size(raw) - pos - 2)
        spy_block = Enum.map_join(spy_kv_pairs, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
        before <> spy_block <> after_part

      :nomatch ->
        raw
    end
  end

  @doc """
  True when the spy's assertions reference the response body
  (`response_body` or `response_binary_body`). Walks both legacy flat-list
  assertion shapes and the grouped `%{"assertions" => [...], "groups" => [...]}`
  shape used by the rule compiler.

  Used to decide whether a streaming-path spy needs to buffer the upstream
  body before evaluating: H1→H1 routes to `recv_spy_buffered_body/6`, the
  H1→H2 bridge translator enters its own buffering mode.
  """
  @spec assertions_touch_body?(map() | list() | nil) :: boolean()
  def assertions_touch_body?(%{assertions: assertions}) when not is_nil(assertions) do
    do_assertions_touch_body?(assertions)
  end

  def assertions_touch_body?(spec) when is_map(spec) or is_list(spec) do
    do_assertions_touch_body?(spec)
  end

  def assertions_touch_body?(_), do: false

  @doc """
  True when an assertions structure contains a `request_body` assertion.

  Walks every nested map rather than the two known keys: a spy keeps its
  assertions at the top level, a mock parks its request assertions under
  "request", and either can nest further under "groups".
  """
  @spec assertions_touch_request_body?(term()) :: boolean()
  def assertions_touch_request_body?(%{assertions: assertions}) when not is_nil(assertions),
    do: assertions_touch_request_body?(assertions)

  def assertions_touch_request_body?(%{} = node) do
    request_body_assertion?(node) or
      Enum.any?(node, fn {_key, value} -> assertions_touch_request_body?(value) end)
  end

  def assertions_touch_request_body?(list) when is_list(list),
    do: Enum.any?(list, &assertions_touch_request_body?/1)

  def assertions_touch_request_body?(_other), do: false

  defp request_body_assertion?(%{} = node) do
    case Map.get(node, "type") || Map.get(node, :type) do
      "request_body" -> true
      :request_body -> true
      _ -> false
    end
  end

  @doc """
  Upper bound on bytes accumulated for a spy's body assertion. Reads
  `AlterneraProxy.Settings.get_body_inspect_max_bytes/1` so the per-tenant
  body-inspection cap also governs spy buffering. Falls back to
  `BodyStorage.inline_threshold/0` when `tenant_id` is `nil` or the setting
  isn't a positive integer.
  """
  @spec body_cap(binary() | nil) :: pos_integer()
  def body_cap(nil), do: AlterneraProxy.BodyStorage.inline_threshold()

  def body_cap(tenant_id) when is_binary(tenant_id) do
    case AlterneraProxy.Settings.get_body_inspect_max_bytes(tenant_id) do
      n when is_integer(n) and n > 0 -> n
      _ -> AlterneraProxy.BodyStorage.inline_threshold()
    end
  end

  @doc """
  Emits the shared `[:alternera_proxy, :streaming, :spy, :body_truncated]`
  telemetry event — the single payload shape for all paths (H1 pool, H2
  holder, H1→H2 bridge). `inbound_stream_id` is the numeric H2 stream id
  where one exists, else the request target/path.
  """
  @spec emit_body_truncated(binary() | nil, term(), non_neg_integer(), pos_integer()) :: :ok
  def emit_body_truncated(tenant_id, inbound_stream_id, buffered_bytes, cap_bytes) do
    :telemetry.execute(
      [:alternera_proxy, :streaming, :spy, :body_truncated],
      %{system_time: System.system_time(), buffered_bytes: buffered_bytes},
      %{
        tenant_id: tenant_id,
        inbound_stream_id: inbound_stream_id,
        cap_bytes: cap_bytes
      }
    )
  end

  ## ── internal helpers ─────────────────────────────────────────────────────

  # The mark `execute_spy/3` put on the map the codec carries; the request the
  # codec matched on says the same through its `auth_info`.
  # Also called from the rescue of `evaluate/4`, where `spy_info` may be the
  # very thing that was malformed: anything that is not a map carries no mark.
  defp carries_credentials?(%{} = spy_info) do
    Map.get(spy_info, :redact_credentials) == true or
      TestHook.carries_credentials?(Map.get(spy_info, :pipeline_request))
  end

  defp carries_credentials?(_spy_info), do: false

  # The response's effective content coding for spy-eval decompression.
  # Repeated `Content-Encoding` headers mean layered codings — unsupported.
  defp response_content_encoding(resp_headers_list) do
    values =
      for {k, v} <- resp_headers_list,
          HeaderUtils.downcase(to_string(k)) == "content-encoding",
          do: v

    case values do
      [] -> :identity
      [value] -> encoding_atom(value)
      _multi -> :unsupported
    end
  end

  # Map a Content-Encoding value to a supported encoding atom. NEVER use
  # String.to_atom/1 on a wire-controlled value (atom-table DoS). Unknown
  # and comma-multi codings map to the fixed `:unsupported` sentinel so
  # `InspectionBuffer.allocate/3` transitions to :encoding_unsupported and
  # the body assertions evaluate against `<<>>`. Mirrors
  # `H1PoolForwarder.encoding_atom/1` / `H2HolderCodec`'s request-side map.
  defp encoding_atom(value) do
    case value |> to_string() |> HeaderUtils.trim() |> HeaderUtils.downcase() do
      "identity" -> :identity
      "gzip" -> :gzip
      "x-gzip" -> :gzip
      "deflate" -> :deflate
      "br" -> :br
      "zstd" -> :zstd
      _ -> :unsupported
    end
  end

  defp do_assertions_touch_body?(%{} = node) do
    inner = Map.get(node, "assertions") || Map.get(node, :assertions) || []
    groups = Map.get(node, "groups") || Map.get(node, :groups) || []
    Enum.any?(inner, &body_assertion?/1) or Enum.any?(groups, &do_assertions_touch_body?/1)
  end

  defp do_assertions_touch_body?(list) when is_list(list) do
    Enum.any?(list, &body_assertion?/1)
  end

  defp do_assertions_touch_body?(_), do: false

  defp body_assertion?(%{} = a) do
    case Map.get(a, "type") || Map.get(a, :type) do
      "response_body" -> true
      "response_binary_body" -> true
      :response_body -> true
      :response_binary_body -> true
      _ -> false
    end
  end

  defp body_assertion?(_), do: false

  # Build the response map TestExecutor.evaluate_assertions_post_response/5
  # consumes. Mirrors `H2HolderCodec.build_response_for_assertions/3`.
  defp build_response_for_spy(resp_headers_list, response_time_us, body_bin) do
    status =
      case Enum.find_value(resp_headers_list, fn
             {":status", v} -> v
             _ -> nil
           end) do
        nil ->
          0

        v ->
          case Integer.parse(v) do
            {n, _} -> n
            _ -> 0
          end
      end

    # Combine duplicate header values (RFC 7230 §3.2.2) instead of last-wins —
    # otherwise a spy asserting on an earlier value of a repeated header
    # (Set-Cookie, Vary, Cache-Control, Link, …) silently evaluates against the
    # wrong string. Matches the comma-join the H1→H1 / TestExecutor paths use.
    headers =
      resp_headers_list
      |> Enum.reject(fn {k, _} -> String.starts_with?(to_string(k), ":") end)
      |> Enum.reduce(%{}, fn {k, v}, acc -> Map.update(acc, k, v, &(&1 <> ", " <> v)) end)

    {text_body, binary_body} =
      cond do
        byte_size(body_bin) == 0 -> {"", nil}
        String.valid?(body_bin) -> {body_bin, nil}
        true -> {nil, body_bin}
      end

    %{
      status: status,
      status_code: status,
      headers: headers,
      body: body_bin,
      response_text_body: text_body,
      response_binary_body: binary_body,
      response_time_us: response_time_us
    }
  end

  defp extract_failure_reasons(%{} = assertion_results) do
    assertion_results
    |> Map.get(:assertions, [])
    |> Enum.filter(fn a -> not Map.get(a, :passed, true) end)
    |> Enum.map(fn a -> Map.get(a, :reason) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp extract_failure_reasons(_), do: ""
end
