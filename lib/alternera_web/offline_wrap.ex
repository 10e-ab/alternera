defmodule AlterneraWeb.OfflineWrap do
  @moduledoc """
  Puts `AlterneraWeb.OfflineGuard` around the callbacks of every LiveView and
  LiveComponent: a `@before_compile` of `use AlterneraWeb, :live_view` and
  `:live_component`. Only a callback the module has is wrapped.

  A LiveView that opens while the database is away says so:

      @works_offline true

  A hook that runs after this one (`AlterneraWeb.PaletteAction`'s) has to wrap a
  callback in its turn: a clause it only adds comes after one that takes
  everything.

  A module of its own, with nothing but the macros: every page depends on it
  when it is compiled, and would on whatever it called.
  """

  defmacro live_view(env) do
    works? = Module.get_attribute(env.module, :works_offline) == true

    [
      quote do
        @doc false
        def __works_offline__, do: unquote(works?)

        defoverridable render: 1

        def render(assigns),
          do: AlterneraWeb.OfflineNotice.page(assigns, fn -> super(assigns) end)
      end
      | wrap(env, [
          {:mount, [:params, :session, :socket], :mount},
          {:handle_params, [:params, :uri, :socket], :params},
          {:handle_event, [:event, :params, :socket], :event},
          {:handle_async, [:name, :result, :socket], :event},
          {:handle_info, [:message, :socket], :info}
        ])
    ]
  end

  defmacro live_component(env) do
    [
      quote do
        defoverridable render: 1

        def render(assigns),
          do: AlterneraWeb.OfflineNotice.component(assigns, fn -> super(assigns) end)
      end
      | wrap(env, [
          {:update, [:new_assigns, :socket], :update},
          {:handle_event, [:event, :params, :socket], :event},
          {:handle_async, [:name, :result, :socket], :event}
        ])
    ]
  end

  defp wrap(env, callbacks) do
    for {name, arguments, guard} <- callbacks,
        arity = length(arguments),
        Module.defines?(env.module, {name, arity}, :def) do
      arguments = Enum.map(arguments, &Macro.var(&1, __MODULE__))
      socket = List.last(arguments)
      body = call(guard, name, arguments, socket)

      quote do
        defoverridable [{unquote(name), unquote(arity)}]
        def unquote(name)(unquote_splicing(arguments)), do: unquote(body)
      end
    end
  end

  # What is tried again is handed on: a message as it came, an update as a
  # function of the assigns, since several can wait.
  defp call(:info, name, [message, socket], socket) do
    quote do
      AlterneraWeb.OfflineGuard.info(unquote(message), unquote(socket), fn ->
        unquote(super_call(name, [message, socket]))
      end)
    end
  end

  defp call(:update, name, [new_assigns, socket], socket) do
    quote do
      AlterneraWeb.OfflineGuard.update(
        unquote(new_assigns),
        unquote(socket),
        fn unquote(new_assigns), unquote(socket) ->
          unquote(super_call(name, [new_assigns, socket]))
        end
      )
    end
  end

  defp call(guard, name, arguments, socket) do
    quote do
      AlterneraWeb.OfflineGuard.unquote(guard)(unquote(socket), fn ->
        unquote(super_call(name, arguments))
      end)
    end
  end

  defp super_call(_name, arguments), do: quote(do: super(unquote_splicing(arguments)))
end
