defmodule AlterneraProxyWeb.AuthResetForm do
  @moduledoc """
  Stand-in for `AshAuthentication.Phoenix.Components.Password.ResetForm` that
  gives the "request a password reset link" form a DOM id.

  The library's 2.17.1 component renders its `<.form>` without an `id` (its
  sibling `SignInForm` has `id={@form.id}`), so LiveView cannot recover the
  form after a crash or reconnect and `Phoenix.LiveViewTest` warns on every
  render of the PRO sign-in page. Upstream fixed it on `main`, but the fix has
  only shipped in the 3.0 release candidates.

  Wired up through the library's own `:reset_form_module` override in
  `AlterneraProxyWeb.AuthOverrides`. Everything except `render/1` delegates to
  the library component, and the markup is a copy of it — including reading
  the *library component's* override keys — so all styling stays in
  `AuthOverrides` under `Components.Password.ResetForm` and applies whichever
  component renders.

  Delete this module (and the `:reset_form_module` override) once we are on
  ash_authentication_phoenix 3.x.
  """
  use Phoenix.LiveComponent

  alias AshAuthentication.Phoenix.Components.Password.{Input, ResetForm}

  import AshAuthentication.Phoenix.Components.Helpers, only: [auth_path: 5]

  @impl true
  def update(assigns, socket), do: ResetForm.update(assigns, socket)

  @impl true
  def handle_event(event, params, socket), do: ResetForm.handle_event(event, params, socket)

  @impl true
  def render(assigns) do
    ~H"""
    <div class={override(@overrides, :root_class)}>
      <%= if @label do %>
        <h2 class={override(@overrides, :label_class)}>
          {@label}
        </h2>
      <% end %>

      <.form
        :let={form}
        for={@form}
        id={@form.id}
        phx-submit="submit"
        phx-change="change"
        phx-target={@myself}
        action={auth_path(@socket, @subject_name, @auth_routes_prefix, @strategy, :reset_request)}
        method="POST"
        class={override(@overrides, :form_class)}
      >
        <Input.identity_field
          strategy={@strategy}
          form={form}
          overrides={@overrides}
          gettext_fn={@gettext_fn}
        />

        <%= if @inner_block do %>
          <div class={override(@overrides, :slot_class)}>
            {render_slot(@inner_block, form)}
          </div>
        <% end %>

        <Input.submit
          strategy={@strategy}
          form={form}
          action={:request_reset}
          label={override(@overrides, :button_text)}
          disable_text={override(@overrides, :disable_button_text)}
          overrides={@overrides}
          gettext_fn={@gettext_fn}
        />
      </.form>
    </div>
    """
  end

  # Runtime equivalent of the library's compile-time `override_for/2` macro,
  # pinned to `ResetForm` as the component key: the first override module that
  # *has* the key wins, even when its value is nil.
  defp override(overrides, key) do
    Enum.reduce_while(overrides, nil, fn module, value ->
      case Map.fetch(module.overrides(), {ResetForm, key}) do
        {:ok, found} -> {:halt, found}
        :error -> {:cont, value}
      end
    end)
  end
end
