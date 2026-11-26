defmodule LemonControlPlane.Methods.DoctorBundleTest do
  use ExUnit.Case, async: false

  alias LemonControlPlane.Methods.{DoctorBundle, Registry}

  test "is a registered, admin-scoped async method" do
    assert DoctorBundle.scopes() == [:admin]
    assert "doctor.bundle" in Registry.list_methods()
    assert Registry.dispatch_mode("doctor.bundle") == :async
  end

  test "returns the daemon's redacted runtime sections" do
    assert {:ok, %{"entries" => entries}} = DoctorBundle.handle(%{}, %{})

    assert Enum.sort(Map.keys(entries)) ==
             Enum.sort(LemonCore.Doctor.SupportBundle.section_names())

    media = entries["media_diagnostics.json"]
    assert is_boolean(media["worker_status"]["running"])
    assert is_integer(media["worker_status"]["active_jobs"])
    assert %{"path_hash" => _, "exists" => _} = media["jobs_dir"]

    encoded = Jason.encode!(entries)
    refute encoded =~ File.cwd!()
  end
end
