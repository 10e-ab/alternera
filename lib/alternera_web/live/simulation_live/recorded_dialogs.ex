defmodule AlterneraWeb.SimulationLive.RecordedDialogs do
  @moduledoc """
  What a simulation's page draws of `SimulationLive.FromRecorded`: the tab of
  the **Add saved request** dialog that lists recorded traffic, the dialog
  that makes mocks of recorded answers, and what is said once they are made.
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.SimulationLive.FromRecorded
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Tests.SimulationParts

  # -- requests --------------------------------------------------------------

  attr :recorded, :map, required: true, doc: "`SimulationLive`'s search: see `searched/0` there"
  attr :timezone, :string, required: true

  def recorded_requests(assigns) do
    ~H"""
    <form
      id="simulation-recorded-find-form"
      phx-change="find_recorded"
      phx-submit="find_recorded"
      class="mb-3 mt-4 flex flex-wrap gap-3"
    >
      <label class="min-w-0 flex-1 basis-48 text-xs font-medium">
        <span class="mb-1 block">Search by host or path</span>
        <input
          type="search"
          id="simulation-recorded-find"
          name="find"
          value={@recorded.find}
          placeholder="orders"
          autocomplete="off"
          phx-debounce="300"
          class="alternera-input-sm w-full"
        />
      </label>
      <label class="text-xs font-medium">
        <span class="mb-1 block">Time</span>
        <select id="simulation-recorded-hours" name="hours" class="alternera-input-sm">
          <option
            :for={{hours, label} <- FromRecorded.ranges()}
            value={hours}
            selected={hours == @recorded.hours}
          >
            {label}
          </option>
        </select>
      </label>
    </form>
    <p :if={@recorded.state == :loading} id="simulation-recorded-loading" class="text-sm">
      Reading recorded traffic…
    </p>
    <p :if={@recorded.state == :failed} id="simulation-recorded-failed" role="alert" class="text-sm">
      The recorded traffic could not be read. Try again, or choose a shorter time.
    </p>
    <p
      :if={@recorded.state == :ready and @recorded.rows == []}
      id="simulation-recorded-none"
      class="text-sm"
    >
      No client made such a request {@recorded.among}.
    </p>
    <ul
      :if={@recorded.rows != []}
      id="simulation-recorded-list"
      aria-busy={to_string(@recorded.state == :loading)}
      class="divide-y divide-gray-200 dark:divide-gray-700"
    >
      <li :for={row <- @recorded.rows} id={"simulation-recorded-#{row.id}"} class="py-2 text-sm">
        <div class="flex items-center justify-between gap-3">
          <div class="min-w-0">
            <div class="break-all">
              <span class="font-mono text-xs">{row.method}</span>
              <strong>{row.host}</strong><span class="font-mono text-xs">{row.path}</span>
            </div>
            <div class="mt-0.5 text-xs text-gray-600 dark:text-gray-300">
              <.status status={row.status} />
              Latest {FormatHelpers.format_timestamp(row.at, @timezone)}, {times(row.count)}
              {@recorded.among}
            </div>
          </div>
          <.alternera_button
            :if={@recorded.chosen != row.id}
            id={"simulation-recorded-choose-#{row.id}"}
            variant="secondary"
            size="sm"
            phx-click="choose_recorded"
            phx-value-id={row.id}
            aria-label={"Choose #{FromRecorded.name(row)}"}
          >
            Choose
          </.alternera_button>
        </div>
        <form
          :if={@recorded.chosen == row.id}
          id="simulation-recorded-save-form"
          phx-submit="save_recorded"
          class="mt-2"
        >
          <div class="flex flex-wrap items-end gap-2">
            <label class="min-w-0 flex-1 basis-48 text-xs font-medium">
              <span class="mb-1 block">Name</span>
              <input
                type="text"
                id="simulation-recorded-name"
                name="name"
                value={@recorded.name}
                required
                maxlength="200"
                autocomplete="off"
                phx-mounted={JS.focus()}
                aria-describedby={@recorded.error && "simulation-recorded-error"}
                class={["alternera-input-sm w-full", @recorded.error && "alternera-input-error"]}
              />
            </label>
            <.alternera_button
              type="button"
              variant="secondary"
              size="sm"
              phx-click="choose_recorded"
              phx-value-id=""
            >
              Cancel
            </.alternera_button>
            <.alternera_button
              id="simulation-recorded-save"
              type="submit"
              size="sm"
              phx-disable-with="Saving…"
            >
              Save and add
            </.alternera_button>
          </div>
          <p
            :if={@recorded.error}
            id="simulation-recorded-error"
            role="alert"
            class="mt-1 text-xs text-red-700 dark:text-red-300"
          >
            {@recorded.error}
          </p>
          <p class="mt-1 text-xs text-gray-600 dark:text-gray-300">
            Saved with its headers and body as recorded, the credentials in them too, until it is
            deleted under Saved requests on the Tests page.
          </p>
        </form>
      </li>
    </ul>
    <p
      :if={@recorded.partial?}
      id="simulation-recorded-partial"
      class="mt-3 text-xs text-gray-600 dark:text-gray-300"
    >
      There is more traffic in this time than one search reads. Search for a host or path, or
      choose a shorter time, to find older requests.
    </p>
    <p
      :if={@recorded.rows != []}
      class="mt-3 text-xs text-gray-600 dark:text-gray-300"
    >
      Requests with the same method, host and path are listed once. What simulations sent and
      what pipelines called is left out.
    </p>
    """
  end

  defp times(1), do: "once"
  defp times(count), do: "#{SimulationParts.number(count)} times"

  attr :status, :integer, default: nil

  # The number says it; the colour goes with it.
  defp status(assigns) do
    ~H"""
    <.alternera_badge color={
      cond do
        @status == nil -> "gray"
        @status >= 400 -> "orange"
        true -> "sky"
      end
    }>
      {@status || "No answer"}
    </.alternera_badge>
    """
  end

  # -- answers ---------------------------------------------------------------

  attr :dialog, :map,
    required: true,
    doc: "the `answers`, their `names` by saved request, the `reach`, `without`, and the `error`"

  def answer_dialog(assigns) do
    assigns = assign(assigns, :rows, rows(assigns.dialog))

    ~H"""
    <.alternera_modal
      id="simulation-answer-dialog"
      show
      title={
        if length(@rows) == 1,
          do: "Answer with the recorded answer",
          else: "Answer with the recorded answers"
      }
      size="xl"
      on_cancel="close_dialog"
    >
      <:body>
        <form
          id="simulation-answer-form"
          phx-change="change_answer"
          phx-submit="create_mocks"
          class="space-y-4 text-sm"
        >
          <p>
            {if length(@rows) == 1,
              do: "Creates a mock of the answer that was recorded, and adds a rule that uses it.",
              else: "Creates a mock of each answer that was recorded, and adds a rule for each."}
          </p>
          <.callout :if={@dialog.error} kind={:error} id="simulation-answer-error" role="alert">
            {@dialog.error}
          </.callout>
          <div
            :for={answer <- @rows}
            id={"simulation-answer-#{answer.saved_request_id}"}
            class="space-y-2 border-t border-gray-200 pt-3 first-of-type:border-t-0 first-of-type:pt-0 dark:border-gray-700"
          >
            <label class="block text-xs font-medium">
              <span class="mb-1 block">Name of the mock</span>
              <input
                type="text"
                id={"simulation-answer-name-#{answer.saved_request_id}"}
                name={"names[#{answer.saved_request_id}]"}
                value={@dialog.names[answer.saved_request_id]}
                required
                maxlength="200"
                autocomplete="off"
                phx-debounce="300"
                class="alternera-input-sm w-full"
              />
            </label>
            <.alternera_detail_list layout="inline" label_width="w-20">
              <:item label="Answers">
                <span class="break-all">
                  <span class="font-mono text-xs">{answer.method}</span>
                  {answer.host}<span class="font-mono text-xs">{if @dialog.reach == "path",
                    do: answer.path,
                    else: ", every path"}</span>
                </span>
              </:item>
              <:item label="With">
                <.status status={answer.status} />
                {answer.content_type || "no content type"}, {FormatHelpers.format_bytes(answer.size)}
              </:item>
            </.alternera_detail_list>
            <pre
              :if={answer.preview}
              class="max-h-32 overflow-auto whitespace-pre-wrap break-all rounded border border-gray-200 bg-gray-50 p-2 font-mono text-xs dark:border-gray-700 dark:bg-gray-900/60"
              phx-no-format
            >{answer.preview}</pre>
            <p :if={answer.cut?} class="text-xs text-gray-600 dark:text-gray-300">
              Only the first part of this answer was recorded, and the mock gives that part.
            </p>
          </div>
          <fieldset>
            <legend class="mb-1 text-xs font-medium">Path</legend>
            <label class="flex items-center gap-2">
              <input
                type="radio"
                id="simulation-answer-reach-path"
                name="reach"
                value="path"
                checked={@dialog.reach == "path"}
                class="alternera-radio"
              /> {if length(@dialog.answers) == 1, do: "Only this path", else: "Only these paths"}
            </label>
            <label class="mt-1 flex items-center gap-2">
              <input
                type="radio"
                id="simulation-answer-reach-host"
                name="reach"
                value="host"
                checked={@dialog.reach == "host"}
                class="alternera-radio"
              /> Every path on the host
            </label>
          </fieldset>
          <p
            :if={@dialog.without > 0}
            id="simulation-answer-without"
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {if @dialog.without == 1,
              do:
                "Another request that goes there has no recorded answer left, so it is not covered.",
              else:
                "#{@dialog.without} other requests that go there have no recorded answer left, so they are not covered."}
          </p>
          <p class="text-xs text-gray-600 dark:text-gray-300">
            A mock made here is switched off, so it answers no ordinary traffic, only simulations
            that choose it.
          </p>
        </form>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
        <.alternera_button
          id="simulation-answer-create"
          type="submit"
          form="simulation-answer-form"
          phx-disable-with="Creating…"
        >
          {if length(@rows) == 1,
            do: "Create mock and add rule",
            else: "Create #{length(@rows)} mocks and add rules"}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  @doc "The answers a mock is made of: with every path, one for each method, since the first rule decides."
  @spec rows(map()) :: [map()]
  def rows(%{reach: "host", answers: answers}), do: Enum.uniq_by(answers, & &1.method)
  def rows(%{answers: answers}), do: answers

  attr :made, :list, required: true, doc: "the mocks made on this page since it was last saved"
  attr :tenant_query, :map, required: true

  def made(assigns) do
    ~H"""
    <.callout :if={@made != []} kind={:success} id="simulation-made" role="status">
      <:title>
        {if length(@made) == 1, do: "The mock was created", else: "The mocks were created"}
      </:title>
      Save the simulation to keep the {if length(@made) == 1,
        do: "rule that uses it",
        else: "rules that use them"}.
      <ul class="mt-1">
        <li :for={mock <- @made}>
          {mock.name}:
          <.link
            id={"simulation-made-#{mock.id}"}
            href={SystemsComponents.href(@tenant_query, "/tests/#{mock.id}/edit")}
            target="_blank"
            class="text-blue-600 hover:underline dark:text-blue-400"
          >edit the mock</.link>
        </li>
      </ul>
    </.callout>
    """
  end
end
