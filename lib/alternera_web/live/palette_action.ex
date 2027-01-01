defmodule AlterneraWeb.PaletteAction do
  @moduledoc """
  Shared `palette_action` handler for LiveViews that accept command palette events.

  Each LiveView declares the events it accepts via the `@palette_events` module
  attribute, then calls `use AlterneraWeb.PaletteAction` to inject the three
  `handle_event("palette_action", ...)` clauses at compile time.

  The palette itself works by clicking discovered DOM elements directly. The
  `palette_action` / `@palette_events` mechanism is scaffolding for future
  palette-exclusive commands (e.g. palette_refresh, palette_copy_exchange_url)
  that will be triggered by hidden server-rendered buttons in the page templates.

  ## Security

  The `params` map passed to `handle_event/3` is **attacker-controlled client input**.
  The allowlist check only verifies the event name — it does not sanitize parameters.
  Every handler listed in `@palette_events` **must validate and sanitize params**
  before using them. Never pass params directly to database queries, file operations,
  or other sensitive operations without explicit validation.

  Example:

      use AlterneraWeb.PaletteAction

      @palette_events ~w[my_event other_event]

  The `@palette_events` attribute must be set after the `use` call so that
  `@before_compile` can read the final value. Conventionally, place it directly
  above the corresponding `handle_event` implementations so that allowed events
  and handlers stay co-located. The ordering constraint is only enforced at
  compile time, so a missing or misplaced attribute will raise a `CompileError`.

  The clauses go around the LiveView's own `handle_event/3`, not after it:
  `AlterneraWeb.OfflineWrap`, whose hook has run before this one, has made that
  a single clause which takes every event, and one added after it would never be
  reached. The event itself goes through that guard like any other.
  """

  defmacro __using__(_opts) do
    quote do
      @before_compile AlterneraWeb.PaletteAction
    end
  end

  defmacro __before_compile__(env) do
    palette_events = Module.get_attribute(env.module, :palette_events)

    unless is_list(palette_events) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "#{env.module} uses AlterneraWeb.PaletteAction but @palette_events is not defined. " <>
            "Add `@palette_events ~w[event_name ...]` before the end of the module."
    end

    quote do
      defoverridable handle_event: 3

      def handle_event(
            "palette_action",
            %{"event" => event, "params" => params_json},
            socket
          )
          when event in @palette_events do
        if byte_size(params_json) > 4096 do
          require Logger

          Logger.warning(
            "palette_action: params_json too large (#{byte_size(params_json)} bytes) for event=#{inspect(event)}"
          )

          {:noreply, socket}
        else
          case Jason.decode(params_json) do
            {:ok, params} ->
              handle_event(event, params, socket)

            {:error, _} ->
              require Logger
              Logger.warning("palette_action: malformed JSON params for event=#{inspect(event)}")
              {:noreply, socket}
          end
        end
      end

      def handle_event("palette_action", %{"event" => event}, socket) do
        require Logger
        Logger.warning("palette_action: rejected unknown or malformed event=#{inspect(event)}")
        {:noreply, socket}
      end

      def handle_event("palette_action", _params, socket) do
        require Logger
        Logger.warning("palette_action: received call with missing or invalid params")
        {:noreply, socket}
      end

      def handle_event(event, params, socket), do: super(event, params, socket)
    end
  end
end
