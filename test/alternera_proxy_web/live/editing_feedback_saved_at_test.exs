defmodule AlterneraProxyWeb.EditingFeedbackSavedAtTest do
  @moduledoc """
  The time under *Saved outside this editor* reads in the viewer's timezone.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxyWeb.EditingFeedback

  @at ~U[2026-10-17 16:16:05Z]

  test "the viewer's timezone moves the time" do
    assert EditingFeedback.saved_at(@at, %{timezone: "Europe/Stockholm"}) == "18:16"
  end

  test "the draft's ISO string reads the same as a DateTime" do
    assert EditingFeedback.saved_at("2026-10-17T16:16:05.123456Z", %{timezone: "Europe/Stockholm"}) ==
             "18:16"
  end

  test "no user, or no timezone, reads UTC" do
    assert EditingFeedback.saved_at(@at, nil) == "16:16"
    assert EditingFeedback.saved_at(@at, %{timezone: nil}) == "16:16"
  end

  test "an unknown timezone says UTC" do
    capture_log(fn ->
      assert EditingFeedback.saved_at(@at, %{timezone: "Mars/Olympus"}) == "16:16 UTC"
    end)
  end

  test "an unknown time is nil" do
    assert EditingFeedback.saved_at(nil, %{timezone: "Europe/Stockholm"}) == nil

    capture_log(fn -> assert EditingFeedback.saved_at("soon", nil) == nil end)
  end

  test "a step added to a section names the section as the editor titles it" do
    assert EditingFeedback.label({"before", nil}, %{}) == "a step in Before"
    assert EditingFeedback.label({"on_error", nil}, %{}) == "a step in On error"
    assert EditingFeedback.label({"script-1", "settings"}, %{}) == "the settings of script-1"
  end

  test "a toast says a step was added, and where; anything else changed" do
    assert EditingFeedback.phrase({:added, {"before", nil}}, %{}) == "added a step to Before"

    assert EditingFeedback.phrase({:added, {"pick/branches/b-3", nil}}, %{}) ==
             "added a step to pick"

    assert EditingFeedback.phrase({"script-1", "settings"}, %{}) ==
             "changed the settings of script-1"
  end
end
