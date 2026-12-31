defmodule AlterneraWeb.MigrationsLive.Components do
  @moduledoc """
  What the list of migrations (`MigrationsLive`), the page of one
  (`MigrationsLive.Show`) and the part of a spec's or a request's page that
  lists its own (`MigrationsLive.Section`) share: a migration's requests in words
  (`requests_words/1`), and how what it says of each environment
  (`Testing.MigrationState`) is drawn.
  """

  use AlterneraWeb, :html

  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.TenantFeatures
  alias AlterneraWeb.PipelinesLive.FlowGraph

  import Alternera.Testing.MigrationState
  import AlterneraWeb.SystemsLive.Components, only: [href: 2]

  @doc "A migration's requests in words: `POST /orders*`, or the conditions one by one."
  @spec requests_words(MigrationUnit.t()) :: String.t()
  def requests_words(%{conditions: []}), do: "All requests"

  def requests_words(%{conditions: conditions}) do
    words = Enum.map(conditions, &plain/1)

    if Enum.all?(words, &(elem(&1, 1) != nil)),
      do: words |> Enum.sort() |> Enum.map_join(" ", &elem(&1, 1)),
      else: FlowGraph.conditions_text(conditions, 80)
  end

  # A method and a path that say all there is to say, the method first.
  defp plain(%{"negate" => negate}) when negate not in [nil, false, "false"], do: {2, nil}

  defp plain(%{"type" => "method", "value" => value}),
    do: {0, value |> List.wrap() |> Enum.join(",")}

  defp plain(%{"type" => "path"} = condition) do
    if condition["operator"] in [nil, "equals", "wildcard", "template"],
      do: {1, condition["pattern"] || condition["value"]},
      else: {1, nil}
  end

  defp plain(_condition), do: {2, nil}

  @doc "Whether the tenant sees migrations: they are pipelines', so both have to be on."
  @spec available?(String.t() | nil) :: boolean()
  def available?(nil), do: false

  def available?(tenant_id),
    do: TenantFeatures.on?(tenant_id, :migrations) and TenantFeatures.on?(tenant_id, :pipelines)

  @doc """
  `compared_words/1`'s badge colour: sky only when all are the same, orange while a
  difference is open or the new pipeline fails.
  """
  @spec compared_colour(map()) :: String.t()
  def compared_colour(%{compared: 0}), do: "gray"

  def compared_colour(%{counts: %{different: different, failing: failing}})
      when different > 0 or failing > 0,
      do: "orange"

  def compared_colour(%{counts: %{decided: 0, not_compared: 0}}), do: "sky"
  def compared_colour(_place), do: "gray"

  attr :place, :any, required: true, doc: "the migration's place in one environment, or nil"

  @doc "Who answers in one environment, and how the comparison there came out."
  def answers(%{place: nil} = assigns) do
    ~H"""
    <span class="text-gray-600 dark:text-gray-300">Not there</span>
    """
  end

  def answers(assigns) do
    ~H"""
    <div class="font-semibold text-gray-900 dark:text-white">
      {cond do
        @place.stopped? -> "New pipeline does not run"
        @place.site.answers == :new -> "New pipeline answers"
        true -> "Old platform answers"
      end}
    </div>
    <div class="text-xs text-gray-600 dark:text-gray-300">
      {if @place.site.done, do: "Done", else: compared_words(@place)}
    </div>
    """
  end

  attr :row, :map, required: true

  @doc "What is next for a migration, as a badge."
  def next(assigns) do
    {words, tone} = next_words(assigns.row)
    colour = %{neutral: "gray", attention: "orange", good: "sky"}[tone]
    assigns = assign(assigns, words: words, colour: colour)

    ~H"""
    <.alternera_badge color={@colour}>{@words}</.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :tenant_query, :map, required: true
  attr :through, :boolean, default: false, doc: "whether to say which request each belongs to"

  @doc "Migrations as a table, a column for each environment they are in."
  def migrations_table(assigns) do
    assigns = assign(assigns, :columns, columns(assigns.rows))

    ~H"""
    <table id={@id} class="alternera-table text-sm">
      <thead>
        <tr>
          <th>Integration</th>
          <th :for={{_key, name} <- @columns}>{name}</th>
          <th :if={@through}>Through</th>
          <th>What's next</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={row <- @rows} id={"migration-#{row.unit.id}"}>
          <td class="!whitespace-normal">
            <.link
              class="font-semibold text-blue-600 hover:underline dark:text-blue-400"
              navigate={href(@tenant_query, "/migrations/#{row.unit.id}")}
            >
              {row.unit.name}
            </.link>
            <div class="text-xs text-gray-600 dark:text-gray-300 break-words">
              {requests_words(row.unit)}
            </div>
          </td>
          <td :for={{key, _name} <- @columns}>
            <.answers place={Enum.find(row.places, &(&1.key == key))} />
          </td>
          <td :if={@through} class="!whitespace-normal">
            <.link
              :if={row.unit.request}
              class="text-blue-600 hover:underline dark:text-blue-400"
              navigate={href(@tenant_query, "/requests/#{row.unit.request.id}")}
            >
              {row.unit.request.title}
            </.link>
            <span :if={!row.unit.request}>This spec</span>
          </td>
          <td><.next row={row} /></td>
        </tr>
      </tbody>
    </table>
    """
  end
end
