defmodule Alternera.Testing.PipelineTestFromExchange do
  @moduledoc """
  What a pipeline test (spec 067) is made of when it is saved from a
  recorded exchange: its input, its stubs and the pipelines it may belong
  to (FR-003 to FR-005, FR-013, FR-017).

    * **Input** — the request as the client sent it: `Proxy.OriginalRequest`
      when a pipeline changed the recorded head, else the recorded method,
      URL and headers; the body as the client sent it. The headers that
      instruct the proxy to create a test (`TestFromExchange`'s creation
      set) are dropped: a run must not carry them (P7). So is
      `ALTERNERA-TEST-ID`, which a captured test keeps as its
      `capture_test_id`.
    * **Upstream stub** — the answer before any response step: the status
      and headers as the upstream sent them (`Proxy.OriginalResponse`),
      the body from the response body columns, never `rewritten_bodies`;
      and the request as it was sent (`forwarded_url`, `forwarded_host`).
      None when the exchange never reached the upstream.
    * **Call stubs** — every call the applied pipelines' Request steps
      made, read from their executions (`summary.calls`, a Call step's
      callee under its own pipeline id) and the child exchanges, one per
      attempt of the step in recorded order (`ordinal`): a step that
      retried keeps each attempt's answer, as the run takes one stub per
      attempt (`ApiActions.attempt_call_ids/1`). A run that ended on a
      failure the step's retry covers, with attempts left, holds that
      answer again for each of them.

  A pipeline a step called, and no request matched (a private one above
  all), has a row of its own on the exchange (`PipelineExecution.called?/1`)
  and makes a **call test** (`TestRun.call?/1`): the input is the request
  with `kind` `"call"`, the inputs its held call was given and an empty
  context; the stubs are the calls its own steps made; no upstream stub, as
  a call never reaches the upstream. `call_choices/3` lists those owners.

  Bodies are copied into the stub, not referenced: an exchange's body
  file goes with the exchange's retention, a test's does not.

  Saving is refused, saying why, for an exchange that did not complete or
  answered with a status that is not final. A body the recording kept only
  in part is saved as that part and marked: the test's
  `input_body_is_truncated` and `input_body_size`, a stub's
  `request_is_truncated` / `response_is_truncated` with `*_body_size` the
  whole body's. `cut_note/1` says so to whoever saved it.
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.Preview
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Testing.TestFromExchange

  @doc """
  The pipelines `exchange` executed, innermost (the endpoint) first: the
  owners a test saved from it may have. Empty when no pipeline applied.
  """
  @spec owner_choices(map()) :: [String.t()]
  def owner_choices(exchange) do
    exchange
    |> Map.get(:applied_pipeline_ids)
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.reverse()
  end

  @doc """
  `{:ok, params}` for a test owned by `owner_id` (a pipeline that applied
  to `exchange`, a call test of one called on it, else a request test of a
  pipeline that did not run on it): `input`, `input_digest`,
  `input_body_is_truncated`, `input_body_size`, `stubs` (maps of
  `PipelineTestStub`'s attributes), `name`, `source_exchange_id`,
  `ran_on_exchange` (false for the last kind); or
  `{:error, message}`.
  """
  @spec build(map(), String.t(), term(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def build(exchange, owner_id, actor, tenant_id) do
    owner_id = to_string(owner_id)

    # A pipeline that neither applied nor was called on the exchange (one
    # written from it, whose connected exchange it is) is tested as a
    # request test on it, as one that applied: the stubs are the upstream's
    # answer and the calls of the pipelines that did apply, which the run
    # passes through as it would. Its own steps' calls were never made, so
    # a run that makes one is refused (`ran_on_exchange: false` lets the
    # save say why).
    {built, ran?} =
      cond do
        owner_id in owner_choices(exchange) ->
          {parts(exchange, actor, tenant_id), true}

        owner_id in call_choices(exchange, actor, tenant_id) ->
          {call_parts(exchange, owner_id, actor, tenant_id), true}

        true ->
          {parts(exchange, actor, tenant_id), false}
      end

    with {:ok, parts} <- built do
      {:ok,
       Map.merge(parts, %{
         input_digest: digest(parts.input),
         source_exchange_id: Map.get(exchange, :id),
         ran_on_exchange: ran?
       })}
    end
  end

  @doc """
  The pipelines a step of `exchange`'s pipelines called and that no
  request matched on it (a private one above all), in the order their
  rows were written: the owners a call test saved from it may have
  (`PipelineExecution.called?/1`). Empty when none was called.
  """
  @spec call_choices(map(), term(), String.t()) :: [String.t()]
  def call_choices(exchange, actor, tenant_id) do
    matched = owner_choices(exchange)

    exchange
    |> called_rows(actor, tenant_id)
    |> Enum.map(&to_string(&1.pipeline_id))
    |> Enum.uniq()
    |> Enum.reject(&(&1 in matched))
  end

  # A call test of `owner_id` from its row on `exchange`: the request as
  # the held call found it, the inputs it was given and the context the
  # pipelines around it had written (`summary.called_by`), and the calls its
  # steps made as stubs. A call never reaches the upstream, so there is no
  # upstream stub. The body is the one the exchange came with: the call's
  # record holds its request's head only. A call that recorded no request
  # (a script's) starts from the exchange's request alike.
  defp call_parts(exchange, owner_id, actor, tenant_id) do
    with {:ok, called_by} <- called_by(exchange, owner_id, actor, tenant_id),
         :ok <- completed(exchange),
         {:ok, input, input_cut} <- input(exchange),
         {:ok, calls} <- call_stubs([owner_id], exchange, actor, tenant_id) do
      {:ok,
       %{
         name: call_name(input, called_by),
         input:
           input
           |> as_called(get(called_by, :request))
           |> Map.merge(%{
             "kind" => "call",
             "inputs" => get(called_by, :inputs) || %{},
             "context" => get(called_by, :context) || %{}
           }),
         input_body_is_truncated: input_cut != nil,
         input_body_size: input_cut,
         stubs: calls
       }}
    end
  end

  defp as_called(input, %{} = request) do
    %{
      input
      | "method" => (get(request, :method) || input["method"]) |> to_string() |> String.upcase(),
        "url" => get(request, :url) || input["url"],
        "headers" =>
          case get(request, :headers) do
            %{} = headers -> headers |> Map.new() |> without_instructions()
            _none -> input["headers"]
          end
    }
  end

  defp as_called(input, _none), do: input

  defp called_by(exchange, owner_id, actor, tenant_id) do
    case ApiActions.execution(owner_id, to_string(exchange.id), actor, tenant_id) do
      {:ok, %{summary: summary}} ->
        case get(summary, :called_by) do
          %{} = called_by -> {:ok, called_by}
          _matched -> {:error, "no pipeline with id #{owner_id} applied to this exchange"}
        end

      _none ->
        {:error, "pipeline #{owner_id} neither applied to this exchange nor was called on it"}
    end
  end

  # A step that called more than once (For each, a script's calls) holds
  # one of them on its row: the name says the test is that one.
  defp call_name(input, called_by) do
    name = "Call · #{input["method"]} #{path_of(input["url"])}"

    case get(called_by, :calls) do
      calls when is_integer(calls) and calls > 1 -> "#{name} (one of #{calls} calls)"
      _one -> name
    end
  end

  defp called_rows(exchange, actor, tenant_id) do
    exchange_id = to_string(exchange.id)

    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(exchange_id == ^exchange_id and called)
    # The ids alone: the summaries, steps and all, are not read here.
    |> Ash.Query.select([:id, :pipeline_id])
    |> Ash.Query.sort(id: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error(
          "Pipeline test from exchange #{exchange_id}: could not read the called " <>
            "pipelines' executions: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  What `build/4` takes from `exchange` for a test of any pipeline, one that
  did not run on it included (a pipeline written from the exchange):
  `{:ok, %{name, input, input_body_is_truncated, input_body_size, stubs}}`
  or `{:error, message}`, refused as `build/4` refuses. Nothing is saved.
  """
  @spec parts(map(), term(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def parts(exchange, actor, tenant_id) do
    with :ok <- completed(exchange),
         {:ok, input, input_cut} <- input(exchange),
         {:ok, upstream} <- upstream_stub(exchange),
         {:ok, calls} <-
           call_stubs(Map.get(exchange, :applied_pipeline_ids), exchange, actor, tenant_id) do
      {:ok,
       %{
         name: "#{input["method"]} #{path_of(input["url"])}",
         input: input,
         input_body_is_truncated: input_cut != nil,
         input_body_size: input_cut,
         stubs: List.wrap(upstream) ++ calls
       }}
    end
  end

  @doc """
  A digest of an input: method, URL, headers (lower-cased, sorted) and the
  body's hash, and a call test's inputs and context besides. Capture's
  already-saved check compares it (FR-049).
  """
  @spec digest(map()) :: String.t()
  def digest(input) do
    headers =
      input["headers"]
      |> Kernel.||(%{})
      |> Enum.map(fn {name, value} -> [String.downcase(to_string(name)), to_string(value)] end)
      |> Enum.sort()

    body = :crypto.hash(:sha256, input["body"] || "")

    :sha256
    |> :crypto.hash(
      :erlang.term_to_binary([input["method"], input["url"], headers, body | call_parts(input)])
    )
    |> Base.encode16(case: :lower)
  end

  # A request test's digest is its request's alone.
  defp call_parts(%{"kind" => "call"} = input),
    do: [input["inputs"] || %{}, input["context"] || %{}]

  defp call_parts(_input), do: []

  # -- checks ----------------------------------------------------------------

  defp completed(exchange) do
    cond do
      is_nil(Map.get(exchange, :status_code)) ->
        {:error, "the exchange did not complete, so it has no answer to test against"}

      not TestFromExchange.mockable_status?(exchange) ->
        {:error, TestFromExchange.not_mockable_status_message(exchange)}

      true ->
        :ok
    end
  end

  # -- input -------------------------------------------------------------------

  defp input(exchange) do
    head =
      OriginalRequest.of_exchange(exchange) ||
        %{
          method: Map.get(exchange, :method),
          url: Map.get(exchange, :url),
          headers: Map.get(exchange, :request_headers)
        }

    with {:ok, body, cut} <- body(exchange, :request, "the request body"),
         {:ok, body} <- text_input_body(exchange, body, cut) do
      {:ok,
       %{
         "method" => head.method |> to_string() |> String.upcase(),
         "url" => head.url,
         "headers" => head.headers |> Kernel.||(%{}) |> Map.new() |> without_instructions(),
         "body" => body
       }, cut}
    end
  end

  # A test's input is stored as JSON, so its body is UTF-8 text. A cut
  # that split a character drops the incomplete character's bytes; a
  # binary body is refused, as no test request can hold it. (A stub's
  # bodies have binary columns and are kept as recorded.)
  defp text_input_body(_exchange, nil, _cut), do: {:ok, nil}

  defp text_input_body(exchange, body, cut) do
    case :unicode.characters_to_binary(body) do
      text when is_binary(text) ->
        {:ok, text}

      {:incomplete, text, _rest} when cut != nil ->
        {:ok, text}

      _invalid ->
        Logger.warning(
          "Pipeline test from exchange #{inspect(Map.get(exchange, :id))}: the request " <>
            "body is binary (#{byte_size(body)} bytes, not UTF-8 text); refused"
        )

        {:error,
         "the request body is binary data, not UTF-8 text, and a pipeline test's " <>
           "request holds only a text body"}
    end
  end

  # `ALTERNERA-TEST-ID` goes too: a captured test keeps it as its
  # `capture_test_id`, not as a header of its input (P7).
  defp without_instructions(headers) do
    Map.reject(headers, fn {name, _value} ->
      TestFromExchange.creation_instruction_header?(name) or
        String.downcase(to_string(name)) == "alternera-test-id"
    end)
  end

  # -- stubs ---------------------------------------------------------------------

  # The upstream answered when it was called (and possibly replaced); a
  # pipeline's own answer, a refusal or a failed dial leaves no stub.
  defp upstream_stub(exchange) do
    if reached_upstream?(exchange) do
      with {:ok, stub} <-
             stub_of(exchange, {"the request body sent upstream", "the upstream's answer"}) do
        {:ok, Map.merge(stub, %{kind: :upstream, ordinal: 0})}
      end
    else
      {:ok, nil}
    end
  end

  defp reached_upstream?(exchange) do
    case Map.get(exchange, :upstream) do
      upstream when upstream in ["called", "replaced"] -> true
      nil -> Map.get(exchange, :answered_by) not in ["pipeline", "cache"]
      _not_called_or_failed -> false
    end
  end

  # One stub per attempt of each run of a step, numbered per step in
  # recorded order. A run the recording cut short is filled out
  # (`fill_attempts/2`).
  defp call_stubs(pipeline_ids, exchange, actor, tenant_id) do
    runs =
      pipeline_ids
      |> List.wrap()
      |> Enum.flat_map(&recorded_calls(to_string(&1), exchange, actor, tenant_id))

    judges =
      runs
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Map.new(&{&1, ApiActions.call_judge(&1, actor, tenant_id)})

    runs
    |> Enum.reduce_while({:ok, []}, fn {pipeline_id, step_id, call_ids}, {:ok, acc} ->
      case run_stubs(call_ids, actor, tenant_id) do
        {:ok, stubs} ->
          judge = &judges[pipeline_id].(step_id, &1)
          filled = Enum.map(fill_attempts(stubs, judge), &{pipeline_id, step_id, &1})
          {:cont, {:ok, acc ++ filled}}

        {:error, message} ->
          {:halt, {:error, "a call of step #{step_id}: #{message}"}}
      end
    end)
    |> case do
      {:ok, stubs} -> {:ok, number_calls(stubs)}
      error -> error
    end
  end

  defp run_stubs(call_ids, actor, tenant_id) do
    Enum.reduce_while(call_ids, {:ok, []}, fn call_id, {:ok, acc} ->
      case call_stub(call_id, actor, tenant_id) do
        {:ok, stub} -> {:cont, {:ok, acc ++ [stub]}}
        error -> {:halt, error}
      end
    end)
  end

  # A test run takes one stub per attempt and never the same one twice
  # (`Runner`'s `next_attempt/5`), so a run of a step must hold a stub for
  # every attempt its settings ask for. The recording may hold fewer: the
  # step ran out of time before its next attempt, an attempt left no
  # exchange (a connection that failed), or no new token came after a 401.
  # The run is then filled out with its last answer again, until the step
  # as saved gives up: the test ends on the failure the exchange ended on,
  # with more attempts than were recorded. `judge` is the step's verdict on
  # one stub (`ApiActions.call_failure/4`); the walk is the runner's.
  @most_filled 12

  defp fill_attempts([], _judge), do: []
  defp fill_attempts(stubs, judge), do: fill(stubs, nil, judge, {1, false}, [], 0)

  defp fill(rest, last, judge, {round, renewed?}, acc, filled) do
    {stub, rest, filled} =
      case rest do
        [stub | rest] -> {stub, rest, filled}
        [] -> {last, [], filled + 1}
      end

    case judge.(stub) do
      %{retry?: true, max_attempts: most} when round < most and filled < @most_filled ->
        fill(rest, stub, judge, {round + 1, renewed?}, [stub | acc], filled)

      %{renews?: true} when not renewed? and filled < @most_filled ->
        fill(rest, stub, judge, {1, true}, [stub | acc], filled)

      _the_step_ends_here ->
        Enum.reverse([stub | acc]) ++ rest
    end
  end

  # `{pipeline_id, step_id, call_ids}` for every run of a step that made a
  # call, in recorded order, a Call step's callee under its own id: the
  # exchange of each attempt of the run (`ApiActions.attempt_call_ids/1`).
  defp recorded_calls(pipeline_id, exchange, actor, tenant_id) do
    read = &recorded_steps(&1, &2, actor, tenant_id)
    pipeline_id |> read.(to_string(exchange.id)) |> calls_in(pipeline_id, read)
  end

  # The steps the execution of `pipeline_id` on exchange `exchange_id`
  # recorded; none when there is no such execution.
  defp recorded_steps(pipeline_id, exchange_id, actor, tenant_id) do
    case ApiActions.execution(pipeline_id, exchange_id, actor, tenant_id) do
      {:ok, %{summary: summary}} -> summary |> get(:steps) |> List.wrap()
      _none -> []
    end
  end

  defp calls_in(entries, pipeline_id, read) do
    Enum.flat_map(entries, fn entry ->
      cond do
        get(entry, :plugin) in ["call", "for_each"] ->
          callee = entry |> get(:summary) |> get(:pipeline_id)
          entry |> get(:calls) |> List.wrap() |> calls_in(to_string(callee || pipeline_id), read)

        get(entry, :plugin) == "async" ->
          async_calls(get(entry, :summary), pipeline_id, read)

        true ->
          case ApiActions.attempt_call_ids(entry) do
            [] -> []
            call_ids -> [{pipeline_id, get(entry, :id), call_ids}]
          end
      end
    end)
  end

  # An Async step's run: an exchange of its own, recorded as an execution
  # of the called pipeline, or of the holding one for inline steps (whose
  # in-place run in a test reads its answers under the holding pipeline's
  # id, `Runner.Prepare`'s inline callee). A run not recorded, or not
  # finished when the test is saved, has no calls to keep; the test runs
  # it in place without them, and the gap stays under the step.
  defp async_calls(summary, pipeline_id, read) do
    run_exchange = get(summary, :exchange_id)
    callee = if get(summary, :inline), do: pipeline_id, else: get(summary, :pipeline_id)

    if is_binary(run_exchange) and callee != nil and get(summary, :recorded) != false do
      callee = to_string(callee)
      callee |> read.(run_exchange) |> calls_in(callee, read)
    else
      []
    end
  end

  defp number_calls(stubs) do
    {numbered, _counts} =
      Enum.map_reduce(stubs, %{}, fn {pipeline_id, step_id, stub}, counts ->
        n = Map.get(counts, {pipeline_id, step_id}, 0)

        numbered =
          Map.merge(stub, %{kind: :call, pipeline_id: pipeline_id, step_id: step_id, ordinal: n})

        {numbered, Map.put(counts, {pipeline_id, step_id}, n + 1)}
      end)

    numbered
  end

  defp call_stub(call_id, actor, tenant_id) do
    case Preview.load_exchange(call_id, actor, tenant_id) do
      {:ok, call} -> stub_of(call, {"the call's request body", "the call's answer"})
      :gone -> {:error, "the recorded call (exchange #{call_id}) is no longer stored"}
      :error -> {:error, "the recorded call (exchange #{call_id}) could not be read"}
    end
  end

  # A stub of `exchange`: the request as it was sent, the answer as the
  # upstream sent it. `what` names the two bodies for the log and an error.
  defp stub_of(exchange, {request_what, what}) do
    with {:ok, request_body, request_cut} <- body(exchange, :request, request_what),
         {:ok, response_body, response_cut} <- body(exchange, :response, what) do
      headers = Map.new(Map.get(exchange, :request_headers) || %{})

      headers =
        case Map.get(exchange, :forwarded_host) do
          host when is_binary(host) -> put_host(headers, host)
          _client_host -> headers
        end

      {:ok,
       %{
         method: exchange |> Map.get(:method) |> to_string() |> String.upcase(),
         url: Map.get(exchange, :forwarded_url) || Map.get(exchange, :url),
         request_headers: headers,
         query_params: Map.get(exchange, :query_params),
         status_code: upstream_status(exchange),
         response_headers: TestFromExchange.pre_pipeline_response_headers(exchange),
         response_content_type: Map.get(exchange, :response_content_type),
         response_content_encoding: nil,
         response_time_us: Map.get(exchange, :response_time_us),
         source_exchange_id: Map.get(exchange, :id)
       }
       |> Map.merge(
         body_columns(
           :request,
           request_body,
           request_cut,
           Map.get(exchange, :request_content_type)
         )
       )
       |> Map.merge(
         body_columns(
           :response,
           response_body,
           response_cut,
           Map.get(exchange, :response_content_type)
         )
       )}
    end
  end

  @doc """
  The answer `exchange` recorded, as a stub's response columns: the status
  and headers the upstream sent (`OriginalResponse`), the body in full, and
  `last_updated_from_exchange_id`. **Update the saved answer** writes it to
  a stub (spec 067 S7). A body the recording kept only in part is that
  part, marked `response_is_truncated`.
  """
  @spec answer(map()) :: {:ok, map()} | {:error, String.t()}
  def answer(exchange) do
    with {:ok, body, cut} <- body(exchange, :response, "the answer") do
      {:ok,
       %{
         status_code: upstream_status(exchange),
         response_headers: TestFromExchange.pre_pipeline_response_headers(exchange),
         response_content_type: Map.get(exchange, :response_content_type),
         response_content_encoding: nil,
         response_time_us: Map.get(exchange, :response_time_us),
         response_text_body: nil,
         response_binary_body: nil,
         response_body_file_path: nil,
         last_updated_from_exchange_id: Map.get(exchange, :id)
       }
       |> Map.merge(body_columns(:response, body, cut, Map.get(exchange, :response_content_type)))}
    end
  end

  defp upstream_status(exchange) do
    case Map.get(exchange, :original_response) do
      %{} = stored -> stored["status"] || stored[:status] || Map.get(exchange, :status_code)
      _none -> Map.get(exchange, :status_code)
    end
    |> then(fn status -> if is_binary(status), do: String.to_integer(status), else: status end)
  end

  defp put_host(headers, host) do
    key =
      Enum.find_value(Map.keys(headers), "host", fn key ->
        if String.downcase(to_string(key)) == "host", do: key
      end)

    Map.put(headers, key, host)
  end

  # -- bodies ------------------------------------------------------------------

  # `{:ok, body, cut}`: the body (decoded) or nil when there is none
  # (empty, or its bytes not kept), and nil, or the whole body's size when
  # the recording kept only its start, which is then the body.
  defp body(exchange, side, what) do
    case RecordedBody.read_start(exchange, side) do
      {:ok, "", _cut?} ->
        {:ok, nil, nil}

      {:ok, body, false} ->
        {:ok, body, nil}

      {:ok, body, true} ->
        whole = max(Map.get(exchange, column(side, "body_size")) || 0, byte_size(body))

        Logger.info(
          "Pipeline test from exchange #{inspect(Map.get(exchange, :id))}: #{what} " <>
            "#{RecordedBody.describe(:truncated)}; saving its first #{byte_size(body)} " <>
            "of #{whole} bytes, marked"
        )

        {:ok, body, whole}

      {:error, :none} ->
        {:ok, nil, nil}

      {:error, reason} ->
        Logger.info(
          "Pipeline test from exchange #{inspect(Map.get(exchange, :id))}: #{what} " <>
            RecordedBody.describe(reason)
        )

        {:error, "#{what} " <> RecordedBody.describe(reason)}
    end
  end

  @doc """
  What the person who saved `test` (its stubs loaded) should know when a
  body in it is only the start of the recorded one, or nil: which bodies,
  how much of each was kept, that the test runs on that part, and how to
  record the whole body next time.
  """
  @spec cut_note(map()) :: String.t() | nil
  def cut_note(test) do
    case input_cut(test) ++ Enum.flat_map(loaded_stubs(test), &stub_cuts/1) do
      [] ->
        nil

      cuts ->
        listed =
          cuts
          |> Enum.map(fn {what, kept, whole} ->
            "#{what} (#{format_bytes(kept)} of #{whole_text(whole)})"
          end)
          |> join_listed()

        "The recording kept only part of #{listed}. The test runs on that part, so it may " <>
          "not behave as the real traffic did. To record bodies whole, add the host to " <>
          "Large payload file storage (or raise Max body size) on the tenant's Storage page, " <>
          "send the request again and save the test from the new exchange, or replace the " <>
          "body in the test."
    end
  end

  defp loaded_stubs(test) do
    case Map.get(test, :stubs) do
      stubs when is_list(stubs) -> stubs
      _not_loaded -> []
    end
  end

  defp input_cut(test) do
    if Map.get(test, :input_body_is_truncated) == true do
      body = (Map.get(test, :input) || %{})["body"] || ""
      [{"the request body", byte_size(body), Map.get(test, :input_body_size)}]
    else
      []
    end
  end

  defp stub_cuts(stub) do
    response =
      if stub.response_is_truncated == true,
        do: [{answer_name(stub), stub_kept(stub, :response), stub.response_body_size}],
        else: []

    request =
      if stub.request_is_truncated == true,
        do: [{sent_name(stub), stub_kept(stub, :request), stub.request_body_size}],
        else: []

    response ++ request
  end

  # "a, b and c": the parts are names with sizes, no clause of their own.
  defp join_listed([one]), do: one

  defp join_listed(parts) do
    {init, [last]} = Enum.split(parts, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  # A mark set without a size (by hand, through the API) has none to give.
  defp whole_text(whole) when is_integer(whole), do: format_bytes(whole)
  defp whole_text(_unknown), do: "an unknown size"

  defp answer_name(%{kind: :call} = stub), do: "the answer to " <> call_name(stub)
  defp answer_name(_upstream), do: "the upstream's answer"

  # A stub's request is the one the proxy sent: upstream, or as the call.
  defp sent_name(%{kind: :call} = stub), do: "the request body of " <> call_name(stub)
  defp sent_name(_upstream), do: "the request body sent upstream"

  defp call_name(%{step_id: step_id, ordinal: ordinal}),
    do: "call #{(ordinal || 0) + 1} of step #{step_id}"

  defp stub_kept(stub, side) do
    case Map.get(stub, column(side, "text_body")) || Map.get(stub, column(side, "binary_body")) do
      body when is_binary(body) -> byte_size(body)
      _none -> 0
    end
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_bytes(1), do: "1 byte"
  defp format_bytes(bytes), do: "#{bytes || 0} bytes"

  defp body_columns(side, nil, _cut, _content_type),
    do: %{
      column(side, "storage_type") => nil,
      column(side, "body_size") => 0,
      column(side, "is_truncated") => false
    }

  defp body_columns(side, body, cut, content_type) do
    {storage, column} =
      if String.valid?(body),
        do: {:inline_text, "text_body"},
        else: {:inline_binary, "binary_body"}

    %{
      column(side, column) => body,
      column(side, "storage_type") => storage,
      column(side, "body_size") => cut || byte_size(body),
      column(side, "is_truncated") => cut != nil,
      column(side, "content_type") => content_type
    }
  end

  defp column(side, name), do: String.to_existing_atom("#{side}_#{name}")

  # -- helpers -------------------------------------------------------------------

  defp path_of(url) do
    uri = URI.parse(url || "")
    (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
  end

  defp get(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_other, _key), do: nil
end
