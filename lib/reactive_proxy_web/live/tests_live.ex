defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """
  use ReactiveProxyWeb, :live_view
  require Logger
  alias ReactiveProxy.Testing.Test

  @impl true
  def mount(_params, _session, socket) do
    tenant_id = socket.assigns.current_user.current_tenant_id

    socket =
      socket
      |> assign(:page_title, "Tests")
      |> assign(:tenant_id, tenant_id)
      |> assign(:tests, list_tests(tenant_id, socket.assigns.current_user))
      |> assign(:form, to_form(%{}))
      |> assign(:show_form, false)
      |> assign(:editing_test, nil)
      |> assign(:test_type, "mock")
      |> assign(:conditions, [])
      |> assign(:assertions, [])

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Tests")
    |> assign(:show_form, false)
    |> assign(:editing_test, nil)
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Test")
    |> assign(:show_form, true)
    |> assign(:editing_test, nil)
    |> assign(:form, to_form(default_test_params()))
    |> assign(:test_type, "mock")
    |> assign(:conditions, [])
    |> assign(:assertions, [])
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    test = get_test(id, socket.assigns.tenant_id, socket.assigns.current_user)

    socket
    |> assign(:page_title, "Edit Test")
    |> assign(:show_form, true)
    |> assign(:editing_test, test)
    |> assign(:form, to_form(test_to_params(test)))
    |> assign(:test_type, to_string(test.type))
    |> assign(:conditions, test.conditions || [])
    |> assign(:assertions, test.assertions || [])
  end

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    case Test.destroy!(id, actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
      :ok ->
        socket =
          socket
          |> put_flash(:info, "Test deleted successfully")
          |> assign(:tests, list_tests(socket.assigns.tenant_id, socket.assigns.current_user))

        {:noreply, socket}

      _ ->
        {:noreply, put_flash(socket, :error, "Failed to delete test")}
    end
  end

  @impl true
  def handle_event("toggle", %{"id" => id}, socket) do
    test = get_test(id, socket.assigns.tenant_id, socket.assigns.current_user)

    case Test.update!(test, %{enabled: !test.enabled},
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id) do
      updated_test ->
        socket =
          socket
          |> put_flash(:info, "Test #{if updated_test.enabled, do: "enabled", else: "disabled"}")
          |> assign(:tests, list_tests(socket.assigns.tenant_id, socket.assigns.current_user))

        {:noreply, socket}

      _ ->
        {:noreply, put_flash(socket, :error, "Failed to toggle test")}
    end
  end

  @impl true
  def handle_event("change_type", %{"type" => type}, socket) do
    {:noreply, assign(socket, :test_type, type)}
  end

  @impl true
  def handle_event("add_condition", _, socket) do
    new_condition = %{
      "type" => "path",
      "operator" => "equals",
      "pattern" => "",
      "value" => ""
    }

    conditions = socket.assigns.conditions ++ [new_condition]
    {:noreply, assign(socket, :conditions, conditions)}
  end

  @impl true
  def handle_event("remove_condition", %{"index" => index}, socket) do
    index = String.to_integer(index)
    conditions = List.delete_at(socket.assigns.conditions, index)
    {:noreply, assign(socket, :conditions, conditions)}
  end

  @impl true
  def handle_event("update_condition", %{"index" => index} = params, socket) do
    index = String.to_integer(index)
    updated_condition = build_condition_from_params(params)

    conditions = List.replace_at(socket.assigns.conditions, index, updated_condition)
    {:noreply, assign(socket, :conditions, conditions)}
  end

  @impl true
  def handle_event("add_assertion", _, socket) do
    new_assertion = %{
      "type" => "status_code",
      "expected" => "200"
    }

    assertions = socket.assigns.assertions ++ [new_assertion]
    {:noreply, assign(socket, :assertions, assertions)}
  end

  @impl true
  def handle_event("remove_assertion", %{"index" => index}, socket) do
    index = String.to_integer(index)
    assertions = List.delete_at(socket.assigns.assertions, index)
    {:noreply, assign(socket, :assertions, assertions)}
  end

  @impl true
  def handle_event("validate", %{"test" => test_params}, socket) do
    {:noreply, assign(socket, :form, to_form(test_params))}
  end

  @impl true
  def handle_event("save", %{"test" => test_params}, socket) do
    test_params = prepare_test_params(test_params, socket)

    result = if socket.assigns.editing_test do
      Test.update(socket.assigns.editing_test, test_params,
        actor: socket.assigns.current_user,
        tenant: socket.assigns.tenant_id)
    else
      Test.create(test_params,
        actor: socket.assigns.current_user,
        tenant: socket.assigns.tenant_id)
    end

    case result do
      {:ok, _test} ->
        socket =
          socket
          |> put_flash(:info, "Test #{if socket.assigns.editing_test, do: "updated", else: "created"} successfully")
          |> assign(:tests, list_tests(socket.assigns.tenant_id, socket.assigns.current_user))
          |> push_navigate(to: ~p"/tests")

        {:noreply, socket}

      {:error, changeset} ->
        Logger.error("Failed to save test: #{inspect(changeset.errors)}")
        {:noreply, put_flash(socket, :error, "Failed to save test")}
    end
  end

  @impl true
  def handle_event("cancel", _, socket) do
    {:noreply, push_navigate(socket, to: ~p"/tests")}
  end

  # Private functions

  defp list_tests(tenant_id, current_user) do
    case Test.list_by_priority!(actor: current_user, tenant: tenant_id) do
      tests -> tests
    end
  rescue
    _ -> []
  end

  defp get_test(id, tenant_id, current_user) do
    case Test.read!(id, actor: current_user, tenant: tenant_id) do
      test -> test
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp default_test_params do
    %{
      "name" => "",
      "description" => "",
      "type" => "mock",
      "enabled" => "true",
      "priority" => "100",
      "method" => "GET",
      "url" => "",
      "status_code" => "200",
      "response_headers" => "{}",
      "response_text_body" => "",
      "response_delay_ms" => "0"
    }
  end

  defp test_to_params(test) do
    %{
      "name" => test.name || "",
      "description" => test.description || "",
      "type" => to_string(test.type),
      "enabled" => to_string(test.enabled),
      "priority" => to_string(test.priority),
      "method" => test.method || "GET",
      "url" => test.url || "",
      "status_code" => to_string(test.status_code || 200),
      "response_headers" => Jason.encode!(test.response_headers || %{}),
      "response_text_body" => test.response_text_body || "",
      "response_delay_ms" => to_string(test.response_delay_ms || 0)
    }
  end

  defp prepare_test_params(params, socket) do
    params
    |> Map.put("type", socket.assigns.test_type)
    |> Map.put("conditions", socket.assigns.conditions)
    |> Map.put("assertions", socket.assigns.assertions)
    |> Map.put("tenant_id", socket.assigns.tenant_id)
    |> Map.update("enabled", true, &(&1 == "true"))
    |> Map.update("priority", 100, &String.to_integer/1)
    |> Map.update("status_code", 200, &String.to_integer/1)
    |> Map.update("response_delay_ms", 0, &String.to_integer/1)
    |> Map.update("response_headers", %{}, &decode_json/1)
  end

  defp decode_json(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, map} -> map
      _ -> %{}
    end
  end
  defp decode_json(_), do: %{}

  defp build_condition_from_params(params) do
    %{
      "type" => params["type"] || "path",
      "operator" => params["operator"] || "equals",
      "pattern" => params["pattern"] || "",
      "value" => params["value"] || "",
      "name" => params["name"] || ""
    }
  end

  defp format_conditions(conditions) when is_list(conditions) do
    conditions
    |> Enum.map(fn c ->
      type = c["type"] || c[:type] || "unknown"
      operator = c["operator"] || c[:operator] || ""
      pattern = c["pattern"] || c[:pattern] || c["value"] || c[:value] || ""
      "#{type} #{operator} #{pattern}"
    end)
    |> Enum.join(", ")
  end
  defp format_conditions(_), do: "None"

  defp format_assertions(assertions) when is_list(assertions) do
    assertions
    |> Enum.map(fn a ->
      type = a["type"] || a[:type] || "unknown"
      expected = a["expected"] || a[:expected] || a["value"] || a[:value] || ""
      "#{type}: #{expected}"
    end)
    |> Enum.join(", ")
  end
  defp format_assertions(_), do: "None"
end