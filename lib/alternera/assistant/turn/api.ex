defmodule Alternera.Assistant.Turn.Api do
  @moduledoc """
  One turn on a model API backend (`Agent.AnthropicApi`, `Agent.OpenaiApi`):
  the proxy runs the agent's tool loop itself. It tells its owner (the
  conversation's server) what happened with the same messages
  `Alternera.Assistant.Turn` sends for a CLI agent, so the server, the
  transcript and the sidebar do not know which kind ran:
  `{:turn_event, turn, event}` with `{:init, %{session_id}}`,
  `{:text, chunk}` (batched every `:batch_ms`, 150 ms), `{:assistant,
  %{text, tool_uses}}` and `{:tool_results, results}`, then one
  `{:turn_done, turn, info}` or `{:turn_error, turn, reason}`. `stop/1` is
  `Turn.stop/1`: the same cast.

  ## The loop

  A worker process does the work, so the turn stays free to batch text,
  answer a stop and enforce the ceiling (30 min):

  1. It opens an MCP session on the proxy's own endpoint with the
     conversation key (`Assistant.McpClient`) and lists the tools the key
     may use: the same `Assistant.ToolScope` narrowing, policies and
     masking a CLI agent gets. `assistant_permission` is not offered; the
     turn asks for cards itself. A tool whose arguments all sit in one
     `input` object (how AshAi shapes every action tool) is offered with
     that object's schema as its own (`flatten_tools/1`), and a call's
     arguments are put back under `input` before anything else reads them
     (`wrap_input/2`), so cards, the sidebar and the MCP call see the
     shape they always do. A model then reads one level less, and a
     server that writes nested schema keys in no fixed order (Ollama)
     gets the same prompt prefix at every step and can reuse its cache.
  2. It loads the conversation's history for this agent session
     (`Paths.history_path/2`), compacts it into a working note when it has
     grown past its size (`Turn.Compaction`), appends the user's message
     and asks the model (`Agent.Api.answer/3`). The server sends where the user is at
     the start of that message, not in `:system_prompt`
     (`PageContext.api_message/3`), so the system prompt and the tools,
     which open every request, stay the same from turn to turn.
  3. For each tool call: a tool in `ToolScope.pre_approved/0` runs at once;
     any other waits for the user's card in the sidebar
     (`Assistant.Permissions.ask/2`), exactly as a CLI agent's
     `assistant_permission` call does, so no agent mode can skip a card.
     A call whose input did not parse is answered with an error, not run.
  4. The results go back to the model, until it answers without a call, or
     `@max_steps` (100) answers, or it stops for length or declines.

  The history file is rewritten after every step and only ever appended
  to, but for clearing and compaction; a write that fails ends the turn with `{:history_not_written,
  reason}`, logged. A call the turn was stopped before answering is answered "stopped"
  when the history is next loaded, so the provider never sees a call
  without its result. A resumed session whose file is gone is
  `:unknown_session`, as for a CLI agent: the server clears it and the next
  turn starts a fresh one.

  ## Telemetry

  The worker measures what a turn costs, for the assistant eval
  (`mix assistant.eval`) and for anyone who attaches a handler. Every
  event's metadata has `:conversation_id`, `:adapter`, `:model` and
  `:step`; durations are in native time units.

    * `[:alternera, :assistant, :turn, :start]` — `:tool_count`,
      `:tools_bytes` (the tools as offered, JSON) and `:system_bytes`: the
      prefix every request opens with.
    * `[:alternera, :assistant, :model_request, :stop]` — one model
      call: `:duration`, `:first_text` (to its first streamed text, nil
      when it wrote none), `:input_tokens`, `:cached_tokens`,
      `:output_tokens` (nil where the provider reports none) and
      `:messages_bytes`; metadata `:stop`, `:tool_calls` (names) and the
      provider's `:usage`. A failed call is `:exception`, with `:reason`;
      a cut-off answer, asked once more, adds `retried?: true` (the
      retry's own event follows, under the same step).
    * `[:alternera, :assistant, :tool_call, :stop]` — `:duration`
      (a card's wait included) and `:result_bytes`; metadata `:tool`,
      `:offered?`, `:is_error`, `:cut?` (cut at the result cap) and
      `:arguments`, the names of the arguments the call gave (sorted, no
      values: the assistant eval tells a check with tests from one
      without); a call that stayed nameless adds `:input_keys`.
    * `[:alternera, :assistant, :context, :cleared]` — `:results`,
      `:bytes_before` and `:bytes_after` (the messages, JSON): old tool
      results cleared to make room (`Turn.ContextClearing`).
    * `[:alternera, :assistant, :context, :compacted]` — `:messages`,
      `:bytes_before` and `:bytes_after`: a history past its size replaced
      by the model's working note before the turn's first step
      (`Turn.Compaction`). The request for the note is a `:model_request`
      at step 0.
    * `[:alternera, :assistant, :turn, :stop]` — `:duration` and
      `:steps`; metadata `:result` (the subtype, or the error).
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.ContextWindow
  alias Alternera.Assistant.McpClient
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.ToolScope
  alias Alternera.Assistant.Turn.Compaction
  alias Alternera.Assistant.Turn.ContextClearing
  alias Alternera.Assistant.Turn.ToolProfile

  @batch_ms 150
  @ceiling_ms 30 * 60_000
  @max_steps 100
  # A tool result goes into the history and every later request; past this
  # it is cut, with a note saying so, so one large body cannot fill the
  # model's context. With a context window set on the backend the cap is a
  # sixteenth of it (four bytes a token), from 16,000 bytes, so the
  # pipeline guide's core and a page of traffic still fit, up to this.
  # `config :alternera, :assistant_max_result_bytes` replaces it
  # (tests).
  @max_result_bytes 100_000
  @min_result_bytes 16_000
  @prefix "mcp__alternera__"

  @doc """
  Starts a turn for `owner`. `spec` has `:adapter` (an `Agent.Api`
  module), `:config`, `:mcp_url`, `:key`, `:conversation_id`, `:user_id`,
  `:session_id`, `:resume?`, `:history_path`, `:system_prompt` and
  `:message`. Options: `:batch_ms`, `:ceiling_ms`, `:label`.
  """
  @spec start(pid(), map(), keyword()) :: GenServer.on_start()
  def start(owner, spec, opts \\ []),
    do: GenServer.start(__MODULE__, {owner, spec, opts, Alternera.ScopedEnv.caller_chain()})

  @impl true
  def init({owner, spec, opts, chain}) do
    Process.flag(:trap_exit, true)
    # The starter's `$callers` chain, for the worker below too: under the
    # test sandbox it reaches the test's overrides. A no-op outside the
    # test build (see `Alternera.ScopedEnv`).
    Alternera.ScopedEnv.adopt_callers(chain)
    turn = self()
    callers = [turn | Process.get(:"$callers", [])]

    state = %{
      owner: owner,
      owner_ref: Process.monitor(owner),
      label: Keyword.get(opts, :label, "turn"),
      batch_ms: Keyword.get(opts, :batch_ms, @batch_ms),
      text: [],
      batch_timer: nil,
      worker:
        spawn_link(fn ->
          Process.put(:"$callers", callers)
          run(turn, spec)
        end),
      started_at: System.monotonic_time(:millisecond),
      session_id: spec.session_id
    }

    Process.send_after(self(), :ceiling, Keyword.get(opts, :ceiling_ms, @ceiling_ms))
    {:ok, state}
  end

  @impl true
  def handle_cast(:stop, state) do
    Logger.info("[Assistant] #{state.label}: stopped by the user")
    state = kill_worker(state)

    finish(
      state,
      {:turn_done, %{exit_status: 0, result: result(state, "stopped", true, []), stopped?: true}}
    )
  end

  @impl true
  def handle_info({:worker, {:text, chunk}}, state) do
    state = %{state | text: [state.text | chunk]}

    if state.batch_timer,
      do: {:noreply, state},
      else: {:noreply, %{state | batch_timer: Process.send_after(self(), :flush, state.batch_ms)}}
  end

  def handle_info({:worker, event}, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})
    {:noreply, state}
  end

  def handle_info({:worker_done, outcome}, state) do
    state = flush_text(state)

    message =
      case outcome do
        {:ok, subtype, errors, steps} ->
          {:turn_done,
           %{
             exit_status: 0,
             result: %{result(state, subtype, subtype != "success", errors) | num_turns: steps},
             stopped?: false
           }}

        {:error, reason} ->
          {:turn_error, reason}
      end

    finish(state, message)
  end

  def handle_info(:flush, state), do: {:noreply, flush_text(%{state | batch_timer: nil})}

  def handle_info(:ceiling, state) do
    Logger.warning("[Assistant] #{state.label}: the turn ran past its ceiling and was stopped")
    finish(kill_worker(state), {:turn_error, :ceiling})
  end

  def handle_info({:EXIT, pid, reason}, %{worker: pid} = state) when reason != :normal do
    Logger.error("[Assistant] #{state.label}: the turn's worker crashed: #{inspect(reason)}")
    finish(state, {:turn_error, {:api_failed, "the assistant's turn failed"}})
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state) do
    {:stop, :normal, kill_worker(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp flush_text(%{text: []} = state), do: state

  defp flush_text(state) do
    if state.batch_timer, do: Process.cancel_timer(state.batch_timer)
    send(state.owner, {:turn_event, self(), {:text, IO.iodata_to_binary(state.text)}})
    %{state | text: [], batch_timer: nil}
  end

  defp finish(state, {kind, payload}) do
    send(state.owner, {kind, self(), payload})
    {:stop, :normal, state}
  end

  defp kill_worker(%{worker: nil} = state), do: state

  defp kill_worker(state) do
    Process.unlink(state.worker)
    Process.exit(state.worker, :kill)
    %{state | worker: nil}
  end

  defp result(state, subtype, error?, errors) do
    %{
      subtype: subtype,
      is_error: error?,
      terminal_reason: nil,
      errors: errors,
      text: nil,
      session_id: state.session_id,
      num_turns: nil,
      duration_ms: System.monotonic_time(:millisecond) - state.started_at,
      total_cost_usd: nil,
      permission_denials: []
    }
  end

  # ── the worker ──────────────────────────────────────────────────────────

  defp run(turn, spec) do
    started = System.monotonic_time()
    outcome = run_turn(turn, spec)

    {steps, result} =
      case outcome do
        {:ok, subtype, _errors, steps} -> {steps, subtype}
        {:error, reason} -> {nil, inspect(reason)}
      end

    :telemetry.execute(
      [:alternera, :assistant, :turn, :stop],
      %{duration: System.monotonic_time() - started, steps: steps},
      Map.put(event_metadata(spec, steps), :result, result)
    )

    send(turn, {:worker_done, outcome})
  end

  defp run_turn(turn, spec) do
    with {:ok, client} <- connect(spec),
         {:ok, tools} <- McpClient.list_tools(client),
         {:ok, history} <- load(spec) do
      {tools, wrapped} =
        tools |> Enum.reject(&(&1.name == "assistant_permission")) |> flatten_tools()

      {offered, callable} = ToolProfile.offer(tools, spec.config[:tools], spec[:area])

      spec =
        spec
        |> put_attachments(history)
        |> Map.put(:wrapped_tools, wrapped)
        |> Map.put(:callable, callable)
        |> Map.put(:all_tools, tools)
        |> Map.update(:system_prompt, nil, &ToolProfile.prompt(&1, spec.config[:tools]))

      tools = offered

      # What the model reads up front: a deferred tool is not, until found.
      loaded = ToolProfile.loaded(tools)

      spec =
        Map.put(
          spec,
          :prefix_bytes,
          byte_size(Jason.encode!(loaded)) + byte_size(spec.system_prompt || "")
        )

      send(
        turn,
        {:worker,
         {:init,
          %{
            session_id: spec.session_id,
            model: spec.config[:model],
            context_window: spec.config[:context_window]
          }}}
      )

      # What every request opens with, before any message: the prefix a
      # model reads in full on a cold cache.
      :telemetry.execute(
        [:alternera, :assistant, :turn, :start],
        %{
          system_time: System.system_time(),
          tool_count: length(loaded),
          tools_bytes: byte_size(Jason.encode!(loaded)),
          deferred_count: length(tools) - length(loaded),
          system_bytes: byte_size(spec.system_prompt || "")
        },
        event_metadata(spec, 1)
      )

      history = compact(turn, spec, tools, history)
      messages = history ++ [user_message(spec)]

      with :ok <- save(spec, messages, []) do
        loop(turn, spec, client, tools, messages, 1)
      end
    end
  end

  # The new message's images and PDFs are references in the history
  # (`Attachments.history_content/2`); text files are in its text.
  defp user_message(%{attachments: [_ | _] = attachments} = spec),
    do: %{"role" => "user", "content" => Attachments.history_content(spec.message, attachments)}

  defp user_message(spec), do: spec.adapter.user_message(spec.message)

  # The images and PDFs the turn's requests carry: the new message's, and
  # the ones the history refers to, loaded once; their provider blocks are
  # built once, for every request of the turn (`Attachments.expand/2`).
  defp put_attachments(spec, history) do
    new = Attachments.with_refs(Map.get(spec, :attachments, []))
    known = MapSet.new(new, & &1.ref)
    older = history |> Attachments.refs() |> Enum.reject(&MapSet.member?(known, &1))

    blocks =
      (new ++ Attachments.load(older, spec.conversation_id))
      |> Enum.filter(&(&1.kind in [:image, :pdf]))
      |> Map.new(&{&1.ref, spec.adapter.attachment_block(&1)})

    spec |> Map.put(:attachments, new) |> Map.put(:attachment_blocks, blocks)
  end

  # The model's context window in tokens: the backend's setting, else what
  # the model id is known to have (a Claude model's); nil when unknown.
  defp window(spec),
    do: spec.config[:context_window] || ContextWindow.size(spec.config[:model])

  # A history past its size (`Turn.Compaction`) gives way to a working
  # note the model writes of it, asked for at step 0 with the turn's own
  # system prompt and tools so a server's cache of the history still
  # serves. An answer that is not a note, or a failed call, keeps the
  # history: clearing still makes room within the turn.
  defp compact(turn, spec, tools, history) do
    at_bytes = Compaction.at_bytes(window(spec))
    next = history ++ [user_message(spec)]

    if Compaction.due?(history, next, spec.prefix_bytes, at_bytes) do
      do_compact(turn, spec, tools, history)
    else
      history
    end
  end

  defp do_compact(turn, spec, tools, history) do
    messages = history ++ [spec.adapter.user_message(Compaction.request())]
    request = %{system: spec.system_prompt, messages: messages, tools: tools}
    started = System.monotonic_time()
    first_text = :atomics.new(1, signed: true)

    on_text = fn _text ->
      :atomics.compare_exchange(first_text, 1, 0, System.monotonic_time())
    end

    with {:ok, answer} <- answer(spec, request, on_text, 0),
         _ = model_request_event(spec, 0, started, first_text, answer, messages),
         note when is_binary(note) <- Compaction.note(answer) do
      compacted = [spec.adapter.user_message(note)]
      before_bytes = byte_size(Jason.encode!(history))
      after_bytes = byte_size(Jason.encode!(compacted))

      Logger.info(
        "[Assistant] conversation #{spec.conversation_id}: compacted #{length(history)} " <>
          "messages (#{before_bytes} bytes) into a note (#{after_bytes} bytes)"
      )

      :telemetry.execute(
        [:alternera, :assistant, :context, :compacted],
        %{messages: length(history), bytes_before: before_bytes, bytes_after: after_bytes},
        event_metadata(spec, 0)
      )

      send(turn, {:worker, {:compacted, %{messages: length(history)}}})
      compacted
    else
      {:error, reason} ->
        Logger.warning(
          "[Assistant] conversation #{spec.conversation_id}: the note to compact the history " <>
            "failed (#{describe(reason)}); keeping the history"
        )

        history

      nil ->
        Logger.warning(
          "[Assistant] conversation #{spec.conversation_id}: the model answered the request " <>
            "for a note with no text or a tool call; keeping the history"
        )

        history
    end
  end

  defp connect(spec) do
    case McpClient.connect(spec.mcp_url, spec.key) do
      {:ok, client} -> {:ok, client}
      {:error, reason} -> {:error, {:mcp_failed, "alternera", inspect(reason)}}
    end
  end

  defp loop(_turn, _spec, _client, _tools, _messages, step) when step > @max_steps,
    do: {:ok, "error_max_turns", ["The assistant stopped after #{@max_steps} steps."], @max_steps}

  defp loop(turn, spec, client, tools, messages, step) do
    with {:ok, messages} <- make_room(spec, messages, step) do
      ask(turn, spec, client, tools, messages, step)
    end
  end

  # Old large tool results give way to a note once the request passes its
  # size (`Turn.ContextClearing`); the cleared history is the one kept.
  defp make_room(spec, messages, step) do
    at_bytes = ContextClearing.at_bytes(window(spec))

    case ContextClearing.clear(messages, spec.prefix_bytes, at_bytes) do
      {messages, 0} ->
        {:ok, messages}

      {cleared_messages, count} ->
        Logger.info(
          "[Assistant] conversation #{spec.conversation_id}: cleared #{count} old tool results to make room"
        )

        :telemetry.execute(
          [:alternera, :assistant, :context, :cleared],
          %{
            results: count,
            bytes_before: byte_size(Jason.encode!(messages)),
            bytes_after: byte_size(Jason.encode!(cleared_messages))
          },
          event_metadata(spec, step)
        )

        with :ok <- save(spec, cleared_messages, []), do: {:ok, cleared_messages}
    end
  end

  defp ask(turn, spec, client, tools, messages, step) do
    request = %{system: spec.system_prompt, messages: messages, tools: tools}
    started = System.monotonic_time()
    first_text = :atomics.new(1, signed: true)

    on_text = fn text ->
      # The first streamed text of this answer: how long the model read
      # before it wrote (time to first token, for a call that writes text).
      :atomics.compare_exchange(first_text, 1, 0, System.monotonic_time())
      send(turn, {:worker, {:text, text}})
    end

    case answer(spec, request, on_text, step) do
      {:ok, answer} ->
        model_request_event(spec, step, started, first_text, answer, messages)
        # The history keeps the call as the model made it; everything past
        # this point gets the tool's own `input` shape back.
        messages = messages ++ answer.messages

        answer = %{
          answer
          | tool_uses:
              Enum.map(answer.tool_uses, &(&1 |> ToolProfile.unwrap() |> wrap_input(spec)))
        }

        with :ok <- save(spec, messages, Enum.map(answer.tool_uses, & &1.id)) do
          uses =
            Enum.map(answer.tool_uses, fn use ->
              %{id: use.id, name: @prefix <> use.name, input: use.input || %{}}
            end)

          send(
            turn,
            {:worker,
             {:assistant,
              %{text: answer.text, tool_uses: uses, usage: ContextWindow.tokens(answer.usage)}}}
          )

          after_answer(turn, spec, client, tools, messages, answer, step)
        end

      {:error, reason} ->
        :telemetry.execute(
          [:alternera, :assistant, :model_request, :exception],
          %{duration: System.monotonic_time() - started},
          Map.put(event_metadata(spec, step), :reason, describe(reason))
        )

        {:error, {:api_failed, describe(reason)}}
    end
  end

  # A stream cut off before its finish is asked again once, with a note
  # to the model. A local server ends the stream that way when it cannot
  # parse the tool call the model wrote, and the model, asked again, most
  # often writes it whole; ending the turn would lose the task for one bad
  # call. The note goes with the second request only and is not kept: the
  # history reads as if the model had answered whole the first time.
  @cut_off_note "Your last answer broke off before it was complete, so nothing in it was run. " <>
                  "If it was a tool call, make it again, with its arguments as one valid JSON object."

  defp answer(spec, request, on_text, step) do
    started = System.monotonic_time()
    request = %{request | messages: Attachments.expand(request.messages, spec.attachment_blocks)}

    case spec.adapter.answer(spec.config, request, on_text) do
      {:error, {:stream, :cut_off} = reason} ->
        Logger.warning(
          "[Assistant] the model's answer was cut off at step #{step}; asking once more"
        )

        :telemetry.execute(
          [:alternera, :assistant, :model_request, :exception],
          %{duration: System.monotonic_time() - started},
          Map.merge(event_metadata(spec, step), %{reason: describe(reason), retried?: true})
        )

        note = %{"role" => "user", "content" => @cut_off_note}

        spec.adapter.answer(
          spec.config,
          %{request | messages: request.messages ++ [note]},
          on_text
        )

      other ->
        other
    end
  end

  # ── telemetry ───────────────────────────────────────────────────────────

  defp event_metadata(spec, step) do
    %{
      conversation_id: spec.conversation_id,
      adapter: spec.adapter,
      model: spec.config[:model],
      step: step
    }
  end

  defp model_request_event(spec, step, started, first_text, answer, messages) do
    usage = answer.usage || %{}
    first = :atomics.get(first_text, 1)

    :telemetry.execute(
      [:alternera, :assistant, :model_request, :stop],
      %{
        duration: System.monotonic_time() - started,
        first_text: if(first == 0, do: nil, else: first - started),
        input_tokens: input_tokens(usage),
        cached_tokens: cached_tokens(usage),
        output_tokens: usage["output_tokens"] || usage["completion_tokens"],
        messages_bytes: byte_size(Jason.encode!(messages))
      },
      Map.merge(event_metadata(spec, step), %{
        stop: answer.stop,
        tool_calls: Enum.map(answer.tool_uses, & &1.name),
        searches: Map.get(answer, :searches, []),
        usage: usage
      })
    )
  end

  # Every token the model read: Anthropic counts cache reads and writes
  # apart from `input_tokens`; an OpenAI-compatible API counts them in.
  defp input_tokens(%{"prompt_tokens" => tokens}), do: tokens

  defp input_tokens(usage) do
    case Enum.map(
           ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens),
           &(usage[&1] || 0)
         ) do
      [0, 0, 0] -> nil
      counts -> Enum.sum(counts)
    end
  end

  defp cached_tokens(%{"cache_read_input_tokens" => tokens}), do: tokens
  defp cached_tokens(%{"prompt_tokens_details" => %{"cached_tokens" => tokens}}), do: tokens
  defp cached_tokens(_usage), do: nil

  defp after_answer(turn, spec, client, tools, messages, %{stop: :tool_use} = answer, step) do
    results = Enum.map(answer.tool_uses, &timed_tool(spec, client, spec.callable, &1, step))
    send(turn, {:worker, {:tool_results, results}})
    messages = messages ++ spec.adapter.tool_results_messages(results)

    with :ok <- save(spec, messages, []) do
      loop(turn, spec, client, tools, messages, step + 1)
    end
  end

  # A server tool (the Anthropic API's tool search) still running: asked
  # again with the answer so far, which the API continues.
  defp after_answer(turn, spec, client, tools, messages, %{stop: :pause}, step),
    do: loop(turn, spec, client, tools, messages, step + 1)

  defp after_answer(_turn, _spec, _client, _tools, _messages, %{stop: :end_turn}, step),
    do: {:ok, "success", [], step}

  # Calls in a cut-off answer are not run (their arguments may be
  # incomplete); answering them keeps the history whole.
  defp after_answer(turn, spec, _client, _tools, messages, %{stop: :max_tokens} = answer, step) do
    with :ok <- answer_unrun(turn, spec, messages, answer.tool_uses) do
      {:ok, "error_during_execution", ["The answer was cut off at the model's length limit."],
       step}
    end
  end

  defp after_answer(_turn, _spec, _client, _tools, _messages, %{stop: :refusal}, step),
    do: {:ok, "error_during_execution", ["The model declined to answer."], step}

  defp after_answer(_turn, _spec, _client, _tools, _messages, %{stop: :other}, step),
    do: {:ok, "error_during_execution", ["The model stopped without finishing its answer."], step}

  defp answer_unrun(_turn, _spec, _messages, []), do: :ok

  defp answer_unrun(turn, spec, messages, uses) do
    results =
      Enum.map(
        uses,
        &tool_result(&1, "Not run: the answer was cut off at the length limit.", true)
      )

    send(turn, {:worker, {:tool_results, results}})
    save(spec, messages ++ spec.adapter.tool_results_messages(results), [])
  end

  # The time includes waiting for a card: what the turn spent on the call.
  defp timed_tool(spec, client, names, use, step) do
    started = System.monotonic_time()
    result = run_tool(spec, client, names, use)

    :telemetry.execute(
      [:alternera, :assistant, :tool_call, :stop],
      %{duration: System.monotonic_time() - started, result_bytes: byte_size(result.content)},
      Map.merge(event_metadata(spec, step), %{
        tool: use.name,
        offered?: MapSet.member?(names, use.name),
        is_error: result.is_error,
        cut?: String.contains?(result.content, "\n[Result cut at "),
        arguments: argument_names(use),
        guide_topic: guide_topic(use)
      })
      |> nameless_keys(use)
    )

    result
  end

  # A proxy tool takes its arguments under "input" (`card_details/3` reads
  # them there too): the names are those inside it.
  defp argument_names(%{input: %{"input" => %{} = args} = input}) when map_size(input) == 1,
    do: args |> Map.keys() |> Enum.sort()

  defp argument_names(%{input: %{} = input}), do: input |> Map.keys() |> Enum.sort()
  defp argument_names(_use), do: []

  # get_pipeline_guide's topic, a name from the guide and never the user's
  # data, or "query" for a recipe search: the assistant eval counts the
  # recipes a model read (research §26).
  defp guide_topic(%{name: "get_pipeline_guide", input: %{} = input}) do
    args =
      case input do
        %{"input" => %{} = args} when map_size(input) == 1 -> args
        args -> args
      end

    case args do
      %{"topic" => topic} when is_binary(topic) and topic != "" -> String.slice(topic, 0, 80)
      %{"query" => query} when is_binary(query) and query != "" -> "query"
      _args -> nil
    end
  end

  defp guide_topic(_use), do: nil

  # A call that stays nameless carries the keys of its input (not the
  # values), so that the assistant eval can record what shape a local
  # server's parser left.
  defp nameless_keys(metadata, %{name: "", input: %{} = input}),
    do: Map.put(metadata, :input_keys, input |> Map.keys() |> Enum.sort())

  defp nameless_keys(metadata, _use), do: metadata

  defp run_tool(_spec, _client, _names, %{input: nil} = use),
    do: tool_result(use, "The tool input was not a valid JSON object; call the tool again.", true)

  defp run_tool(_spec, _client, _names, %{name: ""} = use) do
    # The keys and the kind of a `name` only: the values may be anything.
    Logger.warning(
      "[Assistant] a tool call came without a name; its input has the keys " <>
        "#{inspect(Map.keys(use.input))}, name #{inspect(kind(use.input["name"]))}"
    )

    tool_result(use, "The tool call had no tool name; call the tool again by its name.", true)
  end

  defp run_tool(spec, client, names, use) do
    case ToolProfile.refusal(spec.config[:tools], use) do
      nil ->
        run_offered(spec, client, names, use)

      text ->
        Logger.info("[Assistant] refused #{use.name} under the #{spec.config[:tools]} profile")
        tool_result(use, text, true)
    end
  end

  defp run_offered(spec, client, names, use) do
    cond do
      not MapSet.member?(names, use.name) ->
        Logger.warning(
          "[Assistant] the model called #{inspect(use.name)}, which it was not offered"
        )

        hint = if use[:via_call], do: " find_tools lists the tools there are.", else: ""
        tool_result(use, "There is no tool named #{use.name}." <> hint, true)

      ToolProfile.find?(use.name) ->
        tool_result(
          use,
          cap_result(spec, ToolProfile.find(spec.all_tools, use.input["query"])),
          false
        )

      pre_approved?(use.name) ->
        call(spec, client, use)

      true ->
        ask_and_call(spec, client, use)
    end
  end

  defp ask_and_call(spec, client, use) do
    request = %{
      tool_name: @prefix <> use.name,
      input: use.input,
      tool_use_id: use.id,
      user_id: spec.user_id
    }

    case Permissions.ask(spec.conversation_id, request) do
      {:ok, :allowed} ->
        call(spec, client, use)

      {:ok, :denied} ->
        tool_result(use, "Denied in the assistant sidebar", true)

      {:ok, {:refused, message}} ->
        tool_result(use, message, true)

      {:ok, :timed_out} ->
        tool_result(
          use,
          "No answer in the assistant sidebar within #{Permissions.timeout_minutes()} minutes",
          true
        )

      {:error, reason} ->
        Logger.error(
          "[Assistant] conversation #{spec.conversation_id}: the card for #{use.name} failed: #{inspect(reason)}"
        )

        tool_result(
          use,
          "The assistant sidebar could not ask the user, so the tool was not run",
          true
        )
    end
  end

  # A call made through call_tool that failed gets the tool's schema, so
  # the model, which never had the definition, can call it right.
  defp call(spec, client, use) do
    {text, error?} = McpClient.call_tool(client, use.name, use.input)

    hint =
      if error? and use[:via_call],
        do: ToolProfile.schema_hint(spec.all_tools, use.name),
        else: nil

    tool_result(use, cap_result(spec, if(hint, do: text <> "\n" <> hint, else: text)), error?)
  end

  defp cap_result(spec, text) do
    max = max_result_bytes(spec.config[:context_window])

    if byte_size(text) <= max do
      text
    else
      kept = text |> binary_part(0, max) |> String.replace_invalid()

      kept <>
        "\n[Result cut at #{max} of #{byte_size(text)} bytes. Ask for less, " <>
        "such as a narrower search or one body at a time.]"
    end
  end

  @doc false
  # The largest tool result a turn keeps whole, for a backend with
  # `context_window` tokens (nil when none is set).
  @spec max_result_bytes(pos_integer() | nil) :: pos_integer()
  def max_result_bytes(context_window) do
    case Alternera.ScopedEnv.get(:assistant_max_result_bytes) do
      nil when is_integer(context_window) ->
        context_window
        |> Kernel.*(4)
        |> div(16)
        |> max(@min_result_bytes)
        |> min(@max_result_bytes)

      nil ->
        @max_result_bytes

      bytes when is_integer(bytes) and bytes > 0 ->
        bytes
    end
  end

  @doc false
  # `{tools, wrapped}`: each tool whose schema has exactly one property,
  # an object named `input` (required or not), gets that object's schema
  # as its own. `wrapped` maps its name to `:own_input` when that object
  # itself has an `input` property, else to `:plain`. Other tools are
  # offered as listed.
  @spec flatten_tools([map()]) :: {[map()], %{String.t() => :plain | :own_input}}
  def flatten_tools(tools) do
    tools
    |> Enum.map(&%{&1 | input_schema: dedupe_items(&1.input_schema)})
    |> Enum.map_reduce(%{}, fn tool, wrapped ->
      case tool.input_schema do
        %{"type" => "object", "properties" => %{"input" => %{"type" => "object"} = inner} = props}
        when map_size(props) == 1 ->
          kind =
            if Map.has_key?(inner["properties"] || %{}, "input"), do: :own_input, else: :plain

          {%{tool | input_schema: inner}, Map.put(wrapped, tool.name, kind)}

        _ ->
          {tool, wrapped}
      end
    end)
  end

  # A call to a flattened tool, its arguments back under `input`. An input
  # that did not parse (nil) stays nil, so it is answered as one. A call
  # that arrives already wrapped is left alone (a history from before the
  # flattening shows the model calls in that shape), unless the tool takes
  # an argument named `input` of its own: then that is its argument, and
  # the call is wrapped like any other.
  # AshAi gives an array argument's items the argument's own description
  # again, so a long one (a pipeline's parameters, 1.5 KB) is read twice.
  # The copy says nothing the array's does not; dropped wherever it repeats.
  defp dedupe_items(
         %{"items" => %{"description" => same} = items, "description" => same} = schema
       ),
       do: dedupe_items(%{schema | "items" => Map.delete(items, "description")})

  defp dedupe_items(%{} = schema),
    do: Map.new(schema, fn {key, value} -> {key, dedupe_items(value)} end)

  defp dedupe_items(list) when is_list(list), do: Enum.map(list, &dedupe_items/1)
  defp dedupe_items(other), do: other

  defp wrap_input(%{input: input} = use, spec) when is_map(input) do
    case {Map.get(spec.wrapped_tools, use.name), input} do
      {nil, _input} -> use
      {:plain, %{"input" => inner}} when is_map(inner) and map_size(input) == 1 -> use
      {_kind, _input} -> %{use | input: %{"input" => input}}
    end
  end

  defp wrap_input(use, _spec), do: use

  defp kind(value) when is_binary(value), do: {:string, byte_size(value)}
  defp kind(value) when is_map(value), do: :map
  defp kind(value) when is_list(value), do: :list
  defp kind(value), do: value

  defp tool_result(use, content, error?),
    do: %{tool_use_id: use.id, content: content, is_error: error?}

  defp pre_approved?(name), do: Enum.any?(ToolScope.pre_approved(), &(Atom.to_string(&1) == name))

  defp describe({:http, status, body}),
    do: "the model API answered HTTP #{status}: #{api_message(body)}"

  defp describe({:unreachable, %Req.TransportError{reason: :timeout}}),
    do: "the model API sent nothing for 10 minutes, so the turn was ended"

  defp describe({:unreachable, _error}), do: "the model API could not be reached"

  defp describe({:too_large, bytes}),
    do: "the model API sent more than #{div(bytes, 1024 * 1024)} MB and was not read further"

  defp describe({:stream, :cut_off}),
    do: "the model API reported an error: the answer ended before it was complete"

  defp describe({:stream, error}), do: "the model API reported an error: #{api_message(error)}"
  defp describe(:no_key), do: "no API key is set for this backend"
  defp describe(other), do: inspect(other)

  defp api_message(%{"message" => message}) when is_binary(message), do: message

  defp api_message(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => message}}} -> message
      {:ok, %{"error" => message}} when is_binary(message) -> message
      _ -> String.slice(body, 0, 300)
    end
  end

  defp api_message(other), do: inspect(other)

  # ── history ─────────────────────────────────────────────────────────────

  defp load(%{resume?: false}), do: {:ok, []}

  defp load(spec) do
    with {:ok, raw} <- File.read(spec.history_path),
         {:ok, %{"messages" => messages} = stored} <- Jason.decode(raw) do
      {:ok, messages ++ answer_pending(spec, Map.get(stored, "pending", []))}
    else
      {:error, :enoent} ->
        Logger.warning("[Assistant] history #{spec.history_path} is gone; the session is unknown")
        {:error, :unknown_session}

      other ->
        Logger.error(
          "[Assistant] history #{spec.history_path} could not be read: #{inspect(other)}"
        )

        {:error, :unknown_session}
    end
  end

  # Calls a stopped turn never answered: the provider refuses a history
  # with a call and no result.
  defp answer_pending(_spec, []), do: []

  defp answer_pending(spec, ids) do
    spec.adapter.tool_results_messages(
      Enum.map(ids, &%{tool_use_id: &1, content: "Stopped before it ran.", is_error: true})
    )
  end

  # The history holds the whole conversation, tool results included
  # (recorded traffic, settings, at the unmasked level credentials), so it
  # is kept as the turn's prompt file is (`Turn`): its folder 0700, set
  # again on every save so one made before this rule is closed too, and the
  # file created fresh and set to 0600 before the content is written. The
  # rename keeps that mode.
  defp save(spec, messages, pending) do
    path = spec.history_path
    tmp = path <> ".tmp"
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- remove_stale(tmp),
         :ok <- File.write(tmp, "", [:exclusive]),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, Jason.encode!(%{"messages" => messages, "pending" => pending})),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        Logger.error("[Assistant] history #{path} could not be written: #{inspect(reason)}")
        {:error, {:history_not_written, reason}}
    end
  end

  defp remove_stale(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
