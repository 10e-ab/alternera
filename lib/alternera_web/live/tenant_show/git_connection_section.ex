defmodule AlterneraWeb.TenantShow.GitConnectionSection do
  @moduledoc """
  The tenant's git repository on the Environments page
  (`Pipelines.GitConnection`): the repository, how it is reached, the
  credential, the host keys and the poll interval, with **Save**, **Test
  connection** (`Pipelines.GitConnections.test/2`, which lists the
  repository's branches and stores a host key taken on the way) and
  **Remove**.

  **Test connection** tests what is saved, so it is off while the form
  holds a change not saved yet (`dirty?/2`), and it runs in the
  background (`start_async`): git may take its full deadline, and the
  page answers meanwhile. A host key it stored is read back into the
  connection and into the form's Host keys, the other fields left as
  typed.

  The credential is write-only: the field is always empty, a blank one on
  save keeps the stored one, and **Remove stored key** / **Remove stored
  token** takes it away. Only shown while the `environments` licence is
  on (`EnvironmentsTab`); who may save, test and remove is the resource's
  policies' call (a tenant admin), and a refusal shows as the form's error.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.GitConnections

  @auth_options [{"SSH key", "ssh_key"}, {"Token over https", "token"}, {"None (public)", "none"}]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:auth_options, @auth_options)
     |> assign(:connection, nil)
     |> put_form(blank_form())
     |> assign(:error, nil)
     |> assign(:testing, false)
     |> assign(:test_result, nil)}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user}, socket) do
    tenant_changed? = Map.get(socket.assigns, :tenant_id) != tenant.id

    socket =
      socket
      |> assign(:tenant_id, tenant.id)
      |> assign(:current_user, current_user)

    {:ok, if(tenant_changed?, do: load(socket), else: socket)}
  end

  @impl true
  def handle_event("change", %{"git" => params}, socket) do
    {:noreply, put_form(socket, Map.merge(socket.assigns.params, params))}
  end

  def handle_event("save", %{"git" => params}, socket) do
    form = Map.merge(socket.assigns.params, params)

    case GitConnections.put(socket.assigns.tenant_id, attrs(form), opts(socket)) do
      {:ok, connection} ->
        notify_parent({:success, "Git connection saved"})

        {:noreply,
         socket
         |> assign(:error, nil)
         |> assign(:test_result, nil)
         |> show(connection)}

      # Logged there.
      {:error, error} ->
        {:noreply, socket |> put_form(form) |> assign(:error, ErrorMessage.human(error))}
    end
  end

  def handle_event("test", _params, socket) do
    if dirty?(socket.assigns.connection, socket.assigns.params) or socket.assigns.testing do
      # The button is disabled then: a stale page.
      {:noreply, socket}
    else
      tenant_id = socket.assigns.tenant_id
      test_opts = opts(socket)

      {:noreply,
       socket
       |> assign(:testing, true)
       |> assign(:test_result, nil)
       |> start_async(:test, fn -> GitConnections.test(tenant_id, test_opts) end)}
    end
  end

  def handle_event("remove", _params, socket) do
    case GitConnections.remove(socket.assigns.tenant_id, opts(socket)) do
      :ok ->
        notify_parent({:success, "Git connection removed"})

        {:noreply,
         socket
         |> assign(:connection, nil)
         |> put_form(blank_form())
         |> assign(:error, nil)
         |> assign(:test_result, nil)}

      # Logged there.
      {:error, error} ->
        {:noreply, assign(socket, :error, ErrorMessage.human(error))}
    end
  end

  @impl true
  def handle_async(:test, {:ok, result}, socket) do
    socket = socket |> assign(:testing, false) |> assign(:test_result, result)

    # A host key taken on the way is stored: read it back without touching
    # what the form holds.
    {:noreply, if(match?({:ok, _}, result), do: reload_known_hosts(socket), else: socket)}
  end

  def handle_async(:test, {:exit, reason}, socket) do
    Logger.error(
      "Test connection of tenant #{socket.assigns.tenant_id}'s git repository crashed: " <>
        inspect(reason)
    )

    {:noreply,
     socket
     |> assign(:testing, false)
     |> assign(:test_result, {:error, "The test stopped unexpectedly; see the server log."})}
  end

  defp reload_known_hosts(socket) do
    old = socket.assigns.connection

    case GitConnections.get(socket.assigns.tenant_id, opts(socket)) do
      {:ok, %{known_hosts: known_hosts} = connection} ->
        params =
          if socket.assigns.params["known_hosts"] == ((old && old.known_hosts) || ""),
            do: Map.put(socket.assigns.params, "known_hosts", known_hosts || ""),
            else: socket.assigns.params

        socket |> assign(:connection, connection) |> put_form(params)

      {:ok, nil} ->
        socket

      # Logged there.
      {:error, error} ->
        assign(socket, :error, ErrorMessage.human(error))
    end
  end

  defp load(socket) do
    case GitConnections.get(socket.assigns.tenant_id, opts(socket)) do
      {:ok, connection} ->
        show(socket, connection)

      # Logged there.
      {:error, error} ->
        assign(socket, :error, ErrorMessage.human(error))
    end
  end

  defp show(socket, nil), do: socket |> assign(:connection, nil) |> put_form(blank_form())

  defp show(socket, connection) do
    socket
    |> assign(:connection, connection)
    |> put_form(saved_params(connection))
  end

  defp saved_params(connection) do
    %{
      "repository" => connection.repository,
      "auth" => to_string(connection.auth),
      "username" => connection.username || "",
      "credential" => "",
      "clear_credential" => "false",
      "known_hosts" => connection.known_hosts || "",
      "poll_interval_seconds" => to_string(connection.poll_interval_seconds),
      "frozen_tests" => to_string(connection.frozen_tests)
    }
  end

  @doc false
  # Whether the form holds something Save would change: a field that
  # differs from the saved connection (the ones its kind of credential
  # shows), a typed credential or a ticked removal box. No connection is
  # nothing to test.
  def dirty?(nil, _params), do: true

  def dirty?(connection, params) do
    saved = attrs(saved_params(connection))
    typed = attrs(params)

    Enum.any?(
      ~w(repository auth username known_hosts poll_interval_seconds frozen_tests),
      fn field ->
        comparable(typed[field]) != comparable(saved[field])
      end
    ) or comparable(typed["credential"]) != "" or
      typed["clear_credential"] == true
  end

  # The credential field shows for the kind of credential picked; a removal
  # box that is not on screen does not act.
  defp attrs(form) do
    %{
      "repository" => form["repository"],
      "auth" => form["auth"],
      "username" => if(form["auth"] == "token", do: form["username"]),
      "known_hosts" => if(ssh?(form), do: form["known_hosts"]),
      "poll_interval_seconds" => form["poll_interval_seconds"],
      "frozen_tests" => form["frozen_tests"],
      "credential" => if(form["auth"] != "none", do: form["credential"]),
      "clear_credential" => form["auth"] != "none" and form["clear_credential"] == "true"
    }
  end

  @doc false
  # Host keys mean something only to ssh: a key, or no credential over an
  # ssh address.
  def ssh?(params) do
    params["auth"] == "ssh_key" or
      (params["auth"] == "none" and Git.protocol(params["repository"] || "") == "ssh")
  end

  # A browser sends a textarea's lines with CRLF.
  defp comparable(value),
    do: value |> to_string() |> String.replace("\r\n", "\n") |> String.trim()

  defp put_form(socket, params),
    do: socket |> assign(:params, params) |> assign(:form, to_form(params, as: :git))

  defp blank_form do
    %{
      "repository" => "",
      "auth" => "ssh_key",
      "username" => "",
      "credential" => "",
      "clear_credential" => "false",
      "known_hosts" => "",
      "poll_interval_seconds" => "60",
      "frozen_tests" => "masked"
    }
  end

  @doc false
  # Whether the stored credential is of the kind the form now picks: a
  # different kind replaces it, so "stored" would mislead.
  def stored_credential?(nil, _auth), do: false

  def stored_credential?(connection, auth),
    do: connection.has_credential == true and to_string(connection.auth) == auth

  defp opts(socket), do: [actor: socket.assigns.current_user]

  defp notify_parent(msg), do: send(self(), {:environments_tab_notify, msg})
end
