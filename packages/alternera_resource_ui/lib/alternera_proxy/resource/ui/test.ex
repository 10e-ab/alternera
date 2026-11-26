defmodule AlterneraProxy.Resource.UI.Test do
  @moduledoc """
  The test kit for a package's own UI, run with no proxy around.

      # test/test_helper.exs
      AlterneraProxy.Resource.UI.Test.start!()

      defmodule Finance.UITest do
        use AlterneraProxy.Resource.UI.Test

        resource_ui_contract Finance.Resources

        test "the converter converts", %{tenant: tenant} do
          ctx = ui_ctx(tenant, %{system: true}, resource: Finance.UnitOfMeasure)
          {:ok, view, _html} = live_ui(Finance.Converter, ctx)
          ...
        end
      end

  `use` imports `Phoenix.LiveViewTest` and this module's functions, and
  sets the endpoint. `resource_ui_contract/1` generates a test that every
  declared UI module is the kind its declaration needs
  (`AlterneraProxy.Resource.UI.Check`).

  `live_ui/3` mounts a component in a harness that plays the host
  (`AlterneraProxy.Resource.UI.Test.Harness`): every request the
  component makes of the host arrives in the test as
  `{:resource_ui, request}`, and notifications are drawn in `#harness-notifications`.
  Records go through `AlterneraProxy.Resource.UI.Test.Host`, Ash with the
  context's tenant and actor.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.UI
  alias AlterneraProxy.Resource.UI.Context
  alias AlterneraProxy.Resource.UI.Test.Endpoint

  defmacro __using__(_opts) do
    quote do
      import Phoenix.LiveViewTest
      import AlterneraProxy.Resource.UI.Test

      @endpoint AlterneraProxy.Resource.UI.Test.Endpoint
    end
  end

  @doc "Configures and starts the test endpoint; call it once in `test_helper.exs`."
  @spec start!() :: :ok
  def start! do
    if Application.get_env(:phoenix, :json_library) == nil,
      do: Application.put_env(:phoenix, :json_library, Jason)

    Application.put_env(:alternera_resource_ui, Endpoint,
      secret_key_base: String.duplicate("alternera-resource-ui-test-", 3),
      live_view: [signing_salt: "alternera-resource-ui"],
      server: false
    )

    case Endpoint.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  @doc """
  A context for a test: options `:resource` (a resource module),
  `:package` (default `"test"`), `:can_write?` (default `true`) and
  `:timezone`.
  """
  @spec ui_ctx(String.t() | struct(), term(), keyword()) :: Context.t()
  def ui_ctx(tenant, actor, opts \\ []) do
    %Context{
      tenant_id: if(is_binary(tenant), do: tenant, else: tenant.id),
      actor: actor,
      package_id: Keyword.get(opts, :package, "test"),
      resource: if(r = opts[:resource], do: Context.resource(r)),
      timezone: Keyword.get(opts, :timezone, "Etc/UTC"),
      can_write?: Keyword.get(opts, :can_write?, true),
      place: :test,
      key: :harness
    }
  end

  @doc """
  Mounts `module` in the harness. A surface gets `params` (option
  `:params`) and `arg` (option `:arg`); any other component gets the
  option `:assigns` beside `ctx`. Returns `live_isolated/3`'s result.
  """
  defmacro live_ui(module, ctx, opts \\ []) do
    quote do
      Phoenix.LiveViewTest.live_isolated(
        Phoenix.ConnTest.build_conn(),
        AlterneraProxy.Resource.UI.Test.Harness,
        session:
          unquote(__MODULE__).harness_session(
            unquote(module),
            unquote(ctx),
            unquote(opts)
          )
      )
    end
  end

  @doc false
  def harness_session(module, %Context{} = ctx, opts) do
    kind =
      case UI.kind(module) do
        {:ok, %{kind: kind}} ->
          kind

        :error ->
          raise ArgumentError, "#{inspect(module)} does not use AlterneraProxy.Resource.UI"
      end

    %{
      "module" => module,
      "ctx" => ctx,
      "kind" => kind,
      "params" => Keyword.get(opts, :params, %{}),
      "arg" => Keyword.get(opts, :arg),
      "assigns" => Keyword.get(opts, :assigns, %{}),
      "test_pid" => self()
    }
  end

  @doc "Runs a declared action as the host's runner would, without the dialog."
  def run_ui_action(resource, action_id, target, input \\ %{}, %Context{} = ctx) do
    action = Enum.find(Info.ui(resource).actions, &(&1.id == action_id))
    action || raise ArgumentError, "#{inspect(resource)} declares no action #{inspect(action_id)}"
    UI.Actions.run(resource, action, target, input, ctx)
  end

  @doc "Generates a test that `domain`'s UI declarations name modules of the right kind."
  defmacro resource_ui_contract(domain) do
    quote do
      test "the UI declarations of #{inspect(unquote(domain))} name components of the right kind" do
        assert unquote(UI.Check).problems(unquote(domain)) == []
      end
    end
  end
end
