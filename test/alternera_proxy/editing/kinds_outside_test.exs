defmodule AlterneraProxy.Editing.KindsOutsideTest do
  @moduledoc """
  `Editing.Kind.outside/3`: a session hears every write of its kind in the
  tenant, and only one of its own record is a change or a delete for it.
  Anything else is `:other`, so a session does not re-read its stored
  record for another record's write (spec 061, R1).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxy.Editing.Kinds.Pipeline
  alias AlterneraProxy.Editing.Kinds.Test

  @meta %Meta{action: :updated, via: :user, at: ~U[2026-10-19 12:00:00Z]}

  test "a pipeline session: its own record, another record, another tenant" do
    assert Pipeline.outside({:pipeline_changed, "t", "a", @meta}, "t", "a") == :changed
    assert Pipeline.outside({:pipeline_changed, "t", "b", @meta}, "t", "a") == :other
    assert Pipeline.outside({:pipeline_changed, "u", "a", @meta}, "t", "a") == :other
    assert Pipeline.outside({:pipelines_deleted, "t", ["b", "a"], @meta}, "t", "a") == :deleted
    assert Pipeline.outside({:pipelines_deleted, "t", ["b"], @meta}, "t", "a") == :other
  end

  test "a test session: its own record, another record, another tenant" do
    assert Test.outside({:test_changed, "t", "a", @meta}, "t", "a") == :changed
    assert Test.outside({:test_changed, "t", "b", @meta}, "t", "a") == :other
    assert Test.outside({:test_changed, "u", "a", @meta}, "t", "a") == :other
    assert Test.outside({:tests_deleted, "t", ["a"], @meta}, "t", "a") == :deleted
    assert Test.outside({:tests_deleted, "t", ["b"], @meta}, "t", "a") == :other
  end

  test "a new document has no stored record: nothing is about it" do
    assert Pipeline.outside({:pipeline_changed, "t", "a", @meta}, "t", nil) == :other
    assert Test.outside({:tests_deleted, "t", ["a"], @meta}, "t", nil) == :other
  end

  test "compilation messages on the pipelines topic are not writes" do
    assert Pipeline.outside({:compilation_completed, %{}}, "t", "a") == :other
  end
end
