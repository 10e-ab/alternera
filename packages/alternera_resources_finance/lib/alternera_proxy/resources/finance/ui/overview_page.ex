defmodule AlterneraProxy.Resources.Finance.UI.OverviewPage do
  @moduledoc """
  The finance package's **Overview** page: how many records each resource
  holds, and the VAT codes of one country, chosen with buttons kept in the
  page's URL (`put_params/2`). Every read goes through
  `AlterneraProxy.Resource.UI.Records` with the viewer's context.
  """

  use AlterneraProxy.Resource.UI, :surface

  require Logger

  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.ExchangeRate
  alias AlterneraProxy.Resources.Finance.UnitOfMeasure
  alias AlterneraProxy.Resources.Finance.VatCode

  @counted [
    {Currency, "Currencies"},
    {ExchangeRate, "Exchange rates"},
    {VatCode, "VAT codes"},
    {UnitOfMeasure, "Units of measure"}
  ]

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    ctx = socket.assigns.ctx

    counts = for {resource, label} <- @counted, do: {label, count(ctx, resource)}

    # Every VAT code, a page at a time, up to Records.all/3's cap; the page
    # says so when there are more than it read.
    {:ok, %{records: vat_codes, count: vat_count, truncated?: truncated?}} =
      with {:error, error} <- Records.all(ctx, VatCode, sort: [code: :asc]) do
        Logger.warning("Finance overview: reading VAT codes failed: #{inspect(error)}")
        {:ok, %{records: [], count: 0, truncated?: false}}
      end

    countries = vat_codes |> Enum.map(& &1.country_code) |> Enum.uniq() |> Enum.sort()
    country = socket.assigns.params["country"] || List.first(countries)

    {:ok,
     assign(socket,
       counts: counts,
       countries: countries,
       country: country,
       vat_shown: length(vat_codes),
       vat_count: vat_count,
       truncated?: truncated?,
       vat_codes: Enum.filter(vat_codes, &(&1.country_code == country))
     )}
  end

  defp count(ctx, resource) do
    case Records.list(ctx, resource, limit: 1) do
      {:ok, %{count: count}} -> count
      {:error, _logged} -> nil
    end
  end

  @impl true
  def handle_event("country", %{"country" => country}, socket) do
    UI.put_params(socket.assigns.ctx, %{country: country})
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-4">
      <div class="grid grid-cols-2 lg:grid-cols-4 gap-4">
        <.card :for={{label, count} <- @counts} id={@prefix <> "count-" <> slug(label)}>
          <div class="text-xs text-gray-500 dark:text-gray-400">{label}</div>
          <div class="text-2xl font-semibold text-gray-900 dark:text-gray-100" data-count>
            {count || "?"}
          </div>
        </.card>
      </div>

      <.card id={@prefix <> "vat"}>
        <:title>VAT codes by country</:title>
        <:actions>
          <div
            :if={@countries != []}
            role="radiogroup"
            aria-label="Country"
            class="alternera-segmented"
          >
            <button
              :for={country <- @countries}
              type="button"
              role="radio"
              id={@prefix <> "country-" <> country}
              aria-checked={to_string(country == @country)}
              class="alternera-segment px-3"
              phx-click="country"
              phx-value-country={country}
              phx-target={@myself}
            >
              {country}
            </button>
          </div>
        </:actions>
        <.callout :if={@truncated?} kind={:info} size={:sm} class="mb-3">
          Showing the countries of the first {@vat_shown} of {@vat_count} VAT codes.
        </.callout>
        <.empty :if={@countries == []}>No VAT codes yet.</.empty>
        <.record_table
          :if={@countries != []}
          id={@prefix <> "vat-table"}
          records={@vat_codes}
          ctx={@ctx}
          resource={AlterneraProxy.Resources.Finance.VatCode}
          columns={[:code, :rate, :description, :active]}
        />
      </.card>
    </div>
    """
  end

  defp slug(label), do: label |> String.downcase() |> String.replace(" ", "-")
end
