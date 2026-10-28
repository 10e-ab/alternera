defmodule AlterneraProxy.Repo.Migrations.RenameTestTypes do
  use Ecto.Migration

  def up do
    # Rename test types: :assert -> :spy, :request -> :probe
    execute "UPDATE tests SET type = 'spy' WHERE type = 'assert'"
    execute "UPDATE tests SET type = 'probe' WHERE type = 'request'"

    # Also update execution_type in test_executions table
    execute "UPDATE test_executions SET execution_type = 'spy' WHERE execution_type = 'assert'"
    execute "UPDATE test_executions SET execution_type = 'probe' WHERE execution_type = 'request'"
  end

  def down do
    # Revert: :spy -> :assert, :probe -> :request
    execute "UPDATE tests SET type = 'assert' WHERE type = 'spy'"
    execute "UPDATE tests SET type = 'request' WHERE type = 'probe'"

    execute "UPDATE test_executions SET execution_type = 'assert' WHERE execution_type = 'spy'"
    execute "UPDATE test_executions SET execution_type = 'request' WHERE execution_type = 'probe'"
  end
end
