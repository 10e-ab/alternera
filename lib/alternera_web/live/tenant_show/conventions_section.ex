defmodule AlterneraWeb.TenantShow.ConventionsSection do
  @moduledoc """
  The tenant page's **Conventions** page, in its Assistant group: the tenant's rules for names
  and descriptions (`Alternera.Pipelines.Convention`), which
  `Alternera.Pipelines.Conventions` checks on every save, whoever
  saves.

  A table lists the rules in their order (position, then creation), each
  with what it applies to, the rule, its severity, its message and example,
  and the bytes the assistant reads for it when it writes a value the rule
  is about (`Conventions.hint_rules/2`, or `Conventions.render/1` for the
  rule that a new pipeline needs its tests): the UI shows the size of
  everything that adds to the assistant's context.

  Tenant admins (and super admins with `:super_admin_bypass`) switch a rule
  on and off, add, edit and delete rules through a form in a modal; anyone
  else gets the table read-only. Every write acts as the current user, whose
  policies are the authorization, and every failure is logged. A refused
  save shows the resource's field errors under the fields.

  **Try a value** runs `Conventions.check/3` against the saved, enabled
  rules and shows what a save would answer.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.AlterneraEmptyState
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.Convention
  alias Alternera.Pipelines.Conventions

  @message_max 200

  @rule_kind_options [
    {"Matches a pattern", "pattern"},
    {"Is present", "required"},
    {"Is one of", "one_of"}
  ]

  @severity_options [{"Refuse", "refuse"}, {"Warn", "warn"}]

  @form_fields ~w(applies_to label_key rule_kind rule values severity message example enabled)a

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:rows, [])
     |> assign(:editing, nil)
     |> assign(:form_error, nil)
     |> assign(:message_max, @message_max)
     |> assign(:kind_options, kind_options())
     |> assign(:try_kind_options, try_kind_options())
     |> assign(:rule_kind_options, @rule_kind_options)
     |> assign(:severity_options, @severity_options)
     |> assign(:try_findings, nil)
     |> assign_form(blank_params(), [])
     |> assign(:try_form, to_form(%{"applies_to" => "pipeline_name"}, as: :try))}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)

    socket =
      if socket.assigns.tenant_id == tenant.id do
        socket
      else
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:can_edit?, can_edit?(current_user, assigns[:is_tenant_admin] == true))
        |> load()
      end

    {:ok, socket}
  end

  ## Events

  @impl true
  def handle_event("new", _params, socket) do
    guard_edit(socket, "new", fn ->
      {:noreply,
       socket
       |> assign(:editing, :new)
       |> assign(:form_error, nil)
       |> assign_form(blank_params(), [])}
    end)
  end

  def handle_event("edit", %{"id" => id}, socket) do
    guard_edit(socket, "edit", fn ->
      case find(socket, id) do
        nil ->
          Logger.warning(
            "[TenantShow.ConventionsSection] rule #{inspect(id)} to edit not found in tenant #{socket.assigns.tenant_id}"
          )

          notify_parent({:error, "That rule no longer exists"})
          {:noreply, load(socket)}

        convention ->
          {:noreply,
           socket
           |> assign(:editing, convention)
           |> assign(:form_error, nil)
           |> assign_form(params_of(convention), [])}
      end
    end)
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, socket |> assign(:editing, nil) |> assign(:form_error, nil)}
  end

  def handle_event("validate", %{"convention" => params}, socket) do
    {:noreply, assign_form(socket, params, [])}
  end

  def handle_event("save", %{"convention" => params}, socket) do
    guard_edit(socket, "save", fn -> save(socket, socket.assigns.editing, params) end)
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    guard_edit(socket, "toggle", fn ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      with %Convention{} = convention <- find(socket, id),
           {:ok, _updated} <-
             Convention.update_convention(convention, %{enabled: not convention.enabled},
               actor: user,
               tenant: tenant_id
             ) do
        # No toast: the switch shows it. Context counts the rules that are on.
        notify_parent(:switched)
        {:noreply, load(socket)}
      else
        nil ->
          Logger.warning(
            "[TenantShow.ConventionsSection] rule #{inspect(id)} to switch not found in tenant #{tenant_id}"
          )

          notify_parent({:error, "That rule no longer exists"})
          {:noreply, load(socket)}

        {:error, error} ->
          Logger.error(
            "[TenantShow.ConventionsSection] rule #{id} of tenant #{tenant_id} not switched for #{user.id}: #{inspect(error)}"
          )

          notify_parent({:error, "The rule was not switched: " <> ErrorMessage.human(error)})
          {:noreply, load(socket)}
      end
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    guard_edit(socket, "delete", fn ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      with %Convention{} = convention <- find(socket, id),
           :ok <-
             deleted(Convention.delete_convention(convention, actor: user, tenant: tenant_id)) do
        Logger.info(
          "[TenantShow.ConventionsSection] rule #{id} of tenant #{tenant_id} deleted by #{user.id}"
        )

        notify_parent({:success, "Rule deleted"})
        {:noreply, load(socket)}
      else
        nil ->
          Logger.warning(
            "[TenantShow.ConventionsSection] rule #{inspect(id)} to delete not found in tenant #{tenant_id}"
          )

          notify_parent({:error, "That rule no longer exists"})
          {:noreply, load(socket)}

        {:error, error} ->
          Logger.error(
            "[TenantShow.ConventionsSection] rule #{id} of tenant #{tenant_id} not deleted for #{user.id}: #{inspect(error)}"
          )

          notify_parent({:error, "The rule was not deleted: " <> ErrorMessage.human(error)})
          {:noreply, load(socket)}
      end
    end)
  end

  def handle_event("try", %{"try" => params}, socket) do
    kind = kind(params["applies_to"])

    findings =
      case kind do
        nil ->
          nil

        :pipeline_label ->
          label = String.trim(params["label_key"] || "")
          Conventions.check(kind, %{label => params["value"] || ""}, socket.assigns.tenant_id)

        kind ->
          Conventions.check(kind, params["value"] || "", socket.assigns.tenant_id)
      end

    {:noreply,
     socket
     |> assign(:try_form, to_form(params, as: :try))
     |> assign(:try_findings, findings)}
  end

  defp deleted(:ok), do: :ok
  defp deleted({:ok, _record}), do: :ok
  defp deleted({:error, error}), do: {:error, error}

  ## Loading

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    query = Ash.Query.sort(Convention, position: :asc, inserted_at: :asc)

    case Convention.list_conventions(actor: user, tenant: tenant_id, query: query) do
      {:ok, conventions} ->
        assign(socket, :rows, Enum.map(conventions, &row/1))

      {:error, error} ->
        Logger.error(
          "[TenantShow.ConventionsSection] conventions of tenant #{tenant_id} not read for #{user.id}: #{inspect(error)}"
        )

        notify_parent({:error, "The tenant's conventions could not be read"})
        assign(socket, :rows, [])
    end
  end

  # A rule as the table shows it, with the bytes the assistant reads for it.
  defp row(convention) do
    compiled = Conventions.compile(convention)

    %{
      convention: convention,
      subject: Conventions.subject(convention),
      model_bytes: model_bytes(compiled)
    }
  end

  # nil for a pattern that no longer compiles: `Conventions.compile/1` logged
  # it, and the checks leave it out, so the assistant reads nothing of it.
  defp model_bytes(nil), do: nil

  defp model_bytes(%{applies_to: :pipeline_needs_test} = rule),
    do: byte_size(Conventions.render(rule))

  defp model_bytes(rule),
    do: byte_size(Conventions.hint_rules([rule], [rule.applies_to]) || "")

  defp find(socket, id),
    do: Enum.find_value(socket.assigns.rows, &(&1.convention.id == id && &1.convention))

  ## Saving

  defp save(socket, editing, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = attrs(params)

    result =
      case editing do
        %Convention{} = convention ->
          Convention.update_convention(convention, attrs, actor: user, tenant: tenant_id)

        _new ->
          Convention.create_convention(Map.put(attrs, :tenant_id, tenant_id),
            actor: user,
            tenant: tenant_id
          )
      end

    case result do
      {:ok, convention} ->
        Logger.info(
          "[TenantShow.ConventionsSection] rule #{convention.id} of tenant #{tenant_id} saved by #{user.id}"
        )

        notify_parent({:success, "Rule saved"})

        {:noreply,
         socket
         |> assign(:editing, nil)
         |> assign(:form_error, nil)
         |> load()}

      {:error, error} ->
        Logger.error(
          "[TenantShow.ConventionsSection] rule of tenant #{tenant_id} not saved for #{user.id}: #{inspect(error)}"
        )

        {field_errors, other} = split_errors(error)

        {:noreply,
         socket
         |> assign(:form_error, other)
         |> assign_form(params, field_errors)}
    end
  end

  # The form's params as the resource's attributes: the fields a rule of its
  # kind does not take are cleared, so changing a pattern rule to "Is
  # present" drops its pattern, and the rule that a new pipeline needs its
  # tests is always `:required` and takes no example.
  defp attrs(params) do
    applies_to = kind(params["applies_to"])

    rule_kind =
      if applies_to == :pipeline_needs_test,
        do: :required,
        else: option(params["rule_kind"], [:pattern, :required, :one_of])

    %{
      applies_to: applies_to,
      rule_kind: rule_kind,
      rule: if(rule_kind == :pattern, do: params["rule"] || "", else: nil),
      values: if(rule_kind == :one_of, do: lines(params["values"]), else: []),
      label_key: if(applies_to == :pipeline_label, do: blank_nil(params["label_key"])),
      severity: option(params["severity"], [:refuse, :warn]),
      message: params["message"],
      example: if(applies_to != :pipeline_needs_test, do: blank_nil(params["example"])),
      enabled: params["enabled"] == "true"
    }
  end

  # Field errors for the form's fields, and one sentence for the rest (the
  # tenant's cap, a denial).
  defp split_errors(%Ash.Error.Invalid{errors: errors}) do
    {fields, rest} =
      Enum.reduce(errors, {[], []}, fn error, {fields, rest} ->
        case error_field(error) do
          nil -> {fields, [error | rest]}
          field -> {[{field, {ErrorMessage.field_message(error), []}} | fields], rest}
        end
      end)

    other =
      case Enum.reverse(rest) do
        [] -> nil
        rest -> Enum.map_join(rest, "; ", &ErrorMessage.human/1)
      end

    {Enum.reverse(fields), other}
  end

  defp split_errors(error), do: {[], ErrorMessage.human(error)}

  defp error_field(%{field: field}) when field in @form_fields, do: field
  defp error_field(%{fields: [field | _]}) when field in @form_fields, do: field
  defp error_field(_error), do: nil

  ## Forms

  defp assign_form(socket, params, errors) do
    socket
    |> assign(:form, to_form(params, as: :convention, errors: errors))
    |> assign(:form_kind, kind(params["applies_to"]))
    |> assign(:form_rule_kind, params["rule_kind"] || "pattern")
    |> assign(:message_length, String.length(params["message"] || ""))
  end

  defp blank_params do
    %{
      "applies_to" => "pipeline_name",
      "label_key" => "",
      "rule_kind" => "pattern",
      "rule" => "",
      "values" => "",
      "severity" => "refuse",
      "message" => "",
      "example" => "",
      "enabled" => "true"
    }
  end

  defp params_of(convention) do
    %{
      "applies_to" => Atom.to_string(convention.applies_to),
      "label_key" => convention.label_key || "",
      "rule_kind" => Atom.to_string(convention.rule_kind),
      "rule" => convention.rule || "",
      "values" => Enum.join(convention.values || [], "\n"),
      "severity" => Atom.to_string(convention.severity),
      "message" => convention.message || "",
      "example" => convention.example || "",
      "enabled" => to_string(convention.enabled)
    }
  end

  # The select's label for the rule that a new pipeline needs its tests says
  # what it asks: "New pipelines" alone would read as a value to check.
  defp kind_options do
    Enum.map(Conventions.kinds(), fn
      :pipeline_needs_test -> {"New pipelines need tests", "pipeline_needs_test"}
      kind -> {Conventions.kind_label(kind), Atom.to_string(kind)}
    end)
  end

  # `check/3` never reports the rule that a new pipeline needs its tests: it
  # is about a save, not a value.
  defp try_kind_options, do: Enum.reject(kind_options(), &(elem(&1, 1) == "pipeline_needs_test"))

  defp kind(value) when is_binary(value),
    do: Enum.find(Conventions.kinds(), &(Atom.to_string(&1) == value))

  defp kind(_value), do: nil

  defp option(value, allowed) when is_binary(value),
    do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp option(_value, _allowed), do: nil

  defp lines(nil), do: []

  defp lines(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp blank_nil(nil), do: nil

  defp blank_nil(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  ## Authorization

  defp can_edit?(user, tenant_admin?) do
    tenant_admin? or
      (user.is_super_admin == true and
         Alternera.Licensing.feature_enabled?(:super_admin_bypass))
  end

  defp guard_edit(socket, event, fun) do
    if socket.assigns.can_edit? do
      fun.()
    else
      Logger.warning(
        "[TenantShow.ConventionsSection] #{event} refused for user #{socket.assigns.current_user.id} " <>
          "in tenant #{socket.assigns.tenant_id}: not a tenant admin"
      )

      {:noreply, socket}
    end
  end

  defp notify_parent(msg), do: send(self(), {:conventions_section_notify, msg})

  ## Template helpers

  defp rule_text(%{applies_to: :pipeline_needs_test}), do: "Need tests"
  defp rule_text(%{rule_kind: :required}), do: "Is present"
  defp rule_text(%{rule_kind: :one_of, values: values}), do: "One of: " <> Enum.join(values, ", ")
  defp rule_text(%{rule_kind: :pattern}), do: nil

  defp severity_word(:refuse), do: "Refuse"
  defp severity_word(:warn), do: "Warn"

  # Orange and sky, not red and green: readable with red-green colour
  # blindness, and the word says it too.
  defp severity_color(:refuse), do: "orange"
  defp severity_color(:warn), do: "sky"
end
