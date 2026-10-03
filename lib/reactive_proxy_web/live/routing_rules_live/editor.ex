defmodule ReactiveProxyWeb.RoutingRulesLive.Editor do
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.BodyTransform
  alias ReactiveProxy.RoutingRules.Overrides
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.Components.ProxyUserCondition
  alias ReactiveProxyWeb.RuleWriteAccess

  # What a read-only editor still answers: the history panel is a read.
  @read_only_events ~w(toggle_history)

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
    socket_tenant_id = assigns[:tenant_id] || socket.assigns[:tenant_id]

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:read_only, fn -> false end)
      |> assign(:rule, rule)
      |> assign(:form, to_form(changeset))
      |> assign(:form_error, nil)
      |> assign(:transformation_types, transformation_types())
      |> assign(:condition_types, condition_types())
      |> assign_new(:proxy_user_options, fn ->
        ProxyUserCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)
      |> assign_new(:show_history, fn -> false end)
      |> assign(:new_label_key, "")
      |> assign(:new_label_value, "")
      |> assign(:rule_overrides_licensed?, Overrides.licensed?())
      # Read on every update: the note under the conditions follows the
      # tenant setting, and both reads are settings-cache lookups.
      |> assign(:body_matching_enabled, Settings.body_matching_enabled?(socket_tenant_id))
      |> assign(:body_match_max_bytes, Settings.get_body_match_max_bytes(socket_tenant_id))
      # Likewise for the note under the transformations.
      |> assign(
        :body_transformations_enabled,
        Settings.body_transformations_enabled?(socket_tenant_id)
      )
      |> assign(:body_inspect_max_bytes, Settings.get_body_inspect_max_bytes(socket_tenant_id))

    {:ok, socket}
  end

  # A read-only editor (the member may not write rules) renders its fields
  # disabled and has no Save, so none of the editing events can come from the
  # page itself. One pushed by hand changes nothing, not even the form state.
  @impl true
  def handle_event(event, _params, %{assigns: %{read_only: true}} = socket)
      when event not in @read_only_events do
    {:noreply, refuse_write(socket, event, read_only_access(socket))}
  end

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
    # The role is read again: the editor can have been open since before the
    # user's role changed.
    case RuleWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :granted ->
        # Include the current conditions and transformations from the component state
        rule = socket.assigns.rule

        complete_params =
          rule_params
          |> Map.put("conditions", rule.conditions)
          |> Map.put("request_transformations", rule.request_transformations)
          |> Map.put("response_transformations", rule.response_transformations)
          |> Map.put("labels", rule.labels || %{})

        save_rule(socket, rule.id, complete_params)

      access ->
        {:noreply, refuse_write(socket, "save", access)}
    end
  end

  @impl true
  def handle_event("add_condition", %{"condition_type" => condition_type}, socket)
      when condition_type != "" do
    rule = socket.assigns.rule

    # Handle both list and map formats
    conditions = list_to_map_for_ui(Map.get(rule, :conditions))

    new_condition = default_condition(condition_type)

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

  # The proxy user select names itself after its condition: a change event
  # carries the input's own name and value, not its phx-value-* attributes.
  @impl true
  def handle_event("update_condition", %{"proxy_user_condition" => _} = params, socket) do
    {key, value} = ProxyUserCondition.changed(params)

    handle_event(
      "update_condition",
      %{"key" => key, "field" => "value", "value" => value},
      socket
    )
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

    parsed_value = parse_transformation_field(field, value)

    # Update the specific field of the transformation. A body
    # transformation's action decides which fields it has, so switching it
    # drops the fields the new action does not read.
    updated_transformation =
      case {Map.get(transformations, key, %{}), field} do
        {%{"type" => "body"} = body, "action"} -> switch_body_action(body, parsed_value)
        {current, _field} -> Map.put(current, field, parsed_value)
      end

    new_transformations = Map.put(transformations, key, updated_transformation)

    updated_rule = Map.put(rule, transformations_key, new_transformations)
    changeset = build_changeset(updated_rule)

    {:noreply, assign(socket, form: to_form(changeset), rule: updated_rule)}
  end

  # The action select of a body transformation names itself
  # `body_action_<side>_<key>`: a change event carries the form's inputs, not
  # phx-value-* attributes, so `_target` says which row changed.
  @impl true
  def handle_event(
        "update_body_transformation_action",
        %{"_target" => ["body_action_" <> rest = name]} = params,
        socket
      )
      when is_map_key(params, name) do
    case String.split(rest, "_", parts: 2) do
      [side, key] when side in ["request", "response"] ->
        handle_event(
          "update_transformation",
          %{
            "type" => side,
            "key" => key,
            "field" => "action",
            "value" => Map.fetch!(params, name)
          },
          socket
        )

      _ ->
        Logger.warning("Ignoring body transformation action change: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  def handle_event("update_body_transformation_action", params, socket) do
    Logger.warning("Ignoring body transformation action change: #{inspect(params)}")
    {:noreply, socket}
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

  # Why the editor is read-only, for the message: "not a tenant admin" and
  # "could not be determined" must not read the same.
  defp read_only_access(socket) do
    case RuleWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :unknown -> :unknown
      _ -> :denied
    end
  end

  # Logs the refusal and hands the message to the page, which owns the
  # notification.
  defp refuse_write(socket, event, access) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    RuleWriteAccess.log_refusal("RoutingRulesLive.Editor #{event}", user, tenant_id, access)
    message = RuleWriteAccess.refusal_message(access, "change rules")
    send(self(), {:rule_write_refused, message})
    assign(socket, :form_error, message)
  end

  # The change event carries every `operator_<key>` select of the form (path
  # and body conditions both have one), so `_target` names the one that
  # changed; the first `operator_` key is the fallback when it is absent.
  defp extract_operator_key_value(%{"_target" => ["operator_" <> _ = field_name]} = params)
       when is_map_key(params, field_name) do
    {String.replace_prefix(field_name, "operator_", ""), Map.fetch!(params, field_name)}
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

  defp build_request_transformation("body"), do: new_body_transformation()

  defp build_request_transformation(other),
    do: %{"type" => other}

  defp build_response_transformation("headers"),
    do: %{"type" => "headers", "add" => %{}, "remove" => [], "modify" => %{}}

  defp build_response_transformation("body"), do: new_body_transformation()

  defp build_response_transformation(other),
    do: %{"type" => other}

  defp new_body_transformation, do: %{"type" => "body", "action" => "replace", "value" => ""}

  # The body actions in the order the action select offers them, with the
  # fields each one reads (`RoutingRules.BodyTransform`).
  @body_actions [
    {"replace", "Replace", ["value"]},
    {"append", "Append", ["value"]},
    {"prepend", "Prepend", ["value"]},
    {"regex_replace", "Regex replace", ["pattern", "replacement"]},
    {"json_set", "JSON set", ["field", "value"]},
    {"json_remove", "JSON remove", ["field"]},
    {"json_merge", "JSON merge", ["value"]}
  ]

  defp body_actions, do: Enum.map(@body_actions, fn {action, label, _} -> {action, label} end)

  defp body_action_fields(action) do
    case List.keyfind(@body_actions, action, 0) do
      {_action, _label, fields} -> fields
      nil -> ["value"]
    end
  end

  # Keeps the fields the new action reads (an empty string for one it did
  # not have) and drops the rest, so a saved transformation carries only
  # what its action uses.
  defp switch_body_action(transformation, action) do
    fields =
      Map.new(body_action_fields(action), fn field ->
        {field, Map.get(transformation, field, "")}
      end)

    Map.merge(%{"type" => "body", "action" => action}, fields)
  end

  # The label in the "Add transformation..." pickers: a body transformation
  # says what choosing it costs before it is chosen, as body conditions do.
  defp transformation_picker_label(label, "body"), do: label <> " (holds the body in memory)"
  defp transformation_picker_label(label, _type), do: label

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
      {"Body", "body"}
    ]
  end

  # The response picker offers fewer types: a response has no host, path or
  # query of its own to rewrite.
  defp response_transformation_types do
    [
      {"Header Manipulation", "headers"},
      {"Body", "body"}
    ]
  end

  # The "Add condition..." picker renders from this list, in this order.
  # A transformation field's value as the editor stores it: `add` and
  # `modify` are JSON objects, `remove` a comma-separated list, anything else
  # the text as typed.
  defp parse_transformation_field(field, value) when field in ["add", "modify"] do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) -> parsed
      _ -> %{}
    end
  end

  defp parse_transformation_field("remove", value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_transformation_field(_field, value), do: value

  # The condition a new row of each type starts as.
  defp default_condition("path"),
    do: %{"type" => "path", "pattern" => "", "operator" => "equals"}

  defp default_condition("method"),
    do: %{"type" => "method", "value" => "GET"}

  defp default_condition("protocol"),
    do: %{"type" => "protocol", "value" => "https"}

  # Presence checks: the single text input writes the name into
  # "pattern"; a value can only be set through the API or import.
  defp default_condition("headers"),
    do: %{"type" => "headers", "pattern" => "", "operator" => "exists"}

  defp default_condition("query"),
    do: %{"type" => "query", "pattern" => "", "operator" => "exists"}

  defp default_condition("port"),
    do: %{"type" => "port", "value" => ""}

  defp default_condition("client_ip"),
    do: %{"type" => "client_ip", "pattern" => "", "operator" => "equals"}

  defp default_condition("proxy_user"),
    do: %{"type" => "proxy_user", "value" => ""}

  # The body types take the shape the tests editor writes, which is the
  # shape `RoutingRuleMatcher` reads.
  defp default_condition("request_body"),
    do: %{"type" => "request_body", "operator" => "contains", "value" => ""}

  defp default_condition("request_body_json"),
    do: %{"type" => "request_body_json", "json_path" => "", "expected_value" => ""}

  defp default_condition("request_body_xml"),
    do: %{"type" => "request_body_xml", "xpath" => "", "expected_value" => ""}

  defp default_condition(type),
    do: %{"type" => type, "value" => ""}

  defp condition_types do
    [
      {"Path Pattern", "path"},
      {"Method", "method"},
      {"Protocol", "protocol"},
      {"Headers", "headers"},
      {"Query Parameters", "query"},
      {"Port", "port"},
      {"Client IP", "client_ip"},
      {"Proxy User", "proxy_user"},
      {"Request Body", "request_body"},
      {"Request Body JSON", "request_body_json"},
      {"Request Body XML", "request_body_xml"}
    ]
  end

  # The label in the "Add condition..." picker: the three body types say what
  # choosing them costs before they are chosen, as in the tests editor. The
  # condition rows keep the plain label.
  defp condition_picker_label(label, type) do
    if RoutingRuleMatcher.body_condition?(%{"type" => type}),
      do: label <> " (holds the body in memory)",
      else: label
  end

  # The field a JSON or XML body condition names its location in.
  defp body_path_field("request_body_json"), do: "json_path"
  defp body_path_field("request_body_xml"), do: "xpath"

  # The cap as the note shows it: whole kilobytes when it is a multiple of
  # 1024 (the default 65,536 reads "64 KB"), one decimal otherwise.
  defp format_kb(bytes) when is_integer(bytes) and rem(bytes, 1024) == 0,
    do: "#{div(bytes, 1024)} KB"

  defp format_kb(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"

  # The cap as the transformation note shows it: megabytes once it reaches
  # one (the default 1,048,576 reads "1 MB"), kilobytes below that.
  defp format_size(bytes) when is_integer(bytes) and bytes >= 1_048_576 do
    if rem(bytes, 1_048_576) == 0,
      do: "#{div(bytes, 1_048_576)} MB",
      else: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 1)} MB"
  end

  defp format_size(bytes) when is_integer(bytes), do: format_kb(bytes)

  @doc """
  The one note under a routing rule's transformations when the rule has a
  body transformation on either side: that it is skipped while the tenant
  has body transformations off, or what applying it costs, and which bodies
  go through untouched, while it is on. Renders nothing without a body
  transformation.
  """
  attr :transformations, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, default: nil

  def rule_body_transformation_note(assigns) do
    transformations =
      Enum.flat_map(assigns.transformations, fn
        map when is_map(map) -> Map.values(map)
        list when is_list(list) -> list
        _ -> []
      end)

    assigns =
      assign(assigns, :body?, Enum.any?(transformations, &BodyTransform.body_transformation?/1))

    ~H"""
    <div
      :if={@body? and not @enabled}
      id="rule-body-transformation-off-note"
      role="alert"
      class="mt-3 p-3 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-300 dark:border-yellow-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon
            name="hero-exclamation-triangle"
            class="h-5 w-5 text-yellow-600 dark:text-yellow-400"
          />
        </div>
        <div class="ml-3 text-xs text-yellow-800 dark:text-yellow-300 space-y-1">
          <p class="font-medium">
            Body transformations are off for this tenant, so this rule's body transformations are skipped; its other transformations still apply.
          </p>
          <p>
            Turn on
            <.link
              :if={@tenant_id}
              id="rule-body-transformation-settings-link"
              navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
              class="font-medium underline"
            >
              Allow body transformations
            </.link>
            <span :if={!@tenant_id}>Allow body transformations</span>
            in the tenant's Proxy Settings to apply them.
          </p>
        </div>
      </div>
    </div>
    <div
      :if={@body? and @enabled}
      id="rule-body-transformation-cost-note"
      class="mt-3 p-3 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon name="hero-information-circle" class="h-5 w-5 text-blue-600 dark:text-blue-400" />
        </div>
        <div class="ml-3 text-xs text-blue-800 dark:text-blue-200 space-y-1">
          <p>
            To transform a body the proxy holds it in memory, up to the tenant's body inspection cap ({format_size(
              @max_bytes
            )}), decodes it, rewrites it and re-compresses it with its original coding before sending it on with a new Content-Length.
          </p>
          <p>
            The upstream (for a request) or the client (for a response) gets nothing until the whole body has arrived, for every exchange this rule applies to.
          </p>
          <p>
            Forwarded untouched: a body over the cap, a coding the proxy cannot decode, a request without a body, a 206 partial response, a HEAD, 204 or 304 response, and a text/event-stream response.
          </p>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  The one note under a routing rule's match conditions when the rule has a
  body condition: that the condition never holds while the tenant has body
  matching off, or what evaluating it costs while it is on. Renders nothing
  without a body condition. The rule counterpart of
  `ReactiveProxyWeb.TestsLive.Editor.body_matching_note/1`, whose wording is
  about tests.
  """
  attr :conditions, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, default: nil

  def rule_body_matching_note(assigns) do
    conditions =
      case assigns.conditions do
        map when is_map(map) -> Map.values(map)
        list when is_list(list) -> list
        _ -> []
      end

    assigns =
      assign(assigns, :body?, Enum.any?(conditions, &RoutingRuleMatcher.body_condition?/1))

    ~H"""
    <div
      :if={@body? and not @enabled}
      id="rule-body-matching-off-note"
      role="alert"
      class="mt-3 p-3 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-300 dark:border-yellow-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon
            name="hero-exclamation-triangle"
            class="h-5 w-5 text-yellow-600 dark:text-yellow-400"
          />
        </div>
        <div class="ml-3 text-xs text-yellow-800 dark:text-yellow-300 space-y-1">
          <p class="font-medium">
            Body matching is off for this tenant, so a body condition never holds and this rule never applies.
          </p>
          <p>
            Turn on
            <.link
              :if={@tenant_id}
              id="rule-body-matching-settings-link"
              navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
              class="font-medium underline"
            >
              Allow body matching
            </.link>
            <span :if={!@tenant_id}>Allow body matching</span>
            in the tenant's Proxy Settings to use body conditions.
          </p>
        </div>
      </div>
    </div>
    <div
      :if={@body? and @enabled}
      id="rule-body-matching-cost-note"
      class="mt-3 p-3 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon name="hero-information-circle" class="h-5 w-5 text-blue-600 dark:text-blue-400" />
        </div>
        <div class="ml-3 text-xs text-blue-800 dark:text-blue-200 space-y-1">
          <p>
            To evaluate a body condition the proxy reads the request body, up to the tenant's body matching cap ({format_kb(
              @max_bytes
            )}), before it applies rules.
          </p>
          <p>
            This happens for every request that matches this rule's other conditions, and holds each of those requests until the client has sent the whole body, so keep those conditions narrow.
          </p>
        </div>
      </div>
    </div>
    """
  end

  # The inputs of one body transformation row: the action select, then the
  # fields that action reads. Text inputs persist on blur through
  # `update_transformation`; the select through
  # `update_body_transformation_action`, which hands over to it.
  attr :side, :string, required: true
  attr :key, :string, required: true
  attr :transformation, :map, required: true
  attr :target, :any, required: true

  defp body_transformation_fields(assigns) do
    action = Map.get(assigns.transformation, "action", "replace")

    assigns =
      assigns
      |> assign(:action, action)
      |> assign(:fields, body_action_fields(action))
      |> assign(:id_prefix, "rule-#{assigns.side}-transformation-#{assigns.key}")

    ~H"""
    <div class="space-y-2">
      <select
        id={"#{@id_prefix}-action"}
        name={"body_action_#{@side}_#{@key}"}
        aria-label="Body transformation action"
        phx-change="update_body_transformation_action"
        phx-target={@target}
        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
      >
        <option :for={{value, label} <- body_actions()} value={value} selected={value == @action}>
          {label}
        </option>
      </select>
      <input
        :if={"field" in @fields}
        type="text"
        id={"#{@id_prefix}-field"}
        aria-label="JSON field"
        phx-blur="update_transformation"
        phx-value-type={@side}
        phx-value-key={@key}
        phx-value-field="field"
        phx-target={@target}
        value={Map.get(@transformation, "field", "")}
        placeholder="Field (e.g., user.name or items.0.price)"
        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
      />
      <input
        :if={"pattern" in @fields}
        type="text"
        id={"#{@id_prefix}-pattern"}
        aria-label="Regex pattern"
        phx-blur="update_transformation"
        phx-value-type={@side}
        phx-value-key={@key}
        phx-value-field="pattern"
        phx-target={@target}
        value={Map.get(@transformation, "pattern", "")}
        placeholder="Regex pattern (e.g., \bfoo\b)"
        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
      />
      <input
        :if={"replacement" in @fields}
        type="text"
        id={"#{@id_prefix}-replacement"}
        aria-label="Replacement"
        phx-blur="update_transformation"
        phx-value-type={@side}
        phx-value-key={@key}
        phx-value-field="replacement"
        phx-target={@target}
        value={Map.get(@transformation, "replacement", "")}
        placeholder="Replacement (\1 refers to a group)"
        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
      />
      <textarea
        :if={"value" in @fields}
        id={"#{@id_prefix}-value"}
        aria-label={body_value_label(@action)}
        phx-blur="update_transformation"
        phx-value-type={@side}
        phx-value-key={@key}
        phx-value-field="value"
        phx-target={@target}
        placeholder={body_value_placeholder(@action)}
        rows="2"
        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
      >{Map.get(@transformation, "value", "")}</textarea>
    </div>
    """
  end

  defp body_value_label("replace"), do: "New body"
  defp body_value_label("append"), do: "Text to append"
  defp body_value_label("prepend"), do: "Text to prepend"
  defp body_value_label("json_set"), do: "JSON value"
  defp body_value_label("json_merge"), do: "JSON object to merge"
  defp body_value_label(_action), do: "Value"

  defp body_value_placeholder("json_set"),
    do: ~s(JSON value, e.g. "Ada", 42 or {"a": 1}; text that is not JSON is set as a string)

  defp body_value_placeholder("json_merge"), do: ~s(JSON object, e.g. {"debug": true})
  defp body_value_placeholder("replace"), do: "The new body"
  defp body_value_placeholder(_action), do: "Text"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="routing-rule-editor" class="mt-3">
      <div class="flex items-center gap-3 mb-4">
        <h3 class="text-lg font-bold text-gray-900 dark:text-white">
          {cond do
            @read_only -> "Routing Rule"
            @rule.id -> "Edit Routing Rule"
            true -> "Create New Routing Rule"
          end}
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

      <p
        :if={@read_only}
        id="rule-editor-read-only-note"
        class="text-sm text-gray-600 dark:text-gray-300 mb-4"
      >
        Read-only: changing rules needs the tenant admin role.
      </p>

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
        <%!-- Two-column layout on large screens, single column on mobile.
             A fieldset so that one attribute disables every field and button
             in it for a member who may only read the rule. --%>
        <fieldset
          id="routing-rule-editor-fields"
          disabled={@read_only}
          class="grid grid-cols-1 lg:grid-cols-2 gap-6 min-w-0 border-0 p-0 m-0"
        >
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
                  id="rule-add-condition-picker"
                  phx-change="add_condition"
                  phx-target={@myself}
                  name="condition_type"
                  aria-label="Add match condition"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add condition...</option>
                  <option :for={{label, value} <- @condition_types} value={value}>
                    {condition_picker_label(label, value)}
                  </option>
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
                        <% "proxy_user" -> %>
                          Proxy User
                        <% "request_body" -> %>
                          Request Body
                        <% "request_body_json" -> %>
                          Request Body JSON
                        <% "request_body_xml" -> %>
                          Request Body XML
                        <% _ -> %>
                          {condition["type"] || "Condition"}
                      <% end %>
                    </span>
                    <button
                      aria-label="Remove condition"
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
                            aria-label="Path match operator"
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
                            aria-label="Client IP match operator"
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
                    <% "proxy_user" -> %>
                      <ProxyUserCondition.select
                        key={key}
                        value={Map.get(condition, "value")}
                        options={@proxy_user_options}
                        target={@myself}
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "request_body" -> %>
                      <div class="flex space-x-2">
                        <select
                          id={"rule-condition-#{key}-operator"}
                          name={"operator_#{key}"}
                          aria-label="Request body match operator"
                          phx-change="update_condition_operator"
                          phx-target={@myself}
                          class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        >
                          <option
                            value="contains"
                            selected={Map.get(condition, "operator", "contains") == "contains"}
                          >
                            Contains
                          </option>
                          <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                            Equals (exact match)
                          </option>
                          <option value="regex" selected={Map.get(condition, "operator") == "regex"}>
                            Regex
                          </option>
                        </select>
                        <input
                          type="text"
                          id={"rule-condition-#{key}-value"}
                          aria-label="Text to match in the request body"
                          phx-blur="update_condition"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-target={@myself}
                          value={Map.get(condition, "value", "")}
                          placeholder="Text to match in request body"
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                      </div>
                    <% type when type in ["request_body_json", "request_body_xml"] -> %>
                      <div class="space-y-2">
                        <input
                          type="text"
                          id={"rule-condition-#{key}-#{body_path_field(type)}"}
                          aria-label={
                            if type == "request_body_json",
                              do: "JSON path",
                              else: "XPath"
                          }
                          phx-blur="update_condition"
                          phx-value-key={key}
                          phx-value-field={body_path_field(type)}
                          phx-target={@myself}
                          value={Map.get(condition, body_path_field(type), "")}
                          placeholder={
                            if type == "request_body_json",
                              do: "JSON path (e.g., $.user.role)",
                              else: "XPath (e.g., //user/@role or //*[local-name()='identifier'])"
                          }
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <input
                          type="text"
                          id={"rule-condition-#{key}-expected_value"}
                          aria-label="Expected value"
                          phx-blur="update_condition"
                          phx-value-key={key}
                          phx-value-field="expected_value"
                          phx-target={@myself}
                          value={Map.get(condition, "expected_value", "")}
                          placeholder="Expected value (leave empty to check existence)"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                        />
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
                            "query" -> "e.g., api_key"
                            _ -> "Pattern"
                          end
                        }
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                  <% end %>
                </div>
              </div>
              <.rule_body_matching_note
                conditions={Map.get(@rule, :conditions, %{})}
                enabled={@body_matching_enabled}
                max_bytes={@body_match_max_bytes}
                tenant_id={@tenant_id}
              />
            </div>
          </div>

          <%!-- Right Column: Configuration Overrides + Transformations --%>
          <div class="space-y-4">
            <%!-- Configuration Overrides Section --%>
            <.configuration_overrides rule={@rule} licensed?={@rule_overrides_licensed?} />

            <%!-- Request Transformations --%>
            <div class={
              @rule_overrides_licensed? && "border-t border-gray-200 dark:border-gray-700 pt-4"
            }>
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Request Transformations
                </h4>
                <select
                  id="rule-add-request-transformation-picker"
                  phx-change="add_transformation"
                  phx-target={@myself}
                  name="request_transformation_type"
                  aria-label="Add request transformation"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add transformation...</option>
                  <option :for={{label, value} <- @transformation_types} value={value}>
                    {transformation_picker_label(label, value)}
                  </option>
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
                          Body
                        <% _ -> %>
                          {transformation["type"] || "Transformation"}
                      <% end %>
                    </span>
                    <button
                      aria-label="Remove transformation"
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
                            aria-label="Add Headers (JSON format)"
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
                            aria-label="Modify Headers (JSON format - replaces existing values)"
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
                            aria-label="Remove Headers (comma-separated)"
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
                            aria-label="Add Query Parameters (JSON format)"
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
                            aria-label="Modify Query Parameters (JSON format - replaces existing values)"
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
                            aria-label="Remove Query Parameters (comma-separated)"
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
                      <.body_transformation_fields
                        side="request"
                        key={key}
                        transformation={transformation}
                        target={@myself}
                      />
                    <% _ -> %>
                      <div class="text-xs text-gray-500">
                        Configuration needed
                      </div>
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
                  id="rule-add-response-transformation-picker"
                  phx-change="add_response_transformation"
                  phx-target={@myself}
                  name="response_transformation_type"
                  aria-label="Add response transformation"
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add transformation...</option>
                  <option :for={{label, value} <- response_transformation_types()} value={value}>
                    {transformation_picker_label(label, value)}
                  </option>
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
                          Body
                        <% _ -> %>
                          {transformation["type"] || "Transformation"}
                      <% end %>
                    </span>
                    <button
                      aria-label="Remove transformation"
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
                            aria-label="Add Headers (JSON format)"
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
                            aria-label="Modify Headers (JSON format - replaces existing values)"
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
                            aria-label="Remove Headers (comma-separated)"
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
                      <.body_transformation_fields
                        side="response"
                        key={key}
                        transformation={transformation}
                        target={@myself}
                      />
                    <% _ -> %>
                      <div class="text-xs text-gray-500">
                        Configuration needed
                      </div>
                  <% end %>
                </div>
              </div>
            </div>

            <.rule_body_transformation_note
              transformations={[
                Map.get(@rule, :request_transformations, %{}),
                Map.get(@rule, :response_transformations, %{})
              ]}
              enabled={@body_transformations_enabled}
              max_bytes={@body_inspect_max_bytes}
              tenant_id={@tenant_id}
            />
          </div>
        </fieldset>

        <div class="flex justify-end gap-3 mt-6">
          <button
            type="button"
            id="rule-editor-cancel"
            phx-click={JS.push("close_editor")}
            class="inline-flex items-center px-4 py-2 text-sm font-medium text-gray-700 bg-gray-200 hover:bg-gray-300 rounded-md dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
          >
            {if @read_only, do: "Close", else: "Cancel"}
          </button>
          <button
            :if={not @read_only}
            id="rule-editor-save"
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
            can_restore={not @read_only}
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
  licence feature. Without the feature the block is not shown at all; the
  overrides already stored on the rule ride along as hidden inputs so
  saving the rule for another reason keeps them (the resource would
  otherwise see them removed). A stored value the parser cannot read is
  never re-submitted; the licensed editor names it.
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
        timeout_max: timeout_max
      )

    ~H"""
    <input
      :for={{key, value} <- @stored}
      :if={!@licensed?}
      type="hidden"
      name={"routing_rule[metadata][#{key}]"}
      value={value}
    />
    <div :if={@licensed?}>
      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">
        Configuration Overrides (Optional)
      </h4>
      <p class="text-xs text-gray-500 dark:text-gray-300 mb-2">
        Replace the tenant's retry policy, read timeout and upstream protocol preference for requests matching this rule.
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
      <div class="grid grid-cols-1 gap-4">
        <div>
          <label
            for="rule-override-retry-policy"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Retry Policy
          </label>
          <select
            id="rule-override-retry-policy"
            name="routing_rule[metadata][retry_policy]"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
          <label
            for="rule-override-timeout-ms"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Timeout (milliseconds)
          </label>
          <input
            type="number"
            id="rule-override-timeout-ms"
            name="routing_rule[metadata][timeout_ms]"
            value={@overrides[:timeout_ms] || ""}
            min={@timeout_min}
            max={@timeout_max}
            placeholder="Leave empty for tenant default"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          />
        </div>

        <div>
          <label
            for="rule-override-protocol-preference"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Protocol Preference
          </label>
          <select
            id="rule-override-protocol-preference"
            name="routing_rule[metadata][protocol_preference]"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
