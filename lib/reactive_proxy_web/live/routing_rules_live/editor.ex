defmodule ReactiveProxyWeb.RoutingRulesLive.Editor do
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.Overrides

  # Convert list to map for UI editing
  defp list_to_map_for_ui(nil), do: %{}
  defp list_to_map_for_ui([]), do: %{}

  defp list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  defp list_to_map_for_ui(map) when is_map(map), do: map

  @impl true
  def update(%{rule: rule} = assigns, socket) do
    # Convert lists to maps for UI if needed
    rule = %{
      rule
      | conditions: list_to_map_for_ui(rule.conditions),
        request_transformations: list_to_map_for_ui(rule.request_transformations),
        response_transformations: list_to_map_for_ui(rule.response_transformations),
        labels: rule.labels || %{}
    }

    changeset = build_changeset(rule)

    socket =
      socket
      |> assign(assigns)
      |> assign(:rule, rule)
      |> assign(:form, to_form(changeset))
      |> assign(:form_error, nil)
      |> assign(:transformation_types, transformation_types())
      |> assign(:condition_types, condition_types())
      |> assign_new(:show_history, fn -> false end)
      |> assign(:new_label_key, "")
      |> assign(:new_label_value, "")
      |> assign(:rule_overrides_licensed?, Overrides.licensed?())

    {:ok, socket}
  end

  @impl true
  def handle_event("update_new_label", %{"field" => "key", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_key, value)}
  end

  def handle_event("update_new_label", %{"field" => "value", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_value, value)}
  end

  def handle_event("add_label", params, socket) do
    # Accept both the phx-click path (values tracked in assigns via
    # update_new_label) and a legacy form-submit payload, if any.
    key = params["key"] || socket.assigns.new_label_key || ""
    value = params["value"] || socket.assigns.new_label_value || ""
    trimmed_key = String.trim(key)

    if trimmed_key == "" do
      {:noreply, socket}
    else
      rule = socket.assigns.rule
      updated_labels = Map.put(rule.labels || %{}, trimmed_key, value)
      updated_rule = Map.put(rule, :labels, updated_labels)

      {:noreply,
       socket
       |> assign(:rule, updated_rule)
       |> assign(:new_label_key, "")
       |> assign(:new_label_value, "")}
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    rule = socket.assigns.rule
    updated_labels = Map.delete(rule.labels || %{}, key)
    updated_rule = Map.put(rule, :labels, updated_labels)

    {:noreply, assign(socket, :rule, updated_rule)}
  end

  def handle_event("update_label_value", %{"key" => key, "value" => value}, socket) do
    rule = socket.assigns.rule
    updated_labels = Map.put(rule.labels || %{}, key, value)
    updated_rule = Map.put(rule, :labels, updated_labels)
    {:noreply, assign(socket, :rule, updated_rule)}
  end

  @impl true
  def handle_event("validate", %{"routing_rule" => rule_params}, socket) do
    # Merge current conditions and transformations with params
    rule = socket.assigns.rule

    updated_params =
      rule_params
      |> Map.put("conditions", rule.conditions)
      |> Map.put("request_transformations", rule.request_transformations)
      |> Map.put("response_transformations", rule.response_transformations)

    changeset =
      rule
      |> build_changeset(updated_params)
      |> Map.put(:action, :validate)

    # DON'T update the rule in the socket - this causes Ash to not see changes
    # Only update the form to show validation errors
    {:noreply, assign(socket, form: to_form(changeset))}
  end

  # Fallback for validate events that don't have routing_rule params
  # (e.g., when transformation/condition dropdowns change)
  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("save", %{"routing_rule" => rule_params}, socket) do
    # Include the current conditions and transformations from the component state
    rule = socket.assigns.rule

    complete_params =
      rule_params
      |> Map.put("conditions", rule.conditions)
      |> Map.put("request_transformations", rule.request_transformations)
      |> Map.put("response_transformations", rule.response_transformations)
      |> Map.put("labels", rule.labels || %{})

    save_rule(socket, rule.id, complete_params)
  end

  @impl true
  def handle_event("add_condition", %{"condition_type" => condition_type}, socket)
      when condition_type != "" do
    rule = socket.assigns.rule

    # Handle both list and map formats
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    new_condition =
      case condition_type do
        "path" ->
          %{"type" => "path", "pattern" => "", "operator" => "equals"}

        "method" ->
          %{"type" => "method", "value" => "GET"}

        "protocol" ->
          %{"type" => "protocol", "value" => "https"}

        "headers" ->
          %{"type" => "headers", "name" => "", "value" => ""}

        "query" ->
          %{"type" => "query", "name" => "", "value" => ""}

        "port" ->
          %{"type" => "port", "value" => ""}

        "client_ip" ->
          %{"type" => "client_ip", "pattern" => "", "operator" => "equals"}

        _ ->
          %{"type" => condition_type, "value" => ""}
      end

    new_key = "cond_#{System.unique_integer([:positive])}"
    new_conditions = Map.put(conditions, new_key, new_condition)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply,
     socket
     |> assign(:rule, updated_rule)
     |> assign(:form, to_form(changeset))}
  end

  @impl true
  def handle_event("add_condition", _params, socket) do
    # Ignore when no selection
    {:noreply, socket}
  end

  @impl true
  def handle_event("remove_condition", %{"key" => key}, socket) do
    rule = socket.assigns.rule

    # Handle both list and map formats
    conditions =
      case Map.get(rule, :conditions) do
        nil ->
          %{}

        [] ->
          %{}

        list when is_list(list) ->
          list
          |> Enum.with_index()
          |> Enum.into(%{}, fn {item, idx} -> {"cond_#{idx}", item} end)

        map when is_map(map) ->
          map
      end

    new_conditions = Map.delete(conditions, key)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    rule = socket.assigns.rule

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event(
        "update_condition_form",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    rule = socket.assigns.rule

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field} = params,
        socket
      )
      when not is_map_key(params, "value") do
    # Handle select dropdown change events which send the value differently
    # The value comes directly in params with the name attribute as key
    value = Map.get(params, "operator") || ""

    rule = socket.assigns.rule

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event("update_condition_operator", params, socket) do
    case extract_operator_key_value(params) do
      {nil, _} ->
        {:noreply, socket}

      {_, nil} ->
        {:noreply, socket}

      {key, value} ->
        updated_rule = update_condition_operator(socket.assigns.rule, key, value)
        changeset = build_changeset(updated_rule)
        {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
    end
  end

  @impl true
  def handle_event("update_condition_method", %{"key" => key, "value" => method_value}, socket) do
    rule = socket.assigns.rule

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    # Update the method value of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put("value", method_value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_rule = Map.put(rule, :conditions, new_conditions)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event("update_condition", params, socket) do
    # Fallback handler for unmatched update_condition events
    require Logger
    Logger.debug("Ignoring update_condition event: #{inspect(params)}")
    {:noreply, socket}
  end

  @impl true
  def handle_event(
        "update_transformation",
        %{"type" => type, "key" => key, "field" => field, "value" => value},
        socket
      ) do
    Logger.debug(
      "update_transformation called: type=#{type}, key=#{key}, field=#{field}, value=#{value}"
    )

    rule = socket.assigns.rule

    # Determine which transformation list to update
    transformations_key =
      if type == "request", do: :request_transformations, else: :response_transformations

    # Get current transformations as a map
    transformations = list_to_map_for_ui(Map.get(rule, transformations_key))

    # Parse the value based on the field type
    parsed_value =
      case field do
        "add" ->
          # Parse JSON for add field
          case Jason.decode(value) do
            {:ok, parsed} when is_map(parsed) -> parsed
            _ -> %{}
          end

        "remove" ->
          # Parse comma-separated list for remove field
          value
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        "modify" ->
          # Parse JSON for modify field
          case Jason.decode(value) do
            {:ok, parsed} when is_map(parsed) -> parsed
            _ -> %{}
          end

        _ ->
          # For other fields, use the value as-is
          value
      end

    # Update the specific field of the transformation
    updated_transformation =
      Map.get(transformations, key, %{})
      |> Map.put(field, parsed_value)

    new_transformations = Map.put(transformations, key, updated_transformation)

    updated_rule = Map.put(rule, transformations_key, new_transformations)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event("add_transformation", params, socket) do
    transformation_type = Map.get(params, "request_transformation_type", "")

    if transformation_type == "" do
      {:noreply, socket}
    else
      form = socket.assigns.form
      rule = socket.assigns.rule

      # Preserve form data
      updated_rule = %{
        rule
        | name: form[:name].value,
          description: form[:description].value,
          host_pattern: form[:host_pattern].value,
          priority: form[:priority].value || 100,
          enabled: form[:enabled].value
      }

      transformations_key = :request_transformations
      # Handle both list and map formats
      transformations = list_to_map_for_ui(Map.get(updated_rule, transformations_key))

      # Check if host rewrite already exists
      has_host_rewrite =
        Enum.any?(Map.values(transformations), fn t ->
          Map.get(t, "type") == "rewrite_host"
        end)

      # Prevent adding multiple host rewrites
      if transformation_type == "host" && has_host_rewrite do
        {:noreply, assign(socket, :form_error, "Only one host rewrite is allowed per rule")}
      else
        new_transformation = build_request_transformation(transformation_type)
        new_key = "transform_#{System.unique_integer([:positive])}"
        new_transformations = Map.put(transformations, new_key, new_transformation)

        updated_rule = Map.put(updated_rule, transformations_key, new_transformations)
        changeset = build_changeset(updated_rule)

        {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
      end
    end
  end

  @impl true
  def handle_event("add_response_transformation", params, socket) do
    transformation_type = Map.get(params, "response_transformation_type", "")

    if transformation_type == "" do
      {:noreply, socket}
    else
      form = socket.assigns.form
      rule = socket.assigns.rule

      # Preserve form data
      updated_rule = %{
        rule
        | name: form[:name].value,
          description: form[:description].value,
          host_pattern: form[:host_pattern].value,
          priority: form[:priority].value || 100,
          enabled: form[:enabled].value
      }

      transformations = list_to_map_for_ui(Map.get(updated_rule, :response_transformations))

      new_transformation = build_response_transformation(transformation_type)
      new_key = "transform_#{System.unique_integer([:positive])}"
      new_transformations = Map.put(transformations, new_key, new_transformation)
      updated_rule = Map.put(updated_rule, :response_transformations, new_transformations)
      changeset = build_changeset(updated_rule)

      {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
    end
  end

  @impl true
  def handle_event("update_body_action", %{"transformation" => transformation_params}, socket) do
    form = socket.assigns.form
    rule = socket.assigns.rule

    # Preserve form data
    updated_rule = %{
      rule
      | name: form[:name].value,
        description: form[:description].value,
        host_pattern: form[:host_pattern].value,
        priority: form[:priority].value || 100,
        enabled: form[:enabled].value
    }

    # Parse the nested params: %{"request" => %{"key" => %{"action" => "value"}}}
    # or %{"response" => %{"key" => %{"action" => "value"}}}
    {type, key, action} =
      cond do
        Map.has_key?(transformation_params, "request") ->
          request_params = transformation_params["request"]
          [{key, %{"action" => action}}] = Map.to_list(request_params)
          {"request", key, action}

        Map.has_key?(transformation_params, "response") ->
          response_params = transformation_params["response"]
          [{key, %{"action" => action}}] = Map.to_list(response_params)
          {"response", key, action}
      end

    transformations_key =
      if type == "request", do: :request_transformations, else: :response_transformations

    transformations = list_to_map_for_ui(Map.get(updated_rule, transformations_key))

    # Update the action field in the transformation
    updated_transformation =
      Map.get(transformations, key, %{})
      |> Map.put("action", action)

    new_transformations = Map.put(transformations, key, updated_transformation)

    updated_rule = Map.put(updated_rule, transformations_key, new_transformations)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  @impl true
  def handle_event("remove_transformation", %{"type" => type, "key" => key}, socket) do
    form = socket.assigns.form
    rule = socket.assigns.rule

    # Preserve form data
    updated_rule = %{
      rule
      | name: form[:name].value,
        description: form[:description].value,
        host_pattern: form[:host_pattern].value,
        priority: form[:priority].value || 100,
        enabled: form[:enabled].value
    }

    transformations_key =
      if type == "request", do: :request_transformations, else: :response_transformations

    transformations = list_to_map_for_ui(Map.get(updated_rule, transformations_key))
    new_transformations = Map.delete(transformations, key)

    updated_rule = Map.put(updated_rule, transformations_key, new_transformations)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  def handle_event("toggle_history", _params, socket) do
    {:noreply, assign(socket, :show_history, !socket.assigns.show_history)}
  end

  defp extract_operator_key_value(params) do
    case Enum.find(params, fn {k, _v} -> String.starts_with?(k, "operator_") end) do
      {field_name, val} ->
        key = String.replace_prefix(field_name, "operator_", "")
        {key, val}

      nil ->
        {nil, nil}
    end
  end

  defp update_condition_operator(rule, key, value) do
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put("operator", value)

    new_conditions = Map.put(conditions, key, updated_condition)
    Map.put(rule, :conditions, new_conditions)
  end

  # Transformation builders extracted to reduce cyclomatic complexity
  defp build_request_transformation("protocol"),
    do: %{"type" => "protocol", "target_protocol" => "https"}

  defp build_request_transformation("host"),
    do: %{"type" => "rewrite_host", "target_host" => ""}

  defp build_request_transformation("headers"),
    do: %{"type" => "headers", "add" => %{}, "remove" => [], "modify" => %{}}

  defp build_request_transformation("path"),
    do: %{"type" => "rewrite", "new_path" => ""}

  defp build_request_transformation("query"),
    do: %{"type" => "query", "add" => %{}, "remove" => [], "modify" => %{}}

  defp build_request_transformation("body"),
    do: %{"type" => "body", "action" => "replace", "value" => ""}

  defp build_request_transformation(other),
    do: %{"type" => other}

  defp build_response_transformation("headers"),
    do: %{"type" => "headers", "add" => %{}, "remove" => [], "modify" => %{}}

  defp build_response_transformation("body"),
    do: %{"type" => "body", "action" => "replace", "value" => ""}

  defp build_response_transformation(other),
    do: %{"type" => other}

  defp save_rule(socket, nil, rule_params) do
    require Logger
    # Creating new rule
    params = prepare_params(rule_params, socket.assigns.tenant_id)

    # Use Ash.Changeset directly like the admin form does
    result =
      ReactiveProxy.RoutingRules.RoutingRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: params["tenant_id"],
          name: params["name"],
          host_pattern: params["host_pattern"],
          description: params["description"],
          priority: params["priority"],
          enabled: params["enabled"],
          continue: params["continue"],
          conditions: params["conditions"] || [],
          request_transformations: params["request_transformations"] || [],
          response_transformations: params["response_transformations"] || [],
          metadata: params["metadata"] || %{},
          labels: params["labels"] || %{}
        },
        actor: socket.assigns.current_user
      )
      |> Ash.create()

    case result do
      {:ok, _rule} ->
        # Clear the rules cache for this tenant so changes are reflected immediately
        RoutingRules.clear_cache(params["tenant_id"])
        send(self(), {:rule_saved, :created})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create routing rule: #{inspect(error)}")
        error_msg = format_error(error)
        {:noreply, assign(socket, :form_error, error_msg)}
    end
  end

  defp save_rule(socket, _id, rule_params) do
    require Logger
    # Updating existing rule
    params = prepare_params(rule_params, socket.assigns.tenant_id)

    metadata =
      merge_metadata(
        socket.assigns.rule.metadata,
        Map.get(rule_params, "metadata") || %{},
        params["metadata"] || %{}
      )

    # Use Ash.Changeset directly like the admin form does
    update_attrs = %{
      name: params["name"],
      host_pattern: params["host_pattern"],
      description: params["description"],
      priority: params["priority"],
      enabled: params["enabled"],
      continue: params["continue"],
      conditions: params["conditions"] || [],
      request_transformations: params["request_transformations"] || [],
      response_transformations: params["response_transformations"] || [],
      metadata: metadata,
      labels: params["labels"] || %{}
    }

    changeset =
      socket.assigns.rule
      |> Ash.Changeset.for_update(:update, update_attrs, actor: socket.assigns.current_user)

    result = Ash.update(changeset)

    case result do
      {:ok, _updated_rule} ->
        # Clear the rules cache for this tenant so changes are reflected immediately
        RoutingRules.clear_cache(params["tenant_id"])
        send(self(), {:rule_saved, :updated})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update routing rule: #{inspect(error)}")
        error_msg = format_error(error)
        {:noreply, assign(socket, :form_error, error_msg)}
    end
  end

  defp build_changeset(rule, params \\ %{}) do
    # Simple changeset for form validation
    types = %{
      name: :string,
      description: :string,
      host_pattern: :string,
      priority: :integer,
      enabled: :boolean,
      continue: :boolean,
      conditions: :map,
      request_transformations: :map,
      response_transformations: :map
    }

    {rule, types}
    |> Ecto.Changeset.cast(params, Map.keys(types))
    |> Ecto.Changeset.validate_required([:name, :host_pattern, :priority])
    |> Ecto.Changeset.validate_number(:priority, greater_than: 0, less_than_or_equal_to: 1000)
  end

  defp prepare_params(params, tenant_id) do
    # The checkbox sends "on" when checked, nothing when unchecked (but the form ensures it's always present)
    enabled_value = Map.get(params, "enabled") in ["on", "true", true]
    continue_value = Map.get(params, "continue") in ["on", "true", true]

    params
    |> Map.put("tenant_id", tenant_id)
    |> Map.put("enabled", enabled_value)
    |> Map.put("continue", continue_value)
    |> Map.update("priority", 100, fn p ->
      case p do
        p when is_binary(p) -> String.to_integer(p)
        p when is_integer(p) -> p
        _ -> 100
      end
    end)
    |> Map.update("conditions", %{}, &convert_map_to_list/1)
    |> Map.update("request_transformations", %{}, &convert_map_to_list/1)
    |> Map.update("response_transformations", %{}, &convert_map_to_list/1)
    |> Map.update("metadata", %{}, &prepare_metadata/1)
    |> Map.update("labels", %{}, &prepare_labels/1)
  end

  defp prepare_labels(labels) when is_map(labels) do
    labels
    |> Enum.reject(fn {key, _value} -> is_nil(key) or key == "" end)
    |> Enum.map(fn {key, value} -> {to_string(key), to_string(value || "")} end)
    |> Map.new()
  end

  defp prepare_labels(_), do: %{}

  defp prepare_metadata(metadata) when is_map(metadata) do
    # Filter out empty values and convert timeout to integer
    metadata
    |> Enum.reject(fn {_key, value} -> value == "" or is_nil(value) end)
    |> Enum.map(fn {key, value} ->
      case key do
        "timeout_ms" ->
          case Integer.parse(value) do
            {int_value, ""} -> {key, int_value}
            _ -> {key, value}
          end

        _ ->
          {key, value}
      end
    end)
    |> Map.new()
  end

  defp prepare_metadata(_), do: %{}

  # The submitted metadata laid over the stored map: a key the editor has no
  # field for (a legacy or custom key) survives a save, a submitted key wins.
  # `prepare_metadata/1` drops the "Use Tenant Default" spelling (an empty
  # value) before this runs, so a key that was submitted empty is removed
  # from the stored map rather than kept by the merge. A stored override the
  # parser cannot read is not carried over: the editor names it as ignored
  # and `Changes.ValidateOverrides` would refuse to store it again.
  defp merge_metadata(stored, submitted_raw, submitted_prepared) do
    cleared = Map.keys(submitted_raw) -- Map.keys(submitted_prepared)

    (stored || %{})
    |> Overrides.strip_invalid()
    |> Map.drop(cleared)
    |> Map.merge(submitted_prepared)
  end

  defp convert_map_to_list(value) when is_map(value) do
    # Convert map to list of values for Ash
    Map.values(value)
  end

  defp convert_map_to_list(value) when is_list(value), do: value

  defp convert_map_to_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) -> Map.values(parsed)
      {:ok, parsed} when is_list(parsed) -> parsed
      _ -> []
    end
  end

  defp convert_map_to_list(_), do: []

  defp format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} ->
        "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
  end

  defp format_error(error) when is_binary(error), do: error
  defp format_error(error), do: inspect(error)

  defp transformation_types do
    [
      {"Protocol Rewrite", "protocol"},
      {"Host Rewrite", "host"},
      {"Header Manipulation", "headers"},
      {"Path Transformation", "path"},
      {"Query Parameters", "query"},
      {"Body Transformation", "body"}
    ]
  end

  defp condition_types do
    [
      {"Path Pattern", "path"},
      {"Method", "method"},
      {"Headers", "headers"},
      {"Query Parameters", "query"},
      {"Port", "port"},
      {"Protocol", "protocol"},
      {"Client IP", "client_ip"}
    ]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mt-3">
      <div class="flex items-center gap-3 mb-4">
        <h3 class="text-lg font-bold text-gray-900 dark:text-white">
          {if @rule.id, do: "Edit Routing Rule", else: "Create New Routing Rule"}
          <.help_link topic={:rule_editor} />
        </h3>
        <%= if @rule.id && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
          <button
            type="button"
            phx-click="toggle_history"
            phx-target={@myself}
            class={[
              "inline-flex items-center px-2 py-1 text-xs font-medium rounded-md transition-colors",
              @show_history && "bg-indigo-100 text-indigo-700 dark:bg-indigo-900 dark:text-indigo-300",
              !@show_history &&
                "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
            ]}
          >
            <span class="hero-clock w-3.5 h-3.5 mr-1" /> History
          </button>
        <% end %>
      </div>

      <%= if @form_error do %>
        <div class="bg-red-50 border border-red-400 text-red-700 px-4 py-3 rounded mb-4">
          {@form_error}
        </div>
      <% end %>

      <form
        id="routing-rule-editor-form"
        phx-target={@myself}
        phx-change="validate"
        phx-submit="save"
        class="space-y-4"
      >
        <%!-- Two-column layout on large screens, single column on mobile --%>
        <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
          <%!-- Left Column: Basic Fields + Conditions --%>
          <div class="space-y-4">
            <div>
              <label
                for="rule_name"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Name
              </label>
              <input
                type="text"
                id="rule_name"
                name="routing_rule[name]"
                value={@form[:name].value}
                required
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="Enter rule name"
              />
            </div>

            <div>
              <label
                for="rule_description"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Description (Optional)
              </label>
              <textarea
                id="rule_description"
                name="routing_rule[description]"
                rows="2"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="Enter rule description"
              >{@form[:description].value}</textarea>
            </div>

            <div>
              <label
                for="rule_host_pattern"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Host Pattern
              </label>
              <input
                type="text"
                id="rule_host_pattern"
                name="routing_rule[host_pattern]"
                value={@form[:host_pattern].value}
                required
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="*.example.com or localhost:8082"
              />
            </div>

            <div>
              <label
                for="rule_priority"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Priority (lower = higher priority)
              </label>
              <input
                type="number"
                id="rule_priority"
                name="routing_rule[priority]"
                value={@form[:priority].value}
                min="1"
                max="1000"
                required
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="100"
              />
            </div>

            <.input
              field={@form[:enabled]}
              type="checkbox"
              label="Enabled"
            />

            <div>
              <.input
                field={@form[:continue]}
                type="checkbox"
                label="Continue Processing"
              />
              <p class="mt-1 text-sm text-gray-500 dark:text-gray-300">
                When enabled, matching rules with lower priority will also be evaluated and applied
              </p>
            </div>

            <%!-- Labels Section --%>
            <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Labels
                </h4>
                <span class="text-xs text-gray-500 dark:text-gray-300">
                  Key-value pairs to organize and filter rules
                </span>
              </div>

              <div class="space-y-2">
                <div
                  :for={{key, value} <- Enum.sort(Map.get(@rule, :labels, %{}))}
                  class="flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-800 rounded"
                >
                  <span class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0">
                    {key}:
                  </span>
                  <input
                    type="text"
                    name={"label_value_#{key}"}
                    value={value}
                    phx-blur="update_label_value"
                    phx-value-key={key}
                    phx-target={@myself}
                    class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                  <button
                    type="button"
                    phx-click="remove_label"
                    phx-value-key={key}
                    phx-target={@myself}
                    class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
                    aria-label={"Remove label #{key}"}
                  >
                    <.icon name="hero-trash" class="h-3 w-3" />
                  </button>
                </div>

                <%!-- Not a <form>: nesting forms is invalid HTML and would break
                      the parent rule form's submit. Track field values via phx-blur
                      and add the label with a phx-click button. --%>
                <div class="flex items-center gap-2">
                  <input
                    type="text"
                    name="key"
                    value={@new_label_key}
                    phx-blur="update_new_label"
                    phx-value-field="key"
                    phx-target={@myself}
                    placeholder="Key (e.g., env)"
                    class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                  <input
                    type="text"
                    name="value"
                    value={@new_label_value}
                    phx-blur="update_new_label"
                    phx-value-field="value"
                    phx-target={@myself}
                    placeholder="Value (e.g., prod)"
                    class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                  <button
                    type="button"
                    phx-click="add_label"
                    phx-target={@myself}
                    class="inline-flex items-center px-3 py-1 text-xs font-medium rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                  >
                    <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
                  </button>
                </div>
              </div>
            </div>

            <%!-- Conditions Section --%>
            <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Match Conditions</h4>
                <select
                  phx-change="add_condition"
                  phx-target={@myself}
                  name="condition_type"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add condition...</option>
                  <option value="path">Path Pattern</option>
                  <option value="method">Method</option>
                  <option value="protocol">Protocol</option>
                  <option value="headers">Headers</option>
                  <option value="query">Query Parameters</option>
                  <option value="port">Port</option>
                  <option value="client_ip">Client IP</option>
                </select>
              </div>

              <div class="space-y-2">
                <div
                  :for={{key, condition} <- Map.get(@rule, :conditions, %{})}
                  class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
                >
                  <div class="flex items-center justify-between mb-2">
                    <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                      <%= case condition["type"] do %>
                        <% "path" -> %>
                          Path Pattern
                        <% "method" -> %>
                          Method
                        <% "protocol" -> %>
                          Protocol
                        <% "headers" -> %>
                          Headers
                        <% "query" -> %>
                          Query Parameters
                        <% "port" -> %>
                          Port
                        <% "client_ip" -> %>
                          Client IP
                        <% _ -> %>
                          {condition["type"] || "Condition"}
                      <% end %>
                    </span>
                    <button
                      type="button"
                      phx-click="remove_condition"
                      phx-value-key={key}
                      phx-target={@myself}
                      class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                    >
                      <.icon name="hero-trash" class="h-3 w-3" />
                    </button>
                  </div>

                  <%= case condition["type"] do %>
                    <% "method" -> %>
                      <div class="flex flex-wrap gap-2">
                        <div
                          :for={
                            method <- ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
                          }
                          class="flex items-center"
                        >
                          <label class="flex items-center cursor-pointer">
                            <input
                              type="radio"
                              name={"method_condition_#{key}"}
                              value={method}
                              checked={Map.get(condition, "value") == method}
                              phx-click="update_condition"
                              phx-value-key={key}
                              phx-value-field="value"
                              phx-value-value={method}
                              phx-target={@myself}
                              class="mr-1"
                            />
                            <span class="text-sm text-gray-700 dark:text-gray-300">{method}</span>
                          </label>
                        </div>
                      </div>
                    <% "protocol" -> %>
                      <div class="flex items-center space-x-2">
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_condition_#{key}"}
                            value="http"
                            checked={Map.get(condition, "value") == "http"}
                            phx-click="update_condition"
                            phx-value-key={key}
                            phx-value-field="value"
                            phx-value-value="http"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTP
                        </label>
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_condition_#{key}"}
                            value="https"
                            checked={Map.get(condition, "value") == "https"}
                            phx-click="update_condition"
                            phx-value-key={key}
                            phx-value-field="value"
                            phx-value-value="https"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTPS
                        </label>
                      </div>
                    <% "path" -> %>
                      <div>
                        <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">
                          Pattern & Operator
                        </div>
                        <div class="flex space-x-2">
                          <input
                            type="text"
                            phx-blur="update_condition"
                            phx-value-key={key}
                            phx-value-field="pattern"
                            phx-target={@myself}
                            value={Map.get(condition, "pattern", "")}
                            placeholder="e.g., /api/* or /orders-sapi/v1/ping"
                            class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                          <select
                            name={"operator_#{key}"}
                            phx-change="update_condition_operator"
                            phx-target={@myself}
                            value={Map.get(condition, "operator", "equals")}
                            class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          >
                            <option
                              value="equals"
                              selected={Map.get(condition, "operator") == "equals"}
                            >
                              Equals
                            </option>
                            <option
                              value="starts_with"
                              selected={Map.get(condition, "operator") == "starts_with"}
                            >
                              Starts with
                            </option>
                            <option
                              value="contains"
                              selected={Map.get(condition, "operator") == "contains"}
                            >
                              Contains
                            </option>
                            <option value="regex" selected={Map.get(condition, "operator") == "regex"}>
                              Regex
                            </option>
                          </select>
                        </div>
                      </div>
                    <% "port" -> %>
                      <input
                        type="number"
                        phx-blur="update_condition"
                        phx-value-key={key}
                        phx-value-field="value"
                        phx-target={@myself}
                        value={Map.get(condition, "value", "")}
                        placeholder="e.g., 8080, 443"
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "client_ip" -> %>
                      <div class="space-y-2">
                        <div class="grid grid-cols-2 gap-2">
                          <select
                            phx-change="update_condition"
                            phx-value-key={key}
                            phx-value-field="operator"
                            phx-target={@myself}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          >
                            <option
                              value="equals"
                              selected={Map.get(condition, "operator") == "equals"}
                            >
                              Equals
                            </option>
                            <option
                              value="starts_with"
                              selected={Map.get(condition, "operator") == "starts_with"}
                            >
                              Starts with
                            </option>
                            <option
                              value="contains"
                              selected={Map.get(condition, "operator") == "contains"}
                            >
                              Contains
                            </option>
                            <option value="regex" selected={Map.get(condition, "operator") == "regex"}>
                              Regex
                            </option>
                            <option
                              value="in_list"
                              selected={Map.get(condition, "operator") == "in_list"}
                            >
                              In List
                            </option>
                          </select>
                          <input
                            type="text"
                            phx-blur="update_condition"
                            phx-value-key={key}
                            phx-value-field="pattern"
                            phx-target={@myself}
                            value={Map.get(condition, "pattern", "")}
                            placeholder="e.g., 192.168.1.100"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>
                      </div>
                    <% _ -> %>
                      <input
                        type="text"
                        phx-blur="update_condition"
                        phx-value-key={key}
                        phx-value-field={
                          if Map.get(condition, "type") == "port", do: "value", else: "pattern"
                        }
                        phx-target={@myself}
                        value={
                          Map.get(
                            condition,
                            if(Map.get(condition, "type") == "port", do: "value", else: "pattern"),
                            ""
                          )
                        }
                        placeholder={
                          case Map.get(condition, "type") do
                            "headers" -> "e.g., Authorization"
                            "query" -> "e.g., api_key=*"
                            _ -> "Pattern"
                          end
                        }
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                  <% end %>
                </div>
              </div>
            </div>
          </div>

          <%!-- Right Column: Configuration Overrides + Transformations --%>
          <div class="space-y-4">
            <%!-- Configuration Overrides Section --%>
            <.configuration_overrides rule={@rule} licensed?={@rule_overrides_licensed?} />

            <%!-- Request Transformations --%>
            <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Request Transformations
                </h4>
                <select
                  phx-change="add_transformation"
                  phx-target={@myself}
                  name="request_transformation_type"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add transformation...</option>
                  <option value="protocol">Protocol Rewrite</option>
                  <option value="host">Host Rewrite</option>
                  <option value="headers">Header Manipulation</option>
                  <option value="path">Path Transformation</option>
                  <option value="query">Query Parameters</option>
                  <option value="body">Body Transformation</option>
                </select>
              </div>

              <div class="space-y-2">
                <div
                  :for={{key, transformation} <- Map.get(@rule, :request_transformations, %{})}
                  class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
                >
                  <div class="flex items-center justify-between mb-2">
                    <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                      <%= case transformation["type"] do %>
                        <% "protocol" -> %>
                          Protocol Rewrite
                        <% "rewrite_host" -> %>
                          Host Rewrite
                        <% "headers" -> %>
                          Headers
                        <% "rewrite" -> %>
                          Path Rewrite
                        <% "query" -> %>
                          Query Parameters
                        <% "body" -> %>
                          Body Transformation
                        <% _ -> %>
                          {transformation["type"] || "Transformation"}
                      <% end %>
                    </span>
                    <button
                      type="button"
                      phx-click="remove_transformation"
                      phx-value-type="request"
                      phx-value-key={key}
                      phx-target={@myself}
                      class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                    >
                      <.icon name="hero-trash" class="h-3 w-3" />
                    </button>
                  </div>

                  <%= case transformation["type"] do %>
                    <% "protocol" -> %>
                      <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">
                        Target Protocol
                      </div>
                      <div class="flex items-center space-x-2">
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_#{key}"}
                            value="http"
                            checked={transformation["target_protocol"] == "http"}
                            phx-click="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="target_protocol"
                            phx-value-value="http"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTP
                        </label>
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_#{key}"}
                            value="https"
                            checked={transformation["target_protocol"] != "http"}
                            phx-click="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="target_protocol"
                            phx-value-value="https"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTPS
                        </label>
                      </div>
                    <% "rewrite_host" -> %>
                      <input
                        type="text"
                        phx-blur="update_transformation"
                        phx-value-type="request"
                        phx-value-key={key}
                        phx-value-field="target_host"
                        phx-target={@myself}
                        placeholder="Target host (e.g., localhost:8089)"
                        value={transformation["target_host"] || ""}
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "rewrite" -> %>
                      <input
                        type="text"
                        phx-blur="update_transformation"
                        phx-value-type="request"
                        phx-value-key={key}
                        phx-value-field="new_path"
                        phx-target={@myself}
                        placeholder="New path (e.g., /api/v2$1)"
                        value={transformation["new_path"] || ""}
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "headers" -> %>
                      <div class="space-y-2">
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Add Headers (JSON format)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="add"
                            phx-target={@myself}
                            placeholder='{"X-Custom": "value", "X-Another": "value2"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["add"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Modify Headers (JSON format - replaces existing values)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="modify"
                            phx-target={@myself}
                            placeholder='{"User-Agent": "MyCustomAgent/1.0", "Accept": "application/json"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["modify"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Remove Headers (comma-separated)
                          </label>
                          <input
                            type="text"
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="remove"
                            phx-target={@myself}
                            placeholder="Authorization, Cookie"
                            value={Enum.join(transformation["remove"] || [], ", ")}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>
                      </div>
                    <% "query" -> %>
                      <div class="space-y-2">
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Add Query Parameters (JSON format)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="add"
                            phx-target={@myself}
                            placeholder='{"api_key": "secret123", "format": "json"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["add"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Modify Query Parameters (JSON format - replaces existing values)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="modify"
                            phx-target={@myself}
                            placeholder='{"page": "1", "limit": "100"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["modify"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Remove Query Parameters (comma-separated)
                          </label>
                          <input
                            type="text"
                            phx-blur="update_transformation"
                            phx-value-type="request"
                            phx-value-key={key}
                            phx-value-field="remove"
                            phx-target={@myself}
                            placeholder="secret, debug"
                            value={Enum.join(transformation["remove"] || [], ", ")}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>
                      </div>
                    <% "body" -> %>
                      <div class="space-y-2">
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">Action</label>
                          <select
                            name={"transformation[request][#{key}][action]"}
                            phx-change="update_body_action"
                            phx-target={@myself}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          >
                            <option value="replace" selected={transformation["action"] == "replace"}>
                              Replace
                            </option>
                            <option value="append" selected={transformation["action"] == "append"}>
                              Append
                            </option>
                            <option value="prepend" selected={transformation["action"] == "prepend"}>
                              Prepend
                            </option>
                            <option
                              value="regex_replace"
                              selected={transformation["action"] == "regex_replace"}
                            >
                              Regex Replace
                            </option>
                            <option value="json_set" selected={transformation["action"] == "json_set"}>
                              JSON Set Field
                            </option>
                            <option
                              value="json_remove"
                              selected={transformation["action"] == "json_remove"}
                            >
                              JSON Remove Field
                            </option>
                            <option
                              value="json_merge"
                              selected={transformation["action"] == "json_merge"}
                            >
                              JSON Merge
                            </option>
                            <option value="xml_set" selected={transformation["action"] == "xml_set"}>
                              XML Set Text
                            </option>
                            <option
                              value="xml_remove"
                              selected={transformation["action"] == "xml_remove"}
                            >
                              XML Remove Element
                            </option>
                            <option
                              value="xml_add_element"
                              selected={transformation["action"] == "xml_add_element"}
                            >
                              XML Add Element
                            </option>
                            <option
                              value="xml_set_attribute"
                              selected={transformation["action"] == "xml_set_attribute"}
                            >
                              XML Set Attribute
                            </option>
                          </select>
                        </div>
                        <%= case transformation["action"] do %>
                          <% action when action in ["replace", "append", "prepend"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                              <textarea
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="Body content..."
                                rows="3"
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              ><%= transformation["value"] || "" %></textarea>
                            </div>
                          <% "regex_replace" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Pattern</label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="pattern"
                                phx-target={@myself}
                                placeholder="Regex pattern (e.g., password=\w+)"
                                value={transformation["pattern"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Replacement
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="replacement"
                                phx-target={@myself}
                                placeholder="Replacement text (use \1, \2 for captures)"
                                value={transformation["replacement"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% action when action in ["json_set", "json_remove"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Field Path (dot notation, e.g., user.email)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="field"
                                phx-target={@myself}
                                placeholder="user.settings.theme"
                                value={transformation["field"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <%= if action == "json_set" do %>
                              <div>
                                <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                                <input
                                  type="text"
                                  phx-blur="update_transformation"
                                  phx-value-type="request"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-target={@myself}
                                  placeholder="Value to set"
                                  value={transformation["value"] || ""}
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                                />
                              </div>
                            <% end %>
                          <% "json_merge" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                JSON to merge
                              </label>
                              <textarea
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder='{"key": "value", "nested": {"field": true}}'
                                rows="3"
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              ><%= transformation["value"] || "" %></textarea>
                            </div>
                          <% action when action in ["xml_set", "xml_remove"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Path (e.g., root/user/name)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/user/name"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <%= if action == "xml_set" do %>
                              <div>
                                <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                                <input
                                  type="text"
                                  phx-blur="update_transformation"
                                  phx-value-type="request"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-target={@myself}
                                  placeholder="New text content"
                                  value={transformation["value"] || ""}
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                                />
                              </div>
                            <% end %>
                          <% "xml_add_element" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Parent Path (e.g., root/container)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/container"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Name
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="element"
                                phx-target={@myself}
                                placeholder="new_element"
                                value={transformation["element"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Value (optional)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="Text content"
                                value={transformation["value"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% "xml_set_attribute" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Path (e.g., root/item)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/item"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Attribute Name
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="attribute"
                                phx-target={@myself}
                                placeholder="id"
                                value={transformation["attribute"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="request"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="123"
                                value={transformation["value"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% _ -> %>
                            <div class="text-xs text-gray-500">Select an action above</div>
                        <% end %>
                      </div>
                    <% _ -> %>
                      <div class="text-xs text-gray-500">Configuration needed</div>
                  <% end %>
                </div>
              </div>
            </div>

            <%!-- Response Transformations --%>
            <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Response Transformations
                </h4>
                <select
                  phx-change="add_response_transformation"
                  phx-target={@myself}
                  name="response_transformation_type"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add transformation...</option>
                  <option value="headers">Header Manipulation</option>
                  <option value="body">Body Transformation</option>
                </select>
              </div>

              <div class="space-y-2">
                <div
                  :for={{key, transformation} <- Map.get(@rule, :response_transformations, %{})}
                  class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
                >
                  <div class="flex items-center justify-between mb-2">
                    <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                      <%= case transformation["type"] do %>
                        <% "headers" -> %>
                          Headers
                        <% "body" -> %>
                          Body Transformation
                        <% _ -> %>
                          {transformation["type"] || "Transformation"}
                      <% end %>
                    </span>
                    <button
                      type="button"
                      phx-click="remove_transformation"
                      phx-value-type="response"
                      phx-value-key={key}
                      phx-target={@myself}
                      class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                    >
                      <.icon name="hero-trash" class="h-3 w-3" />
                    </button>
                  </div>

                  <%= case transformation["type"] do %>
                    <% "headers" -> %>
                      <div class="space-y-2">
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Add Headers (JSON format)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="response"
                            phx-value-key={key}
                            phx-value-field="add"
                            phx-target={@myself}
                            placeholder='{"X-Response": "value", "Cache-Control": "no-cache"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["add"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Modify Headers (JSON format - replaces existing values)
                          </label>
                          <textarea
                            phx-blur="update_transformation"
                            phx-value-type="response"
                            phx-value-key={key}
                            phx-value-field="modify"
                            phx-target={@myself}
                            placeholder='{"Cache-Control": "max-age=3600", "X-Frame-Options": "SAMEORIGIN"}'
                            rows="2"
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                          ><%= Jason.encode!(transformation["modify"] || %{}) %></textarea>
                        </div>
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">
                            Remove Headers (comma-separated)
                          </label>
                          <input
                            type="text"
                            phx-blur="update_transformation"
                            phx-value-type="response"
                            phx-value-key={key}
                            phx-value-field="remove"
                            phx-target={@myself}
                            placeholder="Server, X-Powered-By"
                            value={Enum.join(transformation["remove"] || [], ", ")}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>
                      </div>
                    <% "body" -> %>
                      <div class="space-y-2">
                        <div>
                          <label class="text-xs text-gray-600 dark:text-gray-300">Action</label>
                          <select
                            name={"transformation[response][#{key}][action]"}
                            phx-change="update_body_action"
                            phx-target={@myself}
                            class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          >
                            <option value="replace" selected={transformation["action"] == "replace"}>
                              Replace
                            </option>
                            <option value="append" selected={transformation["action"] == "append"}>
                              Append
                            </option>
                            <option value="prepend" selected={transformation["action"] == "prepend"}>
                              Prepend
                            </option>
                            <option
                              value="regex_replace"
                              selected={transformation["action"] == "regex_replace"}
                            >
                              Regex Replace
                            </option>
                            <option value="json_set" selected={transformation["action"] == "json_set"}>
                              JSON Set Field
                            </option>
                            <option
                              value="json_remove"
                              selected={transformation["action"] == "json_remove"}
                            >
                              JSON Remove Field
                            </option>
                            <option
                              value="json_merge"
                              selected={transformation["action"] == "json_merge"}
                            >
                              JSON Merge
                            </option>
                            <option value="xml_set" selected={transformation["action"] == "xml_set"}>
                              XML Set Text
                            </option>
                            <option
                              value="xml_remove"
                              selected={transformation["action"] == "xml_remove"}
                            >
                              XML Remove Element
                            </option>
                            <option
                              value="xml_add_element"
                              selected={transformation["action"] == "xml_add_element"}
                            >
                              XML Add Element
                            </option>
                            <option
                              value="xml_set_attribute"
                              selected={transformation["action"] == "xml_set_attribute"}
                            >
                              XML Set Attribute
                            </option>
                          </select>
                        </div>
                        <%= case transformation["action"] do %>
                          <% action when action in ["replace", "append", "prepend"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                              <textarea
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="Body content..."
                                rows="3"
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              ><%= transformation["value"] || "" %></textarea>
                            </div>
                          <% "regex_replace" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Pattern</label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="pattern"
                                phx-target={@myself}
                                placeholder="Regex pattern (e.g., password=\w+)"
                                value={transformation["pattern"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Replacement
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="replacement"
                                phx-target={@myself}
                                placeholder="Replacement text (use \1, \2 for captures)"
                                value={transformation["replacement"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% action when action in ["json_set", "json_remove"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Field Path (dot notation, e.g., user.email)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="field"
                                phx-target={@myself}
                                placeholder="user.settings.theme"
                                value={transformation["field"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <%= if action == "json_set" do %>
                              <div>
                                <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                                <input
                                  type="text"
                                  phx-blur="update_transformation"
                                  phx-value-type="response"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-target={@myself}
                                  placeholder="Value to set"
                                  value={transformation["value"] || ""}
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                                />
                              </div>
                            <% end %>
                          <% "json_merge" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                JSON to merge
                              </label>
                              <textarea
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder='{"key": "value", "nested": {"field": true}}'
                                rows="3"
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              ><%= transformation["value"] || "" %></textarea>
                            </div>
                          <% action when action in ["xml_set", "xml_remove"] -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Path (e.g., root/user/name)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/user/name"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <%= if action == "xml_set" do %>
                              <div>
                                <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                                <input
                                  type="text"
                                  phx-blur="update_transformation"
                                  phx-value-type="response"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-target={@myself}
                                  placeholder="New text content"
                                  value={transformation["value"] || ""}
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                                />
                              </div>
                            <% end %>
                          <% "xml_add_element" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Parent Path (e.g., root/container)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/container"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Name
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="element"
                                phx-target={@myself}
                                placeholder="new_element"
                                value={transformation["element"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Value (optional)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="Text content"
                                value={transformation["value"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% "xml_set_attribute" -> %>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Element Path (e.g., root/item)
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="path"
                                phx-target={@myself}
                                placeholder="root/item"
                                value={transformation["path"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">
                                Attribute Name
                              </label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="attribute"
                                phx-target={@myself}
                                placeholder="id"
                                value={transformation["attribute"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                            <div>
                              <label class="text-xs text-gray-600 dark:text-gray-300">Value</label>
                              <input
                                type="text"
                                phx-blur="update_transformation"
                                phx-value-type="response"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                placeholder="123"
                                value={transformation["value"] || ""}
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% _ -> %>
                            <div class="text-xs text-gray-500">Select an action above</div>
                        <% end %>
                      </div>
                    <% _ -> %>
                      <div class="text-xs text-gray-500">Configuration needed</div>
                  <% end %>
                </div>
              </div>
            </div>
          </div>
        </div>

        <div class="flex justify-end gap-3 mt-6">
          <button
            type="button"
            phx-click={JS.push("close_editor")}
            class="inline-flex items-center px-4 py-2 text-sm font-medium text-gray-700 bg-gray-200 hover:bg-gray-300 rounded-md dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
          >
            Cancel
          </button>
          <button
            type="submit"
            class="px-4 py-2 text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 rounded-md flex items-center gap-2"
          >
            {if @rule.id, do: "Update Rule", else: "Create Rule"}
          </button>
        </div>
      </form>

      <%!-- Version History Panel --%>
      <%= if @show_history && Map.get(@rule, :id) && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
        <div class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-6">
          <.live_component
            module={ReactiveProxyWeb.Components.VersionHistory}
            id={"rule-history-#{Map.get(@rule, :id)}"}
            version_module={ReactiveProxy.RoutingRules.RoutingRule.Version}
            resource_id={Map.get(@rule, :id)}
            tenant_id={@tenant_id}
            resource_label="Rule"
            current_user={@current_user}
          />
        </div>
      <% end %>
    </div>
    """
  end

  @doc """
  The "Configuration Overrides" block of the editor: the three
  `metadata` keys `RoutingRules.Overrides` reads (`retry_policy`,
  `timeout_ms`, `protocol_preference`), gated on the `rule_overrides`
  licence feature. Without the feature the fields are shown disabled with
  the reason, and the overrides already stored on the rule ride along as
  hidden inputs so saving the rule for another reason keeps them (the
  resource would otherwise see them removed). A stored value the parser
  cannot read is named and not re-submitted.
  """
  attr :rule, :map, required: true
  attr :licensed?, :boolean, required: true

  def configuration_overrides(assigns) do
    metadata = assigns.rule.metadata
    {overrides, invalid} = Overrides.parse(metadata)

    # The readable overrides in their stored (string-keyed, canonical) form,
    # for the hidden inputs of the gated editor; only that editor renders
    # them. `normalize_metadata/1` parses once more; `strip_invalid/1` once
    # again, so it runs only when there is something to strip. With the
    # unreadable keys gone the normalisation cannot fail, and a crash here
    # is a parser bug worth seeing.
    stored =
      if assigns.licensed? do
        %{}
      else
        readable = if invalid == [], do: metadata, else: Overrides.strip_invalid(metadata)
        {:ok, canonical} = Overrides.normalize_metadata(readable)
        Map.take(canonical, Overrides.keys())
      end

    {timeout_min, timeout_max} = Overrides.timeout_bounds()

    assigns =
      assign(assigns,
        overrides: overrides,
        invalid: invalid,
        stored: stored,
        timeout_min: timeout_min,
        timeout_max: timeout_max,
        feature: Overrides.feature()
      )

    ~H"""
    <div>
      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">
        Configuration Overrides (Optional)
      </h4>
      <p class="text-xs text-gray-500 dark:text-gray-300 mb-2">
        Replace the tenant's retry policy, read timeout and upstream protocol preference for requests matching this rule.
      </p>
      <p
        :if={!@licensed?}
        class="text-xs text-amber-700 dark:text-amber-300 mb-4"
        data-test="rule-overrides-gate"
      >
        Configuration overrides require the <code>{@feature}</code>
        licence feature. Overrides already saved on this rule are kept but not applied.
      </p>
      <p
        :if={@invalid != []}
        class="text-xs text-red-600 dark:text-red-400 mb-4"
        data-test="rule-overrides-invalid"
      >
        Stored override values that cannot be read and are ignored: {Enum.map_join(
          @invalid,
          ", ",
          &Overrides.describe_invalid/1
        )}. Pick a value to replace them.
      </p>
      <%= if !@licensed? do %>
        <input
          :for={{key, value} <- @stored}
          type="hidden"
          name={"routing_rule[metadata][#{key}]"}
          value={value}
        />
      <% end %>

      <div class="grid grid-cols-1 gap-4">
        <div>
          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
            Retry Policy
          </label>
          <select
            name="routing_rule[metadata][retry_policy]"
            disabled={!@licensed?}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white disabled:opacity-60"
          >
            <option value="">Use Tenant Default</option>
            <option value="disabled" selected={@overrides[:retry_policy] == :disabled}>
              Disabled - No retry
            </option>
            <option value="safe" selected={@overrides[:retry_policy] == :safe}>
              Safe - GET/HEAD/OPTIONS/TRACE only
            </option>
            <option value="idempotent" selected={@overrides[:retry_policy] == :idempotent}>
              Idempotent - Safe methods plus PUT/DELETE
            </option>
            <option value="all_methods" selected={@overrides[:retry_policy] == :all_methods}>
              All Methods - Including POST/PATCH (bodyless requests only)
            </option>
          </select>
        </div>

        <div>
          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
            Timeout (milliseconds)
          </label>
          <input
            type="number"
            name="routing_rule[metadata][timeout_ms]"
            value={@overrides[:timeout_ms] || ""}
            min={@timeout_min}
            max={@timeout_max}
            disabled={!@licensed?}
            placeholder="Leave empty for tenant default"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white disabled:opacity-60"
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
            Protocol Preference
          </label>
          <select
            name="routing_rule[metadata][protocol_preference]"
            disabled={!@licensed?}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white disabled:opacity-60"
          >
            <option value="">Use Tenant Default</option>
            <option value="http1" selected={@overrides[:protocol_preference] == :http1}>
              HTTP/1.1
            </option>
            <option value="http2" selected={@overrides[:protocol_preference] == :http2}>
              HTTP/2
            </option>
          </select>
        </div>
      </div>
    </div>
    """
  end
end
