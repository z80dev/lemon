defmodule LemonAutomation.CronManager.Notifications do
  @moduledoc """
  Run completion delivery and base-session summary forwarding for
  `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.CronManager.Support
  alias LemonAutomation.CronRun
  alias LemonCore.{Bus, Event, RunStore, SessionKey}
  alias LemonCore.Events, as: CoreEvents

  require Logger

  @forwarded_summary_max_bytes 12_000

  def forward_summary_to_base_session(%CronRun{} = run) do
    with {:ok, base_session_key} <- base_session_from_run(run),
         forwarded_answer when is_binary(forwarded_answer) and forwarded_answer != "" <-
           build_forwarded_answer(run) do
      forwarded_run_id = "cron_notify_" <> run.id

      completed = %{
        ok: run.status == :completed,
        answer: forwarded_answer,
        error: forwarded_error(run)
      }

      summary = %{
        completed: completed,
        session_key: base_session_key,
        run_id: forwarded_run_id,
        prompt: forwarded_prompt(run),
        duration_ms: run.duration_ms,
        engine: "cron",
        # A notification-only duplicate of a run already ingested under its own
        # admitted owner: never ingest it, and never let it read as legacy.
        meta: %{
          origin: :cron,
          cron_forwarded_summary: true,
          memory_ingest: false,
          memory_scope: :unproven,
          cron_job_id: run.job_id,
          cron_run_id: run.id,
          cron_router_run_id: run.run_id,
          cron_source_session_key: Support.meta_value(run.meta, :session_key)
        }
      }

      RunStore.finalize(forwarded_run_id, summary)

      # The run-store summary keeps `completed` as a plain map — that is the shape its readers
      # expect — while the bus event carries the typed payload every `:run_completed`
      # subscriber now pattern-matches.
      event =
        Event.new(
          :run_completed,
          CoreEvents.RunCompleted.new(%{
            completed: CoreEvents.Completion.from_map(completed),
            duration_ms: run.duration_ms
          }),
          %{
            run_id: forwarded_run_id,
            session_key: base_session_key,
            origin: :cron,
            cron_forwarded_summary: true,
            cron_job_id: run.job_id,
            cron_run_id: run.id,
            cron_router_run_id: run.run_id
          }
        )

      Bus.broadcast(Bus.session_topic(base_session_key), event)
    else
      _ -> :ok
    end
  rescue
    e ->
      Logger.warning("[CronManager] Failed to forward cron summary: #{Exception.message(e)}")
      :ok
  end

  # The bus broadcast above only reaches processes subscribed at that moment
  # (usually none), so the chat delivery is what actually notifies the user.
  def deliver_to_channel(%CronRun{} = run, job) do
    summary = extract_summary_body(run.output, run.status, run.error)
    LemonAutomation.RunNotifications.cron_finished(job, run, summary)
  rescue
    e ->
      Logger.warning("[CronManager] Failed to deliver cron result: #{Exception.message(e)}")
      :ok
  end

  defp base_session_from_run(%CronRun{} = run) do
    session_key = Support.meta_value(run.meta, :session_key)

    if is_binary(session_key) do
      case SessionKey.parse(session_key) do
        %{kind: :main} ->
          {:ok, session_key}

        %{kind: :channel_peer} = parsed ->
          # Keep the serialized components verbatim (a digest is never re-hashed).
          base = SessionKey.rebuild(%{parsed | sub_id: nil})

          {:ok, base}

        _ ->
          :skip
      end
    else
      :skip
    end
  rescue
    _ -> :skip
  end

  defp build_forwarded_answer(%CronRun{} = run) do
    body = extract_summary_body(run.output, run.status, run.error)

    if is_binary(body) and body != "" do
      message =
        [
          "Cron summary: #{Support.meta_value(run.meta, :job_name) || run.job_id}",
          "triggered_by: #{run.triggered_by}",
          "status: #{run.status}",
          "cron_run_id: #{run.id}",
          if(is_binary(run.run_id), do: "router_run_id: #{run.run_id}", else: nil),
          "",
          body
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n")

      truncate_to_bytes(message, @forwarded_summary_max_bytes)
    else
      ""
    end
  end

  defp extract_summary_body(output, _status, _error) when is_binary(output) do
    trimmed = String.trim(output)

    cond do
      trimmed == "" ->
        nil

      true ->
        case Regex.run(~r/RUN SUMMARY[\s\S]*/u, trimmed) do
          [summary] when is_binary(summary) and summary != "" -> String.trim(summary)
          _ -> trimmed
        end
    end
  end

  defp extract_summary_body(_output, status, error) do
    "Cron run completed with status=#{status}. #{format_forward_error(error)}"
  end

  defp forwarded_error(%CronRun{status: :completed}), do: nil
  defp forwarded_error(%CronRun{error: error}) when is_binary(error) and error != "", do: error
  defp forwarded_error(%CronRun{status: status}), do: to_string(status)

  defp forwarded_prompt(%CronRun{} = run) do
    "Forwarded cron summary for #{Support.meta_value(run.meta, :job_name) || run.job_id}"
  end

  defp format_forward_error(error) when is_binary(error), do: error
  defp format_forward_error(error) when is_atom(error), do: Atom.to_string(error)
  defp format_forward_error(error), do: inspect(error)

  defp truncate_to_bytes(text, max_bytes) when is_binary(text) and byte_size(text) <= max_bytes,
    do: text

  defp truncate_to_bytes(text, max_bytes) when is_binary(text) do
    text
    |> binary_part(0, max_bytes)
    |> trim_to_valid_utf8()
  end

  defp truncate_to_bytes(_text, _max_bytes), do: ""

  defp trim_to_valid_utf8(<<>>), do: ""

  defp trim_to_valid_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      binary
      |> binary_part(0, byte_size(binary) - 1)
      |> trim_to_valid_utf8()
    end
  end
end
