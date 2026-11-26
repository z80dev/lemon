defmodule LemonControlPlane.RuntimeMethodsTest do
  use ExUnit.Case, async: false

  setup do
    original = Application.get_env(:coding_agent, :control_plane_provider)
    Application.put_env(:coding_agent, :control_plane_provider, nil)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:coding_agent, :control_plane_provider)
      else
        Application.put_env(:coding_agent, :control_plane_provider, original)
      end
    end)

    :ok
  end

  describe "methods without an agent runtime" do
    test "tasks.active.list reports the runtime as unavailable, not an empty list" do
      assert {:error, {:unavailable, "Task state is unavailable"}} =
               LemonControlPlane.Methods.TasksActiveList.handle(%{}, %{})
    end

    test "tasks.recent.list reports the runtime as unavailable, not an empty list" do
      assert {:error, {:unavailable, "Task state is unavailable"}} =
               LemonControlPlane.Methods.TasksRecentList.handle(%{}, %{})
    end

    test "sessions.compact reports the runtime as unavailable without exposing registry details" do
      assert LemonControlPlane.Methods.SessionsCompact.handle(
               %{"sessionKey" => "agent:main:x"},
               %{}
             ) ==
               {:error,
                {:unavailable, "Native session runtime unavailable", %{"reason" => "unavailable"}}}
    end
  end
end
