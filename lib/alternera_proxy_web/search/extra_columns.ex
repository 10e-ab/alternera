defmodule AlterneraProxyWeb.Search.ExtraColumns do
  @moduledoc """
  The Search results table's extra columns: row values the built-in
  columns do not show, offered by the Columns dialog and hidden until a
  table layout shows them.

  A type declares its extras with `column/4` in its `table_columns/0`
  (after the built-in columns) and passes them to its table component as
  `extra_columns`, which renders each one as a `:col` slot of
  `alternera_expandable_table/1`. The cells are rendered on every row with
  the `hidden` class and the layout's CSS shows them
  (`AlterneraProxyWeb.Search.TableLayouts`), so showing one re-sends no
  rows; a Search page holds 20 rows, and the Monitor's tables get no
  extras.

  Only values the viewer may see whatever the masking settings go here:
  nothing read from headers, query strings or bodies, which are masked in
  the details. A URL is shown without its query string, as the URL column
  is.

  The key is the label slugified, because that is the `data-col-id` the
  table gives a column.
  """

  use Phoenix.Component
  import AlterneraProxyWeb.Components.Duration, only: [format_us: 1, format_ms: 1]
  import AlterneraProxyWeb.Components.OutsideMark, only: [outside_mark: 1]

  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @type format ::
          :text
          | :mono
          | :integer
          | :reductions
          | :bytes
          | :duration_us
          | :duration_ms
          | :datetime
          | :bool
          | :url

  @doc """
  An extra column: `label`, the row field it shows (or a 1-arity function
  of the row), the format and the Tailwind width class. A reduction
  column takes `outside:`, a 1-arity function of the row answering the
  `!` mark's title when its count leaves out work outside the BEAM
  (`Components.OutsideMark`), nil otherwise.
  """
  def column(label, field_or_fun, format, width, opts \\ []) do
    {field, value} =
      if is_function(field_or_fun, 1), do: {nil, field_or_fun}, else: {field_or_fun, nil}

    %{
      key: slug(label),
      label: label,
      display: "block",
      extra: true,
      field: field,
      value: value,
      format: format,
      class: "hidden #{width}",
      # A column of a field sorts like the type's own columns (the database
      # orders by the attribute, the scan's in-memory sort reads it off the
      # row); one computed from the row has nothing to order by.
      sortable: not is_nil(field),
      outside: Keyword.get(opts, :outside)
    }
  end

  @doc "The extras of a `table_columns/0` list."
  def of(columns), do: Enum.filter(columns, &Map.get(&1, :extra, false))

  @doc "The fields the extras of a `table_columns/0` list sort by, for `sort_fields/0`."
  def sort_fields(columns), do: for(%{sortable: true, field: field} <- of(columns), do: field)

  attr :column, :map, required: true
  attr :row, :map, required: true
  attr :timezone, :string, default: "UTC"

  @doc "One extra column's cell content."
  def cell(assigns) do
    assigns =
      assigns
      |> assign(:text, format(value(assigns.column, assigns.row), assigns))
      |> assign(:outside, outside(assigns.column, assigns.row))

    ~H"""
    <span
      class={[
        "block truncate",
        @column.format in [:mono, :url] && "font-mono text-xs",
        @text == "-" && "text-gray-400 dark:text-gray-500"
      ]}
      data-title-from-text
    >
      {@text}<.outside_mark :if={@outside && @text != "-"} title={@outside} />
    </span>
    """
  end

  defp outside(%{outside: fun}, row) when is_function(fun, 1), do: fun.(row)
  defp outside(_column, _row), do: nil

  defp value(%{value: fun}, row) when is_function(fun, 1), do: fun.(row)
  defp value(%{field: field}, row), do: Map.get(row, field)

  defp format(nil, _assigns), do: "-"
  defp format(%Ash.NotLoaded{}, _assigns), do: "-"
  defp format("", _assigns), do: "-"

  defp format(value, %{column: %{format: format}} = assigns) do
    case format do
      :bytes -> FormatHelpers.format_bytes(value)
      :duration_us -> format_us(value)
      :duration_ms -> format_ms(value)
      :reductions -> FormatHelpers.format_reductions(value)
      :datetime -> FormatHelpers.format_timestamp(value, assigns.timezone)
      :bool -> if value, do: "Yes", else: "No"
      :url -> value |> :binary.split("?") |> hd()
      _ -> to_string(value)
    end
  end

  defp slug(label) do
    label
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end
end
