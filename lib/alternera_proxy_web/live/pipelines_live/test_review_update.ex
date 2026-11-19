defmodule AlterneraProxyWeb.PipelinesLive.TestReviewUpdate do
  @moduledoc """
  One item of the update review of pipeline tests (spec 067 S7, FR-045),
  the second mode of `PipelinesLive.TestReview`: a staleness finding on a
  test's stub (`TestUpdateCandidate` with `pipeline_test_stub_id`), shown
  as the test, its pipeline, which stub (the upstream's answer, or a
  Request step's call), when the change was detected, and the change: the
  status, the header diff and the body diff. A status-only or body-drift
  finding has no body diff and says so in a sentence.

  The recorded values (header values, the body diff) are masked for a
  viewer who sees recorded values masked (`MaskingAccess`), as the Tests
  panel masks a failing expectation's values; one who sees values still
  sees what the tenant's lists hide masked.

  `load/3` reads the candidate's exchange and what **Ignore this field**
  offers for the item (`PipelineTests.update_ignorable/4`), numbered for
  the buttons (`pipeline-test-review-update-ignore-<n>-test|tenant`). The
  exchange may be gone (retention): then nothing is offered, and the item
  says why.
  """

  use Phoenix.Component

  require Logger

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_detail_list: 1]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.TestDisplayMasking
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @doc """
  The candidate's exchange (nil when it is gone or cannot be read, logged)
  and the Ignore this field options as `{field, n}`.
  """
  @spec load(map(), term(), String.t()) :: %{
          exchange: map() | nil,
          options: [{tuple(), integer()}]
        }
  def load(%{candidate: candidate, test: test, stub: stub}, user, tenant_id) do
    case exchange(candidate, user, tenant_id) do
      nil ->
        %{exchange: nil, options: []}

      exchange ->
        options =
          test
          |> PipelineTests.update_ignorable(candidate, stub, exchange)
          |> Enum.with_index()

        %{exchange: exchange, options: options}
    end
  end

  defp exchange(%{exchange_id: nil} = candidate, _user, _tenant_id) do
    Logger.warning("[PipelinesLive.TestReviewUpdate] Candidate #{candidate.id} names no exchange")

    nil
  end

  defp exchange(candidate, user, tenant_id) do
    case Ash.get(HttpExchange, candidate.exchange_id, actor: user, tenant: tenant_id) do
      {:ok, %{} = exchange} ->
        exchange

      {:ok, nil} ->
        Logger.warning(
          "[PipelinesLive.TestReviewUpdate] Exchange #{candidate.exchange_id} of candidate " <>
            "#{candidate.id} is gone"
        )

        nil

      {:error, error} ->
        Logger.warning(
          "[PipelinesLive.TestReviewUpdate] Exchange #{candidate.exchange_id} of candidate " <>
            "#{candidate.id} could not be read: #{inspect(error)}"
        )

        nil
    end
  end

  @doc "Which stub a finding is about, in words."
  @spec stub_label(map()) :: String.t()
  def stub_label(%{kind: :call, ordinal: ordinal, step_id: step_id}),
    do: "Call #{(ordinal || 0) + 1} of step #{step_id}"

  def stub_label(_upstream), do: "The upstream's answer"

  # ── render ─────────────────────────────────────────────────────────────

  @doc "The item: what changed, and the Ignore this field options."
  attr :entry, :map, required: true, doc: "`%{candidate, test, stub}`"
  attr :exchange, :map, default: nil
  attr :options, :list, default: []
  attr :masked, :boolean, default: true
  attr :tenant_wide, :boolean, default: false, doc: "may ignore a body path in every test"
  attr :busy, :boolean, default: false
  attr :timezone, :string, default: "UTC"
  attr :target, :any, required: true

  def details(assigns) do
    candidate = shown_candidate(assigns.entry.candidate, assigns.masked)

    assigns =
      assign(assigns,
        candidate: candidate,
        stub: assigns.entry.stub,
        comparison: Map.get(candidate.diff_summary || %{}, "comparison"),
        headers: header_rows(candidate.headers_diff)
      )

    ~H"""
    <div id="pipeline-test-review-update" class="space-y-4">
      <.alternera_detail_list layout="inline" size="xs" label_width="w-28">
        <:item label="Saved answer">
          <span id="pipeline-test-review-update-stub">{stub_label(@stub)}</span>
        </:item>
        <:item label="Detected">
          <span id="pipeline-test-review-update-detected">
            {format_time(@candidate.detected_at, @timezone)}
          </span>
        </:item>
        <:item label="Status">
          <span
            id="pipeline-test-review-update-status"
            data-changed={to_string(@candidate.status_code_changed == true)}
          >
            {status_text(@candidate, @stub, @exchange)}
          </span>
        </:item>
      </.alternera_detail_list>

      <p
        :if={summary_text(@comparison)}
        id="pipeline-test-review-update-summary"
        class="text-xs text-gray-700 dark:text-gray-300"
      >
        {summary_text(@comparison)}
      </p>

      <div :if={@headers != []}>
        <h4 class="text-xs font-semibold text-gray-900 dark:text-gray-100 mb-1">Headers</h4>
        <table
          id="pipeline-test-review-update-headers"
          class="alternera-table alternera-table-compact text-xs"
        >
          <thead>
            <tr>
              <th>Header</th>
              <th>Change</th>
              <th>Saved</th>
              <th>Now</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @headers} data-header={row.name}>
              <td class="font-mono">{row.name}</td>
              <td>{row.change}</td>
              <td class="font-mono [overflow-wrap:anywhere]">{value(row.old, @masked)}</td>
              <td class="font-mono [overflow-wrap:anywhere]">{value(row.new, @masked)}</td>
            </tr>
          </tbody>
        </table>
      </div>

      <div :if={is_binary(@candidate.response_diff) and @candidate.response_diff != ""}>
        <h4 class="text-xs font-semibold text-gray-900 dark:text-gray-100 mb-1">Body</h4>
        <p
          :if={@masked}
          id="pipeline-test-review-update-body-masked"
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          The body diff is recorded traffic, masked for you.
        </p>
        <pre
          :if={not @masked}
          id="pipeline-test-review-update-body"
          class="max-h-[40vh] overflow-auto rounded-md border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900 p-3 text-xs font-mono text-gray-900 dark:text-gray-100 whitespace-pre-wrap break-all"
        >{@candidate.response_diff}</pre>
      </div>

      <div id="pipeline-test-review-update-ignore">
        <h4 class="text-xs font-semibold text-gray-900 dark:text-gray-100 mb-1">
          Ignore this field
        </h4>
        <.callout
          :if={is_nil(@exchange)}
          id="pipeline-test-review-update-exchange-gone"
          kind={:info}
          size={:sm}
        >
          <p>
            The exchange behind this update is gone, so no field can be offered. Update the saved answer or dismiss the update.
          </p>
        </.callout>
        <p
          :if={@exchange && @options == []}
          id="pipeline-test-review-update-ignore-none"
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          No field to ignore: update the saved answer, or dismiss the update.
        </p>
        <div :if={@options != []} class="flex flex-col items-start gap-1">
          <%= for {field, n} <- @options do %>
            <div class="flex flex-wrap items-center gap-1">
              <button
                type="button"
                id={"pipeline-test-review-update-ignore-#{n}-test"}
                phx-click="review_update_ignore"
                phx-value-option={n}
                phx-value-scope="test"
                phx-target={@target}
                disabled={@busy}
                class="alternera-btn alternera-btn-outline alternera-btn-xs"
              >
                <span>Ignore <span class="font-mono">{field_name(field)}</span> in this test</span>
              </button>
              <button
                :if={@tenant_wide and match?({:body, _, _}, field)}
                type="button"
                id={"pipeline-test-review-update-ignore-#{n}-tenant"}
                phx-click="review_update_ignore"
                phx-value-option={n}
                phx-value-scope="tenant"
                phx-target={@target}
                disabled={@busy}
                title="Left out of the body comparison of every test of this tenant, mocks' too"
                class="alternera-btn alternera-btn-outline alternera-btn-xs"
              >
                <span>Ignore <span class="font-mono">{field_name(field)}</span> in every test</span>
              </button>
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp field_name({_kind, _type, name}), do: name

  defp status_text(candidate, stub, exchange) do
    now = exchange && exchange.status_code

    cond do
      candidate.status_code_changed == true and now ->
        "Changed: #{stub.status_code} saved, #{now} now"

      candidate.status_code_changed == true ->
        "Changed from #{stub.status_code} (the exchange is gone)"

      true ->
        "Unchanged (#{stub.status_code})"
    end
  end

  defp summary_text("status_only"),
    do:
      "The upstream now answers with another status; the bodies were not compared. " <>
        "Updating takes the answer of a recent exchange."

  defp summary_text("body_drift"),
    do:
      "Recent traffic answers with a body of another shape; the body was not compared " <>
        "line by line. Updating takes the answer of a representative exchange."

  defp summary_text("body_not_compared"),
    do: "The content type changed, so the bodies were not compared."

  defp summary_text("structure"),
    do:
      "This test compares the saved answer's structure only: key paths added or removed, " <>
        "the kind of content and the watched headers' presence, never a value."

  defp summary_text(_comparison), do: nil

  # `ResponseDiffer.diff_headers/2` entries: atom keys fresh from the
  # differ, string keys once stored.
  defp header_rows(diff) when is_map(diff) do
    diff
    |> Enum.map(fn {name, change} ->
      kind = field(change, :change)

      {old, new} =
        case kind do
          "added" -> {nil, field(change, :value)}
          "removed" -> {field(change, :value), nil}
          _changed -> {field(change, :old), field(change, :new)}
        end

      %{name: to_string(name), change: kind || "changed", old: old, new: new}
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp header_rows(_diff), do: []

  defp field(change, key) when is_map(change),
    do: Map.get(change, key) || Map.get(change, to_string(key))

  defp field(_change, _key), do: nil

  # A viewer who sees values (`masked` false) still sees what the tenant's
  # lists hide masked, as the MCP review tools show a candidate: a masked
  # header's values and the body diff's masked text. A masked viewer sees
  # no values at all (`value/2`).
  defp shown_candidate(%{tenant_id: tenant_id} = candidate, false) when is_binary(tenant_id) do
    %{
      candidate
      | headers_diff: TestDisplayMasking.headers_diff(candidate.headers_diff || %{}, tenant_id),
        response_diff: TestDisplayMasking.body_diff(candidate.response_diff, tenant_id)
    }
  end

  defp shown_candidate(candidate, _masked), do: candidate

  defp value(nil, _masked), do: "none"
  defp value(_value, true), do: DataMasker.mask_value()
  defp value(value, false) when is_binary(value), do: String.slice(value, 0, 300)
  defp value(value, false), do: inspect(value, limit: 20, printable_limit: 300)

  defp format_time(at, timezone), do: FormatHelpers.format_timestamp(at, timezone, "")
end
