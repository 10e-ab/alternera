defmodule AlterneraWeb.RequestLive.EditDialog do
  @moduledoc """
  Edit, in the title bar of a request's page: the request's particulars
  (`Intakes.Particulars`) in one dialog, the builder first. The builder is
  picked by who may build (a tenant admin or a developer) and is only read
  by anyone else; the type and the person who asked are shown and fixed.
  What is written at length stays edited on its own tab.

  The page holds the dialog as one map, nil while it is closed: `opened`
  (what the request said when it was opened, which `Particulars.save/4`
  checks against), `form`, `builders` (nil when the reader may not pick
  one) and `error`.
  """
  use AlterneraWeb, :html

  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Particulars
  alias Alternera.Intakes.Submissions
  alias AlterneraWeb.SafeParams

  @labels %{
    "assignee_id" => "The builder",
    "title" => "The name",
    "description" => "The purpose",
    "desired_date" => "The day it is wanted by",
    "priority" => "The priority"
  }
  @builds [:tenant_admin, :developer]
  # A type may hold another kind of answer under these keys: that one is
  # edited on its own tab, and never written from here.
  @answers %{"desired_date" => "date", "priority" => "single_choice"}

  @doc """
  The dialog's state for `request`. `picker` is the reader when they may
  pick the builder, else false or nil.
  """
  def open(request, members, picker) do
    opened = Particulars.read(request)

    %{
      opened: opened,
      form: to_form(typeable(opened), as: :request),
      builders: if(picker, do: builders(request, members, picker)),
      answers: Enum.filter(fields(request), &(@answers[&1["key"]] == &1["type"])),
      error: nil
    }
  end

  @doc """
  Who may be picked, `{label, id}` by name: the members who may build, the
  reader too when they may without being one (a super admin), and the
  builder the request has, marked when they no longer may.
  """
  def builders(request, members, picker) do
    may = for %{id: id, name: name, role: role} <- members, role in @builds, do: {name, id}
    may = put_new(may, picker.id, Submissions.user_name(picker))

    if request.assignee_id,
      do:
        put_new(
          may,
          request.assignee_id,
          "#{person_name(request.assignee, "Someone who left")} (may no longer build here)"
        ),
      else: may
  end

  defp put_new(people, id, name) do
    if List.keymember?(people, id, 1),
      do: people,
      else: Enum.sort_by([{name, id} | people], fn {name, _id} -> String.downcase(name) end)
  end

  @doc "The dialog with what is typed in it."
  def typed(editing, params) do
    # A field left alone in an earlier event was marked as unused, which
    # would hide what is wrong with it now.
    params = SafeParams.drop_unused_markers(params)
    %{editing | form: to_form(Map.merge(editing.form.params, params), as: :request)}
  end

  @doc "What the dialog asks to be saved, by `Particulars.keys/0`, or the field that cannot be."
  def wanted(%{form: %{params: params}} = editing, can_build) do
    answers = Enum.map(editing.answers, & &1["key"])
    keys = ["title", "description" | answers] ++ if(can_build, do: ["assignee_id"], else: [])
    wanted = Map.new(keys, &{&1, value(params[&1])})

    if wanted["title"], do: {:ok, wanted}, else: {:error, {:field, "title", "Give it a name."}}
  end

  @doc "The dialog after a field was refused."
  def refused(%{form: %{params: params}} = editing, {:field, key, message}) do
    errors = [{String.to_existing_atom(key), {message, []}}]
    %{editing | form: to_form(params, as: :request, errors: errors), error: nil}
  end

  @doc "The dialog after a failed save."
  def failed(editing, message), do: %{editing | error: "Not saved: " <> message}

  @doc """
  The dialog after someone else changed what it would write: it keeps what
  was typed, says what the request says now, and a second Save goes in
  over that.
  """
  def changed(editing, now) do
    lines =
      for {key, value} <- now,
          do:
            "#{@labels[key]} was changed to #{said(key, value, editing)} while you had this open."

    %{
      editing
      | opened: Map.merge(editing.opened, now),
        error: Enum.join(lines ++ ["Nothing was saved. Save again to use what you wrote."], " ")
    }
  end

  defp said(_key, nil, _editing), do: "nothing"

  defp said("assignee_id", id, editing) do
    case List.keyfind(editing.builders || [], id, 1) do
      {name, _id} -> name
      nil -> "someone else"
    end
  end

  defp said("desired_date", day, _editing), do: day(day)
  defp said(_key, value, _editing), do: "“#{value}”"

  defp typeable(opened), do: Map.new(opened, fn {key, value} -> {key, value || ""} end)

  defp value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp value(_value), do: nil

  attr :editing, :map, required: true
  attr :request, :map, required: true

  def dialog(assigns) do
    ~H"""
    <.alternera_modal
      id="request-edit-modal"
      title="Edit request"
      on_cancel="close_edit_request"
      size="lg"
    >
      <:body>
        <.form
          for={@editing.form}
          id="request-edit-form"
          class="space-y-4"
          phx-change="edit_request_typed"
          phx-submit="save_edit_request"
        >
          <.callout :if={@editing.error} id="request-edit-error" kind={:error}>
            {@editing.error}
          </.callout>
          <.input
            :if={@editing.builders}
            field={@editing.form[:assignee_id]}
            type="select"
            label="Builder"
            options={[{"Nobody yet", ""} | @editing.builders]}
            data-modal-autofocus
          />
          <.input
            field={@editing.form[:title]}
            label="Name"
            phx-debounce="300"
          />
          <.input
            field={@editing.form[:description]}
            type="textarea"
            rows="2"
            label="Purpose, in one sentence"
            placeholder="Say in one sentence what this request is for."
            phx-debounce="300"
          />
          <div :if={@editing.answers != []} class="grid gap-4 sm:grid-cols-2">
            <%= for field <- @editing.answers do %>
              <.input
                :if={field["key"] == "desired_date"}
                field={@editing.form[:desired_date]}
                type="date"
                label="Wanted by"
              />
              <.input
                :if={field["key"] == "priority"}
                field={@editing.form[:priority]}
                type="select"
                label="Priority"
                options={[{"Not set", ""} | priorities(field, @editing.opened["priority"])]}
              />
            <% end %>
          </div>
          <div id="request-edit-fixed">
            <.alternera_detail_list layout="grid">
              <:item :if={!@editing.builders} label="Builder">
                {person_name(@request.assignee, "Nobody yet")}
              </:item>
              <:item label="Type">{type_name(@request)}</:item>
              <:item label="Requested by">
                {person_name(@request.requester, "Unknown")}
                <span class="alternera-page-note">
                  Can't be changed: they are the one who agrees on the tests.
                </span>
              </:item>
            </.alternera_detail_list>
          </div>
        </.form>
      </:body>
      <:actions>
        <.alternera_button
          id="request-edit-cancel"
          variant="secondary"
          phx-click="close_edit_request"
        >
          Cancel
        </.alternera_button>
        <.alternera_button id="request-edit-save" type="submit" form="request-edit-form">
          Save
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  defp type_name(%{intake_type: %{name: name}}), do: name
  defp type_name(_request), do: "Unknown"

  # The value it has stays pickable when the type no longer lists it.
  defp priorities(field, held),
    do: Enum.uniq(List.wrap(field["options"]) ++ List.wrap(held))
end
