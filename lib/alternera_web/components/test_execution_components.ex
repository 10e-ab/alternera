defmodule AlterneraWeb.Components.TestExecutionComponents do
  @moduledoc """
  Timing readouts for a test execution, shared by every surface that shows one.

  A test execution costs two separate things, measured by different code:

    * MATCHING — finding the test, either through the tenant's compiled module
      or the interpreted matcher.
    * EXECUTION — serving a mock's response, or evaluating a spy's assertions
      once the upstream response is in.

  Neither includes the upstream round trip, and a mock's configured response
  delay is deliberate waiting rather than cost, so it is reported apart from
  both (see `response_delay_us/1`), and so is the time a request queued for the
  mock's concurrency limit (see `queue_wait_us/1`).

  These live here because three surfaces render them — the Executions tab, its
  detail modal, and the monitor's exchange detail — and they had drifted: the
  monitor showed the execution slice alone under the label "Evaluation time",
  which made a slow match look free, and the modal showed no timing at all.
  """

  use Phoenix.Component
  import AlterneraWeb.Components.Duration, only: [format_us: 1]

  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_detail_list: 1]

  alias Alternera.Testing.Review.Assertions, as: ReviewAssertions
  alias Alternera.Testing.TestDisplayMasking
  alias AlterneraWeb.Components.MaskedValue

  @doc """
  Total cost of an execution: matching + execution.

  This is the figure the Executions tab's Duration column shows, so the views
  can be reconciled without adding the parts up by hand.

  nil only when neither part was recorded; a missing half counts as 0, since
  executions written before matching was measured stored 0 anyway.
  """
  def total_duration_us(execution) do
    matching = Map.get(execution, :matching_duration_us)
    executing = Map.get(execution, :execution_duration_us)

    case {matching, executing} do
      {nil, nil} -> nil
      {m, e} -> (m || 0) + (e || 0)
    end
  end

  @doc """
  The mock response delay actually slept, in microseconds, or nil.

  Deliberately NOT part of `total_duration_us/1`: a configured delay is waiting
  the user asked for, not proxy cost, and it used to sit inside the recorded
  execution time where it dwarfed everything else.
  """
  def response_delay_us(execution) do
    case Map.get(execution, :matched_conditions) do
      %{} = matched ->
        us = Map.get(matched, :response_delay_us) || Map.get(matched, "response_delay_us")

        if is_integer(us) and us > 0 do
          us
        else
          # Executions recorded before the sleep was measured only have the
          # configured value; ms → µs so the display is consistent.
          ms = Map.get(matched, :response_delay_ms) || Map.get(matched, "response_delay_ms")
          if is_integer(ms) and ms > 0, do: ms * 1000
        end

      _ ->
        nil
    end
  end

  @doc """
  The time a request queued for its mock's concurrency limit, in microseconds,
  or nil when it did not queue.

  NOT part of `total_duration_us/1`, like the response delay: the executor takes
  it out of the measured window (`TestExecutor.subtract_response_delay/2`).
  """
  def queue_wait_us(execution) do
    case Map.get(execution, :matched_conditions) do
      %{} = matched ->
        us = Map.get(matched, :queue_wait_us) || Map.get(matched, "queue_wait_us")
        if is_integer(us) and us > 0, do: us

      _ ->
        nil
    end
  end

  @doc """
  Why the mock's concurrency limit refused this request, in words, or nil when
  it did not. The execution of a refused request is a success, as a mock's is
  whatever it answers, so this line is what tells the two apart.
  """
  def over_limit_text(execution) do
    case Map.get(execution, :matched_conditions) do
      %{} = matched ->
        case Map.get(matched, :over_limit) || Map.get(matched, "over_limit") do
          reason when reason in [:queue_full, "queue_full"] -> "Refused: queue full"
          reason when reason in [:queue_timeout, "queue_timeout"] -> "Refused: queue timeout"
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  An execution's recorded response body as a record `body_display/1` accepts,
  or nil when the execution captured no body.

  A test execution stores a response SNAPSHOT — a plain jsonb map of
  status/headers/body, not an HTTP exchange row — so the shared body component
  cannot read it directly. Rather than hand-rolling a second body renderer for
  this one modal (which is how it ended up as an unformatted `<pre>`), the
  snapshot is presented as the handful of fields that component looks up.

  The snapshot is written with atom keys and read back from jsonb with string
  keys, so both are accepted.
  """
  def response_body_record(execution) do
    snapshot = Map.get(execution, :response_snapshot) || %{}
    body = snapshot_get(snapshot, "body") || snapshot_get(snapshot, "body_preview")

    if is_binary(body) and body != "" do
      %{
        id: Map.get(execution, :id),
        response_storage_type: :inline_text,
        response_text_body: body,
        response_content_type: snapshot_content_type(snapshot),
        response_body_size: byte_size(body),
        response_is_truncated: snapshot_get(snapshot, "body_truncated") == true
      }
    end
  end

  defp snapshot_get(snapshot, key) when is_map(snapshot) do
    Map.get(snapshot, key) || Map.get(snapshot, String.to_existing_atom(key))
  rescue
    # An atom key that has never existed in this VM cannot be in the map either
    ArgumentError -> Map.get(snapshot, key)
  end

  defp snapshot_get(_snapshot, _key), do: nil

  # Header casing is preserved as it arrived, so the lookup is case-insensitive.
  defp snapshot_content_type(snapshot) do
    case snapshot_get(snapshot, "headers") do
      headers when is_map(headers) ->
        Enum.find_value(headers, fn {k, v} ->
          if is_binary(k) and String.downcase(k) == "content-type", do: v
        end)

      _ ->
        nil
    end
  end

  @doc """
  Whether the expected and the actual value of assertion result `item` were
  redacted before they were stored, and whether either is `masked` in `item`
  for the viewer. `item` may be masked for display, which hides the redaction
  marker and can make two different values equal, so the values are read from
  `execution`. Only the answers are returned, never a stored value.

  A result without its stored counterpart is `masked` when a value of it is
  the mask token.
  """
  @spec redacted_values(map(), map()) :: %{
          expected: boolean(),
          actual: boolean(),
          masked: boolean()
        }
  def redacted_values(execution, item) do
    id = result_id(item)
    shown = compared_values(item)

    found =
      id && Enum.find(ReviewAssertions.result_list(execution), &(result_id(&1) == id))

    {expected, actual} = stored = if found, do: compared_values(found), else: shown

    %{
      expected: TestDisplayMasking.redacted_actual?(expected),
      actual: TestDisplayMasking.redacted_actual?(actual),
      masked:
        if(found,
          do: shown != stored,
          else: shown |> Tuple.to_list() |> Enum.any?(&MaskedValue.token?/1)
        )
    }
  end

  defp compared_values(item),
    do: {item["expected"] || item[:expected], item["actual"] || item[:actual]}

  defp result_id(item), do: item["assertion_id"] || item[:assertion_id]

  @doc """
  The timing breakdown as a labelled list, for a detail panel or modal.
  """
  attr :execution, :map, required: true
  attr :class, :string, default: nil

  def timing_breakdown(assigns) do
    assigns =
      assigns
      |> assign(:matching_us, Map.get(assigns.execution, :matching_duration_us))
      |> assign(:execution_us, Map.get(assigns.execution, :execution_duration_us))
      |> assign(:delay_us, response_delay_us(assigns.execution))
      |> assign(:queue_us, queue_wait_us(assigns.execution))
      |> assign(:total_us, total_duration_us(assigns.execution))

    ~H"""
    <.alternera_detail_list layout="rows" class={@class}>
      <:item label="Matching:">
        {format_us(@matching_us)}
      </:item>
      <:item label="Execution:">
        {format_us(@execution_us)}
      </:item>
      <:item :if={@total_us} label="Total:" class="font-medium">
        {format_us(@total_us)}
      </:item>
      <%!-- After the total, not between the parts and their sum: the delay is
            not one of the addends, and sitting mid-list it read like one. --%>
      <:item
        :if={@delay_us}
        label="Response Delay:"
        class="text-amber-600 dark:text-amber-400"
        title="Deliberate mock response delay — excluded from Execution and Total"
      >
        {format_us(@delay_us)}
      </:item>
      <:item
        :if={@queue_us}
        label="Queued:"
        class="text-amber-600 dark:text-amber-400"
        title="Waiting for the mock's concurrency limit — excluded from Execution and Total"
      >
        {format_us(@queue_us)}
      </:item>
    </.alternera_detail_list>
    """
  end

  @doc """
  The same numbers on one line, for the monitor's exchange detail.

  Renders nothing when neither part was recorded, rather than a row of dashes:
  spy rows written before matching was measured have only the one figure.
  """
  attr :execution, :map, required: true

  def timing_line(assigns) do
    assigns =
      assigns
      |> assign(:matching_us, Map.get(assigns.execution, :matching_duration_us) || 0)
      |> assign(:execution_us, Map.get(assigns.execution, :execution_duration_us) || 0)
      |> assign(:delay_us, response_delay_us(assigns.execution))
      |> assign(:queue_us, queue_wait_us(assigns.execution))
      |> assign(:total_us, total_duration_us(assigns.execution))

    ~H"""
    <div :if={@total_us} class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs">
      <span class="text-gray-500 dark:text-gray-300">
        Matching {format_us(@matching_us)}
      </span>
      <span class="text-gray-500 dark:text-gray-300">
        Execution {format_us(@execution_us)}
      </span>
      <span class="font-medium text-gray-700 dark:text-gray-300">
        {format_us(@total_us)} total test time
      </span>
      <%!-- After the total, not between the parts and their sum: the delay is
            not one of the addends, and sitting mid-list it read like one. --%>
      <span
        :if={@delay_us}
        class="text-amber-600 dark:text-amber-400"
        title="Deliberate mock response delay — excluded from the total"
      >
        Delay {format_us(@delay_us)}
      </span>
      <span
        :if={@queue_us}
        class="text-amber-600 dark:text-amber-400"
        title="Waiting for the mock's concurrency limit — excluded from the total"
      >
        Queued {format_us(@queue_us)}
      </span>
    </div>
    """
  end
end
