defmodule ReactiveProxyWeb.Components.MaskedValue do
  @moduledoc """
  A value the tenant's masking settings hide, in a form that edits it: the
  test editor's header, query-param, condition and assertion rows.

  Such a value is never part of the page while it is masked. The row shows
  the mask token in the style the exchange views use, and one control:

    * a viewer `ReactiveProxy.MaskingAccess.unmasked?/2` allows gets an eye
      that REVEALS the stored value (the form holds it server-side and
      checks the permission again when the eye is pressed);
    * anyone else gets a pencil that OVERRIDES it, as the replay modal does
      for a masked header: an empty input for a new value. The stored value
      is not on the form at all, only the token that stands for it, and
      discarding the override goes back to that.

  Which keys are masked follows the tenant's `mask_headers` and
  `mask_query_params` lists, the rule of every other surface
  (`ReactiveProxy.DataMasker.config_masked_key?/3`), not the built-in
  sensitive-name patterns.

  ## The masking state of a form

  `new/2` builds it and the form keeps it in one assign:

    * `:permitted` - the viewer may reveal
    * `:scope` - the `t:ReactiveProxy.DataMasker.scope/0` the form's data was
      loaded under: `:unmasked` for a permitted viewer, the tenant otherwise
    * `:tenant_id` - the tenant whose lists apply
    * `:open` - the refs of the rows shown as an input although their key is
      masked: revealed by a permitted viewer, or being overridden
    * `:stored` - the refs of the rows that stand for a stored value, which
      an override can be discarded back to

  A row is named by a ref, a string the form chooses (`"condition:item_2"`).
  """

  use Phoenix.Component

  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Settings

  @type t :: %{
          permitted: boolean(),
          scope: DataMasker.scope(),
          tenant_id: String.t() | nil,
          open: MapSet.t(String.t()),
          stored: MapSet.t(String.t()),
          headers: [String.t()],
          query: [String.t()]
        }

  @reveal_event "reveal_masked_value"
  @hide_event "hide_masked_value"
  @override_event "override_masked_value"
  @discard_event "discard_masked_override"

  @doc "The event the eye pushes, with the row's ref as `row`."
  def reveal_event, do: @reveal_event
  @doc "The event that masks a revealed row again."
  def hide_event, do: @hide_event
  @doc "The event the pencil pushes."
  def override_event, do: @override_event
  @doc "The event that discards an override."
  def discard_event, do: @discard_event

  @doc "The mask token."
  def token, do: DataMasker.mask_value()

  @doc """
  The masking state of a form over the data of `tenant_id`, for a viewer who
  may (`permitted?`) or may not see the stored values.
  """
  @spec new(boolean(), String.t() | nil) :: t()
  def new(permitted?, tenant_id) do
    %{
      permitted: permitted?,
      scope: if(permitted?, do: :unmasked, else: tenant_id),
      tenant_id: tenant_id,
      open: MapSet.new(),
      stored: MapSet.new(),
      headers: Settings.get_mask_headers(tenant_id),
      query: Settings.get_mask_query_params(tenant_id)
    }
  end

  @doc """
  The state a component falls back to when it is rendered without one: a
  viewer who may not reveal, and no row open.
  """
  @spec default(String.t() | nil) :: t()
  def default(tenant_id), do: new(false, tenant_id)

  @doc "Whether the tenant masks the value of header or query param `name`."
  @spec masked_key?(t(), :header | :query | nil, term()) :: boolean()
  def masked_key?(masking, :header, name),
    do: DataMasker.config_masked_key?(name, true, masking.headers)

  def masked_key?(masking, :query, name),
    do: DataMasker.config_masked_key?(name, true, masking.query)

  def masked_key?(_masking, _kind, _name), do: false

  @doc """
  How the value of row `ref` is shown:

    * `:plain` - the key is not masked (or there is no value to hide): the
      form's ordinary input
    * `:masked` - the token and one control, no input
    * `:open` - an input, with the control that closes it again
  """
  @spec state(t(), :header | :query | nil, term(), term(), String.t()) ::
          :plain | :masked | :open
  def state(masking, kind, name, value, ref) do
    cond do
      not masked_key?(masking, kind, name) -> :plain
      MapSet.member?(masking.open, ref) -> :open
      value in [nil, ""] -> :plain
      true -> :masked
    end
  end

  @doc "Whether an override of row `ref` can be discarded back to a stored value."
  @spec stored?(t(), String.t()) :: boolean()
  def stored?(masking, ref), do: MapSet.member?(masking.stored, ref)

  @doc "`masking` with row `ref` shown as an input."
  @spec open(t(), String.t()) :: t()
  def open(masking, ref), do: %{masking | open: MapSet.put(masking.open, ref)}

  @doc "`masking` with row `ref` masked again."
  @spec close(t(), String.t()) :: t()
  def close(masking, ref), do: %{masking | open: MapSet.delete(masking.open, ref)}

  @doc "`masking` with row `ref` standing for a stored value."
  @spec put_stored(t(), String.t()) :: t()
  def put_stored(masking, ref), do: %{masking | stored: MapSet.put(masking.stored, ref)}

  @doc "`masking` without any trace of row `ref`, for a row that was removed."
  @spec forget(t(), String.t()) :: t()
  def forget(masking, ref) do
    %{
      masking
      | open: MapSet.delete(masking.open, ref),
        stored: MapSet.delete(masking.stored, ref)
    }
  end

  @doc """
  `masking` with every ref renamed by `fun`, which returns the new ref, or
  nil for a ref to forget. For a form whose row refs shift (a row inserted
  ahead of the others, a row renamed).
  """
  @spec rename(t(), (String.t() -> String.t() | nil)) :: t()
  def rename(masking, fun) do
    rename_set = fn set ->
      set |> Enum.map(fun) |> Enum.reject(&is_nil/1) |> MapSet.new()
    end

    %{masking | open: rename_set.(masking.open), stored: rename_set.(masking.stored)}
  end

  # ---- Read-only views: peeking ------------------------------------------

  @typedoc """
  What a read-only view needs to offer peeking, or nil for a viewer who may
  not reveal (no button is rendered and nothing else changes):

    * `:target` - the `phx-target` of the peek events
    * `:values` - the stored values being shown, by ref
  """
  @type peek :: %{target: term(), values: %{String.t() => term()}} | nil

  @doc """
  The ref of one value of a recorded row. `row_id` is the table row it is
  shown in (the one to draw again), `record_id` the record that holds the
  value: the same for an exchange, a session under a message otherwise.
  `key` names a header or query param.
  """
  @spec peek_ref(String.t(), term(), term(), String.t(), term()) :: String.t()
  def peek_ref(kind, row_id, record_id, field, key \\ nil)

  def peek_ref(kind, row_id, record_id, field, nil),
    do: "#{kind}:#{row_id}:#{record_id}:#{field}"

  def peek_ref(kind, row_id, record_id, field, key),
    do: "#{kind}:#{row_id}:#{record_id}:#{field}:#{key}"

  @doc """
  A ref taken apart: `{:ok, %{kind:, row_id:, record_id:, field:, key:}}`,
  or `:error` for anything else (refs arrive in client events).
  """
  @spec parse_peek_ref(term()) :: {:ok, map()} | :error
  def parse_peek_ref(ref) when is_binary(ref) do
    case String.split(ref, ":", parts: 5) do
      [kind, row_id, record_id, field | key] when kind != "" and field != "" ->
        with {:ok, row_id} <- Ecto.UUID.cast(row_id),
             {:ok, record_id} <- Ecto.UUID.cast(record_id) do
          {:ok,
           %{
             kind: kind,
             row_id: row_id,
             record_id: record_id,
             field: field,
             key: List.first(key)
           }}
        end

      _other ->
        :error
    end
  end

  def parse_peek_ref(_ref), do: :error

  @doc "The stored value being shown for `ref`: `{:ok, value}` or `:error`."
  @spec peeked(peek(), String.t()) :: {:ok, term()} | :error
  def peeked(nil, _ref), do: :error
  def peeked(%{values: values}, _ref) when map_size(values) == 0, do: :error
  def peeked(%{values: values}, ref), do: Map.fetch(values, ref)

  @doc """
  A stored value as the cell beside a peek button shows it: the values of a
  repeated header joined, anything else as text.
  """
  @spec display_text(term()) :: String.t()
  def display_text(values) when is_list(values), do: Enum.map_join(values, ", ", &to_string/1)
  def display_text(value), do: to_string(value)

  @doc "Whether `value` is the mask token, that is, stands for a hidden value."
  @spec token?(term()) :: boolean()
  def token?(value), do: value == DataMasker.mask_value()

  @doc """
  Whether `text` (a payload, a URL) carries the mask token, that is, has
  parts a peek would show.
  """
  @spec contains_token?(term()) :: boolean()
  def contains_token?(text) when is_binary(text),
    do: String.contains?(text, DataMasker.mask_value())

  def contains_token?(_text), do: false

  @doc """
  The peek button of a read-only view (the monitor and the search page, the
  replay modal): an eye beside a masked value that shows the stored value
  in place, and an eye-slash that masks it again. Icon only. It pushes the
  events the form controls above push (`reveal_event/0`, `hide_event/0`)
  with the value's ref as `row`; the server checks the permission when the
  eye is pressed and answers with that one value: on a page that draws its
  rows in a stream with the `peek_value` event, which changes the value and
  this button in place (`ReactiveProxyWeb.Live.Shared.MaskingReveal`).

  The caller renders it only for a viewer who may reveal. `shown` says the
  value beside it is the stored one.

  ## Examples

      <.peek_button id="peek-42" ref="http:42:request_header:Cookie" shown={false} target={@myself} />
  """
  attr :id, :string, default: nil
  attr :ref, :string, required: true
  attr :shown, :boolean, required: true
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  def peek_button(assigns) do
    assigns =
      assigns
      |> assign(:event, if(assigns.shown, do: @hide_event, else: @reveal_event))
      |> assign(:label, if(assigns.shown, do: "Hide value", else: "Show value"))

    # ONE element in both states. The page switches it in place when the
    # server answers a peek (the `peek_value` listener in app.js changes
    # `data-peek`, the event and the label); two buttons swapped by `:if`
    # would replace the element the keyboard focus is on. Both icons are in
    # it, and `data-peek` decides which one shows and the colour.
    ~H"""
    <button
      type="button"
      id={@id}
      data-peek={if(@shown, do: "hide", else: "show")}
      data-no-expand="true"
      phx-click={@event}
      phx-value-row={@ref}
      phx-target={@target}
      title={@label}
      aria-label={@label}
      class={[
        "group/peek shrink-0 p-0.5 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300",
        "data-[peek=hide]:text-amber-600 data-[peek=hide]:hover:text-amber-800",
        "dark:data-[peek=hide]:text-amber-400 dark:data-[peek=hide]:hover:text-amber-300",
        @class
      ]}
    >
      <%!-- Literal spans, not <.icon>: the button renders inside LiveView
           stream rows, where <.icon>'s runtime class list is re-sent for
           every row of every insert (CLAUDE.md, the stream carve-out). --%>
      <span class="hero-eye w-4 h-4 group-data-[peek=hide]/peek:hidden" />
      <span class="hero-eye-slash w-4 h-4 group-data-[peek=show]/peek:hidden" />
    </button>
    """
  end

  @doc """
  The masked form of a value: the token, read-only, and the control that
  opens the row.

  ## Examples

      <.masked_value
        id="response-header-value-3"
        ref="response_header:3"
        masking={@masking}
        target={@myself}
      />
  """
  attr :id, :string, required: true, doc: "the DOM id the row's input would have"
  attr :ref, :string, required: true
  attr :masking, :map, required: true
  attr :target, :any, required: true
  attr :class, :any, default: nil

  def masked_value(assigns) do
    assigns =
      assigns
      |> assign(:token, token())
      |> assign(:reveal_event, @reveal_event)
      |> assign(:override_event, @override_event)

    ~H"""
    <div id={"#{@id}-masked"} data-masked-value class={["flex items-center gap-1 min-w-0", @class]}>
      <input
        type="text"
        value={@token}
        disabled
        aria-label="Masked value"
        title="Masked by the tenant's masking settings"
        class="w-full min-w-0 px-2 py-1 text-sm font-mono border rounded border-gray-300 dark:border-gray-600 bg-gray-50 dark:bg-gray-800 text-red-600 dark:text-red-400 cursor-not-allowed"
      />
      <button
        :if={@masking.permitted}
        type="button"
        id={"#{@id}-reveal"}
        phx-click={@reveal_event}
        phx-value-row={@ref}
        phx-target={@target}
        title="Show value"
        aria-label="Show value"
        class="shrink-0 p-1 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
      >
        <.icon name="hero-eye" class="w-4 h-4" />
      </button>
      <button
        :if={not @masking.permitted}
        type="button"
        id={"#{@id}-override"}
        phx-click={@override_event}
        phx-value-row={@ref}
        phx-target={@target}
        title="Override — set a new value instead of the stored one"
        aria-label="Override — set a new value instead of the stored one"
        class="shrink-0 p-1 text-gray-400 hover:text-blue-600 dark:hover:text-blue-400"
      >
        <.icon name="hero-pencil-square" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  @doc """
  The control beside the input of an open row: mask it again (a permitted
  viewer), or discard the override and keep the stored value (anyone else,
  when the row stands for one). Renders nothing for an override with no
  stored value behind it.
  """
  attr :id, :string, required: true, doc: "the DOM id of the row's input"
  attr :ref, :string, required: true
  attr :masking, :map, required: true
  attr :target, :any, required: true

  def open_control(assigns) do
    assigns =
      assigns
      |> assign(:hide_event, @hide_event)
      |> assign(:discard_event, @discard_event)

    ~H"""
    <button
      :if={@masking.permitted}
      type="button"
      id={"#{@id}-hide"}
      phx-click={@hide_event}
      phx-value-row={@ref}
      phx-target={@target}
      title="Hide value"
      aria-label="Hide value"
      class="shrink-0 p-1 text-amber-600 hover:text-amber-800 dark:text-amber-400 dark:hover:text-amber-300"
    >
      <.icon name="hero-eye-slash" class="w-4 h-4" />
    </button>
    <button
      :if={not @masking.permitted and stored?(@masking, @ref)}
      type="button"
      id={"#{@id}-discard"}
      phx-click={@discard_event}
      phx-value-row={@ref}
      phx-target={@target}
      title="Discard override — keep the stored value"
      aria-label="Discard override — keep the stored value"
      class="shrink-0 p-1 text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
    >
      <.icon name="hero-arrow-uturn-left" class="w-4 h-4" />
    </button>
    """
  end
end
