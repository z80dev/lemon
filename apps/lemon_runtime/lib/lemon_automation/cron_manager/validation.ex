defmodule LemonAutomation.CronManager.Validation do
  @moduledoc """
  Parameter validation, normalization, and patch analysis for cron job
  creation and updates in `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{CronAuthority, CronDelivery, CronJob, CronSchedule, CronStore}

  def validate_params(params) do
    required = [:name, :schedule]

    missing =
      Enum.filter(required, fn key ->
        is_nil(params[key]) and is_nil(params[Atom.to_string(key)])
      end)

    case missing do
      [] ->
        with {:ok, params} <- validate_execution_target(params),
             {:ok, params} <- validate_add_feature_fields(params),
             {:ok, params} <- normalize_schedule_patch(params) do
          {:ok, params}
        else
          {:error, reason} when is_binary(reason) -> {:error, {:invalid_schedule, reason}}
          error -> error
        end

      keys ->
        {:error, {:missing_keys, keys}}
    end
  end

  def prepare_update_patch(%CronJob{} = job, params) do
    with {:ok, params} <- validate_patch_target(job, params),
         {:ok, params} <-
           validate_feature_fields(params, CronJob.execution_mode(job), job.id, job.timezone),
         {:ok, params} <-
           validate_admission_field(
             params,
             CronJob.execution_mode(job),
             job.profile_id,
             job.admission
           ),
         {:ok, params} <- normalize_schedule_patch(params, job.timezone) do
      {:ok, preserve_timestamp_one_shot(job, params)}
    end
  end

  def session_authority(job, nil), do: {:ok, job.authority}

  def session_authority(job, session_opts) do
    if CronAuthority.owned_by?(job.authority, Keyword.get(session_opts, :session_key)),
      do: CronAuthority.restrict(job.authority, session_opts),
      else: {:error, :not_found}
  end

  def changed_fields(params, false), do: mutable_patch_fields(params)

  def changed_fields(params, true),
    do: Enum.sort(Enum.uniq([:authority | mutable_patch_fields(params)]))

  def immutable_patch_fields(params) when is_map(params) do
    []
    |> maybe_add_immutable(:agent_id, [:agent_id, "agent_id", :agentId, "agentId"], params)
    |> maybe_add_immutable(
      :session_key,
      [:session_key, "session_key", :sessionKey, "sessionKey"],
      params
    )
    |> maybe_add_immutable(
      :captured_default_model,
      [:captured_default_model, "captured_default_model", "capturedDefaultModel"],
      params
    )
    |> maybe_add_immutable(:authority, [:authority, "authority"], params)
  end

  def immutable_patch_fields(_), do: []

  def cron_update_action(%CronJob{enabled: true}, %CronJob{enabled: false}, params)
      when is_map(params),
      do: :job_paused

  def cron_update_action(%CronJob{enabled: false}, %CronJob{enabled: true}, params)
      when is_map(params),
      do: :job_resumed

  def cron_update_action(_old, _new, _params), do: :job_updated

  def has_any_key?(params, keys), do: Enum.any?(keys, &Map.has_key?(params, &1))

  defp prepare_schedule(params, schedule, timezone) do
    case CronSchedule.prepare(schedule, timezone) do
      {:ok, schedule, once} ->
        params = params |> Map.delete("schedule") |> Map.put(:schedule, schedule)
        params = if once, do: params |> Map.delete("once") |> Map.put(:once, true), else: params
        {:ok, params}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_execution_target(params) do
    prompt = params[:prompt] || params["prompt"]
    command = params[:command] || params["command"]

    cond do
      present?(prompt) and present?(command) ->
        {:error, {:invalid_target, "Set either prompt or command, not both"}}

      present?(command) ->
        {:ok, Map.put(params, :command, String.trim(command))}

      present?(prompt) ->
        required = [:agent_id, :session_key, :prompt]

        missing =
          Enum.filter(required, fn key ->
            not present?(params[key] || params[Atom.to_string(key)])
          end)

        case missing do
          [] -> {:ok, params}
          keys -> {:error, {:missing_keys, keys}}
        end

      true ->
        {:error, {:missing_keys, [:prompt_or_command]}}
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_), do: true

  defp preserve_timestamp_one_shot(job, params) do
    if fetch_param(params, :schedule) == :error and fetch_param(params, :once) == {:ok, false} and
         match?({:ok, {:once_at, _}}, CronSchedule.parse(job.schedule, job.timezone)) do
      params |> Map.delete("once") |> Map.put(:once, true)
    else
      params
    end
  end

  defp validate_add_feature_fields(params) do
    mode = if present?(params[:command] || params["command"]), do: :command, else: :agent
    job_id = params[:id] || params["id"]

    with {:ok, params} <- validate_feature_fields(params, mode, job_id),
         {:ok, params} <- validate_admission_field(params, mode, nil, nil),
         {:ok, params} <- validate_authority_field(params, mode) do
      {:ok, params}
    else
      {:invalid_target, reason} -> {:error, {:invalid_target, reason}}
    end
  end

  # Launcher authority bounds prompt jobs only. A malformed record is refused,
  # never stored as an unrestricted job.
  defp validate_authority_field(params, mode) do
    case fetch_param(params, :authority) do
      :error ->
        {:ok, params}

      {:ok, value} ->
        case {CronAuthority.validate(value), mode} do
          {{:ok, nil}, _mode} ->
            {:ok, params}

          {{:ok, authority}, :agent} ->
            {:ok, params |> Map.delete("authority") |> Map.put(:authority, authority)}

          {{:ok, _authority}, :command} ->
            {:invalid_target, "Launcher authority requires a prompt job"}

          {{:error, _reason}, _mode} ->
            {:invalid_target, "Invalid launcher authority"}
        end
    end
  end

  # Shared validation for the job-quality and delivery fields. Returns the
  # normalized params (atom keys, trimmed values) or an `{:invalid_target,
  # reason}` tuple that each caller maps onto its own error shape.
  defp validate_feature_fields(params, mode, job_id, default_timezone \\ "UTC") do
    with {:ok, params} <- validate_timezone_field(params, default_timezone),
         {:ok, params} <- validate_cwd(params),
         {:ok, params} <- validate_monitor_flags(params),
         {:ok, params} <- validate_numeric_fields(params),
         {:ok, params} <- validate_profile_field(params, mode),
         {:ok, params} <- validate_model_field(params, mode),
         {:ok, params} <- validate_context_from(params, mode, job_id),
         {:ok, params} <- validate_deliver_to(params) do
      validate_once(params)
    end
  end

  defp validate_timezone_field(params, default_timezone) do
    timezone =
      case fetch_param(params, :timezone) do
        :error -> default_timezone
        {:ok, value} -> value
      end

    case CronSchedule.validate_timezone(timezone) do
      :ok ->
        {:ok, params}

      {:error, :invalid_timezone} ->
        {:invalid_target, "Invalid timezone"}

      {:error, :timezone_unavailable} ->
        {:invalid_target, "Timezone database is unavailable"}
    end
  end

  defp validate_admission_field(params, mode, default_profile, default_admission) do
    profile =
      case fetch_param(params, :profile_id) do
        :error -> default_profile
        {:ok, value} -> value
      end

    admission =
      case fetch_param(params, :admission) do
        :error -> default_admission
        {:ok, value} -> value
      end

    if not is_nil(admission) and mode != :agent do
      {:invalid_target, "Admission callbacks require a profile agent job"}
    else
      case LemonAutomation.CronAdmission.validate(admission, profile) do
        {:ok, canonical} ->
          if fetch_param(params, :admission) == :error,
            do: {:ok, params},
            else: {:ok, params |> Map.delete("admission") |> Map.put(:admission, canonical)}

        {:error, reason} ->
          {:invalid_target, reason}
      end
    end
  end

  defp validate_profile_field(params, mode) do
    case fetch_param(params, :profile_id) do
      :error ->
        {:ok, params}

      {:ok, nil} ->
        {:ok, params}

      {:ok, id} when is_binary(id) and id != "" and mode == :agent ->
        case LemonCore.ProfileStore.get(id) do
          {:ok, _profile} -> {:ok, params}
          {:error, :not_found} -> {:invalid_target, "Unknown profile"}
          {:error, _} -> {:invalid_target, "Profile is unavailable"}
        end

      _ ->
        {:invalid_target, "profile_id must name a profile for an agent job"}
    end
  end

  defp validate_cwd(params) do
    case fetch_param(params, :cwd) do
      :error ->
        {:ok, params}

      {:ok, nil} ->
        {:ok, params}

      {:ok, cwd} when is_binary(cwd) ->
        if String.trim(cwd) != "" do
          {:ok, params |> Map.delete("cwd") |> Map.put(:cwd, Path.expand(cwd))}
        else
          {:invalid_target, "cwd must be a non-empty directory path"}
        end

      _ ->
        {:invalid_target, "cwd must be a directory path"}
    end
  end

  defp validate_deliver_to(params) do
    case fetch_param(params, :deliver_to) do
      :error ->
        {:ok, params}

      {:ok, value} ->
        case CronDelivery.validate(value) do
          {:ok, normalized} ->
            {:ok, params |> Map.delete("deliver_to") |> Map.put(:deliver_to, normalized)}

          {:error, reason} ->
            {:invalid_target, reason}
        end
    end
  end

  defp validate_once(params) do
    case fetch_param(params, :once) do
      :error ->
        {:ok, params}

      {:ok, nil} ->
        {:ok, params |> Map.delete("once") |> Map.put(:once, false)}

      {:ok, value} when is_boolean(value) ->
        {:ok, params |> Map.delete("once") |> Map.put(:once, value)}

      {:ok, _value} ->
        {:invalid_target, "once must be a boolean"}
    end
  end

  defp validate_numeric_fields(params) do
    CronJob.numeric_bounds()
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, params}, fn field, acc ->
      with {:ok, value} <- fetch_param(params, field),
           {:error, reason} <- CronJob.validate_numeric(field, value) do
        {:halt, {:invalid_target, reason}}
      else
        _ -> {:cont, acc}
      end
    end)
  end

  defp validate_monitor_flags(params) do
    invalid =
      [:monitor, :monitor_notify_first_run]
      |> Enum.filter(fn key ->
        case fetch_param(params, key) do
          {:ok, value} -> not is_boolean(value)
          :error -> false
        end
      end)

    if invalid == [] do
      {:ok, params}
    else
      {:invalid_target, "monitor flags must be booleans"}
    end
  end

  defp validate_model_field(params, mode) do
    case fetch_param(params, :model) do
      :error ->
        {:ok, params}

      {:ok, value} ->
        params = Map.delete(params, "model")

        cond do
          mode != :agent ->
            {:invalid_target, "model can only be set on prompt cron jobs"}

          is_nil(value) ->
            {:ok, Map.put(params, :model, nil)}

          is_binary(value) and String.trim(value) == "" ->
            {:ok, Map.put(params, :model, nil)}

          is_binary(value) ->
            {:ok, Map.put(params, :model, String.trim(value))}

          true ->
            {:invalid_target, "model must be a string"}
        end
    end
  end

  defp validate_context_from(params, mode, job_id) do
    case fetch_param(params, :context_from) do
      :error ->
        {:ok, params}

      {:ok, value} ->
        params = Map.delete(params, "context_from")

        cond do
          is_nil(value) ->
            {:ok, Map.put(params, :context_from, nil)}

          mode != :agent ->
            {:invalid_target, "context_from can only be set on prompt cron jobs"}

          not is_binary(value) or String.trim(value) == "" ->
            {:invalid_target, "context_from must be a non-empty job id"}

          String.trim(value) == job_id ->
            {:invalid_target, "context_from cannot reference the job itself"}

          is_nil(CronStore.get_job(String.trim(value))) ->
            {:invalid_target, "context_from references unknown job #{String.trim(value)}"}

          true ->
            {:ok, Map.put(params, :context_from, String.trim(value))}
        end
    end
  end

  # Fetches a param under its atom key, falling back to the string key, so an
  # explicit `false`/`nil` value is distinguishable from an absent key.
  defp fetch_param(params, key) when is_map(params) do
    case Map.fetch(params, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(params, Atom.to_string(key))
    end
  end

  defp validate_patch_target(%CronJob{} = job, params) do
    mode = CronJob.execution_mode(job)

    cond do
      has_any_key?(params, [:command, "command", :env, "env"]) and mode != :command ->
        {:invalid_target, "Command fields can only update command cron jobs"}

      has_any_key?(params, [:prompt, "prompt"]) and mode != :agent ->
        {:invalid_target, "Prompt can only update prompt cron jobs"}

      has_any_key?(params, [:command, "command"]) ->
        validate_command_patch(params)

      has_any_key?(params, [:env, "env"]) ->
        validate_env_patch(params)

      true ->
        {:ok, params}
    end
  end

  defp validate_command_patch(params) do
    command = params[:command] || params["command"]

    if is_binary(command) and String.trim(command) != "" do
      params =
        params
        |> Map.delete("command")
        |> Map.put(:command, String.trim(command))

      validate_env_patch(params)
    else
      {:invalid_target, "Command cron jobs require a non-empty command"}
    end
  end

  defp validate_env_patch(params) do
    env = params[:env] || params["env"]

    if is_nil(env) or is_map(env) do
      {:ok, params}
    else
      {:invalid_target, "Command cron env must be a map"}
    end
  end

  defp normalize_schedule_patch(params, default_timezone \\ "UTC") do
    schedule = params[:schedule] || params["schedule"]
    timezone = params[:timezone] || params["timezone"] || default_timezone

    if is_binary(schedule) do
      prepare_schedule(params, schedule, timezone)
    else
      {:ok, params}
    end
  end

  defp mutable_patch_fields(params) when is_map(params) do
    params
    |> Map.keys()
    |> Enum.map(&normalize_patch_field/1)
    |> Enum.reject(&(&1 in [:agent_id, :session_key, :unknown]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_patch_field(field) when is_atom(field), do: field
  defp normalize_patch_field("jitterSec"), do: :jitter_sec
  defp normalize_patch_field("timeoutMs"), do: :timeout_ms
  defp normalize_patch_field("maxRetries"), do: :max_retries
  defp normalize_patch_field("retryBackoffMs"), do: :retry_backoff_ms

  defp normalize_patch_field(field) when is_binary(field) do
    field
    |> Macro.underscore()
    |> String.to_existing_atom()
  rescue
    _ -> :unknown
  end

  defp normalize_patch_field(_), do: :unknown

  defp maybe_add_immutable(fields, field, keys, params) do
    if Enum.any?(keys, &Map.has_key?(params, &1)) do
      fields ++ [field]
    else
      fields
    end
  end
end
