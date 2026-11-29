defmodule LemonWeb.Chat.PaneLive.Composer do
  @moduledoc """
  Prompt submission, active-run guidance (follow-up/steer/redirect), run status
  reconciliation, and stop handling for `LemonWeb.Chat.PaneLive`.
  """

  require Logger

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias LemonAgent.NodeRegistry
  alias LemonWeb.Chat.{Backend, Setup, Transcript, Uploads}
  alias LemonWeb.Chat.PaneLive.{Recovery, State}

  @control_modes [:followup, :steer, :redirect]

  def send_message(params, socket) do
    chat = params["chat"] || %{}
    raw = chat["prompt"] || ""
    prompt = String.trim(raw)
    mode = normalize_mode(chat["mode"])
    socket = socket |> assign(:draft, raw) |> State.ensure_cwd()

    cond do
      not socket.assigns.setup_ready? ->
        {:noreply, assign(socket, :submit_error, Setup.message())}

      is_nil(socket.assigns.cwd) ->
        {:noreply, assign(socket, :submit_error, "Session workspace is unavailable")}

      socket.assigns.run.status == :unavailable ->
        {:noreply,
         socket
         |> assign(:submit_error, nil)
         |> State.notice(
           :warning,
           "Lemon must confirm this session's run status before sending. Check status and try again."
         )}

      socket.assigns.run.status in [:running, :stopping] and mode in @control_modes ->
        submit_control(socket, prompt, mode)

      socket.assigns.run.status in [:running, :stopping] ->
        submit_control(socket, prompt, :followup)

      true ->
        submit_prompt(socket, prompt)
    end
  end

  # An explicit check also rereads session state: it is how an operator
  # leaves an "unknown" snapshot, which is never polled automatically.
  def refresh_run_status(socket) do
    case socket |> Recovery.request_snapshot(:state) |> reconcile() do
      {:ok, socket, _run_id} ->
        {:noreply, State.notice(socket, :info, "The run is still active.")}

      {:none, socket} ->
        {:noreply,
         State.notice(socket, :info, "No run is active. Send a new message to start one.")}

      {:unavailable, socket} ->
        {:noreply,
         State.notice(
           socket,
           :warning,
           "Lemon could not check the active run. Its last known state is unchanged; try again."
         )}
    end
  end

  def stop(socket) do
    target =
      case reconcile(socket) do
        {:ok, socket, run_id} -> {socket, run_id}
        {:none, socket} -> {socket, nil}
        {:unavailable, socket} -> {socket, socket.assigns.run.run_id}
      end

    case target do
      {socket, nil} ->
        {:noreply, State.notice(socket, :info, "No run is active.")}

      {socket, run_id} ->
        case Backend.abort(run_id) do
          :ok ->
            {:noreply,
             socket
             |> assign(:run, %{socket.assigns.run | status: :stopping, run_id: run_id})
             |> assign(:submit_error, nil)
             |> State.notice(:info, "Stop requested.")}

          {:error, :outcome_unknown} ->
            {:noreply,
             State.notice(
               socket,
               :warning,
               "Lemon could not confirm the stop request. Check the run status before trying again."
             )}

          {:error, _} ->
            {:noreply,
             assign(
               socket,
               :submit_error,
               "Lemon could not stop that run. Check its status and try again."
             )}
        end
    end
  end

  def reconcile(socket) do
    case Backend.active_run(socket.assigns.session_key) do
      {:ok, run_id} ->
        run = socket.assigns.run

        status =
          if run.status == :stopping and run.run_id == run_id, do: :stopping, else: :running

        {:ok, assign(socket, :run, %{run | status: status, run_id: run_id}), run_id}

      :none ->
        {:none, assign(socket, :run, State.idle_run())}

      :unavailable ->
        run = socket.assigns.run

        socket =
          if run.status in [:running, :stopping] and is_binary(run.run_id),
            do: socket,
            else: assign(socket, :run, %{State.idle_run() | status: :unavailable})

        {:unavailable, socket}
    end
  end

  def maybe_assign_mode(socket, mode) do
    case normalize_mode(mode) do
      mode when mode in @control_modes -> assign(socket, :control_mode, mode)
      _ -> socket
    end
  end

  def normalize_mode("followup"), do: :followup
  def normalize_mode("steer"), do: :steer
  def normalize_mode("redirect"), do: :redirect
  def normalize_mode(_), do: :collect

  defp submit_control(socket, prompt, mode) do
    cond do
      prompt == "" ->
        {:noreply, assign(socket, :submit_error, "Enter guidance for the active run.")}

      byte_size(prompt) > NodeRegistry.max_control_text_bytes() ->
        {:noreply,
         assign(
           socket,
           :submit_error,
           "Active-run guidance must be 16 KB or less. Shorten the message and try again."
         )}

      Uploads.entries?(socket) ->
        {:noreply,
         assign(
           socket,
           :submit_error,
           "Active-run guidance is text only. Remove the attachment or send it after the run finishes."
         )}

      true ->
        case reconcile(socket) do
          {:ok, socket, active_run_id} ->
            case Backend.send_prompt(
                   socket.assigns.session_key,
                   prompt,
                   State.send_opts(socket, queue_mode: mode)
                 ) do
              {:ok, _submission_id} ->
                # The original run stays the stop target, not the submission id.
                socket =
                  socket
                  |> State.insert(Transcript.user_item(prompt, [], mode))
                  |> assign(:run, %{socket.assigns.run | run_id: active_run_id})
                  |> assign(:submit_error, nil)
                  |> State.clear_composer()
                  |> State.notice(:success, control_success(mode))

                socket =
                  if mode == :followup,
                    do:
                      assign(
                        socket,
                        :queued,
                        socket.assigns.queued ++
                          [%{id: System.unique_integer([:positive]), text: prompt}]
                      ),
                    else: socket

                {:noreply, socket}

              {:error, :outcome_unknown} ->
                {:noreply,
                 State.notice(
                   socket,
                   :warning,
                   "Lemon could not confirm whether that guidance was sent. Check the transcript before sending it again."
                 )}

              {:error, _} ->
                {:noreply,
                 State.notice(
                   socket,
                   :danger,
                   "Lemon refused that active-run request. The message was not sent."
                 )}
            end

          {:none, socket} ->
            {:noreply,
             State.notice(
               socket,
               :warning,
               "That run has already finished. Your message was not sent; send it as a new message instead."
             )}

          {:unavailable, socket} ->
            {:noreply,
             State.notice(
               socket,
               :warning,
               "Lemon could not confirm whether that run is still active. Your message was not sent; check status and try again."
             )}
        end
    end
  end

  defp submit_prompt(socket, prompt) do
    if Uploads.in_progress?(socket) do
      {:noreply,
       assign(socket, :submit_error, "Please wait for uploads to finish before sending.")}
    else
      if prompt == "" and not Uploads.entries?(socket) do
        {:noreply, assign(socket, :submit_error, "Enter a message or attach a file.")}
      else
        case Uploads.consume(socket) do
          {:ok, attachments} -> do_submit(socket, prompt, attachments)
          {:error, message} -> {:noreply, assign(socket, :submit_error, message)}
        end
      end
    end
  end

  defp do_submit(socket, prompt, attachments) do
    names = Uploads.display_names(attachments)
    text = Uploads.submission_prompt(prompt, attachments)
    opts = State.send_opts(socket, images: attachments.images)

    case Backend.send_prompt(socket.assigns.session_key, text, opts) do
      {:ok, run_id} ->
        State.notify_parent(socket, :sessions_changed)

        {:noreply,
         socket
         |> State.insert(
           Transcript.user_item(if(prompt == "", do: "(attachments)", else: prompt), names)
         )
         |> assign(
           run: %{status: :running, run_id: run_id, started_at_ms: State.now(), model: nil},
           last_run_id: run_id,
           submit_error: nil,
           control_notice: nil
         )
         |> State.clear_composer()}

      {:error, :outcome_unknown} ->
        {:noreply,
         State.notice(
           socket,
           :warning,
           "Lemon could not confirm whether that message was sent. Check the transcript before sending it again."
         )}

      {:error, error} ->
        Logger.info("chat.send refused: #{inspect(error)}")

        {:noreply,
         socket
         |> State.notice_item(
           "danger",
           "Lemon could not start that run. Check /diagnostics and try again."
         )
         |> assign(
           :submit_error,
           "Lemon could not start that run. Check /diagnostics and try again."
         )}
    end
  end

  defp control_success(:followup),
    do: "Follow-up queued. It runs after the current work finishes."

  defp control_success(:steer), do: "Steer sent to the active run."
  defp control_success(:redirect), do: "Redirect sent. Completed tool work is kept."
end
