defmodule AlterneraProxy.Assistant.NotByAssistantCoverageTest do
  @moduledoc """
  Every tenant action that accepts a masking field (assistant_data_access,
  the mask and redaction lists) carries `Validations.NotByAssistant`, so a
  new action cannot let the assistant widen what it may read; and every
  write action of `Pipelines.Convention` carries it with `fields: :all`, so
  a conversation cannot change the rules its own saves are checked against.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Assistant.Validations.NotByAssistant
  alias AlterneraProxy.Pipelines.Convention
  alias Ash.Resource.Info

  @masking_fields Tenant.settings_field_groups()
                  |> Enum.find_value(fn
                    {:masking, _action, fields} -> fields
                    _ -> nil
                  end)

  test "the masking group is known" do
    assert :assistant_data_access in @masking_fields
  end

  test "every tenant action that accepts a masking field refuses the assistant's key" do
    actions =
      for action <- Info.actions(Tenant),
          action.type in [:create, :update],
          Enum.any?(List.wrap(action.accept), &(&1 in @masking_fields)),
          do: action

    assert Enum.any?(actions, &(&1.name == :update_masking))

    for action <- actions, action.type == :update do
      guarded? =
        Enum.any?(action.changes, fn
          %{validation: {NotByAssistant, _opts}} -> true
          _ -> false
        end)

      assert guarded?, "Tenant.#{action.name} accepts masking fields without NotByAssistant"
    end
  end

  test "every write action of a convention refuses the assistant's key" do
    actions = for action <- Info.actions(Convention), action.type != :read, do: action

    assert Enum.map(actions, & &1.type) |> Enum.sort() == [:create, :destroy, :update]

    for action <- actions do
      guarded? =
        Enum.any?(action.changes, fn
          %{validation: {NotByAssistant, opts}} -> opts[:fields] == :all
          _ -> false
        end)

      assert guarded?, "Convention.#{action.name} lacks NotByAssistant with fields: :all"
    end
  end
end
