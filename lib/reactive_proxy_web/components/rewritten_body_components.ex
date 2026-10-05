defmodule ReactiveProxyWeb.Components.RewrittenBodyComponents do
  @moduledoc """
  An exchange's body before and after a pipeline's body transformation.

  The exchange's own `request_*` / `response_*` body columns hold the body as
  the client or the upstream sent it; `ReactiveProxy.Proxy.RewrittenBodies`
  reads what the pipelines turned it into. Both are shown through
  `ReactiveDetailsView.body_display/1`, so the body after the pipelines gets the
  same formatting and the same masking as the one before them:
  `after_pipelines_record/3` puts the rewritten body into the exchange's body
  fields for one side, and the copy goes through `DataMasker` like the
  original does.

  Two surfaces use it: the monitor's exchange details
  (`exchange_body_versions/1`, an "As sent" / "After pipelines" switch) and the
  Executions tab of the Pipelines page (`body_before_after/1`, the two
  side by side).

  The pane after the pipelines carries no peek button and no Prettify / Raw
  buttons: both re-read the exchange's stored body by record id, which is the
  body before the pipelines.
  """
  use Phoenix.Component

  require Logger

  import ReactiveProxyWeb.Components.ReactiveDetailsView, only: [body_display: 1]

  alias Phoenix.LiveView.JS
  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.RewrittenBodies

  @type side :: RewrittenBodies.side()

  @doc """
  The exchange with the body after the pipelines in place of `side`'s own body,
  ready for `body_display/1`: `{:ok, record, cut?}`, `:none` when the pipelines
  left that side alone, or `{:error, reason}` when it cannot be read.

  A text body longer than the inline threshold is masked whole under `scope`
  and cut to the same 1 KB preview a file-stored original gets (`cut?` is
  then true); masking it again on display changes nothing.
  """
  @spec after_pipelines_record(map(), side(), term()) ::
          {:ok, map(), boolean()} | :none | {:error, term()}
  def after_pipelines_record(exchange, side, scope) do
    case RewrittenBodies.read(exchange, side) do
      {:ok, body, content_type} ->
        {fields, cut?} = body_fields(side, body, content_type, scope)
        {:ok, Map.merge(exchange, fields), cut?}

      :none ->
        :none

      {:error, reason} ->
        Logger.warning(
          "Body after the pipelines (#{side}) of exchange #{Map.get(exchange, :id)} cannot be shown: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp body_fields(side, body, content_type, scope) do
    binary? = not String.valid?(body) or BodyStorage.is_binary_content?(body, content_type)

    {storage_type, text, binary, cut?} =
      cond do
        binary? ->
          {:inline_binary, nil, body, false}

        byte_size(body) > BodyStorage.inline_threshold() ->
          shown = body |> DataMasker.mask_body(scope) |> BodyStorage.create_preview(content_type)
          {:inline_text, shown, nil, true}

        true ->
          {:inline_text, body, nil, false}
      end

    fields =
      side
      |> field_names()
      |> Map.new(fn
        {:storage_type, key} -> {key, storage_type}
        {:text_body, key} -> {key, text}
        {:binary_body, key} -> {key, binary}
        {:file_path, key} -> {key, nil}
        {:content_type, key} -> {key, content_type}
        {:body_size, key} -> {key, byte_size(body)}
        {:is_truncated, key} -> {key, false}
        {:decompressed, key} -> {key, false}
      end)

    {fields, cut?}
  end

  defp field_names(:request) do
    [
      storage_type: :request_storage_type,
      text_body: :request_text_body,
      binary_body: :request_binary_body,
      file_path: :request_body_file_path,
      content_type: :request_content_type,
      body_size: :request_body_size,
      is_truncated: :request_is_truncated,
      decompressed: :request_body_decompressed
    ]
  end

  defp field_names(:response) do
    [
      storage_type: :response_storage_type,
      text_body: :response_text_body,
      binary_body: :response_binary_body,
      file_path: :response_body_file_path,
      content_type: :response_content_type,
      body_size: :response_body_size,
      is_truncated: :response_is_truncated,
      decompressed: :response_body_decompressed
    ]
  end

  # `body_display/1`'s name for each side.
  defp body_type(:request), do: "probe"
  defp body_type(:response), do: "response"

  @doc """
  An exchange's body on one side in the monitor's details.

  Without a rewritten body this is the plain `body_display/1` it always was.
  With one, an "As sent" / "After pipelines" switch sits above two panes; "As
  sent" shows first. The switch is client-side (it moves the `hidden` class
  between the panes, as the page's menus do): the details
  render inside a LiveView stream row, which does not re-render on an assign
  change, and the search page renders the same details without the monitor's
  event handlers. Both panes are rendered with the row.
  """
  attr :exchange, :map, required: true
  attr :side, :atom, required: true, values: [:request, :response]

  attr :has_body, :boolean,
    required: true,
    doc: "whether the exchange has its own body on this side"

  attr :id, :string, required: true, doc: "container id of the body as sent"
  attr :tenant_id, :string, default: nil
  attr :peek, :map, default: nil
  attr :peek_ref, :string, default: nil
  attr :target, :any, default: nil

  def exchange_body_versions(assigns) do
    assigns =
      assign(assigns, :rewritten, RewrittenBodies.rewritten?(assigns.exchange, assigns.side))

    ~H"""
    <%= if @rewritten do %>
      <div id={"#{@id}-versions"} class="space-y-1">
        <div class="flex flex-wrap items-center gap-2">
          <div
            role="group"
            aria-label="Body version"
            class="inline-flex rounded border border-gray-300 dark:border-gray-600 overflow-hidden text-xs"
          >
            <button
              type="button"
              id={"#{@id}-show-as-sent"}
              aria-pressed="true"
              phx-click={show_version(@id, "as-sent", "after-pipelines")}
              class={version_button_class()}
            >
              As sent
            </button>
            <button
              type="button"
              id={"#{@id}-show-after-pipelines"}
              aria-pressed="false"
              phx-click={show_version(@id, "after-pipelines", "as-sent")}
              class={[version_button_class(), "border-l border-gray-300 dark:border-gray-600"]}
            >
              After pipelines
            </button>
          </div>
          <span class="text-xs text-gray-500 dark:text-gray-300">
            A pipeline rewrote this body.
          </span>
        </div>

        <div id={"#{@id}-as-sent"}>
          <.body_display
            :if={@has_body}
            record={@exchange}
            tenant_id={@tenant_id}
            peek={@peek}
            peek_ref={@peek_ref}
            body_type={body_type(@side)}
            id={@id}
            target={@target}
          />
          <p :if={!@has_body} class="text-xs text-gray-500 dark:text-gray-300 italic">
            No body was sent.
          </p>
        </div>

        <div id={"#{@id}-after-pipelines"} class="hidden">
          <.after_pipelines_body
            exchange={@exchange}
            side={@side}
            tenant_id={@tenant_id}
            id={"#{@id}-after"}
          />
        </div>
      </div>
    <% else %>
      <.body_display
        :if={@has_body}
        record={@exchange}
        tenant_id={@tenant_id}
        peek={@peek}
        peek_ref={@peek_ref}
        body_type={body_type(@side)}
        id={@id}
        target={@target}
      />
    <% end %>
    """
  end

  defp show_version(id, show, hide) do
    JS.remove_class("hidden", to: "##{id}-#{show}")
    |> JS.add_class("hidden", to: "##{id}-#{hide}")
    |> JS.set_attribute({"aria-pressed", "true"}, to: "##{id}-show-#{show}")
    |> JS.set_attribute({"aria-pressed", "false"}, to: "##{id}-show-#{hide}")
  end

  defp version_button_class do
    "px-2 py-0.5 text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 " <>
      "hover:bg-gray-50 dark:hover:bg-gray-700 " <>
      "aria-pressed:bg-blue-600 aria-pressed:text-white dark:aria-pressed:bg-blue-500"
  end

  @doc """
  The body after the pipelines on `side`, masked under `tenant_id` like the
  original: the body, a note when the pipelines left it alone, or a line saying
  it cannot be read.
  """
  attr :exchange, :map, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :tenant_id, :string, default: nil
  attr :id, :string, required: true
  attr :label, :string, default: "Body after the pipelines"

  def after_pipelines_body(assigns) do
    assigns =
      assign(
        assigns,
        :rewritten,
        after_pipelines_record(assigns.exchange, assigns.side, assigns.tenant_id)
      )

    ~H"""
    <%= case @rewritten do %>
      <% {:ok, record, cut?} -> %>
        <div>
          <.body_display
            record={record}
            tenant_id={@tenant_id}
            body_type={body_type(@side)}
            id={@id}
            body_id={"#{@id}-body"}
            label={@label}
            format_controls={false}
          />
          <p :if={cut?} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Showing the start of a {RewrittenBodies.size(@exchange, @side)}-byte body.
          </p>
        </div>
      <% :none -> %>
        <p id={@id} class="text-xs text-gray-500 dark:text-gray-300 italic">
          The pipelines left this body as it was.
        </p>
      <% {:error, reason} -> %>
        <p id={@id} class="text-xs text-red-600 dark:text-red-400">
          The body after the pipelines could not be read ({error_text(reason)}).
        </p>
    <% end %>
    """
  end

  defp error_text(:capture_failed), do: "it could not be stored when the exchange was recorded"
  defp error_text(:enoent), do: "its file is gone"
  defp error_text(:outside_storage), do: "its file is outside the tenant's storage"

  defp error_text(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp error_text(reason), do: inspect(reason)

  @doc """
  The body as sent and after the pipelines, side by side (stacked on narrow
  screens), for the Executions tab. Neither pane has the Prettify / Raw
  buttons or a peek: the page handles neither event.
  """
  attr :exchange, :map, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :tenant_id, :string, default: nil
  attr :id, :string, required: true

  def body_before_after(assigns) do
    assigns = assign(assigns, :has_body, has_body?(assigns.exchange, assigns.side))

    ~H"""
    <div id={@id} class="grid grid-cols-1 md:grid-cols-2 gap-3">
      <div id={"#{@id}-before"} class="min-w-0">
        <.body_display
          :if={@has_body}
          record={@exchange}
          tenant_id={@tenant_id}
          body_type={body_type(@side)}
          id={"#{@id}-before-body"}
          body_id={"#{@id}-before-pane"}
          label="Before"
          format_controls={false}
        />
        <p :if={!@has_body} class="text-xs text-gray-500 dark:text-gray-300 italic">
          Before: no body was sent.
        </p>
      </div>
      <div id={"#{@id}-after"} class="min-w-0">
        <.after_pipelines_body
          exchange={@exchange}
          side={@side}
          tenant_id={@tenant_id}
          id={"#{@id}-after-body"}
          label="After pipelines"
        />
      </div>
    </div>
    """
  end

  # Mirrors HttpExchangeComponents' has_request_body?/has_response_body?:
  # the storage metadata, which is loaded even when the body is not.
  defp has_body?(exchange, side) do
    names = field_names(side)
    size = Map.get(exchange, Keyword.fetch!(names, :body_size)) || 0
    path_key = Keyword.fetch!(names, :file_path)

    case Map.get(exchange, Keyword.fetch!(names, :storage_type)) do
      type when type in [:inline_text, :inline_binary, "inline_text", "inline_binary"] -> size > 0
      type when type in [:file, "file"] -> is_binary(Map.get(exchange, path_key)) and size > 0
      _ -> false
    end
  end
end
