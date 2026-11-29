defmodule LemonChannels.Adapters.Discord.Transport.Consumer do
  @moduledoc false
  use Nostrum.Consumer

  alias LemonChannels.Adapters.Discord.ThreadResolver

  @transport LemonChannels.Adapters.Discord.Transport

  # Nostrum 0.10's default consumer callback creates an unowned task. Forward
  # directly instead; the transport's task supervisor owns all event work.
  @impl GenServer
  def handle_info({:event, event}, state) do
    handle_event(event)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  def handle_event({name, payload, _ws_state} = event) do
    if name in [:READY, :RESUMED] do
      LemonChannels.Registry.record_status("discord", :connected)
    end

    :ok = ThreadResolver.observe_event(name, payload)

    if pid = Process.whereis(@transport) do
      send(pid, {:discord_event, event})
    end
  end
end
