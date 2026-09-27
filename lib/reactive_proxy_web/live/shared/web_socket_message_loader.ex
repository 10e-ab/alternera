defmodule ReactiveProxyWeb.Live.Shared.WebSocketMessageLoader do
  @moduledoc """
  Single-row reads of `ReactiveProxy.Proxy.WebSocketMessage` for the pages
  that render messages in an expandable table.

  Shared by the monitor's WebSocket Messages tab
  (`ReactiveProxyWeb.ProxyMonitor.WebSocketMessagesTab`) and the Search
  page's WebSocket target, so both expand, collapse and fetch payloads for a
  row through the same queries and the same field lists. The list queries
  stay with their pages: they differ in filters, windows and pagination; only
  the per-row work is identical.

  ## Field lists

  A row in the table carries `base_fields/0` plus `session_row_fields/0` on
  the session, nothing more: the table is the monitor's highest-volume
  stream, and every field selected here travels with every inserted row.
  Expanding a row loads `expand_fields/0` and `session_expand_fields/0` on
  demand. Keep the two pairs aligned with what the components read:
  `ReactiveProxyWeb.Components.WebSocketMessageComponents` renders rows from
  the first pair and the details panel from the union.

  ## Time-range guard

  `WebSocketMessage` installs `ReactiveProxy.Proxy.Preparations.RequireTimeRange`
  as a resource-level preparation, so every read of the partitioned table
  must carry a bound. Each read here filters on the primary key — `Ash.get/3`
  by id, or an explicit `id == ^id` — and ids are UUIDv7, which the
  preparation accepts as a partition-pruning bound. No date arguments are
  needed, and none are added.

  ## Masking

  Every row this module hands back is masked for display: the tenant's
  `mask_body_patterns` are applied to `payload_preview` and `payload_text`
  by `prepare_row/2`, which also masks a loaded session's upgrade headers
  and query params (`DataMasker.mask_session_for_display/2`), and
  `fetch_payload/3` masks the text it returns.

  Each function that masks takes a `t:ReactiveProxy.DataMasker.scope/0`
  next to the tenant the row is read in: the tenant id to mask by its
  settings, or `:unmasked` for a viewer who revealed the recorded values
  (`ReactiveProxyWeb.Live.Shared.MaskingReveal`). The shorter arities mask
  by the tenant.
  Masking happens here and never in storage: the recorder redacts, the
  pages mask (docs/internals/chapters/recording.adoc, "Masking").
  `payload_binary` is left alone, as `DataMasker.mask_record_body/1` leaves
  HTTP binary bodies alone.

  ## Errors

  Every failed read is logged here, once, with the message id; callers
  branch on the returned reason without logging again. A row that is not in
  the database yet is expected on the monitor (the table streams live
  messages ahead of their recording), so `:not_found` is logged at debug
  level and everything else at error.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.SystemActor

  @base_fields [
    :id,
    :session_id,
    :direction,
    :message_type,
    :payload_size,
    :payload_preview,
    :is_truncated,
    :timestamp,
    :sequence_number
  ]

  @session_row_fields [:upstream_url]

  @expand_fields [
    :payload_text,
    :payload_binary,
    :payload_storage_type,
    :opcode,
    :is_masked,
    :is_compressed,
    :is_fragmented,
    :metadata
  ]

  @session_expand_fields [:upstream_url, :query_params, :headers]

  @doc "The message attributes a table row renders."
  @spec base_fields() :: [atom()]
  def base_fields, do: @base_fields

  @doc "The session attributes a table row renders, loaded through `:session`."
  @spec session_row_fields() :: [atom()]
  def session_row_fields, do: @session_row_fields

  @doc "The message attributes loaded when a row is expanded."
  @spec expand_fields() :: [atom()]
  def expand_fields, do: @expand_fields

  @doc "The session attributes loaded when a row is expanded."
  @spec session_expand_fields() :: [atom()]
  def session_expand_fields, do: @session_expand_fields

  @doc """
  Everything a row needs before it is rendered: the session URL cached on
  the map (`cache_session_url/1`), and the payload and the loaded session's
  headers and query params masked under `scope`.
  """
  @spec prepare_row(map(), DataMasker.scope()) :: map()
  def prepare_row(message, scope) do
    message
    |> cache_session_url()
    |> mask_payload_for_display(scope)
    |> mask_session_for_display(scope)
  end

  # The expanded row shows the session's upgrade headers and query params;
  # mask them the way the Sessions tab and the HTTP view do.
  defp mask_session_for_display(%{session: %{} = session} = message, tenant_id)
       when not is_struct(session, Ash.NotLoaded) do
    %{message | session: DataMasker.mask_session_for_display(session, tenant_id)}
  end

  defp mask_session_for_display(message, _tenant_id), do: message

  defp mask_payload_for_display(message, tenant_id) do
    Enum.reduce([:payload_preview, :payload_text], message, fn key, acc ->
      case Map.get(acc, key) do
        text when is_binary(text) -> Map.put(acc, key, DataMasker.mask_body(text, tenant_id))
        _ -> acc
      end
    end)
  end

  @doc """
  Copies the session's URL onto the message as `:_cached_session_url`.

  A stream re-render can hand the components a message whose `:session`
  is no longer loaded; the cached copy keeps the URL column stable. A message
  without a loaded session (and without a cached URL) is returned unchanged.
  """
  @spec cache_session_url(map()) :: map()
  def cache_session_url(message) do
    url =
      case message do
        %{session: %{upstream_url: url}} when is_binary(url) -> url
        %{_cached_session_url: url} when is_binary(url) -> url
        _ -> nil
      end

    if url, do: Map.put(message, :_cached_session_url, url), else: message
  end

  @doc """
  Loads a message with everything the expanded details panel renders.

  Fetches the row by primary key, loads `expand_fields/0` and the session's
  `session_expand_fields/0`, prepares the row (`prepare_row/2`) and marks
  the message `expanded: true`. Returns `{:error, :not_found}` for a row that is not in
  the database, `{:error, :invalid_id}` for an id that is not a UUID, and
  `{:error, reason}` for any other failure.
  """
  @spec load_expanded(String.t(), term(), String.t()) :: {:ok, map()} | {:error, term()}
  def load_expanded(id, actor, tenant_id), do: load_expanded(id, actor, tenant_id, tenant_id)

  @spec load_expanded(String.t(), term(), String.t(), DataMasker.scope()) ::
          {:ok, map()} | {:error, term()}
  def load_expanded(id, actor, tenant_id, scope) do
    with {:ok, id} <- cast_id(id),
         {:ok, message} <- get(id, actor, tenant_id),
         {:ok, loaded} <- load_expand_fields(message, actor, tenant_id) do
      {:ok, loaded |> prepare_row(scope) |> Map.put(:expanded, true)}
    end
  end

  @doc """
  Re-reads the row as the table renders it: `base_fields/0` plus the
  session's `session_row_fields/0`, prepared with `prepare_row/2`.

  Used to redraw a collapsed row whose expanded copy is no longer cached.
  Returns `{:error, :not_found}` when the row is not in the database,
  `{:error, :invalid_id}` for an id that is not a UUID.
  """
  @spec load_base(String.t(), term(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :invalid_id | term()}
  def load_base(id, actor, tenant_id), do: load_base(id, actor, tenant_id, tenant_id)

  @spec load_base(String.t(), term(), String.t(), DataMasker.scope()) ::
          {:ok, map()} | {:error, :not_found | :invalid_id | term()}
  def load_base(id, actor, tenant_id, scope) do
    with {:ok, id} <- cast_id(id) do
      result =
        WebSocketMessage
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.select(@base_fields)
        |> Ash.Query.load(session: @session_row_fields)
        |> Ash.Query.limit(1)
        |> Ash.read_one(actor: actor, tenant: tenant_id)

      case result do
        {:ok, %WebSocketMessage{} = message} ->
          {:ok, prepare_row(message, scope)}

        {:ok, nil} ->
          Logger.debug("[WS Messages] Message #{id} not in DB yet")
          {:error, :not_found}

        {:error, reason} ->
          Logger.error("[WS Messages] Failed to load message #{id}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  The full payload of a message as text, for the raw/expanded body views.

  Reads as the system actor: the button lives inside a details panel the
  current user has already been allowed to load. Returns `payload_text`,
  else the base64 of `payload_binary`, else `payload_preview` (or `""`),
  the text forms masked under `scope`.
  """
  @spec fetch_payload(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch_payload(id, tenant_id), do: fetch_payload(id, tenant_id, tenant_id)

  @spec fetch_payload(String.t(), String.t(), DataMasker.scope()) ::
          {:ok, String.t()} | {:error, term()}
  def fetch_payload(id, tenant_id, scope) do
    result =
      WebSocketMessage
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select([:payload_text, :payload_binary, :payload_preview])
      |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)

    case result do
      {:ok, nil} ->
        Logger.warning("[WS Messages] Payload requested for missing message #{id}")
        {:error, :not_found}

      {:ok, message} ->
        payload =
          cond do
            message.payload_text -> DataMasker.mask_body(message.payload_text, scope)
            message.payload_binary -> Base.encode64(message.payload_binary)
            true -> DataMasker.mask_body(message.payload_preview || "", scope)
          end

        {:ok, payload}

      {:error, reason} ->
        Logger.error("[WS Messages] Failed to fetch payload of message #{id}: #{inspect(reason)}")

        {:error, reason}
    end
  end

  # The id comes from the DOM (phx-value-id), so it is not trusted to be a
  # UUID; Ash would refuse the filter, but with a cast error rather than a
  # reason a caller can branch on.
  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("[WS Messages] Ignoring non-UUID message id #{inspect(id)}")
        {:error, :invalid_id}
    end
  end

  defp get(id, actor, tenant_id) do
    case Ash.get(WebSocketMessage, id, actor: actor, tenant: tenant_id) do
      {:ok, message} ->
        {:ok, message}

      {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
        if Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)) do
          Logger.debug("[WS Messages] Message #{id} not in DB yet")
          {:error, :not_found}
        else
          Logger.error("[WS Messages] Failed to load message #{id}: #{inspect(reason)}")
          {:error, reason}
        end

      {:error, reason} ->
        Logger.error("[WS Messages] Failed to load message #{id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp load_expand_fields(message, actor, tenant_id) do
    case Ash.load(message, @expand_fields ++ [session: @session_expand_fields],
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, loaded} ->
        {:ok, loaded}

      {:error, reason} ->
        Logger.error(
          "[WS Messages] Failed to load details of message #{message.id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end
end
