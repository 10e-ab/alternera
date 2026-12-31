defmodule AlterneraWeb.Live.Shared.MaskingReveal do
  @moduledoc """
  Who may peek at a masked value on the monitor and the search page, and
  what they are peeking at.

  Both pages load and render recorded values masked, for everyone: the rows
  in their streams and in the search result caches are always the masked
  form. A viewer `Alternera.MaskingAccess.unmasked?/2` allows gets a
  peek button beside each masked value
  (`AlterneraWeb.Components.MaskedValue.peek_button/1`). Pressing it
  asks for that one value: `peek/3` reads the permission again, reads the
  value from the database, keeps it in the `:peeked` assign and answers
  with an event that changes that value, and its button, in place. Nobody
  else is sent the button, and the event pushed by hand is refused.

  ## In place

  A peek does not draw the row again. The rows are in streams, and a row
  that is inserted again is morphed back to what the server renders: a body
  the viewer switched to Raw or to its expanded nested form goes back to
  the formatted one, an opened `<details>` closes, the row changes height
  and the page moves under the viewer. So `peek/3` and `hide/3` push

    * `peek_value` for a value in a cell (a header, a query param, a URL, an
      assertion result), handled by a listener in `app.js`, and
    * `update_body_display` with `swap_content` for a body or a payload,
      handled by the pane's own `BodyDisplay` hook, which keeps the view the
      pane is in,

  and the button is switched by the same listener. `:peeked` is kept all
  the same: whenever the row IS drawn again for a reason of its own (it
  expands, a live update arrives for it), the components draw the value
  from it, and the two agree.

  ## Assigns

    * `:masking_permitted` - the viewer may peek
    * `:search_scope` - what a filter matches under
      (`t:Alternera.DataMasker.scope/0`): `:unmasked` for a permitted
      viewer, who can look at any value anyway, the tenant for everyone else
    * `:peeked` - the stored values being shown, by ref
      (`AlterneraWeb.Components.MaskedValue.peek_ref/5`). Empty until
      something is peeked, so a table of rows costs nothing here.
    * `:masking_enabled` - always true; the exchange components mask by the
      tenant's lists when they render

  `:peeked` lives in the process that handles the events (the LiveView on
  the search page, the tab component on the monitor) and nowhere else. A
  value leaves it when it is hidden again, when its row collapses
  (`forget_row/2`), when the tenant changes and when the viewer loses the
  permission; a reload starts empty.

  ## Keeping the permission current

  A membership can change while a page is open. The permission is read
  again whenever the viewer has the page query the database: `refresh/2` on
  the search page as a search starts, `refresh_component/2` in a monitor tab
  as it loads a page of rows, and `peek/3` on every peek. The live stream
  path does not read it.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  require Ash.Query
  require Logger

  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.WebSocketSession
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.Components.WebSocketSessionComponents
  alias AlterneraWeb.HtmlFormatter
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.Live.Shared.WebSocketMessageLoader
  alias AlterneraWeb.XmlFormatter

  @type socket :: Phoenix.LiveView.Socket.t()

  @http_bodies %{"request_body" => "request", "response_body" => "response"}

  @body_loads [
    :request_text_body,
    :request_binary_body,
    :response_text_body,
    :response_binary_body
  ]

  @doc """
  Reads the viewer's permission in `tenant_id` and assigns the masking
  state, with nothing peeked. Called at mount and whenever the page's tenant
  changes; a mount passes its `:mount_memberships` so the permission is
  answered without another read (`MaskingAccess.unmasked?/3`).
  """
  @spec assign_masking(socket(), term(), String.t() | nil, [struct()] | nil) :: socket()
  def assign_masking(socket, user, tenant_id, memberships \\ nil) do
    socket
    |> put_permission(MaskingAccess.unmasked?(user, tenant_id, memberships), tenant_id)
    |> assign(:masking_enabled, true)
    |> assign(:peeked, %{})
  end

  @doc """
  Reads the permission again and corrects the assigns when it is not what
  they say: `{:changed, socket}`, or `{:unchanged, socket}`. A viewer who
  lost it loses what they were peeking at; the caller draws those rows again
  when `had_peeked?/1` of the socket it passed in was true.
  """
  @spec refresh(socket(), String.t()) :: {:changed | :unchanged, socket()}
  def refresh(socket, page) do
    user = socket.assigns[:current_user]
    tenant_id = tenant_id(socket)
    permitted? = MaskingAccess.unmasked?(user, tenant_id)

    if permitted? == (socket.assigns[:masking_permitted] == true) do
      {:unchanged, socket}
    else
      log_permission_change(page, user, tenant_id, permitted?)
      {:changed, socket |> put_permission(permitted?, tenant_id) |> assign(:peeked, %{})}
    end
  end

  @doc "Whether anything is being peeked at."
  @spec had_peeked?(socket()) :: boolean()
  def had_peeked?(socket), do: map_size(socket.assigns[:peeked] || %{}) > 0

  @doc """
  Copies the page's permission into a tab component: `{socket, redraw?}`.

  `assigns` are the ones the parent LiveView rendered the component with.
  `redraw?` is true when the viewer lost the permission while the tab was
  showing peeked values: the rows that show them are in a stream, which
  does not re-render, so the tab loads its page again.
  """
  @spec sync_component(socket(), map()) :: {socket(), boolean()}
  def sync_component(socket, assigns) do
    tenant_id = assigns[:tenant_id]
    permitted? = assigns[:masking_permitted] == true
    lost? = socket.assigns[:masking_permitted] == true and not permitted?
    tenant_changed? = socket.assigns[:tenant_id] not in [nil, tenant_id]
    redraw? = socket.assigns[:initialized] == true and lost? and had_peeked?(socket)

    peeked = if lost? or tenant_changed?, do: %{}, else: socket.assigns[:peeked] || %{}

    socket =
      socket
      |> put_permission(permitted?, tenant_id)
      |> assign(:peeked, peeked)

    {socket, redraw?}
  end

  @doc """
  `refresh/2` for a monitor tab component, called as it loads rows from the
  database. The tab's own assigns are corrected at once, so the query that
  follows runs under the permission the viewer has now and the rows are
  drawn without peeked values, and the parent LiveView is sent
  `{:masking_permission_changed, permitted?}` to correct the page's.
  """
  @spec refresh_component(socket(), String.t()) :: socket()
  def refresh_component(socket, page) do
    case refresh(socket, page) do
      {:unchanged, socket} ->
        socket

      {:changed, socket} ->
        send(self(), {:masking_permission_changed, socket.assigns.masking_permitted})
        socket
    end
  end

  @doc """
  Shows the stored value of `ref`: `{:ok, socket, parsed_ref}` with the
  value in `:peeked` and the events pushed that draw it in place, or
  `{:error, socket, message}` with the text for the page's error
  notification. The permission is read from the database, not from the
  assigns; a refusal is logged and corrects the assigns.
  """
  @spec peek(socket(), term(), String.t()) ::
          {:ok, socket(), map()} | {:error, socket(), String.t()}
  def peek(socket, ref, page) do
    user = socket.assigns[:current_user]
    tenant_id = tenant_id(socket)

    with {:ok, parsed} <- parse(ref, page),
         :ok <- permit(socket, user, tenant_id, page),
         {:ok, value} <- fetch(parsed, user, tenant_id) do
      peeked = Map.put(socket.assigns[:peeked] || %{}, ref, value)

      socket =
        socket
        |> assign(:peeked, peeked)
        |> push_display(ref, parsed, shown(parsed, value))

      {:ok, socket, parsed}
    else
      {:refused, socket} ->
        {:error, socket, "You are not allowed to see masked values"}

      {:error, reason} ->
        Logger.error(
          "[#{page}] Could not read the value of #{inspect(ref)} for user " <>
            "#{inspect(user && Map.get(user, :id))}: #{inspect(reason)}"
        )

        {:error, socket, "Could not read the value"}
    end
  end

  @doc """
  Masks `ref` again, in place: `{socket, parsed_ref}`, or `{socket, nil}`
  for a ref that is not one. The masked form is made of the value that was
  shown, or read again where the settings alone do not give it (a body, an
  assertion result); when that read fails the caller draws the row again
  (`{:redraw, socket, parsed_ref}`), so that the stored value does not stay
  on the page.
  """
  @spec hide(socket(), term(), String.t()) ::
          {socket(), map() | nil} | {:redraw, socket(), map()}
  def hide(socket, ref, page) do
    with {:ok, parsed} <- MaskedValue.parse_peek_ref(ref),
         {stored, peeked} = Map.pop(socket.assigns[:peeked] || %{}, ref),
         socket = assign(socket, :peeked, peeked),
         user = socket.assigns[:current_user],
         {:ok, display} <- hidden(parsed, stored, user, tenant_id(socket)) do
      {push_display(socket, ref, parsed, display), parsed}
    else
      :error ->
        Logger.warning("[#{page}] Ignoring a hide of #{inspect(ref)}: not a value ref")
        {socket, nil}

      {:error, reason} ->
        {:ok, parsed} = MaskedValue.parse_peek_ref(ref)

        Logger.error(
          "[#{page}] Could not read the masked form of #{inspect(ref)}, drawing the row " <>
            "again: #{inspect(reason)}"
        )

        peeked = Map.delete(socket.assigns[:peeked] || %{}, ref)
        {:redraw, assign(socket, :peeked, peeked), parsed}
    end
  end

  @doc "Drops what is being peeked at in row `row_id`, for a row that collapses."
  @spec forget_row(socket(), term()) :: socket()
  def forget_row(socket, row_id) do
    case socket.assigns[:peeked] do
      peeked when is_map(peeked) and map_size(peeked) > 0 ->
        row_id = to_string(row_id)

        kept =
          Map.reject(peeked, fn {ref, _value} ->
            match?({:ok, %{row_id: ^row_id}}, MaskedValue.parse_peek_ref(ref))
          end)

        assign(socket, :peeked, kept)

      _nothing ->
        socket
    end
  end

  @doc "Drops everything that is being peeked at, for a page of rows that is replaced."
  @spec forget_all(socket()) :: socket()
  def forget_all(socket) do
    if had_peeked?(socket), do: assign(socket, :peeked, %{}), else: socket
  end

  @doc """
  What a body is read under by the controls that fetch it again (Raw,
  Prettify, Expand nested): `:unmasked` while the body is being peeked at,
  the tenant otherwise. `field` is `"request_body"`, `"response_body"` or
  `"payload"`.
  """
  @spec body_scope(map(), String.t(), term(), String.t()) :: DataMasker.scope()
  def body_scope(assigns, kind, record_id, field) do
    ref = MaskedValue.peek_ref(kind, record_id, record_id, field)

    if assigns[:masking_permitted] == true and Map.has_key?(assigns[:peeked] || %{}, ref),
      do: :unmasked,
      else: assigns[:current_tenant_id] || assigns[:tenant_id]
  end

  @doc """
  What a cached search result depends on in the viewer: whether they may
  see recorded values, which decides what a search matched. What they peek
  at is not part of it, since cached rows are always masked.
  """
  @spec fingerprint(map()) :: boolean()
  def fingerprint(assigns), do: assigns[:masking_permitted] == true

  # ---- Drawing a value in place -------------------------------------------

  # What is drawn for a value that is shown.
  defp shown(%{kind: "wss", field: "url"} = ref, stored),
    do: %{shown: true, text: stored, copy_id: url_copy_id(ref), copy_text: stored}

  defp shown(%{field: "assertion"}, stored),
    do: %{shown: true, html: HttpExchangeComponents.assertion_result_html(stored)}

  defp shown(%{field: field}, stored) when field in ~w(request_body response_body payload),
    do: %{shown: true, body: stored}

  defp shown(_ref, stored), do: %{shown: true, text: MaskedValue.display_text(stored)}

  # What is drawn for a value that is masked again: `{:ok, display}`.
  defp hidden(%{kind: "wss", field: "url"} = ref, stored, _user, tenant_id)
       when is_binary(stored) do
    masked = DataMasker.mask_url_query(stored, tenant_id)

    {:ok,
     %{
       shown: false,
       text: WebSocketSessionComponents.format_session_url(masked),
       copy_id: url_copy_id(ref),
       copy_text: masked
     }}
  end

  defp hidden(%{kind: "http", field: "assertion", key: index} = ref, _stored, user, tenant_id) do
    loads = [:test_execution_id, :test_executed, :executed_test_id]

    with {index, ""} <- Integer.parse(index || ""),
         {:ok, exchange} <- get_exchange(ref.record_id, loads, user, tenant_id),
         {:ok, result} <-
           HttpExchangeComponents.masked_assertion_result(exchange, index, tenant_id) do
      {:ok, %{shown: false, html: HttpExchangeComponents.assertion_result_html(result)}}
    else
      {:error, reason} -> {:error, reason}
      _not_an_index -> {:error, {:invalid_index, index}}
    end
  end

  defp hidden(%{kind: "http", field: field} = ref, _stored, user, tenant_id)
       when is_map_key(@http_bodies, field) do
    body_type = Map.fetch!(@http_bodies, field)

    with {:ok, exchange} <- get_exchange(ref.record_id, @body_loads, user, tenant_id) do
      case DataMasker.get_displayable_body_content(exchange, tenant_id, body_type) do
        {:ok, :text, content} -> {:ok, %{shown: false, body: content}}
        other -> {:error, {:no_text_body, other}}
      end
    end
  end

  defp hidden(%{kind: "wsm", field: "payload"} = ref, _stored, _user, tenant_id) do
    with {:ok, payload} <-
           WebSocketMessageLoader.fetch_payload(ref.record_id, tenant_id, tenant_id) do
      {:ok, %{shown: false, body: payload}}
    end
  end

  defp hidden(_ref, _stored, _user, _tenant_id),
    do: {:ok, %{shown: false, text: DataMasker.mask_value()}}

  # The events that draw `display` in place. A body goes through the pane's
  # own hook, which keeps the view the pane is in; the button is switched by
  # the `peek_value` listener either way.
  defp push_display(socket, ref, parsed, %{body: body, shown: shown?}) do
    socket
    |> push_event("update_body_display", %{
      "body_id" => dom_prefix(socket) <> body_dom_id(parsed),
      "swap_content" => true,
      "content" => body,
      "prettified" => prettified(body)
    })
    |> push_event("peek_value", %{ref: ref, shown: shown?})
  end

  defp push_display(socket, ref, _parsed, display) do
    display = Map.replace_lazy(display, :copy_id, &(dom_prefix(socket) <> &1))
    push_event(socket, "peek_value", Map.put(display, :ref, ref))
  end

  # A search in a Workbench tab puts its pane's prefix before every id.
  defp dom_prefix(socket), do: socket.assigns[:dom_prefix] || ""

  # The DOM ids the components give these elements
  # (AlterneraDetailsView.body_display/1, WebSocketMessageComponents,
  # WebSocketSessionComponents).
  defp body_dom_id(%{kind: "wsm", record_id: id}), do: "ws-payload-#{id}"
  defp body_dom_id(%{field: "request_body", record_id: id}), do: "body-probe-#{id}"
  defp body_dom_id(%{field: "response_body", record_id: id}), do: "body-response-#{id}"

  defp url_copy_id(%{record_id: id}), do: "copy-session-url-#{id}"

  # The formatted form of a body, as the pane shows one: nil for a body none
  # of the formatters takes.
  defp prettified(body) do
    with :error <- JsonFormatter.prettify_json(body),
         :error <- XmlFormatter.prettify_xml(body),
         :error <- HtmlFormatter.prettify_html(body) do
      nil
    else
      {:ok, formatted} -> formatted
    end
  end

  # ---- The one value ------------------------------------------------------

  defp parse(ref, page) do
    case MaskedValue.parse_peek_ref(ref) do
      {:ok, parsed} ->
        {:ok, parsed}

      :error ->
        Logger.warning("[#{page}] Ignoring a peek at #{inspect(ref)}: not a value ref")
        {:error, :invalid_ref}
    end
  end

  defp permit(socket, user, tenant_id, page) do
    if MaskingAccess.unmasked?(user, tenant_id) do
      :ok
    else
      Logger.warning(
        "[#{page}] Refused a peek: user #{inspect(user && Map.get(user, :id))} may not see " <>
          "unmasked data in tenant #{inspect(tenant_id)}"
      )

      # A tab component tells the page, which holds the assigns of its own.
      if socket.assigns[:masking_permitted] == true and socket.assigns[:myself] do
        send(self(), {:masking_permission_changed, false})
      end

      {:refused, socket |> put_permission(false, tenant_id) |> assign(:peeked, %{})}
    end
  end

  @http_fields %{
    "request_header" => :request_headers,
    "response_header" => :response_headers,
    "request_trailer" => :request_trailing_headers,
    "dropped_request_header" => :dropped_request_headers,
    "response_trailer" => :response_trailing_headers,
    "query_param" => :query_params
  }

  defp fetch(%{kind: "http", field: field, key: key} = ref, user, tenant_id)
       when is_map_key(@http_fields, field) and is_binary(key) do
    attribute = Map.fetch!(@http_fields, field)

    with {:ok, exchange} <- get_exchange(ref.record_id, [attribute], user, tenant_id) do
      fetch_key(Map.get(exchange, attribute), key)
    end
  end

  defp fetch(%{kind: "http", field: field} = ref, user, tenant_id)
       when is_map_key(@http_bodies, field) do
    body_type = Map.fetch!(@http_bodies, field)

    with {:ok, exchange} <- get_exchange(ref.record_id, @body_loads, user, tenant_id) do
      case DataMasker.get_displayable_body_content(exchange, :unmasked, body_type) do
        {:ok, :text, content} -> {:ok, content}
        other -> {:error, {:no_text_body, other}}
      end
    end
  end

  defp fetch(%{kind: "http", field: "assertion", key: index} = ref, user, tenant_id)
       when is_binary(index) do
    with {index, ""} <- Integer.parse(index),
         {:ok, exchange} <- get_exchange(ref.record_id, [:test_execution_id], user, tenant_id) do
      HttpExchangeComponents.stored_assertion_result(exchange, index, tenant_id)
    else
      {:error, reason} -> {:error, reason}
      _not_an_index -> {:error, {:invalid_index, index}}
    end
  end

  defp fetch(%{kind: "wss", field: field, key: key} = ref, user, tenant_id)
       when field in ["header", "query_param"] and is_binary(key) do
    attribute = if field == "header", do: :headers, else: :query_params

    with {:ok, session} <- get_session(ref.record_id, [attribute], user, tenant_id) do
      fetch_key(Map.get(session, attribute), key)
    end
  end

  defp fetch(%{kind: "wss", field: "url"} = ref, user, tenant_id) do
    with {:ok, session} <- get_session(ref.record_id, [:upstream_url], user, tenant_id) do
      {:ok, session.upstream_url}
    end
  end

  # The loader reads as the system actor inside the tenant; the viewer's
  # permission in that tenant has just been read.
  defp fetch(%{kind: "wsm", field: "payload"} = ref, _user, tenant_id),
    do: WebSocketMessageLoader.fetch_payload(ref.record_id, tenant_id, :unmasked)

  defp fetch(ref, _user, _tenant_id), do: {:error, {:unknown_value, ref.kind, ref.field}}

  defp fetch_key(%{} = map, key) when not is_struct(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:no_such_key, key}}
    end
  end

  defp fetch_key(_other, key), do: {:error, {:no_such_key, key}}

  defp get_exchange(id, loads, user, tenant_id),
    do: Ash.get(HttpExchange, id, actor: user, tenant: tenant_id, load: loads)

  # Filters on the primary key, a UUIDv7, which the resource's
  # RequireTimeRange preparation accepts as a partition bound.
  defp get_session(id, select, user, tenant_id) do
    result =
      WebSocketSession
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select(select)
      |> Ash.Query.limit(1)
      |> Ash.read_one(actor: user, tenant: tenant_id)

    case result do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  # ---- Assigns ------------------------------------------------------------

  defp put_permission(socket, permitted?, tenant_id) do
    socket
    |> assign(:masking_permitted, permitted?)
    |> assign(:search_scope, if(permitted?, do: :unmasked, else: tenant_id))
  end

  defp tenant_id(socket), do: socket.assigns[:current_tenant_id] || socket.assigns[:tenant_id]

  defp log_permission_change(page, user, tenant_id, permitted?) do
    Logger.warning(
      "[#{page}] User #{inspect(user && Map.get(user, :id))} " <>
        if(permitted?, do: "may now", else: "may no longer") <>
        " see unmasked data in tenant #{inspect(tenant_id)}"
    )
  end
end
