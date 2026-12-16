defmodule Mix.Tasks.Alternera.PluginRemoveTest do
  @moduledoc """
  `mix alternera.plugin remove` asks before taking out a package whose
  plugins enabled steps use (`removal_confirmed?/3`): it lists each step as
  failing or skipped and goes on only on a yes. The shell is passed in, so
  the test answers on its own process.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers
  alias Mix.Tasks.Alternera.Plugin, as: Task

  setup do
    tenant = TestHelpers.create_tenant()

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "gated",
      host_pattern: "api.example.com",
      before: [
        %{"id" => "must", "plugin" => "fail", "settings" => %{"message" => "no"}},
        %{
          "id" => "may",
          "plugin" => "fail",
          "on_error" => "continue",
          "settings" => %{"message" => "no"}
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant}
  end

  test "lists the steps that would stop running and removes only on a yes" do
    send(self(), {:mix_shell_input, :yes?, false})
    refute Task.removal_confirmed?("acme", ["fail"], Mix.Shell.Process)

    assert_received {:mix_shell, :error, [listing]}
    assert listing =~ "Once acme is removed"
    assert listing =~ "gated: must (fails), may (skipped)"
    assert_received {:mix_shell, :yes?, ["Remove acme anyway?"]}

    send(self(), {:mix_shell_input, :yes?, true})
    assert Task.removal_confirmed?("acme", ["fail"], Mix.Shell.Process)
  end

  test "goes on without asking when no enabled step uses the plugins" do
    assert Task.removal_confirmed?("acme", ["sqs_nothing_uses"], Mix.Shell.Process)
    assert Task.removal_confirmed?("acme", [], Mix.Shell.Process)
    refute_received {:mix_shell, :yes?, _question}
  end
end
