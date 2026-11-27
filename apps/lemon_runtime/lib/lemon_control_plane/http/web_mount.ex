defmodule LemonControlPlane.HTTP.WebMount do
  @moduledoc """
  Fast `:persistent_term` mount point for an optional web UI Plug (such as
  `LemonWeb.Endpoint`) served behind `LemonControlPlane.HTTP.Router`.

  Keeping registration runtime-only avoids any compile-time dependency from
  `lemon_runtime` onto `lemon_web`, so `runtime_min` boots cleanly without
  `:lemon_web` while `runtime_full` serves LiveView and browser routes on the
  single Operator listener port (`4040`).
  """

  @key {__MODULE__, :plug}

  @spec register(module()) :: :ok
  def register(plug) when is_atom(plug) do
    :persistent_term.put(@key, plug)
    :ok
  end

  @spec unregister() :: :ok
  def unregister do
    :persistent_term.erase(@key)
    :ok
  end

  @spec plug() :: module() | nil
  def plug do
    :persistent_term.get(@key, nil)
  end
end
