defmodule AlterneraWeb.PipelinesLive.FlowStepChanges do
  @moduledoc """
  What one step changed in the flow's Preview (`FlowComponents`): the
  dry run's outcomes of the step, and of the steps inside a container,
  each with its `changes` (`Pipelines.Preview`'s `:trace_steps`, masked
  there), drawn with the editor's preview components
  (`BeforeAfterComponents`): the request or response head's line and
  header diffs, a body's line diff with the full bodies behind a toggle,
  and the answer a step gave. A step that changed nothing says so.
  """

  use Phoenix.Component

  alias Alternera.Pipelines.Preview
  alias Alternera.Testing.ResponseDiffer
  alias AlterneraWeb.Components.BeforeAfterComponents
  alias AlterneraWeb.Components.PipelineExecutionComponents

  # How many changed lines a step's box on the canvas shows (`compact/1`).
  @canvas_lines 40
  @canvas_line_chars 120

  attr :id, :string, required: true

  attr :steps, :list,
    required: true,
    doc: "the dry run's outcomes of the node and those inside it"

  def changes(assigns) do
    assigns =
      assign(assigns,
        entries:
          assigns.steps
          |> Enum.filter(&is_map(Map.get(&1, :changes)))
          |> Enum.with_index(),
        named?: assigns.steps |> Enum.map(&Map.get(&1, :path)) |> Enum.uniq() |> length() > 1
      )

    ~H"""
    <section :if={@entries != []} id={"#{@id}-changes"} class="space-y-3">
      <h3 class="alternera-flow-details-heading">What it changed</h3>
      <div :for={{step, index} <- @entries} id={"#{@id}-changes-#{index}"} class="space-y-2">
        <p class={BeforeAfterComponents.heading_class()}>
          {phase_label(step.changes)}<span :if={@named?} class="font-mono font-normal"> · {Map.get(
            step,
            :id
          ) || step.path}</span>
        </p>
        <.change id={"#{@id}-changes-#{index}"} changes={step.changes} />
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :changes, :map, required: true

  defp change(%{changes: %{kind: :request} = changes} = assigns) do
    assigns = assign(assigns, :nothing?, nothing?(changes))

    ~H"""
    <p :if={@nothing?} class="text-xs text-gray-500 dark:text-gray-400">
      Nothing on the request head.
    </p>
    <BeforeAfterComponents.line_diff
      :if={@changes.changed.method}
      id={"#{@id}-method"}
      label="Method"
      old={@changes.before.method}
      new={@changes.after.method}
      changed
    />
    <BeforeAfterComponents.line_diff
      :if={@changes.changed.url}
      id={"#{@id}-url"}
      label="URL"
      old={@changes.before.url}
      new={@changes.after.url}
      changed
    />
    <BeforeAfterComponents.header_diff
      :if={@changes.changed.headers?}
      id={"#{@id}-headers"}
      old={@changes.before.headers}
      new={@changes.after.headers}
      changed={@changes.changed.headers}
      only_changed
    />
    <.answer id={@id} answer={@changes.answer} />
    """
  end

  defp change(%{changes: %{kind: :response} = changes} = assigns) do
    assigns = assign(assigns, :nothing?, nothing?(changes))

    ~H"""
    <p :if={@nothing?} class="text-xs text-gray-500 dark:text-gray-400">
      Nothing on the response head.
    </p>
    <BeforeAfterComponents.line_diff
      :if={@changes.changed.status}
      id={"#{@id}-status"}
      label="Status"
      old={@changes.before[:status]}
      new={@changes.after[:status]}
      changed
    />
    <BeforeAfterComponents.header_diff
      :if={@changes.changed.headers?}
      id={"#{@id}-headers"}
      old={@changes.before.headers}
      new={@changes.after.headers}
      changed={@changes.changed.headers}
      only_changed
    />
    <.answer id={@id} answer={@changes.answer} />
    """
  end

  defp change(%{changes: %{kind: :body}} = assigns) do
    ~H"""
    <BeforeAfterComponents.body_change
      id={"#{@id}-body"}
      side={@changes.side}
      label={if @changes.side == :request, do: "Request body", else: "Response body"}
      body={@changes.body}
      show_label={false}
    />
    <.answer id={@id} answer={@changes.answer} />
    """
  end

  defp change(assigns), do: ~H""

  # The answer a step gave (Respond, a Fail's error answer): its status, and
  # its body when it has one.
  attr :id, :string, required: true
  attr :answer, :map, default: nil

  defp answer(%{answer: nil} = assigns), do: ~H""

  defp answer(assigns) do
    ~H"""
    <div id={"#{@id}-answer"} class="space-y-1">
      <p class="text-xs text-gray-700 dark:text-gray-200">
        Answered with status <span class="font-mono">{Map.get(@answer, :status)}</span>
      </p>
      <BeforeAfterComponents.body_pane
        :if={is_binary(Map.get(@answer, :body)) and Map.get(@answer, :body) != ""}
        id={"#{@id}-answer-body"}
        side={:response}
        caption="Body"
        body={@answer.body}
      />
    </div>
    """
  end

  defp nothing?(%{kind: :request, changed: changed, answer: answer}),
    do: not changed.method and not changed.url and not changed.headers? and is_nil(answer)

  defp nothing?(%{kind: :response, changed: changed, answer: answer}),
    do: not changed.status and not changed.headers? and is_nil(answer)

  @doc """
  The upstream call on the step the response comes from (Upstream,
  Continue), from the dry run's masked result: the request as the steps
  forward it (method, URL, headers and body) and the body that came back,
  before the After steps (its status and headers are the step's outputs,
  in its outcome above). An empty body says the upstream answered with
  none; a body the preview could not read says why; one it did not hold
  points to the Response, which says why.
  """
  attr :id, :string, required: true
  attr :result, :map, required: true, doc: "the dry run's masked `Preview` result"

  def upstream(assigns) do
    result = assigns.result

    assigns =
      assign(assigns,
        sent: get_in(result, [:request, :after]),
        sent_body:
          body_of(
            get_in(result, [:bodies, :request]),
            :after,
            get_in(result, [:passed, :request])
          ),
        response: Map.get(result, :response),
        came_back:
          body_of(
            get_in(result, [:bodies, :response]),
            :before,
            get_in(result, [:passed, :response])
          ),
        came_back_reason: get_in(result, [:passed, :response, :unavailable])
      )

    ~H"""
    <section id={"#{@id}-upstream"} class="space-y-3">
      <div :if={@sent} id={"#{@id}-upstream-sent"} class="space-y-2">
        <h3 class="alternera-flow-details-heading">Sent to the upstream</h3>
        <p class="break-all font-mono text-xs text-gray-800 dark:text-gray-100">
          {@sent.method} {@sent.url}
        </p>
        <BeforeAfterComponents.header_diff
          id={"#{@id}-upstream-sent-headers"}
          old={@sent.headers}
          new={@sent.headers}
        />
        <BeforeAfterComponents.body_pane
          :if={is_binary(@sent_body) and @sent_body != ""}
          id={"#{@id}-upstream-sent-body"}
          side={:request}
          caption="Body"
          body={@sent_body}
        />
      </div>
      <div :if={@response} id={"#{@id}-upstream-response"} class="space-y-2">
        <%!-- The status and headers are the step's outputs, listed above
             with its outcome: only the body here. --%>
        <h3 class="alternera-flow-details-heading">What came back · body</h3>
        <%= cond do %>
          <% is_binary(@came_back) and @came_back != "" -> %>
            <BeforeAfterComponents.body_pane
              id={"#{@id}-upstream-response-body"}
              side={:response}
              caption="Body"
              body={@came_back}
              content_type={header(@response.before.headers, "content-type")}
            />
          <% is_binary(@came_back) -> %>
            <p
              id={"#{@id}-upstream-response-empty"}
              class="text-xs text-gray-500 dark:text-gray-400"
            >
              The upstream answered with an empty body.
            </p>
          <% @came_back_reason -> %>
            <p
              id={"#{@id}-upstream-response-unavailable"}
              class="text-xs text-gray-500 dark:text-gray-400"
            >
              The body cannot be shown: {@came_back_reason}.
            </p>
          <% true -> %>
            <p class="text-xs text-gray-500 dark:text-gray-400">
              The body is not held in the preview: Response shows why.
            </p>
        <% end %>
      </div>
    </section>
    """
  end

  @doc """
  What the client gets, from the dry run's masked result: the response as
  it leaves the pipelines around this one when they ran their way out, else
  as this pipeline leaves it (`Preview.final/1`), with its `body` (nil when
  the preview holds none, and `reason` why when it knows) and the `error`
  that ended it. nil when the run ended with no response.
  """
  @spec client_answer(map()) ::
          %{
            status: integer() | nil,
            content_type: String.t() | nil,
            body: binary() | nil,
            reason: String.t() | nil,
            error: String.t() | nil
          }
          | nil
  def client_answer(result) do
    final = Preview.final(result)

    case {result, final.status} do
      {_result, nil} ->
        nil

      {%{way_out: %{response: %{after: head}, body: body}}, status} ->
        client_answer(status, head, binary_or_nil(body.after), nil, final)

      {%{response: %{after: head}}, status} ->
        passed = get_in(result, [:passed, :response])

        client_answer(
          status,
          head,
          body_of(get_in(result, [:bodies, :response]), :after, passed),
          is_map(passed) && Map.get(passed, :unavailable),
          final
        )
    end
  end

  defp client_answer(status, head, body, reason, final) do
    %{
      status: status,
      content_type: header(head.headers, "content-type"),
      body: body,
      reason: reason || nil,
      error: final.error && "#{final.error.type}: #{final.error.message}"
    }
  end

  defp binary_or_nil(body) when is_binary(body), do: body
  defp binary_or_nil(_none), do: nil

  # A side's body at `at` (`:before` or `:after`): the body steps' result
  # when they ran, else the body as it passed untouched.
  defp body_of(ran, at, passed) do
    case {ran, passed} do
      {%{} = ran, _passed} when is_binary(:erlang.map_get(at, ran)) -> Map.get(ran, at)
      {_ran, %{body: body}} when is_binary(body) -> body
      _none -> nil
    end
  end

  defp header(headers, name) when is_map(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: to_string(value)
    end)
  end

  defp header(_headers, _name), do: nil

  @doc """
  What the canvas draws inside a step's box (`FlowComponents`): its error
  and its `changes`, from the dry run's outcomes of that step, as rows
  `%{label, lines, more}` (`lines` `{:del | :add | :note, text}`, at most
  `#{@canvas_lines}`, `more` the lines left out). Worked out once per dry
  run (`FlowState`), not on every render. Empty when the step changed
  nothing. The inputs a step passed are on its box (`FlowCallInputs`).
  """
  @spec compact([map()]) :: [map()]
  def compact(steps), do: Enum.flat_map(steps, &outcome_rows/1)

  defp outcome_rows(step) do
    error =
      case {Map.get(step, :outcome), Map.get(step, :error)} do
        {:failed, error} when is_binary(error) ->
          [%{label: "Failed", lines: [{:del, cut(error)}], more: 0}]

        _ok ->
          []
      end

    error ++ change_rows(Map.get(step, :changes))
  end

  defp change_rows(%{kind: :body, side: side, body: body} = changes) do
    rows =
      if Map.get(body, :changed?, body.before != body.after) do
        {lines, more} =
          body.before
          |> ResponseDiffer.diff_bodies(body.after, Map.get(body, :content_type))
          |> String.split("\n")
          |> Enum.flat_map(fn
            "+++" <> _ -> []
            "---" <> _ -> []
            "-" <> text -> [{:del, cut(text)}]
            "+" <> text -> [{:add, cut(text)}]
            _same -> []
          end)
          |> take_lines()

        [
          %{
            label: if(side == :request, do: "Request body", else: "Response body"),
            lines: lines,
            more: more
          }
        ]
      else
        []
      end

    rows ++ answer_rows(Map.get(changes, :answer))
  end

  defp change_rows(%{kind: kind, before: old, after: new, changed: changed} = changes)
       when kind in [:request, :response] do
    head = head_notes(kind, old, new, changed)
    headers = header_lines(old.headers || %{}, new.headers || %{})
    {lines, more} = take_lines(head ++ headers)

    rows =
      if lines == [],
        do: [],
        else: [
          %{
            label: if(kind == :request, do: "Request", else: "Response"),
            lines: lines,
            more: more
          }
        ]

    rows ++ answer_rows(Map.get(changes, :answer))
  end

  defp change_rows(_none), do: []

  # A request head's method and URL, a response head's status, when changed.
  defp head_notes(:request, old, new, changed) do
    Enum.filter(
      [
        changed.method && {:note, "#{old.method} → #{new.method}"},
        changed.url && {:note, cut(new.url)}
      ],
      & &1
    )
  end

  defp head_notes(:response, old, new, changed) do
    if changed.status, do: [{:note, "status #{old[:status]} → #{new[:status]}"}], else: []
  end

  defp answer_rows(%{} = answer) do
    body =
      case Map.get(answer, :body) do
        text when is_binary(text) and text != "" ->
          text |> String.split("\n") |> Enum.reject(&(&1 == "")) |> Enum.map(&{:note, cut(&1)})

        _none ->
          []
      end

    {lines, more} = take_lines([{:add, "status #{Map.get(answer, :status)}"} | body])
    [%{label: "Answers", lines: lines, more: more}]
  end

  defp answer_rows(_none), do: []

  # Headers added, removed or given another value, by name.
  defp header_lines(old, new) do
    old = Map.new(old, fn {name, value} -> {to_string(name), value} end)
    new = Map.new(new, fn {name, value} -> {to_string(name), value} end)

    removed =
      for {name, value} <- old, not Map.has_key?(new, name), do: {:del, cut("#{name}: #{value}")}

    set =
      for {name, value} <- new, Map.get(old, name) != value do
        {:add, cut("#{name}: #{value}")}
      end

    Enum.sort(removed ++ set)
  end

  defp take_lines(lines) do
    {Enum.take(lines, @canvas_lines), max(length(lines) - @canvas_lines, 0)}
  end

  @doc """
  The rows a recorded step's box draws (Executions' As recorded), as
  `compact/1` draws a dry run's: its error when it failed, then each write
  its Changes record names (`PipelineExecutionComponents.step_changes/2`,
  masked under `scope`): where, then the value before and after. A body's
  write is its size before and after (`323 bytes` → `317 bytes`): a
  recording keeps no body.
  """
  @spec recorded_rows(map(), String.t() | nil) :: [map()]
  def recorded_rows(step, scope) do
    # A step records each phase it ran in under that phase's key: a body
    # step that failed on the response body did so there, its head entry
    # skipped.
    error =
      [step | Enum.map([:request_body, :response, :response_body], &field(step, &1))]
      |> Enum.filter(&is_map/1)
      |> Enum.find_value([], fn phase ->
        case {field(phase, :outcome), field(phase, :error)} do
          {outcome, error} when outcome in ["failed", :failed] and is_binary(error) ->
            [%{label: "Failed", lines: [{:del, cut(error)}], more: 0}]

          _ok ->
            nil
        end
      end)

    writes =
      step
      |> PipelineExecutionComponents.step_changes(scope)
      |> Enum.map(fn change ->
        lines =
          [change.old && {:del, cut(change.old)}, change.new && {:add, cut(change.new)}]
          |> Enum.filter(& &1)

        {lines, more} = take_lines(if(lines == [], do: [{:note, change.op}], else: lines))
        %{label: change.label, lines: lines, more: more}
      end)

    error ++ writes
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc "`text` cut to what a box shows of a line."
  @spec cut(term()) :: String.t()
  def cut(text) do
    text = to_string(text)

    if String.length(text) > @canvas_line_chars,
      do: String.slice(text, 0, @canvas_line_chars) <> "…",
      else: text
  end

  defp phase_label(%{kind: :request}), do: "Request head"
  defp phase_label(%{kind: :response}), do: "Response head"
  defp phase_label(%{kind: :body, side: :request}), do: "Request body"
  defp phase_label(%{kind: :body, side: :response}), do: "Response body"
end
