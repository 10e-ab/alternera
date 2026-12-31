defmodule AlterneraWeb.Components.ReplaySaved do
  @moduledoc """
  **Save request** in Replay (`Components.ReplayModal`): reads and writes a
  `Testing.SavedRequest` as the viewer, and draws the form that asks for its
  name. What the form holds and whether it may be kept is the dialog's to
  say (`ReplayModal`'s `keepable/1`).

  Offered with the tenant's Simulator on, and Tests too, whose page lists
  what was saved. The content is never logged.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SavedRequest

  @doc "Whether the tenant's features let a request be saved."
  @spec offered?(String.t() | nil) :: boolean()
  def offered?(tenant_id) do
    is_binary(tenant_id) and TenantFeatures.on?(tenant_id, :simulator) and
      TenantFeatures.on?(tenant_id, :tests)
  end

  @doc "Whether `user` may save requests in `tenant_id`."
  @spec allowed?(term(), String.t()) :: boolean()
  def allowed?(nil, _tenant_id), do: false

  def allowed?(user, tenant_id),
    do: Ash.can?({SavedRequest, :create, %{tenant_id: tenant_id}}, user, tenant: tenant_id)

  # Framing headers are recomputed by the transport, which sets content-length
  # from the actual body, and proxy-control headers are added by the proxy
  # hop. Host and User-Agent are kept, and so are ALTERNERA-* headers: the
  # client sent them, and a request sent again carries them again.
  @framing_headers ~w(content-length transfer-encoding connection proxy-connection proxy-authorization keep-alive upgrade)

  # Recorded headers that make the proxy act rather than identify the
  # request: create, update or delete tests (`AutoMockCreator`), or tie the
  # exchange to a scenario run (`HttpExchangeRecorder`). A request sent again
  # to look at a status code must not do that again. ALTERNERA-TEST-ID only
  # says which mock or spy the request is for, and is not among them.
  @control_headers ~w(alternera-test-create alternera-test-update alternera-test-delete alternera-scenario-execution-id)

  @doc "Whether a recorded header is one a request sent again carries (any case)."
  @spec replayable_header?(String.t()) :: boolean()
  def replayable_header?(name), do: not HeaderUtils.lower_in?(name, @framing_headers)

  @doc "Whether a recorded header makes the proxy act, and so starts switched off."
  @spec acts_on_proxy?(String.t()) :: boolean()
  def acts_on_proxy?(name), do: HeaderUtils.lower_in?(name, @control_headers)

  @doc "The saved request `id` and its content, as `user` reads it."
  @spec read(String.t(), term(), String.t()) ::
          {:ok, struct(), SavedRequest.content()} | {:error, String.t()}
  def read(id, user, tenant_id) do
    with {:ok, saved} <- get(id, user, tenant_id) do
      case SavedRequest.content(saved) do
        {:ok, content} -> {:ok, saved, content}
        # Logged there.
        {:error, _reason} -> {:error, "saved request #{id} holds no readable content"}
      end
    end
  end

  @doc "The saved request `id` as `user` reads it, or `{:error, reason}` for the log."
  @spec get(String.t(), term(), String.t()) :: {:ok, struct()} | {:error, String.t()}
  def get(id, user, tenant_id) do
    case Ash.get(SavedRequest, id, actor: user, tenant: tenant_id) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        {:error, "saved request #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @doc """
  Creates (nil `id`) or updates a saved request with `attrs`, the content
  among them. `{:error, message}` is for the screen, and logged here.
  """
  @spec save(String.t() | nil, map(), term(), String.t()) ::
          {:ok, struct()} | {:error, String.t()}
  def save(nil, attrs, user, tenant_id) do
    attrs
    |> Map.put(:tenant_id, tenant_id)
    |> SavedRequest.create(actor: user, tenant: tenant_id)
    |> saved("create", tenant_id)
  end

  def save(id, attrs, user, tenant_id) do
    case get(id, user, tenant_id) do
      {:ok, saved} ->
        saved
        |> SavedRequest.update(
          Map.drop(attrs, [:client_protocol, :direction, :source_exchange_id]),
          actor: user,
          tenant: tenant_id
        )
        |> saved("update", tenant_id)

      {:error, reason} ->
        Logger.warning("[ReplaySaved] Not updated: #{reason}")
        {:error, "The saved request is no longer there, so nothing was saved."}
    end
  end

  defp saved({:ok, saved}, _action, _tenant_id), do: {:ok, saved}

  # The error is not inspected: it carries the changeset, and that the content.
  defp saved({:error, error}, action, tenant_id) do
    message = error_text(error)

    Logger.error("[ReplaySaved] Failed to #{action} a saved request of #{tenant_id}: #{message}")
    {:error, message}
  end

  defp error_text(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, " ", fn
      %{field: :content, message: message} when is_binary(message) ->
        message

      %Ash.Error.Changes.Required{field: field} ->
        "#{Phoenix.Naming.humanize(field)} is required."

      %{field: field, message: message, vars: vars}
      when is_atom(field) and not is_nil(field) and is_binary(message) ->
        "#{Phoenix.Naming.humanize(field)} #{interpolate(message, vars)}."

      error ->
        "The request could not be saved (#{inspect(error.__struct__)})."
    end)
  end

  defp error_text(%Ash.Error.Forbidden{}), do: "You may not save requests in this tenant."
  defp error_text(error), do: "The request could not be saved (#{inspect(error.__struct__)})."

  defp interpolate(message, vars) do
    Enum.reduce(vars || [], message, fn
      {key, value}, text when is_binary(value) or is_number(value) or is_atom(value) ->
        String.replace(text, "%{#{key}}", to_string(value))

      _other, text ->
        text
    end)
  end

  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :rename, :boolean, required: true
  attr :target, :any, required: true

  @doc "Asks for the name; drawn beside the request's form, never inside it."
  def name_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-submit="save_request"
      phx-target={@target}
      class="alternera-card p-3 mb-3 space-y-2"
    >
      <.input
        field={@form[:name]}
        id={"#{@id}-name"}
        type="text"
        label="Name"
        required
        maxlength="200"
        autocomplete="off"
        phx-mounted={Phoenix.LiveView.JS.focus()}
      />
      <p class="text-xs text-gray-600 dark:text-gray-300">
        Keeps the request as the form holds it, with the credentials in it, until you delete it
        under Saved requests on the Tests page.
      </p>
      <div class="flex gap-2">
        <.alternera_button id={"#{@id}-submit"} type="submit" size="sm">
          {if @rename, do: "Rename and save", else: "Save"}
        </.alternera_button>
        <.alternera_button
          id={"#{@id}-cancel"}
          type="button"
          variant="secondary"
          size="sm"
          phx-click="close_save_request"
          phx-target={@target}
        >
          Cancel
        </.alternera_button>
      </div>
    </.form>
    """
  end
end
