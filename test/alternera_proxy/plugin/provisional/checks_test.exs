defmodule AlterneraProxy.Plugin.Provisional.ChecksTest do
  @moduledoc """
  A plugin checks its step's settings against the flow with `flow_errors/2`
  (`Plugin.Provisional.Checks`): the proxy's save calls it once the step
  stands where it may, and the host answers the conditions and the cache
  vocabulary with the code a cache container's checks run.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Plugin.Provisional.Checks
  alias AlterneraProxy.Plugin.Test.Host
  alias AlterneraProxy.Plugins.PluginHost

  defmodule Checked do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "checked_against_the_flow",
      name: "Checked",
      description: "Checks its conditions and its place."

    @behaviour AlterneraProxy.Plugin.Provisional.Checks

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "checked"
    def editor, do: __MODULE__
    def call(_inputs, _opts, _context), do: {:ok, []}

    @impl AlterneraProxy.Plugin.Provisional.Checks
    def flow_errors(step, place) do
      send(self(), {:place, place})
      conditions = get_in(step, ["settings", "when"]) || []

      Checks.condition_errors(conditions, :request) ++
        Checks.cache_settings_errors(Map.take(step["settings"] || %{}, ["ttl"]))
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :plugins)
    Application.put_env(:alternera_proxy, :plugins, [Checked])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)
  end

  defp step(settings),
    do: %{"id" => "c", "plugin" => "checked_against_the_flow", "settings" => settings}

  test "the save calls flow_errors/2 with the step's place and labels its messages" do
    assert {:ok, _sections} = FlowCheck.check(%{"before" => [step(%{})]}, %{})
    assert_received {:place, %{section: :before, side: :request}}

    assert {:error, errors} =
             FlowCheck.check(
               %{"after" => [step(%{"when" => [%{"value" => "x"}], "ttl" => -1})]},
               %{}
             )

    assert_received {:place, %{section: :after, side: :response}}
    text = inspect(errors)
    assert text =~ "condition 1: a condition needs a type"
    assert text =~ "ttl must be a whole number of seconds"
  end

  test "the proxy's host answers with the container's vocabulary" do
    assert PluginHost.condition_errors([%{"type" => "method", "value" => "GET"}], :request) == []

    assert [message] =
             PluginHost.condition_errors(
               [%{"type" => "response_status", "value" => "200"}],
               :request
             )

    assert message =~ "condition 1:"

    assert PluginHost.cache_settings_errors(%{"ttl" => 60, "store" => "pages"}) == []
    assert ["store must be" <> _] = PluginHost.cache_settings_errors(%{"store" => "no spaces"})
    assert PluginHost.cache_key_reads_body?("${body}")
    refute PluginHost.cache_key_reads_body?("${method} ${path}")
  end

  test "the test host checks a condition's shape only" do
    assert Host.condition_errors([%{"type" => "anything"}, %{}, "x"], :response) == [
             "condition 2: a condition needs a type",
             "condition 3: a condition must be an object"
           ]

    assert Host.cache_settings_errors(%{"ttl" => -1}) == []
    refute Host.cache_key_reads_body?("${body}")
  end
end
