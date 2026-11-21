defmodule AlterneraProxyWeb.PipelinesLive.FlowCacheEntry do
  @moduledoc """
  "In the cache now", in a response cache step's details in the flow: the
  entry the step's store holds under the key the run shown looked up
  (`FlowState.cache_entry_target/2`), its status, headers and body, how
  old it is and its size.

  It is the entry as this instance holds it when it is read, not the one
  the exchange got: an entry expires, is replaced and is evicted, and the
  cache keeps no link to the exchanges it served. Entries live in memory
  on each instance (`Pipelines.Store`), so another instance may hold
  another one. The entry is read when the step or the key changes and on
  Refresh, with `Store.peek/3`: looking counts no hit or miss and does not
  mark the entry read. A body kept in a file is read up to
  `Defaults.in_memory_hold_max_bytes/0`, and a compressed one is decoded
  as the preview decodes a hit (`PreviewUpstream.decoded_body/3`). The
  headers are masked under the tenant's list and drawn as the answer's
  above them (`FlowExchangeDetails`): a folded `details_kv_list`, and the
  body under a fold of its own.
  """
  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.Components.AlterneraDetailsView,
    only: [details_kv_list: 1, fold_js: 1]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  @impl true
  def mount(socket), do: {:ok, assign(socket, target: nil, ref: nil, entry: nil)}

  # `target` is `FlowState.cache_entry_target/2`'s. A parent render with
  # the same one changes nothing: the store is worked out and the entry
  # read only when the pipeline's sections, the step or the key change.
  @impl true
  def update(%{target: target} = assigns, socket) do
    socket =
      assign(socket,
        id: assigns.id,
        key: target.key,
        step_id: target.step_id,
        tenant_id: assigns.tenant_id
      )

    seen = {assigns.tenant_id, target}

    if seen == socket.assigns.target do
      {:ok, socket}
    else
      ref =
        FlowState.cache_ref(
          assigns.tenant_id,
          target.pipeline_id,
          target.sections,
          target.step_id
        )

      {:ok, socket |> assign(target: seen, ref: ref) |> read()}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  defp read(%{assigns: %{ref: nil}} = socket),
    do: assign(socket, :entry, %{found: false, error: "This step has no store to read."})

  # A secret store's key is shown as `[secret]` (`ResponseLookup.shown_key/1`)
  # and its entries are not shown either.
  defp read(%{assigns: %{key: "[secret]"}} = socket),
    do:
      assign(socket, :entry, %{
        found: false,
        error: "The store is secret: its entries are not shown."
      })

  # A named store keeps the entry under the cache's own prefix
  # (`CacheKey.entry_key/3`), the step's own store under the key itself.
  defp read(%{assigns: %{tenant_id: tenant_id, ref: ref, key: key, step_id: step_id}} = socket),
    do: assign(socket, :entry, entry(tenant_id, ref, CacheKey.entry_key(ref, step_id, key)))

  @doc false
  # What the section shows of the entry stored under `key`.
  @spec entry(String.t(), term(), String.t()) :: map()
  def entry(tenant_id, ref, key) do
    case Store.peek(tenant_id, ref, key) do
      {:ok, %{kind: :response, value: %{} = value} = entry} ->
        headers = headers(value)
        masked = masked(headers, Settings.get_mask_headers(tenant_id))

        %{
          found: true,
          age_s: entry.age_s,
          bytes: entry.bytes,
          status: Map.get(value, "status"),
          headers: masked,
          body: body(headers, Map.get(value, "body"))
        }

      {:ok, entry} ->
        Logger.warning(
          "Pipeline flow: the cache entry #{inspect(key)} of tenant #{tenant_id} " <>
            "is not a response but #{inspect(entry.kind)}"
        )

        %{found: false, error: "The entry under this key is not a cached response."}

      :miss ->
        %{found: false}

      {:error, reason} ->
        Logger.warning(
          "Pipeline flow: the cache entry #{inspect(key)} of tenant #{tenant_id} " <>
            "could not be read: #{inspect(reason)}"
        )

        %{found: false, error: "The entry could not be read: #{reason}."}
    end
  end

  defp headers(value) do
    value
    |> Map.get("headers", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      [name, header_value] -> [{to_string(name), to_string(header_value)}]
      {name, header_value} -> [{to_string(name), to_string(header_value)}]
      _other -> []
    end)
  end

  # As the exchange details mask headers: the tenant's list alone.
  defp masked(headers, mask_list) do
    Map.new(headers, fn {name, value} ->
      if DataMasker.config_masked_key?(name, true, mask_list),
        do: {name, DataMasker.mask_value()},
        else: {name, value}
    end)
  end

  # `{:text, text}`, `{:binary, size}` or `{:error, why}`.
  defp body(_headers, nil), do: {:text, ""}
  defp body(_headers, <<>>), do: {:text, ""}
  defp body(headers, body) when is_binary(body), do: decoded(headers, body)

  defp body(headers, {:file, _path, size} = handle) do
    max = Defaults.in_memory_hold_max_bytes()

    if size > max do
      {:error, "The body is #{size} bytes, past the #{max} shown here."}
    else
      decoded(headers, Body.read(handle))
    end
  rescue
    error in File.Error ->
      Logger.warning("Pipeline flow: a cached body file not read: #{Exception.message(error)}")
      {:error, "The body's file could not be read: the entry may have just been replaced."}
  end

  defp body(_headers, _other), do: {:error, "The body is in a form that cannot be shown."}

  defp decoded(headers, body) do
    case PreviewUpstream.decoded_body(headers, body, "the cached response's") do
      {:ok, decoded} -> text(decoded)
      {:error, why} -> {:error, why}
    end
  end

  defp text(body) do
    if String.valid?(body) do
      case Jason.decode(body) do
        {:ok, json} -> {:text, Jason.encode!(json, pretty: true)}
        {:error, _not_json} -> {:text, body}
      end
    else
      {:binary, byte_size(body)}
    end
  end

  @impl true
  def render(assigns) do
    # The panel's small type, as the answer's toggles above it.
    assigns = assign(assigns, :fold_class, "text-xs font-medium text-gray-700 dark:text-gray-300")

    ~H"""
    <section id={@id} class="space-y-2 border-t border-gray-200 pt-3 dark:border-gray-700">
      <div class="flex items-center gap-2">
        <h3 class="alternera-flow-details-heading mb-0 flex-1">In the cache now</h3>
        <button
          type="button"
          id={"#{@id}-refresh"}
          class="alternera-icon-btn"
          title="Read the entry again"
          aria-label="Read the entry again"
          phx-click="refresh"
          phx-target={@myself}
        >
          <.icon name="hero-arrow-path" class="w-4 h-4 phx-click-loading:animate-spin" />
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        The entry under the key this run looked up, as this instance holds it now: it may have
        expired or been replaced since this exchange.
      </p>
      <.alternera_detail_list layout="rows" size="xs">
        <:item label="Key" class="break-all font-mono">{@key}</:item>
        <:item :if={@entry.found} label="Age">{@entry.age_s} s</:item>
        <:item :if={@entry.found} label="Size">{@entry.bytes} bytes</:item>
        <:item :if={@entry.found} label="Status" class="tabular-nums">{@entry.status}</:item>
      </.alternera_detail_list>
      <p
        :if={not @entry.found}
        id={"#{@id}-none"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        {Map.get(@entry, :error) || "Nothing is cached under this key now."}
      </p>
      <%= if @entry.found do %>
        <%!-- Drawn as the answer above it is (`FlowExchangeDetails`). --%>
        <.details_kv_list
          :if={@entry.headers != %{}}
          items={@entry.headers}
          id={"#{@id}-headers"}
          label="Headers"
          region_label="Headers of the cached response"
          show_filter_buttons={false}
          fold={:closed}
          fold_class={@fold_class}
        />
        <div id={"#{@id}-body-section"}>
          <.section_toggle
            title="Body"
            open={true}
            class={@fold_class}
            id={"#{@id}-body-fold-toggle"}
            click={fold_js("#{@id}-body-fold")}
          />
          <div id={"#{@id}-body-fold"} class="mt-1">
            <%= case @entry.body do %>
              <% {:text, ""} -> %>
                <p id={"#{@id}-body-empty"} class="text-xs text-gray-500 dark:text-gray-400">
                  No body.
                </p>
              <% {:text, text} -> %>
                <.code_block
                  id={"#{@id}-body"}
                  title="Copy the body"
                  class="[&>pre]:max-h-96 [&>pre]:overflow-y-auto"
                  phx-no-format
                >{text}</.code_block>
              <% {:binary, size} -> %>
                <p id={"#{@id}-body-binary"} class="text-xs text-gray-500 dark:text-gray-400">
                  {size} bytes of binary.
                </p>
              <% {:error, why} -> %>
                <p id={"#{@id}-body-error"} class="text-xs text-gray-500 dark:text-gray-400">
                  {why}
                </p>
            <% end %>
          </div>
        </div>
      <% end %>
    </section>
    """
  end
end
