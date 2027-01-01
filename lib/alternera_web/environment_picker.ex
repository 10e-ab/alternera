defmodule AlterneraWeb.EnvironmentPicker do
  @moduledoc """
  The sidebar's environment picker: which environment this tab looks at.

  The choice is the URL parameter `environment`, carried from page to page
  by the navigation links like `tenant_id` and stored nowhere. Its value
  is one of the tenant's environment ids, or `none` for the default
  environment (requests in no environment, "Live"); anything else, and
  no parameter, picks nothing. It is the parameter the monitor's HTTP
  Environment filter already reads, so that filter is the picker's
  choice; the Executions tab's filter starts from it, the pipelines list
  highlights its column and the Releases tab marks it.

  `mount/2` runs from `LiveUserAuth` for every signed-in page. It offers
  the environments requests may run in (`EnvironmentTag.stages/2`): every
  one with the `environments` licence, else the built-in Saved one, so a
  tenant without it can look at Saved's traffic and stores beside Live's.
  For a tenant with any it assigns
  `:environment_picker` (`%{environments, current}`) and
  `:current_environment_id`, and follows the parameter on every
  `handle_params`; otherwise both are nil and the header shows no picker.
  The tenant's environments are read once per mount (a tenant switch
  navigates, which mounts again) and again when the Environments tab
  changes them. While the database is away the page shows no picker, or the
  one it had.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.Components.EnvironmentTag

  @none "none"

  @doc "The picker's value for the default environment."
  @spec none() :: String.t()
  def none, do: @none

  @doc """
  Assigns the picker for the socket's tenant and follows the URL, and
  reads the environments again when the Environments tab changes them
  (`{:environments_tab_notify, {:success, _}}`).
  """
  @spec mount(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def mount(socket, params) do
    if socket.assigns[:current_tenant_id] do
      socket
      |> assign(:environment_param, param(params))
      |> load()
      |> follow()
    else
      socket
      |> assign(:environment_picker, nil)
      |> assign(:current_environment_id, nil)
    end
  end

  @doc """
  The environment `value` names among `environments`: its id, `none/0`,
  or nil for anything else.
  """
  @spec current([map()], term()) :: String.t() | nil
  def current(_environments, @none), do: @none

  def current(environments, value) when is_binary(value) do
    if Enum.any?(environments, &(&1.id == value)), do: value, else: nil
  end

  def current(_environments, _value), do: nil

  # Only a connected socket follows: the dead render took the mount's
  # params. A LiveView not mounted at the router (`live_render/3`) has no
  # handle_params and keeps the choice it mounted with.
  defp follow(socket) do
    if connected?(socket) do
      socket
      |> follow_params()
      |> attach_hook(:environment_picker_reload, :handle_info, fn
        {:environments_tab_notify, {:success, _message}}, socket ->
          {:cont, if(SignInCopy.away?(), do: socket, else: load(socket))}

        _message, socket ->
          {:cont, socket}
      end)
    else
      socket
    end
  end

  defp follow_params(%{router: nil} = socket), do: socket

  defp follow_params(socket) do
    attach_hook(socket, :environment_picker, :handle_params, fn params, _uri, socket ->
      {:cont, socket |> assign(:environment_param, param(params)) |> put_current()}
    end)
  end

  # A LiveView not mounted at the router gets no params map.
  defp param(params) when is_map(params), do: params["environment"]
  defp param(_params), do: nil

  defp load(socket),
    do: socket |> assign(:picker_environments, environments(socket)) |> put_current()

  # No picker for a tenant without environments.
  defp put_current(%{assigns: %{picker_environments: []}} = socket) do
    socket
    |> assign(:environment_picker, nil)
    |> assign(:current_environment_id, nil)
  end

  defp put_current(socket) do
    environments = socket.assigns.picker_environments
    current = current(environments, socket.assigns.environment_param)

    socket
    |> assign(:environment_picker, %{environments: environments, current: current})
    |> assign(:current_environment_id, current)
  end

  defp environments(socket) do
    user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:current_tenant_id]

    if user && tenant_id && not SignInCopy.away?() do
      tenant_id
      |> EnvironmentTag.stages(user)
      |> Enum.map(&Map.take(&1, [:id, :name, :color, :source]))
    else
      []
    end
  end
end
