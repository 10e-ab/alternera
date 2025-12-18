defmodule ReactiveProxyWeb.RoutingRulesLive.Index do
  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  require Ash.Query

  @page_size 20

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.{RoutingRule, CompilationSupervisor, Storage}

  @impl true
  def mount(params, session, socket) do
    # Get the current user from socket assigns (set by LiveUserAuth)
    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(session, current_user)

    if connected?(socket) && tenant_id do
      # Subscribe to routing rule updates
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "routing_rules:#{tenant_id}")
    end

    # Build current_uri from params to preserve query params from other pages
    current_uri = build_rules_uri(params)

    # Initialize filters
    initial_filters = %{
      "enabled" => "all",
      "continue" => "all",
      "name" => "",
      "pattern" => ""
    }

    socket =
      socket
      |> assign(:tenant_id, tenant_id)
      |> assign(:page_title, "Routing Rules")
      |> assign(:current_scope, current_user)
      |> assign(:current_uri, current_uri)
      |> assign(:selected_rule, nil)
      |> assign(:show_editor, false)
      |> assign(:show_test, false)
      |> assign(:compilation_status, nil)
      |> assign(:available_versions, [])
      |> assign(:active_version, nil)
      |> assign(:selected_version, nil)
      |> assign(:compiling, false)
      |> assign(:show_compile_modal, false)
      |> assign(:compile_options, %{
        version_name: "",
        record_execution: true,
        record_exchanges: true,
        debug_mode: false
      })
      |> assign(:compilation_task, nil)
      |> assign(:enabled_rules_count, 0)
      # Filter and pagination assigns
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:rules, [])
      |> assign(:all_rules, [])
      # Sorting
      |> assign(:sort_field, :priority)
      |> assign(:sort_direction, :asc)
      |> then(fn s ->
        if tenant_id do
          s
          |> load_rules()
          |> load_compilation_status()
        else
          s
        end
      end)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Update current_uri to preserve query params
    current_uri = build_rules_uri(params)

    # Parse sort params from URL
    sort_field = parse_sort_field(params["sort_by"])
    sort_direction = parse_sort_direction(params["sort_dir"])

    socket =
      socket
      |> assign(:current_uri, current_uri)
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)

    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :edit, %{"id" => id} = params) do
    try do
      rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

      socket
      |> assign(:page_title, "Edit Rule")
      |> assign(:selected_rule, rule)
      |> assign(:show_editor, true)
      |> assign(:return_to, Map.get(params, "return_to"))
    rescue
      Ash.Error.Query.NotFound ->
        socket
        |> put_flash(:error, "Rule not found")
        |> push_navigate(to: ~p"/routing-rules")

      error ->
        socket
        |> put_flash(:error, "Error loading rule: #{inspect(error)}")
        |> push_navigate(to: ~p"/routing-rules")
    end
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Rule")
    |> assign(:selected_rule, %RoutingRule{
      tenant_id: socket.assigns.tenant_id,
      priority: 100,
      enabled: true,
      conditions: %{},
      request_transformations: %{},
      response_transformations: %{}
    })
    |> assign(:show_editor, true)
    |> assign(:return_to, nil)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Routing Rules")
    |> assign(:selected_rule, nil)
    |> assign(:show_editor, false)
    |> assign(:return_to, nil)
    |> load_rules()
  end

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    # Need to pass actor for authorization
    actor = socket.assigns.current_user

    try do
      # Get the rule - this will raise if not found
      rule = RoutingRules.get_rule!(id, actor: actor)

      # Delete the rule
      case RoutingRules.delete_rule(rule, actor: actor) do
        :ok ->
          # Clear the cache for this tenant
          RoutingRules.clear_cache(socket.assigns.tenant_id)

          socket =
            socket
            |> notify_success("Rule deleted successfully")
            |> load_rules()

          {:noreply, socket}

        {:error, error} ->
          socket = notify_error(socket, "Failed to delete rule: #{inspect(error)}")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      error ->
        socket = notify_error(socket, "Error: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_enabled", %{"rule_id" => id}, socket) do
    actor = socket.assigns.current_user
    require Logger

    # Direct database update using Ash API
    try do
      # Get a fresh copy from the database - don't use cached state
      fresh_rule = ReactiveProxy.RoutingRules.get_rule!(id, actor: actor)

      # Toggle based on the fresh database state
      new_enabled = !fresh_rule.enabled

      result =
        fresh_rule
        |> Ash.Changeset.for_update(
          :update,
          %{enabled: new_enabled},
          actor: actor
        )
        |> Ash.update()

      case result do
        {:ok, updated_rule} ->
          message =
            if updated_rule.enabled,
              do: "Rule '#{updated_rule.name}' enabled",
              else: "Rule '#{updated_rule.name}' disabled"

          # Cache clearing happens automatically via ClearCacheAfterChange module
          # Reload rules to get fresh state from database
          socket =
            socket
            |> notify_success(message)
            |> load_rules()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to update rule: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update rule: #{inspect(error)}")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Rule not found with ID: #{id}")
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the rule")
        {:noreply, socket}
    end
  end

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    # Build URL with current params plus new sort params
    uri = URI.parse(socket.assigns[:current_uri] || "/routing-rules")

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    updated_params =
      existing_params
      |> Map.put("sort_by", field)
      |> Map.put("sort_dir", direction)

    url = "/routing-rules?" <> URI.encode_query(updated_params)

    {:noreply, push_patch(socket, to: url)}
  end

  @impl true
  def handle_event("test_rule", %{"id" => id}, socket) do
    try do
      rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

      socket =
        socket
        |> assign(:selected_rule, rule)
        |> assign(:show_test, true)

      {:noreply, socket}
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      error ->
        socket = notify_error(socket, "Error: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("close_editor", _params, socket) do
    return_path = get_return_path(socket)

    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> push_navigate(to: return_path)

    {:noreply, socket}
  end

  @impl true
  def handle_event("close_test", _params, socket) do
    socket =
      socket
      |> assign(:show_test, false)
      |> assign(:selected_rule, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("reorder", %{"from" => from, "to" => to}, socket) do
    rules = socket.assigns.rules
    actor = socket.assigns.current_user

    # Reorder rules and update priorities
    reordered = reorder_rules(rules, from, to)

    # Update priorities in database
    Task.async(fn ->
      Enum.with_index(reordered, fn rule, index ->
        RoutingRules.update_rule(rule, %{priority: (index + 1) * 10}, actor: actor)
      end)
    end)

    socket =
      socket
      |> assign(:rules, reordered)
      |> put_flash(:info, "Rule order updated")

    {:noreply, socket}
  end

  def handle_event("show_compile_modal", _params, socket) do
    {:noreply, assign(socket, :show_compile_modal, true)}
  end

  def handle_event("close_compile_modal", _params, socket) do
    {:noreply, assign(socket, :show_compile_modal, false)}
  end

  def handle_event("toggle_compile_option", %{"option" => option}, socket) do
    options = socket.assigns.compile_options
    key = String.to_existing_atom(option)
    updated_options = Map.put(options, key, !Map.get(options, key))
    {:noreply, assign(socket, :compile_options, updated_options)}
  end

  def handle_event("update_version_name", %{"value" => name}, socket) do
    # phx-keyup sends %{"key" => ..., "value" => ...}
    options = socket.assigns.compile_options
    updated_options = Map.put(options, :version_name, name)
    {:noreply, assign(socket, :compile_options, updated_options)}
  end

  # Filter event handlers
  def handle_event("search", _params, socket) do
    Logger.info(
      "[RoutingRules] Performing search with filters: #{inspect(socket.assigns.filters)}"
    )

    socket =
      socket
      |> assign(:current_page, 1)
      |> load_rules()

    {:noreply, socket}
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[RoutingRules] Updating filters: #{inspect(filters)}")

    # Update filter count
    active_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:current_page, 1)
      |> load_rules()

    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "enabled" => "all",
      "continue" => "all",
      "name" => "",
      "pattern" => ""
    }

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_page, 1)
      |> load_rules()

    {:noreply, socket}
  end

  # Pagination event handlers
  def handle_event("next_page", _params, socket) do
    new_page = min(socket.assigns.current_page + 1, socket.assigns.total_pages)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_rules()

    {:noreply, socket}
  end

  def handle_event("prev_page", _params, socket) do
    new_page = max(socket.assigns.current_page - 1, 1)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_rules()

    {:noreply, socket}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, _} ->
        new_page = page |> max(1) |> min(socket.assigns.total_pages)

        socket =
          socket
          |> assign(:current_page, new_page)
          |> load_rules()

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("compile_rules", _params, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    options = socket.assigns.compile_options

    # Check if user has permission (must be tenant admin)
    if has_compile_permission?(current_user, tenant_id) do
      socket =
        socket
        |> assign(:compiling, true)
        |> assign(:show_compile_modal, false)

      # Schedule periodic status check while compiling
      if connected?(socket) do
        Process.send_after(self(), :check_compilation_progress, 1000)
      end

      # Start compilation with options and track the task
      parent = self()

      task =
        Task.async(fn ->
          # In test environment, allow the task to access the database sandbox
          if Application.get_env(:reactive_proxy, :sql_sandbox) do
            Ecto.Adapters.SQL.Sandbox.allow(ReactiveProxy.Repo, parent, self())
          end

          # Pass the options to the compilation supervisor
          # IMPORTANT: load_after_compile is set to false to prevent automatic activation
          result =
            CompilationSupervisor.compile_tenant(tenant_id,
              load_after_compile: false,
              compiler_options: options
            )

          # Store the recording preferences (this would be saved to user/tenant settings)
          if options.debug_mode do
            require Logger
            Logger.info("Compiling rules with debug mode enabled for tenant #{tenant_id}")
            Logger.info("Options: #{inspect(options)}")
          end

          result
        end)

      # Store the task reference so we can handle its completion
      socket = assign(socket, :compilation_task, task)

      # Send immediate feedback
      socket = put_flash(socket, :info, "Compilation started with selected options...")
      {:noreply, socket}
    else
      socket = put_flash(socket, :error, "You don't have permission to compile rules")
      {:noreply, socket}
    end
  end

  def handle_event("download_source", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if has_compile_permission?(current_user, tenant_id) do
      version = String.to_integer(version_str)

      # Get the source code from storage
      case Storage.get_module(tenant_id, version) do
        {:ok, module_data} when not is_nil(module_data.source_code) ->
          # Create filename with tenant and version info
          clean_tenant_id = String.slice(tenant_id, 0..7)
          filename = "routing_rules_#{clean_tenant_id}_v#{version}.ex"

          # Send the source code as a download (encode in base64)
          socket =
            socket
            |> push_event("download", %{
              filename: filename,
              content: Base.encode64(module_data.source_code),
              content_type: "text/x-elixir"
            })
            |> put_flash(:info, "Downloading source for version #{version}")

          {:noreply, socket}

        {:ok, _} ->
          socket = put_flash(socket, :error, "Source code not available for version #{version}")
          {:noreply, socket}

        {:error, _reason} ->
          socket = put_flash(socket, :error, "Failed to retrieve source for version #{version}")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "You don't have permission to download source code")
      {:noreply, socket}
    end
  end

  def handle_event("select_version", %{"version" => version_str}, socket) do
    # Just update UI state - doesn't activate the version
    selected_version =
      case version_str do
        "" -> nil
        nil -> nil
        v when is_binary(v) and v != "" -> String.to_integer(v)
      end

    {:noreply, assign(socket, :selected_version, selected_version)}
  end

  def handle_event("delete_version", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if has_compile_permission?(current_user, tenant_id) do
      version = String.to_integer(version_str)

      # If we're deleting the active version, switch to interpreted mode first
      if socket.assigns.active_version == version do
        Storage.set_active_version(tenant_id, nil)
      end

      case Storage.delete_version(tenant_id, version) do
        :ok ->
          # Reload compilation status to refresh available versions
          # Also reset selected_version if we deleted the selected one
          socket =
            socket
            |> load_compilation_status()
            |> put_flash(:info, "Version #{version} deleted successfully")

          {:noreply, socket}

        {:error, reason} ->
          Logger.error("Failed to delete version #{version}: #{inspect(reason)}")
          socket = put_flash(socket, :error, "Failed to delete version #{version}")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "You don't have permission to delete versions")
      {:noreply, socket}
    end
  end

  def handle_event("set_active_version", params, socket) do
    require Logger
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    version = params["version"]
    Logger.info("set_active_version event received with params: #{inspect(params)}")

    Logger.info(
      "Version extracted: #{inspect(version)}, is_binary: #{is_binary(version)}, byte_size: #{if is_binary(version), do: byte_size(version), else: "N/A"}"
    )

    if has_compile_permission?(current_user, tenant_id) do
      # Parse version (might be "" for nil)
      active_version =
        case version do
          "" -> nil
          nil -> nil
          v when is_binary(v) and v != "" -> String.to_integer(v)
          v when is_integer(v) -> v
        end

      Logger.info("Parsed active_version: #{inspect(active_version)}")

      # Update active version
      # First get the compilation status record
      case RoutingRules.get_compilation_status_by_tenant(tenant_id, authorize?: false) do
        {:ok, [status]} ->
          Logger.info(
            "Current status before update: active_version=#{inspect(status.active_version)}"
          )

          # Update the active version on the status record
          case RoutingRules.update_compilation_status(status, %{active_version: active_version},
                 authorize?: false
               ) do
            {:ok, updated_status} ->
              Logger.info("Successfully updated to: #{inspect(updated_status.active_version)}")

              # Load the compiled module if switching to a compiled version
              if active_version do
                case ReactiveProxy.RoutingRules.Runtime.load_module(tenant_id, active_version) do
                  :ok ->
                    Logger.info(
                      "Successfully loaded compiled module for version #{active_version}"
                    )

                  {:error, reason} ->
                    Logger.warning("Failed to load compiled module: #{inspect(reason)}")
                end
              end

              socket =
                socket
                |> put_flash(
                  :info,
                  "Active version updated to #{if active_version, do: "Version #{active_version}", else: "None (Interpreted)"}"
                )
                |> load_compilation_status()

              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to update active version: #{inspect(error)}")
              socket = put_flash(socket, :error, "Failed to update active version")
              {:noreply, socket}
          end

        error ->
          Logger.error("No compilation status found: #{inspect(error)}")
          socket = put_flash(socket, :error, "No compilation status found")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "You don't have permission to change the active version")
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:check_compilation_progress, socket) do
    # Only check if we're still compiling
    if socket.assigns[:compiling] do
      prev_status = socket.assigns[:compilation_status]
      socket = load_compilation_status(socket)
      new_status = socket.assigns[:compilation_status]

      # Check if compilation just completed
      socket =
        if prev_status != new_status && new_status == "compiled" do
          socket
          |> push_event("notification", %{
            type: "success",
            message:
              "✅ Rules compiled successfully! Version #{socket.assigns.active_version} is now ready to be used."
          })
        else
          socket
        end

      # Schedule another check if still compiling
      if socket.assigns.compiling do
        Process.send_after(self(), :check_compilation_progress, 1000)
      end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({ref, result}, socket) when is_reference(ref) do
    # Check if this is our compilation task
    if socket.assigns[:compilation_task] && socket.assigns.compilation_task.ref == ref do
      # Clean up the task
      Process.demonitor(ref, [:flush])

      socket =
        socket
        |> assign(:compilation_task, nil)
        |> assign(:compiling, false)

      # Handle the compilation result
      case result do
        :ok ->
          socket =
            socket
            |> put_flash(:info, "✅ Rules compiled successfully!")
            # Refresh status and available versions
            |> load_compilation_status()
            # Refresh rules in case hash needs updating
            |> load_rules()

          {:noreply, socket}

        {:error, reason} ->
          error_message =
            case reason do
              :already_compiling -> "Compilation already in progress"
              _ -> "Compilation failed: #{inspect(reason)}"
            end

          socket = put_flash(socket, :error, error_message)
          {:noreply, socket}
      end
    else
      # Not our task, ignore
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    # Handle task crash
    if socket.assigns[:compilation_task] && socket.assigns.compilation_task.ref == ref do
      socket =
        socket
        |> assign(:compilation_task, nil)
        |> assign(:compiling, false)
        |> put_flash(:error, "Compilation process crashed")

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:rule_saved, action}, socket) do
    message =
      case action do
        :created -> "Rule created successfully"
        :updated -> "Rule updated successfully"
        _ -> "Rule saved successfully"
      end

    return_path = get_return_path(socket)

    socket =
      socket
      |> notify_success(message)
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> load_rules()
      |> push_navigate(to: return_path)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:rule_tested, result}, socket) do
    socket =
      socket
      |> put_flash(:info, "Test completed: #{result}")

    {:noreply, socket}
  end

  # Handle compilation result
  def handle_info({ref, :ok}, socket) when is_reference(ref) do
    # Compilation succeeded
    Process.demonitor(ref, [:flush])

    socket =
      socket
      |> assign(:compiling, false)
      |> put_flash(:info, "Rules compiled successfully!")
      |> load_compilation_status()

    {:noreply, socket}
  end

  def handle_info({ref, {:ok, _compilation_result}}, socket) when is_reference(ref) do
    # Compilation succeeded (alternative format)
    Process.demonitor(ref, [:flush])

    socket = load_compilation_status(socket)

    socket =
      socket
      |> assign(:compiling, false)
      |> push_event("notification", %{
        type: "success",
        message:
          "✅ Rules compiled successfully! Version #{socket.assigns.active_version} is now ready to be used."
      })

    {:noreply, socket}
  end

  def handle_info({ref, {:error, reason}}, socket) when is_reference(ref) do
    # Compilation failed
    Process.demonitor(ref, [:flush])

    socket =
      socket
      |> assign(:compiling, false)
      |> put_flash(:error, "Compilation failed: #{inspect(reason)}")

    {:noreply, socket}
  end

  def handle_info({:compilation_completed, payload}, socket) do
    # Handle the compilation completed broadcast
    socket =
      case payload.status do
        :success ->
          socket
          |> assign(:compiling, false)
          # Reload status and versions
          |> load_compilation_status()
          # Reload rules to update hash
          |> load_rules()
          |> push_event("notification", %{
            type: "success",
            message:
              "✅ Rules compiled successfully! Version #{payload.version} is now ready to be used."
          })

        :failed ->
          socket
          |> assign(:compiling, false)
          |> load_compilation_status()
          |> push_event("notification", %{
            type: "error",
            message: "Compilation failed: #{inspect(payload.error)}"
          })
      end

    {:noreply, socket}
  end

  defp load_rules(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      filters = socket.assigns.filters
      page = socket.assigns.current_page
      per_page = socket.assigns.per_page
      sort_field = socket.assigns.sort_field
      sort_direction = socket.assigns.sort_direction
      current_user = socket.assigns.current_user
      offset = (page - 1) * per_page

      # Build base query with tenant filter
      base_query =
        RoutingRule
        |> Ash.Query.filter(tenant_id == ^tenant_id)

      # Apply filters at the database level
      filtered_query = apply_query_filters(base_query, filters)

      # Get total count of filtered results
      total_count =
        case Ash.count(filtered_query, actor: current_user, authorize?: false) do
          {:ok, count} -> count
          _ -> 0
        end

      # Apply sorting and pagination
      paginated_query =
        filtered_query
        |> Ash.Query.sort([{sort_field, sort_direction}])
        |> Ash.Query.offset(offset)
        |> Ash.Query.limit(per_page)

      # Fetch paginated results
      paginated_rules =
        case Ash.read(paginated_query, actor: current_user, authorize?: false) do
          {:ok, rules} ->
            rules

          {:error, error} ->
            Logger.error("Failed to load routing rules: #{inspect(error)}")
            []
        end

      # Get enabled count (separate query for all enabled rules)
      enabled_count =
        case Ash.count(
               RoutingRule
               |> Ash.Query.filter(tenant_id == ^tenant_id and enabled == true),
               actor: current_user,
               authorize?: false
             ) do
          {:ok, count} -> count
          _ -> 0
        end

      # Load all rules for compilation change detection (unfiltered, but we only need updated_at)
      all_rules =
        case Ash.read(base_query, actor: current_user, authorize?: false) do
          {:ok, rules} -> rules
          _ -> []
        end

      total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

      socket
      |> assign(:rules, paginated_rules)
      |> assign(:total_count, total_count)
      |> assign(:displayed_count, length(paginated_rules))
      |> assign(:total_pages, total_pages)
      |> assign(:enabled_rules_count, enabled_count)
      |> assign(:all_rules, all_rules)
    else
      socket
      |> assign(:rules, [])
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:total_pages, 1)
      |> assign(:enabled_rules_count, 0)
      |> assign(:all_rules, [])
    end
  end

  # Build Ash query filters from filter params
  defp apply_query_filters(query, filters) do
    query
    |> maybe_filter_by_name(filters["name"])
    |> maybe_filter_by_pattern(filters["pattern"])
    |> maybe_filter_by_enabled(filters["enabled"])
    |> maybe_filter_by_continue(filters["continue"])
  end

  defp maybe_filter_by_name(query, nil), do: query
  defp maybe_filter_by_name(query, ""), do: query

  defp maybe_filter_by_name(query, name) do
    search_term = "%#{name}%"
    Ash.Query.filter(query, ilike(name, ^search_term) or ilike(description, ^search_term))
  end

  defp maybe_filter_by_pattern(query, nil), do: query
  defp maybe_filter_by_pattern(query, ""), do: query

  defp maybe_filter_by_pattern(query, pattern) do
    search_term = "%#{pattern}%"
    Ash.Query.filter(query, ilike(host_pattern, ^search_term))
  end

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, nil), do: query

  defp maybe_filter_by_enabled(query, "enabled") do
    Ash.Query.filter(query, enabled == true)
  end

  defp maybe_filter_by_enabled(query, "disabled") do
    Ash.Query.filter(query, enabled == false)
  end

  defp maybe_filter_by_continue(query, "all"), do: query
  defp maybe_filter_by_continue(query, nil), do: query

  defp maybe_filter_by_continue(query, "yes") do
    Ash.Query.filter(query, continue == true)
  end

  defp maybe_filter_by_continue(query, "no") do
    Ash.Query.filter(query, continue == false)
  end

  defp get_tenant_id(session, current_user) do
    # Try to get tenant_id from various sources
    cond do
      # First check if user has a current_tenant_id
      current_user && current_user.current_tenant_id ->
        current_user.current_tenant_id

      # Check session for tenant_id
      session["tenant_id"] ->
        session["tenant_id"]

      # Check session for current_tenant_id
      session["current_tenant_id"] ->
        session["current_tenant_id"]

      # No tenant found
      true ->
        nil
    end
  end

  defp reorder_rules(rules, from_index, to_index) do
    from_index = String.to_integer(from_index)
    to_index = String.to_integer(to_index)

    {moved_rule, remaining} = List.pop_at(rules, from_index)
    List.insert_at(remaining, to_index, moved_rule)
  end

  defp load_compilation_status(socket) do
    tenant_id = socket.assigns.tenant_id

    case RoutingRules.get_compilation_status_by_tenant(tenant_id, authorize?: false) do
      {:ok, [status | _]} ->
        # Found a compilation status record
        socket
        |> assign(:compilation_status, status)
        |> assign(:available_versions, status.available_versions || [])
        |> assign(:active_version, status.active_version)
        |> assign(:selected_version, status.active_version)

      {:ok, []} ->
        # No compilation status yet
        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)

      _ ->
        # Error case
        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)
    end
  end

  defp has_compile_permission?(user, tenant_id) do
    # Check if user is super admin or tenant admin
    user && (user.is_super_admin || is_tenant_admin?(user, tenant_id))
  end

  defp is_tenant_admin?(user, tenant_id) do
    # Check user's role in the tenant using the by_user_and_tenant query
    case ReactiveProxy.Accounts.UserTenantMembership.by_user_and_tenant(user.id, tenant_id,
           authorize?: false
         ) do
      {:ok, [membership | _]} ->
        # Check if the user has tenant_admin role
        membership.role == :tenant_admin && !membership.disabled

      _ ->
        false
    end
  end

  defp rules_changed_after_compilation?(rules, compiled_at) do
    # Check if any rule (enabled or disabled) was modified after compilation
    # This catches all changes including enabling/disabling rules
    Enum.any?(rules, fn rule ->
      DateTime.compare(rule.updated_at, compiled_at) == :gt
    end)
  end

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%b %d, %Y %H:%M:%S")
  end

  defp get_version_compiler_options(tenant_id, version) do
    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        # Try both atom and string keys since metadata might have string keys
        Map.get(module_data.metadata, :compiler_options) ||
          Map.get(module_data.metadata, "compiler_options", %{})

      _ ->
        %{}
    end
  end

  defp get_version_name(tenant_id, version) do
    options = get_version_compiler_options(tenant_id, version)

    # Try both atom and string keys
    name =
      Map.get(options, :version_name) ||
        Map.get(options, "version_name", "")

    if name && name != "", do: name, else: nil
  end

  # Allowed sort fields for routing rules
  @sort_fields ~w(priority name host_pattern enabled continue inserted_at)a

  defp parse_sort_field(nil), do: :priority
  defp parse_sort_field(""), do: :priority

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in @sort_fields do
      field_atom
    else
      :priority
    end
  rescue
    ArgumentError -> :priority
  end

  defp parse_sort_direction(nil), do: :asc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :asc

  @impl true
  def render(assigns) do
    ~H"""
    <div id="routing-rules-live" phx-hook="Download">
      <Layouts.app
        flash={@flash}
        current_scope={@current_scope}
        current_user={assigns[:current_user]}
        current_uri={@current_uri}
      >
        <div :if={@tenant_id == nil} class="text-center py-12">
          <.icon name="hero-exclamation-triangle" class="mx-auto h-12 w-12 text-yellow-400" />
          <h3 class="mt-2 text-sm font-medium text-gray-900">No Tenant Selected</h3>
          <p class="mt-1 text-sm text-gray-500">
            Please select a tenant from the dropdown in the navigation bar to manage routing rules.
          </p>
        </div>

        <div :if={@tenant_id != nil}>
          <div class="mb-4">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">Routing Rules</h1>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              Configure request routing and transformation rules
            </p>
          </div>
          
    <!-- Compilation Status Bar -->
          <div
            :if={has_compile_permission?(@current_user, @tenant_id)}
            class="bg-white dark:bg-gray-800 rounded-lg shadow mb-4"
          >
            <div class="p-4">
              <div class="flex flex-wrap items-center justify-between gap-y-3">
                <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
                  <!-- Compile Button -->
                  <button
                    id="compile-rules-button"
                    phx-click="show_compile_modal"
                    disabled={@compiling || @enabled_rules_count == 0}
                    class={[
                      "inline-flex items-center px-4 py-2 text-sm font-medium rounded-md shadow-sm",
                      if(@compiling || @enabled_rules_count == 0,
                        do: "bg-gray-300 text-gray-500 cursor-not-allowed",
                        else: "bg-green-600 text-white hover:bg-green-700"
                      )
                    ]}
                  >
                    <%= if @compiling do %>
                      <svg
                        class="animate-spin -ml-1 mr-2 h-4 w-4 text-white"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                      >
                        <circle
                          class="opacity-25"
                          cx="12"
                          cy="12"
                          r="10"
                          stroke="currentColor"
                          stroke-width="4"
                        >
                        </circle>
                        <path
                          class="opacity-75"
                          fill="currentColor"
                          d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
                        >
                        </path>
                      </svg>
                      Compiling...
                    <% else %>
                      <.icon name="hero-cpu-chip" class="h-4 w-4 mr-2" /> Compile Rules
                    <% end %>
                  </button>
                  
    <!-- Version Selector and Actions -->
                  <div class="flex flex-wrap items-center gap-2">
                    <label class="text-sm font-medium text-gray-700 dark:text-gray-300 whitespace-nowrap">
                      Version:
                    </label>
                    <form
                      phx-change="select_version"
                      id="version-selector-form"
                      class="flex flex-wrap items-center gap-2"
                    >
                      <select
                        name="version"
                        id="version-select"
                        disabled={@compiling}
                        class="block w-48 px-3 py-2 text-sm border border-gray-300 dark:border-gray-600 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:text-white"
                      >
                        <option value="" selected={@selected_version == nil}>
                          None (Use Interpreted)
                        </option>
                        <%= for version <- @available_versions do %>
                          <% version_name = get_version_name(@tenant_id, version) %>
                          <option value={to_string(version)} selected={@selected_version == version}>
                            Version {version}{if version_name, do: " - #{version_name}"}{if @active_version ==
                                                                                              version,
                                                                                            do: " ✓"}
                          </option>
                        <% end %>
                      </select>
                      <!-- Activate button - only show if selected differs from active -->
                      <%= if @selected_version != @active_version do %>
                        <button
                          type="button"
                          phx-click="set_active_version"
                          phx-value-version={
                            if @selected_version, do: to_string(@selected_version), else: ""
                          }
                          class="inline-flex items-center px-3 py-2 border border-green-300 dark:border-green-600 text-sm leading-4 font-medium rounded-md text-green-700 dark:text-green-300 bg-white dark:bg-gray-700 hover:bg-green-50 dark:hover:bg-green-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-green-500"
                          title={
                            if @selected_version,
                              do: "Activate Version #{@selected_version}",
                              else: "Switch to Interpreted Mode"
                          }
                        >
                          <.icon name="hero-check" class="h-4 w-4 mr-1" /> Activate
                        </button>
                      <% end %>
                      <!-- Delete button - show if a version is selected -->
                      <%= if @selected_version do %>
                        <button
                          type="button"
                          phx-click="delete_version"
                          phx-value-version={@selected_version}
                          data-confirm={"Are you sure you want to delete Version #{@selected_version}? This cannot be undone."}
                          class="inline-flex items-center p-2 border border-red-300 dark:border-red-600 text-sm leading-4 font-medium rounded-md text-red-700 dark:text-red-300 bg-white dark:bg-gray-700 hover:bg-red-50 dark:hover:bg-red-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-red-500"
                          title={"Delete Version #{@selected_version}"}
                        >
                          <.icon name="hero-trash" class="h-4 w-4" />
                        </button>
                      <% end %>
                    </form>

                    <%= if @selected_version do %>
                      <button
                        phx-click="download_source"
                        phx-value-version={@selected_version}
                        class="inline-flex items-center px-3 py-2 border border-gray-300 dark:border-gray-600 text-sm leading-4 font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-700 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500"
                        title={"Download source code for Version #{@selected_version}"}
                      >
                        <.icon name="hero-arrow-down-tray" class="h-4 w-4" />
                        <span class="ml-1">Source</span>
                      </button>
                    <% end %>
                  </div>
                  
    <!-- Status Indicator and Compiler Options for Selected Version -->
                  <div class="flex flex-wrap items-center gap-2">
                    <%= cond do %>
                      <% @compiling -> %>
                        <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200">
                          <svg
                            class="animate-pulse -ml-0.5 mr-1 h-2 w-2"
                            fill="currentColor"
                            viewBox="0 0 8 8"
                          >
                            <circle cx="4" cy="4" r="3" />
                          </svg>
                          Compiling
                        </span>
                      <% @selected_version -> %>
                        <!-- Show compiler option badges for selected version -->
                        <% selected_options =
                          get_version_compiler_options(@tenant_id, @selected_version) %>
                        <% # Handle both string and atom keys in options
                        record_execution =
                          Map.get(selected_options, :record_execution) ||
                            Map.get(selected_options, "record_execution", false)

                        record_exchanges =
                          Map.get(selected_options, :record_exchanges) ||
                            Map.get(selected_options, "record_exchanges", false)

                        debug_mode =
                          Map.get(selected_options, :debug_mode) ||
                            Map.get(selected_options, "debug_mode", false) %>
                        <!-- Show if this is the active version -->
                        <%= if @selected_version == @active_version do %>
                          <span
                            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-700 dark:bg-green-900 dark:text-green-300"
                            title="This version is currently active"
                          >
                            <.icon name="hero-check-circle" class="h-3 w-3 mr-1" /> Active
                          </span>
                        <% end %>
                        <%= if record_execution do %>
                          <span
                            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-300"
                            title="Recording rule execution metrics"
                          >
                            <.icon name="hero-chart-bar" class="h-3 w-3 mr-1" /> Metrics
                          </span>
                        <% end %>
                        <%= if record_exchanges do %>
                          <span
                            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-purple-100 text-purple-700 dark:bg-purple-900 dark:text-purple-300"
                            title="Recording HTTP exchanges"
                          >
                            <.icon name="hero-arrows-right-left" class="h-3 w-3 mr-1" /> Recording
                          </span>
                        <% end %>
                        <%= if debug_mode do %>
                          <span
                            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-700 dark:bg-yellow-900 dark:text-yellow-300"
                            title="Debug mode enabled"
                          >
                            <.icon name="hero-bug-ant" class="h-3 w-3 mr-1" /> Debug
                          </span>
                        <% end %>
                        <%= if !record_execution && !record_exchanges do %>
                          <span
                            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300"
                            title="No recording enabled"
                          >
                            <.icon name="hero-x-circle" class="h-3 w-3 mr-1" /> No Recording
                          </span>
                        <% end %>
                      <% @compilation_status && @compilation_status.status == "failed" -> %>
                        <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200">
                          <svg class="-ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
                            <circle cx="4" cy="4" r="3" />
                          </svg>
                          Last compile failed
                        </span>
                      <% true -> %>
                        <!-- Show warning if rules changed after last successful compilation -->
                        <%= if @compilation_status && @compilation_status.compiled_at && rules_changed_after_compilation?(@all_rules, @compilation_status.compiled_at) do %>
                          <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200">
                            <.icon name="hero-exclamation-circle" class="h-3 w-3 mr-1" />
                            Rules changed
                          </span>
                        <% end %>
                    <% end %>
                  </div>
                </div>
                
    <!-- Last Compiled Info and Compiler Options -->
                <%= if @compilation_status && @compilation_status.compiled_at do %>
                  <div class="text-xs text-gray-500 dark:text-gray-400">
                    Last compiled: {format_datetime(@compilation_status.compiled_at)}
                  </div>
                <% end %>
              </div>
            </div>
          </div>
          
    <!-- Compilation Progress -->
          <div
            :if={@compiling}
            class="bg-blue-50 dark:bg-blue-900/20 rounded-lg shadow mb-4 compilation-status"
            data-compilation-status="compiling"
          >
            <div class="p-4">
              <div class="flex items-center">
                <div class="flex-shrink-0">
                  <svg
                    class="animate-spin h-5 w-5 text-blue-600 dark:text-blue-400"
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                  >
                    <circle
                      class="opacity-25"
                      cx="12"
                      cy="12"
                      r="10"
                      stroke="currentColor"
                      stroke-width="4"
                    >
                    </circle>
                    <path
                      class="opacity-75"
                      fill="currentColor"
                      d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
                    >
                    </path>
                  </svg>
                </div>
                <div class="ml-3">
                  <h3 class="text-sm font-medium text-blue-800 dark:text-blue-200">
                    Compilation in progress...
                  </h3>
                  <div class="mt-2 text-sm text-blue-700 dark:text-blue-300">
                    <p>Compiling routing rules for optimal performance</p>
                  </div>
                </div>
              </div>
              <!-- Progress bar -->
              <div class="mt-4">
                <div class="bg-blue-200 dark:bg-blue-700 rounded-full h-2 overflow-hidden progress-bar">
                  <div
                    class="bg-blue-600 dark:bg-blue-400 h-2 rounded-full animate-pulse"
                    style="width: 100%"
                  >
                  </div>
                </div>
              </div>
            </div>
          </div>

          <%!-- Filter Panel --%>
          <div class="mb-4 bg-white dark:bg-gray-800 shadow-sm rounded-lg p-4">
            <.form for={@filter_form} phx-change="update_filters" id="rules-filter-form">
              <div class="flex flex-wrap items-end gap-4">
                <%!-- Name Filter --%>
                <div class="flex-1 min-w-[150px]">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Search by name/description
                  </label>
                  <input
                    type="text"
                    name="filters[name]"
                    value={@filters["name"] || ""}
                    placeholder="Search by name/description..."
                    phx-debounce="300"
                    class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Pattern Filter --%>
                <div class="flex-1 min-w-[150px]">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Search by pattern
                  </label>
                  <input
                    type="text"
                    name="filters[pattern]"
                    value={@filters["pattern"] || ""}
                    placeholder="Search by pattern..."
                    phx-debounce="300"
                    class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Status Filter --%>
                <div class="w-[120px]">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Status
                  </label>
                  <select
                    name="filters[enabled]"
                    class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <option value="all" selected={@filters["enabled"] == "all"}>All</option>
                    <option value="enabled" selected={@filters["enabled"] == "enabled"}>
                      Enabled
                    </option>
                    <option value="disabled" selected={@filters["enabled"] == "disabled"}>
                      Disabled
                    </option>
                  </select>
                </div>

                <%!-- Continue Filter --%>
                <div class="w-[120px]">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Continue
                  </label>
                  <select
                    name="filters[continue]"
                    class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <option value="all" selected={@filters["continue"] == "all"}>All</option>
                    <option value="yes" selected={@filters["continue"] == "yes"}>
                      Yes
                    </option>
                    <option value="no" selected={@filters["continue"] == "no"}>
                      No
                    </option>
                  </select>
                </div>

                <%!-- Clear Filters and Add New Rule Buttons --%>
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    phx-click="clear_filters"
                    disabled={@active_filter_count == 0}
                    class={[
                      "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 flex items-center",
                      if(@active_filter_count > 0,
                        do: "bg-gray-600 text-white hover:bg-gray-700",
                        else:
                          "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed"
                      )
                    ]}
                  >
                    <.icon name="hero-x-mark" class="w-4 h-4" />
                    <span class="hidden sm:inline ml-1">
                      Clear
                    </span>
                  </button>
                  <.link
                    patch={~p"/routing-rules/new"}
                    class="h-[38px] px-4 inline-flex items-center bg-blue-600 text-white text-sm rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                  >
                    <.icon name="hero-plus" class="w-4 h-4" />
                    <span class="hidden sm:inline ml-1">
                      New Rule
                    </span>
                  </.link>
                </div>
              </div>

              <div class="mt-4 flex justify-between items-center">
                <div class="text-sm text-gray-600 dark:text-gray-400">
                  Showing {@displayed_count} of {@total_count} rules
                </div>
              </div>
            </.form>
          </div>

          <.reactive_simple_table
            id="rules-table"
            rows={@rules}
            empty_message="No routing rules found. Create a new rule to get started."
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort"
          >
            <:col :let={rule} label="Name / Description" field={:name} sortable={true}>
              <div class="text-sm font-medium text-gray-900 dark:text-white truncate">
                {rule.name}
              </div>
              <div
                :if={rule.description}
                class="text-xs text-gray-500 dark:text-gray-400 mt-1 truncate"
              >
                {rule.description}
              </div>
              <%!-- Configuration Override Badges --%>
              <div
                :if={rule.metadata && map_size(rule.metadata) > 0}
                class="flex flex-wrap gap-1 mt-2"
              >
                <%= if rule.metadata["retry_policy"] do %>
                  <span
                    class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-orange-100 text-orange-700 dark:bg-orange-900 dark:text-orange-300"
                    title={"Retry: #{rule.metadata["retry_policy"]}"}
                  >
                    <.icon name="hero-arrow-path" class="h-3 w-3 mr-1" /> {rule.metadata[
                      "retry_policy"
                    ]}
                  </span>
                <% end %>
                <%= if rule.metadata["timeout_ms"] do %>
                  <span
                    class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-300"
                    title={"Timeout: #{rule.metadata["timeout_ms"]}ms"}
                  >
                    <.icon name="hero-clock" class="h-3 w-3 mr-1" /> {rule.metadata["timeout_ms"]}ms
                  </span>
                <% end %>
                <%= if rule.metadata["protocol_preference"] do %>
                  <span
                    class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-purple-100 text-purple-700 dark:bg-purple-900 dark:text-purple-300"
                    title={"Protocol: #{rule.metadata["protocol_preference"]}"}
                  >
                    <.icon name="hero-server-stack" class="h-3 w-3 mr-1" /> {rule.metadata[
                      "protocol_preference"
                    ]}
                  </span>
                <% end %>
                <%= if rule.metadata["websocket_enabled"] do %>
                  <span
                    class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-green-100 text-green-700 dark:bg-green-900 dark:text-green-300"
                    title={"WebSocket: #{rule.metadata["websocket_enabled"]}"}
                  >
                    <.icon name="hero-bolt" class="h-3 w-3 mr-1" />
                    WS: {rule.metadata["websocket_enabled"]}
                  </span>
                <% end %>
              </div>
            </:col>
            <:col
              :let={rule}
              label="Pattern"
              field={:host_pattern}
              sortable={true}
              class="hidden lg:block"
            >
              <code class="text-xs bg-gray-100 dark:bg-gray-700 px-2 py-1 rounded truncate block">
                {rule.host_pattern}
              </code>
            </:col>
            <:col
              :let={rule}
              label="Priority"
              field={:priority}
              sortable={true}
              class="hidden sm:block w-24"
            >
              <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200">
                {rule.priority}
              </span>
            </:col>
            <:col
              :let={rule}
              label="Status"
              field={:enabled}
              sortable={true}
              class="hidden sm:block w-24"
            >
              <.link
                phx-click="toggle_enabled"
                phx-value-rule_id={rule.id}
                class={[
                  "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium cursor-pointer transition-colors select-none",
                  if(rule.enabled,
                    do:
                      "bg-green-100 text-green-800 hover:bg-green-200 dark:bg-green-900 dark:text-green-200 dark:hover:bg-green-800",
                    else:
                      "bg-gray-100 text-gray-800 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
                  )
                ]}
              >
                {if rule.enabled, do: "Enabled", else: "Disabled"}
              </.link>
            </:col>
            <:col
              :let={rule}
              label="Continue"
              field={:continue}
              sortable={true}
              class="hidden md:block w-28"
            >
              <%= if Map.get(rule, :continue, false) do %>
                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200">
                  <.icon name="hero-arrow-right" class="h-3 w-3 mr-1" /> Continue
                </span>
              <% else %>
                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-400">
                  <.icon name="hero-stop" class="h-3 w-3 mr-1" /> Terminal
                </span>
              <% end %>
            </:col>
            <:col :let={rule} label="Actions" class="w-28 text-right">
              <div class="flex items-center justify-end space-x-2">
                <button
                  phx-click="test_rule"
                  phx-value-id={rule.id}
                  class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 p-1 rounded hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
                  title="Test Rule"
                >
                  <.icon name="hero-beaker" class="h-4 w-4" />
                </button>
                <.link
                  patch={~p"/routing-rules/#{rule}/edit"}
                  class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
                >
                  <.icon name="hero-pencil" class="h-4 w-4" />
                </.link>
                <button
                  phx-click="delete"
                  phx-value-id={rule.id}
                  data-confirm="Are you sure you want to delete this rule?"
                  class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
                >
                  <.icon name="hero-trash" class="h-4 w-4" />
                </button>
              </div>
            </:col>
          </.reactive_simple_table>

          <%!-- Pagination Controls --%>
          <.reactive_pagination
            :if={@displayed_count > 0}
            current_page={@current_page}
            total_pages={@total_pages}
            total_count={@total_count}
            per_page={@per_page}
            prev_event="prev_page"
            next_event="next_page"
            goto_event="goto_page"
          />
          
    <!-- Editor Modal -->
          <%= if @show_editor do %>
            <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
              <div
                class="relative top-20 mx-auto p-5 border max-w-7xl w-full shadow-lg rounded-md bg-white dark:bg-gray-800"
                phx-click-away="close_editor"
              >
                <.live_component
                  module={ReactiveProxyWeb.RoutingRulesLive.Editor}
                  id={@selected_rule.id || :new}
                  rule={@selected_rule}
                  tenant_id={@tenant_id}
                  current_user={@current_user}
                />
              </div>
            </div>
          <% end %>
          
    <!-- Test Modal -->
          <%= if @show_test do %>
            <div
              class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50"
              phx-window-keydown="close_test"
              phx-key="Escape"
            >
              <div
                class="relative top-20 mx-auto p-5 border max-w-2xl w-full shadow-lg rounded-md bg-white dark:bg-gray-800"
                phx-click-away="close_test"
              >
                <.live_component
                  module={ReactiveProxyWeb.RoutingRulesLive.Test}
                  id={"test-#{@selected_rule.id}"}
                  rule={@selected_rule}
                  tenant_id={@tenant_id}
                />
              </div>
            </div>
          <% end %>
        </div>
        
    <!-- Compilation Options Modal -->
        <%= if @show_compile_modal do %>
          <div
            class="fixed inset-0 z-50 overflow-y-auto"
            aria-labelledby="modal-title"
            role="dialog"
            aria-modal="true"
          >
            <div class="flex items-center justify-center min-h-screen pt-4 px-4 pb-20 text-center sm:p-0">
              <!-- Background overlay -->
              <div
                class="fixed inset-0 bg-gray-500 bg-opacity-75 transition-opacity"
                phx-click="close_compile_modal"
              >
              </div>
              
    <!-- Modal panel -->
              <div class="relative inline-block align-middle bg-white dark:bg-gray-800 rounded-lg text-left overflow-hidden shadow-xl transform transition-all sm:my-8 sm:max-w-lg sm:w-full">
                <div class="bg-white dark:bg-gray-800 px-4 pt-5 pb-4 sm:p-6 sm:pb-4">
                  <div class="sm:flex sm:items-start">
                    <div class="mx-auto flex-shrink-0 flex items-center justify-center h-12 w-12 rounded-full bg-green-100 dark:bg-green-900 sm:mx-0 sm:h-10 sm:w-10">
                      <svg
                        class="h-6 w-6 text-green-600 dark:text-green-400"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke="currentColor"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          stroke-width="2"
                          d="M10.325 4.317c.426-1.756 2.924-1.756 3.35 0a1.724 1.724 0 002.573 1.066c1.543-.94 3.31.826 2.37 2.37a1.724 1.724 0 001.065 2.572c1.756.426 1.756 2.924 0 3.35a1.724 1.724 0 00-1.066 2.573c.94 1.543-.826 3.31-2.37 2.37a1.724 1.724 0 00-2.572 1.065c-.426 1.756-2.924 1.756-3.35 0a1.724 1.724 0 00-2.573-1.066c-1.543.94-3.31-.826-2.37-2.37a1.724 1.724 0 00-1.065-2.572c-1.756-.426-1.756-2.924 0-3.35a1.724 1.724 0 001.066-2.573c-.94-1.543.826-3.31 2.37-2.37.996.608 2.296.07 2.572-1.065z"
                        />
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          stroke-width="2"
                          d="M15 12a3 3 0 11-6 0 3 3 0 016 0z"
                        />
                      </svg>
                    </div>
                    <div class="mt-3 text-center sm:mt-0 sm:ml-4 sm:text-left w-full">
                      <h3
                        class="text-lg leading-6 font-medium text-gray-900 dark:text-white"
                        id="modal-title"
                      >
                        Compilation Options
                      </h3>
                      <div class="mt-4 space-y-4">
                        <!-- Version Name -->
                        <div>
                          <label
                            for="version-name"
                            class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                          >
                            Version Name <span class="text-gray-400 font-normal">(optional)</span>
                          </label>
                          <input
                            type="text"
                            id="version-name"
                            name="version_name"
                            value={@compile_options.version_name}
                            phx-keyup="update_version_name"
                            phx-debounce="200"
                            placeholder="e.g., Production v1, Testing headers..."
                            class="mt-1 block w-full px-3 py-2 border border-gray-300 dark:border-gray-600 rounded-md shadow-sm placeholder-gray-400 focus:outline-none focus:ring-green-500 focus:border-green-500 dark:bg-gray-700 dark:text-white sm:text-sm"
                          />
                          <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                            Give this version a descriptive name to identify it later
                          </p>
                        </div>
                        
    <!-- Record Rule Execution Metrics -->
                        <div class="flex items-start">
                          <div class="flex items-center h-5">
                            <input
                              id="record-execution"
                              type="checkbox"
                              checked={@compile_options.record_execution}
                              phx-click="toggle_compile_option"
                              phx-value-option="record_execution"
                              class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
                            />
                          </div>
                          <div class="ml-3 text-sm">
                            <label
                              for="record-execution"
                              class="font-medium text-gray-700 dark:text-gray-300"
                            >
                              Record rule execution
                            </label>
                            <p class="text-gray-500 dark:text-gray-400">
                              Save detailed rule execution records to the database for performance analysis
                            </p>
                          </div>
                        </div>
                        
    <!-- Record HTTP Exchanges -->
                        <div class="flex items-start">
                          <div class="flex items-center h-5">
                            <input
                              id="record-exchanges"
                              type="checkbox"
                              checked={@compile_options.record_exchanges}
                              phx-click="toggle_compile_option"
                              phx-value-option="record_exchanges"
                              class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
                            />
                          </div>
                          <div class="ml-3 text-sm">
                            <label
                              for="record-exchanges"
                              class="font-medium text-gray-700 dark:text-gray-300"
                            >
                              Record HTTP exchanges
                            </label>
                            <p class="text-gray-500 dark:text-gray-400">
                              Store all HTTP requests and responses in the database (will impact performance with high traffic)
                            </p>
                          </div>
                        </div>
                        
    <!-- Debug Mode -->
                        <div class="flex items-start">
                          <div class="flex items-center h-5">
                            <input
                              id="debug-mode"
                              type="checkbox"
                              checked={@compile_options.debug_mode}
                              phx-click="toggle_compile_option"
                              phx-value-option="debug_mode"
                              class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
                            />
                          </div>
                          <div class="ml-3 text-sm">
                            <label
                              for="debug-mode"
                              class="font-medium text-gray-700 dark:text-gray-300"
                            >
                              Enable debug mode
                            </label>
                            <p class="text-gray-500 dark:text-gray-400">
                              Generate detailed compilation logs for troubleshooting rule issues
                            </p>
                          </div>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
                <div class="bg-gray-50 dark:bg-gray-900 px-4 py-3 sm:px-6 sm:flex sm:flex-row-reverse">
                  <button
                    type="button"
                    phx-click="compile_rules"
                    class="w-full inline-flex justify-center rounded-md border border-transparent shadow-sm px-4 py-2 bg-blue-600 text-base font-medium text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 sm:ml-3 sm:w-auto sm:text-sm"
                  >
                    Compile Rules
                  </button>
                  <button
                    type="button"
                    phx-click="close_compile_modal"
                    class="mt-3 w-full inline-flex items-center justify-center rounded-md border border-gray-300 dark:border-gray-600 shadow-sm px-4 py-2 bg-white dark:bg-gray-700 text-base font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500 sm:mt-0 sm:ml-3 sm:w-auto sm:text-sm"
                  >
                    <.icon name="hero-x-mark" class="w-4 h-4" />
                    <span class="hidden sm:inline ml-1">
                      Cancel
                    </span>
                  </button>
                </div>
              </div>
            </div>
          </div>
        <% end %>
      </Layouts.app>
    </div>
    """
  end

  # Build current URI to preserve query params from other pages
  defp build_rules_uri(params) do
    # Filter out params that are used for routing (like "id" for edit action)
    # and keep other params like filters from other pages
    # Note: Exclude lists and maps as URI.encode_query doesn't support them
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, value} when is_map(value) -> false
        {_key, list} when is_list(list) -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/routing-rules?" <> URI.encode_query(query_params)
    else
      "/routing-rules"
    end
  end

  # Get the return path from socket assigns, defaulting to /routing-rules
  defp get_return_path(socket) do
    case Map.get(socket.assigns, :return_to) do
      nil -> ~p"/routing-rules"
      return_to when is_binary(return_to) -> return_to
      _ -> ~p"/routing-rules"
    end
  end

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and
        value not in [nil, "", "all", []]
    end)
  end
end
