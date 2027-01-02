defmodule AlterneraWeb.PipelinesLive.StoresTab do
  @moduledoc """
  The Stores tab of the Pipelines page (spec 062, T025;
  `/pipelines?pipelines_tab=stores`): the tenant's pipeline stores on the
  proxy instance that serves the page (`Pipelines.Store`), with their
  counters, and each named store's settings (`Pipelines.StoreConfig`).
  The old `/stores` address redirects here (`MovedPageController`).

  Entries live in memory on each instance and a restart empties them, so
  every number here is this instance's: the tab says which one
  (`InstanceIdentity.id/0`); a synchronized or a persistent store's
  counts are the cluster's, and a persistent store keeps its entries in
  the database through restarts. The settings rows are in the database
  and shared by every instance.

  The named stores are the union of the stores this instance holds
  entries or counters for and the StoreConfig rows. Opening one lists its
  keys (`Store.list_keys/3`, a page at a time), looks a key up and shows
  the value as JSON, never for a secret store (`Store.Limits.secret?/2`:
  only "secret" and the size), and offers, to a tenant admin or a
  developer (`PipelineWriteAccess`), delete key, clear store and the
  settings form. A blank settings field stores nil, which falls back to
  the tenant's Store and cache settings.

  The Secret mark is a tenant admin's alone: it decides who reads a
  store's values, and a developer reads masked. For a writer below tenant
  admin both Secret checkboxes are disabled (`:can_mark_secret`, read in
  `update/2` when the tenant, the environment or the write access
  changes), and `save_config` and `create_store` read the role again
  (`EffectiveRole.at_least?/3`) and never send `secret` for them: a save
  keeps the stored mark, a new store is not secret, and a posted value
  that differs is ignored and logged. The resource's policy
  (`Alternera.Pipelines.StoreConfig.ChangesSecret`) refuses the same change.

  The settings form also picks the store's `kind` (Local / Synchronized /
  Persistent), for a synchronized store its `on_unavailable` (Fail / Keep
  locally) and for a persistent one its `when_full` (Refuse / Evict), as
  segmented controls whose buttons set the form's hidden fields
  (`set_config_choice`). A persistent store also has `reads` and
  `during_outage`, each a list of radio buttons with a line of what it means,
  and its `read_cache_ms` as a number (0..60000) while it is read from the
  database. A store that is too large for a copy on each instance
  (`Store.Copies.fits?/2`) says so, and is not offered what needs one. Synchronized and Keep locally need the
  `synchronized_store` licence, Persistent and Evict the
  `persistent_store` licence: without one its options show disabled with
  a notice, and a store that already has a licensed kind can still be set
  back to Local, which the resource's policy allows.

  New store (tenant admins and developers) creates a StoreConfig row by name, with
  the same settings fields and the same Kind control (`kind_fields/1`,
  whose buttons post `form` so `set_config_choice` sets the right form),
  before anything writes to the store, so a store is made with its kind
  rather than changed to it, which clears it; a name
  that already has a row is refused rather than overwritten, and the new
  store opens with no entries.

  The parent passes `tenant_id`, `current_user` and `write_access` (the
  `PipelineWriteAccess.check/2` result it computed for the same user and
  tenant), and the header picker's `environment_picker` and
  `current_environment_id`: the tab shows the entries of the environment
  the picker names (`Store.Scope.environment/2`), the default
  environment's for none or no picker. A store's settings are the
  tenant's, the same in every environment. The lists load when the
  component first renders and when the tenant or the environment changes; the Refresh button and every write reload them, a
  parent re-render does not. Writes are checked in every `handle_event`
  with `AlterneraWeb.PipelineWriteAccess` (tenant admin, developer or
  licensed super admin), and the StoreConfig writes also carry the user as the
  actor for the resource's policies. Private stores of cache containers
  are listed read-only with their counters, each under its pipeline's name
  (one read of the tenant's pipelines by id, as the user, for all rows)
  linked to the pipeline's flow (`FlowComponents.flow_path/3`, as a Workbench
  tab), the version after it and the id as the
  tooltip. A pipeline deleted since shows the name its versions last
  recorded (`Pipelines.DeletedNames.last_names/2`) with "(deleted)" and no
  link; one with neither shows its id.
  """
  use AlterneraWeb, :live_component

  # A component's own flash reaches the page only with a redirect, so its
  # outcomes are toasts (which also set the flash).
  import AlterneraWeb.NotificationHelpers, only: [notify_success: 2, notify_error: 2]

  require Logger

  require Ash.Query

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Readable
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.StoreConfig
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  @keys_page 50
  @config_fields ~w(default_ttl_seconds max_entries max_value_bytes max_bytes secret description kind on_unavailable when_full reads during_outage read_cache_ms)
  # The choices of the settings form's segmented controls, by form field:
  # each posted string maps to its atom here, so user input never reaches
  # `String.to_atom/1`. The first of each is the attribute's default, which
  # needs no licence.
  @choices %{
    "kind" => [{"local", :local}, {"synchronized", :synchronized}, {"persistent", :persistent}],
    "on_unavailable" => [{"fail", :fail}, {"local", :local}],
    "when_full" => [{"refuse", :refuse}, {"evict", :evict}],
    "reads" => [{"memory", :memory}, {"database", :database}],
    "during_outage" => [
      {"read_only", :read_only},
      {"refuse", :refuse},
      {"read_write", :read_write}
    ]
  }
  # The licence each non-default choice needs.
  @choice_licences %{
    {"kind", :synchronized} => :synchronized_store,
    {"kind", :persistent} => :persistent_store,
    {"on_unavailable", :local} => :synchronized_store,
    {"when_full", :evict} => :persistent_store
  }
  @read_cache_ms_max 60_000
  # What New store starts with: a local store, and the defaults of the
  # choices that only show for another kind.
  @new_store_defaults %{
    "secret" => "false",
    "kind" => "local",
    "on_unavailable" => "fail",
    "when_full" => "refuse",
    "reads" => "memory",
    "during_outage" => "read_only",
    "read_cache_ms" => "1000"
  }
  # Form ids prefix their inputs' DOM ids, which would otherwise be the
  # bare `lookup_key` / `config_max_entries` on a page full of forms.
  @lookup_form_id "pipelines-store-lookup"
  @config_form_id "pipelines-store-config"
  @new_form_id "pipelines-store-new"
  @name_rule "Name must be 1–64 letters, digits, underscore, dot or hyphen"
  @empty_stats %{
    entries: 0,
    bytes: 0,
    disk_bytes: 0,
    evictions: 0,
    hits: 0,
    misses: 0,
    bypasses: 0
  }

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:store_key, :unset)
     |> assign(:write_access, :unset)
     |> assign(:can_mark_secret, false)
     |> assign(:instance_id, InstanceIdentity.id())
     |> assign(:tenant_stats, @empty_stats)
     |> assign(:stores, [])
     |> assign(:private_stores, [])
     |> close_new_store()
     |> reset_selection()}
  end

  @impl true
  def update(assigns, socket) do
    environment = picked_environment(assigns)
    store_key = Scope.environment(assigns.tenant_id, environment && environment.id)
    tenant_changed? = store_key != socket.assigns.store_key
    access = assigns.write_access
    role_stale? = tenant_changed? or access != socket.assigns.write_access

    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> then(fn socket ->
        if role_stale? do
          assign(
            socket,
            :can_mark_secret,
            may_mark_secret?(access, assigns.current_user, assigns.tenant_id)
          )
        else
          socket
        end
      end)
      |> assign(:write_access, access)
      |> assign(:can_write, PipelineWriteAccess.granted?(access))
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:store_key, store_key)
      |> assign(:environment, environment)
      |> assign(:environment_picker, Map.get(assigns, :environment_picker))
      |> assign(:return_to, Map.get(assigns, :return_to))
      |> assign(:synchronized_licensed, feature?(:synchronized_store))
      |> assign(:persistent_licensed, feature?(:persistent_store))
      |> then(&assign(&1, :licences, licences(&1.assigns)))

    socket =
      if tenant_changed?,
        do: socket |> close_new_store() |> reset_selection() |> load(),
        else: socket

    {:ok, socket}
  end

  # The environment the header picker names, `%{id, name, color}`; nil for
  # the default environment, no choice or no picker.
  defp picked_environment(assigns) do
    case {Map.get(assigns, :environment_picker), Map.get(assigns, :current_environment_id)} do
      {%{environments: environments}, id} when is_binary(id) ->
        Enum.find(environments, &(&1.id == id))

      _none ->
        nil
    end
  end

  defp reset_selection(socket) do
    socket
    |> assign(:selected, nil)
    |> assign(:lookup, nil)
    |> assign(:lookup_form, lookup_form(""))
    |> assign(:config_form, nil)
    |> assign(:config_error, nil)
    |> assign(:too_large, nil)
    |> assign(:keys, [])
    |> assign(:keys_next, nil)
    |> assign(:keys_after, 0)
  end

  defp lookup_form(key), do: to_form(%{"key" => key}, as: :lookup, id: @lookup_form_id)
  defp config_form(params), do: to_form(params, as: :config, id: @config_form_id)
  # Fields the current kind hides are not posted; their defaults stay so
  # that picking that kind later, after a change or a refused submit, shows
  # them filled in.
  defp new_form(params),
    do: to_form(Map.merge(@new_store_defaults, params), as: :new_store, id: @new_form_id)

  defp close_new_store(socket) do
    socket
    |> assign(:new_form, nil)
    |> assign(:new_error, nil)
  end

  # -- events ---------------------------------------------------------------

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> load() |> reload_selected()}
  end

  def handle_event("select_store", %{"name" => name}, socket) do
    if Store.valid_name?(name) do
      {:noreply, socket |> assign(:selected, name) |> open_store()}
    else
      Logger.warning("StoresTab select_store ignored an invalid name #{inspect(name)}")
      {:noreply, socket}
    end
  end

  def handle_event("close_store", _params, socket) do
    {:noreply,
     socket
     |> assign(:selected, nil)
     |> assign(:lookup, nil)
     |> assign(:config_form, nil)
     |> assign(:config_error, nil)}
  end

  def handle_event("keys_next", _params, %{assigns: %{keys_next: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("keys_next", _params, socket) do
    {:noreply, socket |> assign(:keys_after, socket.assigns.keys_next) |> load_keys()}
  end

  def handle_event("keys_first", _params, socket) do
    {:noreply, socket |> assign(:keys_after, 0) |> load_keys()}
  end

  def handle_event("lookup", %{"lookup" => %{"key" => key}}, socket) do
    %{store_key: store_key, selected: name} = socket.assigns
    form = lookup_form(key)

    if is_binary(name) and is_binary(key) and key != "" do
      {:noreply,
       socket |> assign(:lookup_form, form) |> assign(:lookup, lookup(store_key, name, key))}
    else
      {:noreply, socket |> assign(:lookup_form, form) |> assign(:lookup, nil)}
    end
  end

  def handle_event("delete_key", %{"key" => key}, socket) do
    with_write(socket, "delete a store entry", fn socket ->
      %{tenant_id: tenant_id, store_key: store_key, selected: name} = socket.assigns

      case Store.delete(store_key, {:named, name}, key) do
        {:ok, deleted?} ->
          message = if deleted?, do: "Deleted #{key}", else: "#{key} was already gone"

          socket
          |> notify_success(message)
          |> drop_lookup_of(key)
          |> load()
          |> load_keys()

        {:error, reason} ->
          Logger.error(
            "StoresTab could not delete key #{inspect(key)} of store #{name} in tenant " <>
              "#{tenant_id}: #{inspect(reason)}"
          )

          notify_error(socket, "Could not delete the key: #{reason}")
      end
    end)
  end

  def handle_event("clear_store", %{"name" => name}, socket) do
    with_write(socket, "clear a store", fn socket ->
      %{tenant_id: tenant_id, store_key: store_key} = socket.assigns

      if Store.valid_name?(name) do
        case Store.clear(store_key, {:named, name}) do
          {:ok, count} ->
            socket
            |> notify_success(
              "Cleared #{name}: #{count} entries removed#{on_instance(store_config(socket, name))}"
            )
            |> assign(:lookup, nil)
            |> assign(:keys_after, 0)
            |> load()
            |> reload_selected()

          {:error, reason} ->
            Logger.error(
              "StoresTab could not clear store #{name} in tenant #{tenant_id}: #{inspect(reason)}"
            )

            notify_error(socket, "Could not clear #{name}: #{reason}")
        end
      else
        Logger.warning("StoresTab clear_store ignored an invalid name #{inspect(name)}")
        socket
      end
    end)
  end

  def handle_event("new_store", _params, socket) do
    with_write(socket, "create a store", fn socket ->
      socket
      |> assign(:new_form, new_form(@new_store_defaults))
      |> assign(:new_error, nil)
    end)
  end

  def handle_event("cancel_new_store", _params, socket) do
    {:noreply, close_new_store(socket)}
  end

  def handle_event("validate_new_store", %{"new_store" => params}, socket) do
    if socket.assigns.new_form do
      {:noreply, assign(socket, :new_form, new_form(params))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("create_store", %{"new_store" => params}, socket) do
    with_write(socket, "create a store", fn socket ->
      create_store(socket, params)
    end)
  end

  def handle_event("validate_config", %{"config" => params}, socket) do
    # What the current kind hides is not posted, and is there when it shows again.
    held = if form = socket.assigns.config_form, do: form.params, else: %{}
    {:noreply, assign(socket, :config_form, config_form(Map.merge(held, params)))}
  end

  # A segmented control's button: sets one hidden field of the settings
  # form, keeping what the other fields hold. A non-default choice needs
  # the licence; its button is disabled without it, and this refuses it too.
  # The choice travels as `choice`, not `value`: a clicked button sends its
  # own (empty) `value` property under that name, over `phx-value-value`.
  def handle_event("set_config_choice", %{"field" => field, "choice" => value} = params, socket) do
    {form_key, error_key, build} =
      case params["form"] do
        "new" -> {:new_form, :new_error, &new_form/1}
        _config -> {:config_form, :config_error, &config_form/1}
      end

    with %Phoenix.HTML.Form{params: form_params} <- socket.assigns[form_key],
         {:ok, choice} <- parse_choice(field, value),
         :ok <- choice_allowed(field, choice, licences(socket.assigns)) do
      {:noreply,
       socket
       |> assign(form_key, build.(Map.put(form_params, field, value)))
       |> assign(error_key, nil)}
    else
      nil ->
        {:noreply, socket}

      {:error, message} ->
        Logger.warning("StoresTab refused #{field}=#{inspect(value)}: #{message}")
        {:noreply, assign(socket, error_key, message)}
    end
  end

  def handle_event("save_config", %{"config" => params}, socket) do
    with_write(socket, "change a store's settings", fn socket ->
      save_config(socket, params)
    end)
  end

  def handle_event(event, params, socket) do
    Logger.warning("StoresTab ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # Every write runs only for a tenant admin or a developer, whatever the
  # tab showed.
  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("StoresTab #{action}", user, tenant_id, access)
      {:noreply, notify_error(socket, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp save_config(socket, params) do
    %{tenant_id: tenant_id, selected: name, current_user: user} = socket.assigns

    case config_attrs(params) do
      {:ok, attrs} ->
        opts = [actor: user, tenant: tenant_id]
        mark? = may_mark_secret?(socket)

        result =
          case StoreConfig.get_by_name(tenant_id, name, opts) do
            {:ok, nil} ->
              attrs = own_secret(attrs, mark?, false, params, socket, name)
              StoreConfig.upsert(tenant_id, name, attrs, opts)

            {:ok, config} ->
              attrs = own_secret(attrs, mark?, config.secret == true, params, socket, name)
              StoreConfig.update(config, attrs, opts)

            {:error, error} ->
              {:error, error}
          end

        case result do
          {:ok, _config} ->
            socket
            |> notify_success("Settings of #{name} saved")
            |> assign(:config_error, nil)
            |> load()
            |> reload_selected()

          {:error, error} ->
            Logger.error(
              "StoresTab could not save the settings of store #{name} in tenant " <>
                "#{tenant_id}: #{inspect(error)}"
            )

            socket
            |> assign(:config_form, config_form(params))
            |> assign(:config_error, Alternera.ErrorMessage.human(error))
        end

      {:error, message} ->
        Logger.warning("StoresTab refused the settings of store #{name}: #{message}")

        socket
        |> assign(:config_form, config_form(params))
        |> assign(:config_error, message)
    end
  end

  defp create_store(socket, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    name = String.trim(params["name"] || "")
    opts = [actor: user, tenant: tenant_id]

    result =
      with {:name, true} <- {:name, Store.valid_name?(name)},
           {:ok, attrs} <- config_attrs(params),
           {:ok, nil} <- StoreConfig.get_by_name(tenant_id, name, opts) do
        attrs =
          attrs
          |> own_secret(may_mark_secret?(socket), false, params, socket, name)
          |> Map.put_new(:secret, false)

        StoreConfig.create(Map.merge(attrs, %{tenant_id: tenant_id, name: name}), opts)
      else
        {:name, false} -> {:refused, @name_rule}
        {:error, message} when is_binary(message) -> {:refused, message}
        {:ok, _existing} -> {:refused, "A store named #{name} already exists"}
        {:error, error} -> {:error, error}
      end

    case result do
      {:ok, _config} ->
        socket
        |> notify_success("Created store #{name}")
        |> close_new_store()
        |> load()
        |> assign(:selected, name)
        |> open_store()

      {:refused, message} ->
        Logger.warning(
          "StoresTab refused to create store #{inspect(name)} in tenant #{tenant_id}: #{message}"
        )

        socket
        |> assign(:new_form, new_form(params))
        |> assign(:new_error, message)

      {:error, error} ->
        Logger.error(
          "StoresTab could not create store #{inspect(name)} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        socket
        |> assign(:new_form, new_form(params))
        |> assign(:new_error, Alternera.ErrorMessage.human(error))
    end
  end

  # The Secret mark is a tenant admin's. The role is read at the event:
  # the assign says what the form offered when the tab last loaded, and a
  # page opened before a demotion is still connected until it reloads.
  defp may_mark_secret?(socket) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns
    may_mark_secret?(access, user, tenant_id)
  end

  defp may_mark_secret?(access, user, tenant_id) do
    PipelineWriteAccess.granted?(access) and
      EffectiveRole.at_least?(user, tenant_id, :tenant_admin)
  end

  # What a writer below tenant admin sends: never `secret`, so an update
  # keeps the stored mark. A posted value that differs from `stored` did
  # not come from the form, whose checkbox is disabled for them.
  defp own_secret(attrs, true, _stored, _params, _socket, _name), do: attrs

  defp own_secret(attrs, false, stored, params, socket, name) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    kept = to_string(stored)

    case Map.fetch(params, "secret") do
      {:ok, posted} when posted != kept ->
        Logger.warning(
          "StoresTab ignored secret=#{inspect(posted)} for store #{inspect(name)} in tenant " <>
            "#{tenant_id} from user #{inspect(user && user.id)}: only a tenant admin " <>
            "changes a store's Secret mark (stored: #{stored})"
        )

      _same_or_absent ->
        :ok
    end

    Map.delete(attrs, :secret)
  end

  # Blank numbers are nil (the tenant default); anything else must be a
  # whole number, which the resource then range-checks.
  defp config_attrs(params) do
    Enum.reduce_while(
      ~w(default_ttl_seconds max_entries max_value_bytes max_bytes),
      {:ok, %{}},
      fn
        field, {:ok, acc} ->
          case parse_number(params[field]) do
            {:ok, value} -> {:cont, {:ok, Map.put(acc, String.to_existing_atom(field), value)}}
            :error -> {:halt, {:error, "#{label(field)} must be a whole number or empty"}}
          end
      end
    )
    |> case do
      {:ok, attrs} ->
        description =
          case String.trim(params["description"] || "") do
            "" -> nil
            text -> text
          end

        attrs = Map.merge(attrs, %{secret: params["secret"] == "true", description: description})

        with {:ok, attrs} <- put_choices(attrs, params) do
          put_read_cache_ms(attrs, params)
        end

      error ->
        error
    end
  end

  # The `@choices`, when the form posts them; a
  # value outside the choices is refused.
  defp put_choices(attrs, params) do
    Enum.reduce_while(Map.keys(@choices), {:ok, attrs}, fn field, {:ok, acc} ->
      case Map.fetch(params, field) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          case parse_choice(field, value) do
            {:ok, choice} -> {:cont, {:ok, Map.put(acc, String.to_existing_atom(field), choice)}}
            {:error, message} -> {:halt, {:error, message}}
          end
      end
    end)
  end

  # Posted only while the form shows a persistent store; absent, the
  # stored value stays. Blank is the attribute's default.
  defp put_read_cache_ms(attrs, %{"read_cache_ms" => value}) do
    case parse_number(value) do
      {:ok, nil} ->
        {:ok, Map.put(attrs, :read_cache_ms, 1_000)}

      {:ok, ms} when ms in 0..@read_cache_ms_max ->
        {:ok, Map.put(attrs, :read_cache_ms, ms)}

      _other ->
        {:error, "Read cache must be a whole number of milliseconds from 0 to 60000"}
    end
  end

  defp put_read_cache_ms(attrs, _params), do: {:ok, attrs}

  defp parse_choice(field, value) do
    with {:ok, choices} <- Map.fetch(@choices, field),
         {_string, atom} <- List.keyfind(choices, value, 0) do
      {:ok, atom}
    else
      _ -> {:error, "#{choice_label(field)} cannot be #{inspect(value)}"}
    end
  end

  # `licences` maps each licence to whether this install has it.
  defp choice_allowed(field, choice, licences) do
    case Map.fetch(@choice_licences, {field, choice}) do
      :error ->
        :ok

      {:ok, licence} ->
        if Map.get(licences, licence, false),
          do: :ok,
          else: {:error, licence_message(licence)}
    end
  end

  defp licence_message(:synchronized_store),
    do: "A synchronized store needs the synchronized store licence"

  defp licence_message(:persistent_store),
    do: "A persistent store needs the persistent store licence"

  defp licences(assigns) do
    %{
      synchronized_store: assigns.synchronized_licensed,
      persistent_store: assigns.persistent_licensed
    }
  end

  defp choice_label("kind"), do: "Kind"
  defp choice_label("on_unavailable"), do: "When the owner is unreachable"
  defp choice_label("when_full"), do: "When full"
  defp choice_label("reads"), do: "Reads"
  defp choice_label("during_outage"), do: "During a database outage"
  defp choice_label(_field), do: "This setting"

  defp feature?(feature), do: Alternera.Licensing.feature_enabled?(feature)

  defp parse_number(nil), do: {:ok, nil}

  defp parse_number(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        {:ok, nil}

      text ->
        case Integer.parse(text) do
          {int, ""} -> {:ok, int}
          _other -> :error
        end
    end
  end

  defp parse_number(_value), do: :error

  defp label("default_ttl_seconds"), do: "Default time to live"
  defp label("max_entries"), do: "Most entries"
  defp label("max_value_bytes"), do: "Largest value"
  defp label("max_bytes"), do: "Most memory"

  # -- loading --------------------------------------------------------------

  defp load(%{assigns: %{tenant_id: nil}} = socket) do
    socket
    |> assign(:tenant_stats, @empty_stats)
    |> assign(:stores, [])
    |> assign(:private_stores, [])
  end

  defp load(socket) do
    %{tenant_id: tenant_id, store_key: store_key, current_user: user} = socket.assigns
    listed = Store.list_stores(store_key)
    configs = configs(tenant_id, user)

    named = for %{ref: {:named, name}, stats: stats} <- listed, into: %{}, do: {name, stats}

    stores =
      (Map.keys(named) ++ Map.keys(configs))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(fn name ->
        config = Map.get(configs, name)

        %{
          name: name,
          stats: Map.merge(@empty_stats, store_stats(store_key, name, named, config)),
          config: config
        }
      end)

    private =
      for %{ref: {:private, pipeline_id, version, container_id}, stats: stats} <- listed do
        %{
          pipeline_id: pipeline_id,
          version: version,
          container_id: container_id,
          stats: Map.merge(@empty_stats, stats)
        }
      end

    private = put_pipeline_names(private, tenant_id, user)

    socket
    |> assign(:tenant_stats, Map.merge(@empty_stats, Store.tenant_stats(store_key)))
    |> assign(:stores, stores)
    |> assign(:private_stores, private)
  end

  # Each cache container's pipeline, by name: `pipeline_name` is
  # `{:live, name}`, `{:deleted, name}` or nil (neither readable nor named
  # by a version). One read of the live pipelines, one of the versions of
  # the rest.
  defp put_pipeline_names([], _tenant_id, _user), do: []

  defp put_pipeline_names(private, tenant_id, user) do
    ids = private |> Enum.map(& &1.pipeline_id) |> Enum.uniq()
    live = live_pipeline_names(ids, tenant_id, user)
    deleted = DeletedNames.last_names(Enum.reject(ids, &Map.has_key?(live, &1)), tenant_id)

    Enum.map(private, fn store ->
      name =
        case {Map.fetch(live, store.pipeline_id), Map.fetch(deleted, store.pipeline_id)} do
          {{:ok, name}, _} -> {:live, name}
          {:error, {:ok, name}} -> {:deleted, name}
          {:error, :error} -> nil
        end

      Map.put(store, :pipeline_name, name)
    end)
  end

  defp live_pipeline_names(ids, tenant_id, user) do
    query =
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :name])

    case Ash.read(query, actor: user, tenant: tenant_id) do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "StoresTab could not read the pipelines of #{length(ids)} cache containers in " <>
            "tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # A synchronized or persistent store's counts are the cluster's, not
  # this instance's.
  defp store_stats(tenant_id, name, _named, %{kind: kind}) when kind != :local,
    do: Store.stats(tenant_id, {:named, name})

  defp store_stats(_tenant_id, name, named, _config), do: Map.get(named, name) || %{}

  defp configs(tenant_id, user) do
    case StoreConfig.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
      {:ok, rows} ->
        Map.new(rows, &{&1.name, &1})

      {:error, error} ->
        Logger.error(
          "StoresTab could not read the store settings of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp open_store(socket) do
    socket
    |> assign(:lookup, nil)
    |> assign(:lookup_form, lookup_form(""))
    |> assign(:config_error, nil)
    |> assign(:keys_after, 0)
    |> load_keys()
    |> assign_config_form()
  end

  # After a write or a refresh: the open store's keys and settings again.
  defp reload_selected(%{assigns: %{selected: nil}} = socket), do: socket

  defp reload_selected(socket) do
    socket
    |> load_keys()
    |> assign_config_form()
  end

  defp load_keys(%{assigns: %{selected: nil}} = socket), do: socket

  defp load_keys(socket) do
    %{store_key: store_key, selected: name, keys_after: from} = socket.assigns
    page = Store.list_keys(store_key, {:named, name}, limit: @keys_page, after: from)

    socket
    |> assign(:keys, page.keys)
    |> assign(:keys_next, page.next)
  end

  defp assign_config_form(socket) do
    config =
      Enum.find_value(socket.assigns.stores, &(&1.name == socket.assigns.selected && &1.config))

    params =
      Map.new(@config_fields, fn field ->
        value = config && Map.get(config, String.to_existing_atom(field))
        {field, shown(field, value)}
      end)

    socket
    |> assign(:config_form, config_form(params))
    |> assign(:too_large, too_large(config))
  end

  # A setting as its field shows it; a store without a row has the defaults.
  defp shown("secret", value), do: to_string(value == true)
  defp shown(field, nil), do: Map.get(@new_store_defaults, field, "")
  defp shown(_field, value), do: to_string(value)

  # Why the store cannot be held in memory, or nil.
  defp too_large(%{kind: :persistent} = config) do
    # The size is asked for only when there is no copy to tell.
    case Copies.status(config.tenant_id, config.name) do
      %{state: :ready} -> nil
      _no_copy -> why_not(Copies.fits?(config.tenant_id, config.name))
    end
  end

  defp too_large(_config), do: nil

  defp why_not(:ok), do: nil
  defp why_not({:error, why}), do: why

  defp lookup(store_key, name, key) do
    ref = {:named, name}
    secret? = Limits.secret?(store_key, ref)

    case Store.lookup(store_key, ref, key) do
      {:ok, entry} ->
        %{
          key: key,
          found: true,
          secret: secret?,
          kind: entry.kind,
          bytes: entry.bytes,
          age_s: entry.age_s
        }
        |> Map.merge(if(secret?, do: %{json: nil}, else: preview(entry)))

      :miss ->
        %{key: key, found: false}

      {:error, reason} ->
        Logger.warning(
          "StoresTab lookup of #{inspect(key)} in store #{name} of #{store_key} " <>
            "failed: #{inspect(reason)}"
        )

        %{key: key, found: false, error: to_string(reason)}
    end
  end

  # The JSON shown, cut at `@preview_bytes` (on a character boundary): a
  # cached response or a cache container's entry may hold a body of
  # megabytes, which the page should not carry whole.
  @preview_bytes 64 * 1024

  defp preview(entry) do
    json = pretty(entry)

    if byte_size(json) > @preview_bytes,
      do: %{json: String.byte_slice(json, 0, @preview_bytes), json_bytes: byte_size(json)},
      else: %{json: json, json_bytes: nil}
  end

  # Shown as the plain data a Store step reads (`Store.Readable.json/2`): a
  # cache container's replayed edits as lists, a cached response with its
  # status and headers, and its body as text, its size when it is kept in a
  # file or is not UTF-8.
  defp pretty(%{kind: kind, value: value}) do
    case Jason.encode(Readable.json(kind, value), pretty: true) do
      {:ok, json} ->
        json

      {:error, error} ->
        Logger.warning("StoresTab could not show a store value as JSON: #{inspect(error)}")
        inspect(value, pretty: true, limit: 200)
    end
  end

  defp drop_lookup_of(%{assigns: %{lookup: %{key: key}}} = socket, key),
    do: assign(socket, :lookup, nil)

  defp drop_lookup_of(socket, _key), do: socket

  # -- view helpers ---------------------------------------------------------

  @doc "The DOM id suffix of a store name (names may hold dots)."
  @spec dom_key(String.t()) :: String.t()
  def dom_key(name), do: Base.encode16(name, case: :lower)

  defp bytes(n), do: FormatHelpers.format_bytes(n)

  defp settings_summary(nil), do: "tenant defaults"

  defp settings_summary(config) do
    parts =
      [
        config.default_ttl_seconds && ttl_text(config.default_ttl_seconds),
        config.max_entries && "#{format_integer(config.max_entries)} entries",
        config.max_value_bytes && "values up to #{bytes(config.max_value_bytes)}",
        config.max_bytes && "#{bytes(config.max_bytes)} in all"
      ]
      |> Enum.reject(&(&1 in [nil, false]))

    if parts == [], do: "tenant defaults", else: Enum.join(parts, " · ")
  end

  defp ttl_text(0), do: "never expires"
  defp ttl_text(seconds), do: "TTL #{format_integer(seconds)} s"

  defp ttl_left(nil), do: "never"
  defp ttl_left(seconds), do: "#{format_integer(seconds)} s"

  defp selected_store(stores, name), do: Enum.find(stores, &(&1.name == name))

  # The Kind control with what follows from it (When the owner is
  # unreachable, When full, Read cache) and the licence notice, shared by the
  # settings form (`which` "config") and New store ("new"). The segmented
  # buttons post `form` with the choice, so `set_config_choice` knows which
  # form's hidden field to set.
  attr :form, Phoenix.HTML.Form, required: true
  attr :prefix, :string, required: true
  attr :which, :string, required: true
  attr :licences, :map, required: true
  attr :synchronized_licensed, :boolean, required: true
  attr :persistent_licensed, :boolean, required: true
  attr :too_large, :string, default: nil
  attr :myself, :any, required: true

  defp kind_fields(assigns) do
    ~H"""
    <%!-- The segmented buttons set these hidden fields. --%>
    <input
      type="hidden"
      id={@form[:kind].id}
      name={@form[:kind].name}
      value={@form[:kind].value}
    />
    <input
      type="hidden"
      id={@form[:on_unavailable].id}
      name={@form[:on_unavailable].name}
      value={@form[:on_unavailable].value}
    />
    <input
      type="hidden"
      id={@form[:when_full].id}
      name={@form[:when_full].name}
      value={@form[:when_full].value}
    />
    <div id={"#{@prefix}-kind-field"}>
      <div
        id={"#{@prefix}-kind-label"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        Kind
      </div>
      <div
        id={"#{@prefix}-kind"}
        role="radiogroup"
        aria-labelledby={"#{@prefix}-kind-label"}
        class="alternera-segmented"
      >
        <button
          :for={
            {value, text} <- [
              {"local", "Local"},
              {"synchronized", "Synchronized"},
              {"persistent", "Persistent"}
            ]
          }
          type="button"
          id={"#{@prefix}-kind-#{value}"}
          role="radio"
          aria-checked={to_string(@form[:kind].value == value)}
          disabled={choice_disabled?("kind", value, @licences)}
          phx-click="set_config_choice"
          phx-value-form={@which}
          phx-value-field="kind"
          phx-value-choice={value}
          phx-target={@myself}
          class="alternera-segment px-3"
        >
          {text}
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        <%= case @form[:kind].value do %>
          <% "synchronized" -> %>
            One value per key across the cluster: each key has one owner instance, and every instance reads and writes it there.
          <% "persistent" -> %>
            Entries are kept in the database, shared by every instance and kept through restarts. Each write is a database query, so it suits state that must survive a restart more than a hot per-request counter.
          <% _local -> %>
            Each proxy instance keeps its own entries.
        <% end %>
      </p>
    </div>
    <div
      :if={@form[:kind].value == "synchronized"}
      id={"#{@prefix}-on-unavailable-field"}
    >
      <div
        id={"#{@prefix}-on-unavailable-label"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        When the owner is unreachable
      </div>
      <div
        id={"#{@prefix}-on-unavailable"}
        role="radiogroup"
        aria-labelledby={"#{@prefix}-on-unavailable-label"}
        class="alternera-segmented"
      >
        <button
          :for={{value, text} <- [{"fail", "Fail"}, {"local", "Keep locally"}]}
          type="button"
          id={"#{@prefix}-on-unavailable-#{value}"}
          role="radio"
          aria-checked={to_string(@form[:on_unavailable].value == value)}
          disabled={choice_disabled?("on_unavailable", value, @licences)}
          phx-click="set_config_choice"
          phx-value-form={@which}
          phx-value-field="on_unavailable"
          phx-value-choice={value}
          phx-target={@myself}
          class="alternera-segment px-3"
        >
          {text}
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        <%= if @form[:on_unavailable].value == "local" do %>
          This instance keeps the key itself until the owner is back, so counts and seen-lists are per instance meanwhile.
        <% else %>
          The step fails with store_unavailable.
        <% end %>
      </p>
    </div>
    <div :if={@form[:kind].value == "persistent"} class="space-y-4 py-1">
      <.callout
        :if={@too_large}
        id={"#{@prefix}-too-large"}
        kind={:warning}
        size={:sm}
      >
        <:title>Too large to hold in memory</:title>
        This store is read from the database, and refuses reads and writes while the database is away: {@too_large}.
      </.callout>
      <.choices
        id={"#{@prefix}-reads"}
        field={@form[:reads]}
        label="Reads"
        disabled={if @too_large, do: ["memory"], else: []}
      >
        <:choice value="memory" name="From memory">
          no database call. Every instance holds the whole store, and sees a change made on another one within moments, at most 30 seconds
        </:choice>
        <:choice value="database" name="From the database">
          each read asks the database, or a copy no older than Read cache. Set that to 0 when a read must never be old
        </:choice>
        <:note>Writes and counters always go through the database while it is there.</:note>
      </.choices>
      <.choices
        id={"#{@prefix}-during-outage"}
        field={@form[:during_outage]}
        label="During a database outage"
        disabled={if @too_large, do: ["read_only", "read_write"], else: []}
      >
        <:choice value="refuse" name="Refuse reads and writes">
          steps that use this store fail. For when an old value is worse than none
        </:choice>
        <:choice value="read_only" name="Read only">
          pipelines can read this store. Steps that write to it fail until the database is back
        </:choice>
        <:choice value="read_write" name="Read and write">
          writes are kept in memory and stored when the database is back. Not for payments or locks: two instances can both write the same key
        </:choice>
        <:note :if={not DatabaseOfflineMode.enabled?()}>
          <span id={"#{@prefix}-offline-mode-off"}>
            The store refuses, whatever is chosen here, until a system admin turns on Offline mode.
          </span>
        </:note>
      </.choices>
    </div>
    <div
      :if={@form[:kind].value == "persistent"}
      id={"#{@prefix}-persistent-fields"}
      class="grid grid-cols-1 md:grid-cols-2 gap-x-4"
    >
      <div id={"#{@prefix}-when-full-field"}>
        <div
          id={"#{@prefix}-when-full-label"}
          class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
        >
          When full
        </div>
        <div
          id={"#{@prefix}-when-full"}
          role="radiogroup"
          aria-labelledby={"#{@prefix}-when-full-label"}
          class="alternera-segmented"
        >
          <button
            :for={{value, text} <- [{"refuse", "Refuse"}, {"evict", "Evict"}]}
            type="button"
            id={"#{@prefix}-when-full-#{value}"}
            role="radio"
            aria-checked={to_string(@form[:when_full].value == value)}
            disabled={choice_disabled?("when_full", value, @licences)}
            phx-click="set_config_choice"
            phx-value-form={@which}
            phx-value-field="when_full"
            phx-value-choice={value}
            phx-target={@myself}
            class="alternera-segment px-3"
          >
            {text}
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
          <%= if @form[:when_full].value == "evict" do %>
            A new key removes the entries that expire soonest, then the oldest, to make room.
          <% else %>
            A new key fails with store_full; keys already there can still be written.
          <% end %>
        </p>
      </div>
      <div :if={@form[:reads].value == "database"} class="mb-2">
        <label
          for={@form[:read_cache_ms].id}
          class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
        >Read cache (ms)</label>
        <input
          type="number"
          id={@form[:read_cache_ms].id}
          name={@form[:read_cache_ms].name}
          value={@form[:read_cache_ms].value}
          min="0"
          max="60000"
          class="alternera-input w-full"
        />
        <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
          How long an instance may answer a read with what it read last; 0 always asks the database.
        </p>
      </div>
    </div>
    <.callout
      :if={not @synchronized_licensed or not @persistent_licensed}
      id={"#{@prefix}-unlicensed"}
      kind={:info}
      size={:sm}
    >
      <span
        :if={not @synchronized_licensed}
        id={"#{@prefix}-synchronized-unlicensed"}
      >
        A synchronized store needs the synchronized store licence.
      </span>
      <span
        :if={not @persistent_licensed}
        id={"#{@prefix}-persistent-unlicensed"}
      >
        A persistent store needs the persistent store licence.
      </span>
      <span :if={@which == "config"}>A store of either kind can still be set back to Local.</span>
    </.callout>
    """
  end

  # One of a few, each with a line of what it means.
  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :disabled, :list, default: []

  slot :choice, required: true do
    attr :value, :string, required: true
    attr :name, :string, required: true
  end

  slot :note

  defp choices(assigns) do
    ~H"""
    <div id={@id} role="radiogroup" aria-labelledby={"#{@id}-label"}>
      <div id={"#{@id}-label"} class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
      </div>
      <div class="space-y-1.5">
        <label
          :for={choice <- @choice}
          class={[
            "flex items-start gap-2",
            if(choice.value in @disabled, do: "opacity-60", else: "cursor-pointer")
          ]}
        >
          <input
            type="radio"
            id={"#{@id}-#{choice.value}"}
            name={@field.name}
            value={choice.value}
            checked={@field.value == choice.value}
            disabled={choice.value in @disabled}
            class="alternera-radio mt-0.5 shrink-0"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">
            <span class="font-medium">{choice.name}</span> — {render_slot(choice)}
          </span>
        </label>
      </div>
      <p :for={note <- @note} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {render_slot(note)}
      </p>
    </div>
    """
  end

  # Whether a segmented option is offered: the default always, the others
  # only under their licence.
  defp choice_disabled?(field, value, licences) do
    {:ok, choice} = parse_choice(field, value)
    choice_allowed(field, choice, licences) != :ok
  end

  defp synchronized?(%{kind: :synchronized}), do: true
  defp synchronized?(_config), do: false

  defp persistent?(%{kind: :persistent}), do: true
  defp persistent?(_config), do: false

  # Where a store's entries are, said after what is done to them: a local
  # store's are this instance's; a synchronized or persistent store has one
  # value per key for every instance, and clearing it reaches them all.
  defp on_instance(config) do
    if synchronized?(config) or persistent?(config), do: "", else: " on this instance"
  end

  defp store_config(socket, name) do
    case Enum.find(socket.assigns.stores, &(&1.name == name)) do
      %{config: config} -> config
      nil -> nil
    end
  end
end
