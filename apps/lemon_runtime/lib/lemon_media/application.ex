defmodule LemonMedia.Application do
  @moduledoc false

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def start_link(_opts \\ []) do
    start(:normal, [])
  end

  def start(_type, _args) do
    children = [
      LemonMedia.GoogleAuth,
      LemonMedia.MediaJobSupervisor
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: LemonMedia.Supervisor)
  end
end
