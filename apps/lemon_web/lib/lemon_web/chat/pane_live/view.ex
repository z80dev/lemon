defmodule LemonWeb.Chat.PaneLive.View do
  @moduledoc """
  HEEx template and display helpers for `LemonWeb.Chat.PaneLive`.
  """

  use Phoenix.Component

  import LemonWeb.UI

  alias LemonCore.SessionKey
  alias LemonWeb.Chat.{Components, Inspector, Setup, Uploads}
  alias LemonWeb.Chat.PaneLive.State
  alias Phoenix.LiveView.JS

  def render(%{invalid: true} = assigns) do
    ~H"""
    <div class="flex h-full items-center justify-center p-6">
      <.empty_state icon="alert-circle" title="Invalid session" description="That session key is not valid." />
    </div>
    """
  end

  def render(assigns) do
    assigns =
      assign(assigns,
        tool_profiles: State.tool_profiles(),
        thinking_levels: State.thinking_levels(),
        tabs: Inspector.tabs(),
        ctx_pct: context_percent(assigns.context),
        title: assigns.meta.title || short_title(assigns.session_key)
      )

    ~H"""
    <div
      id={"pane-#{@dom_key}"}
      class="chat-pane flex h-full min-h-0 min-w-0 flex-1 bg-bg"
      phx-hook="ChatPane"
      data-pane={@dom_key}
      data-role={@role}
      data-run-state={run_state(assigns)}
      data-title={@title}
      phx-drop-target={@uploads.files.ref}
    >
      <section class="flex min-w-0 flex-1 flex-col" aria-label={"Chat: #{@title}"}>
        <%!-- Header --%>
        <header class="relative z-20 shrink-0 border-b border-line bg-surface">
          <div class="flex h-11 items-center gap-1.5 px-2 sm:px-3">
            <button
              :if={@role == "primary"}
              type="button"
              class="btn btn-ghost btn-icon btn-sm"
              phx-click={JS.dispatch("lemon:chat-action", to: "body", detail: %{action: "toggle-sidebar"})}
              aria-label="Toggle sessions sidebar"
              title="Sessions (⌘B)"
            >
              <.icon name="panel-left" class="h-4 w-4" />
            </button>
            <form :if={@renaming} id={"rename-#{@dom_key}"} phx-submit="rename" class="flex min-w-0 flex-1 items-center gap-1">
              <input
                name="title"
                value={@meta.title}
                maxlength="160"
                class="input h-7 min-w-0 flex-1 text-[13px] font-semibold"
                aria-label="Session title"
                phx-mounted={JS.focus()}
                phx-keydown="cancel-rename"
                phx-key="Escape"
                placeholder="Name this session"
              />
              <.button type="submit" size="sm" variant="primary" mutation>Save</.button>
              <.button size="sm" variant="ghost" phx-click="cancel-rename">Cancel</.button>
            </form>
            <h2 :if={!@renaming} class="min-w-0">
            <button
              type="button"
              id={"title-#{@dom_key}"}
              class="group flex min-w-0 items-center gap-1.5 rounded-md px-1.5 py-1 text-left hover:bg-surface-2"
              phx-click="start-rename"
              title="Rename session"
            >
              <.icon :if={@meta.pinned} name="pin" class="h-3.5 w-3.5 shrink-0 text-accent-text" />
              <span class="truncate text-[13.5px] font-semibold text-fg">{@title}</span>
              <.icon name="pencil" class="h-3 w-3 shrink-0 text-subtle opacity-0 group-hover:opacity-100" />
            </button>
            </h2>
            <div :if={!@renaming} class="flex min-w-0 items-center gap-1.5">
              <.status_badge run={@run} approvals={@approvals} dom_key={@dom_key} />
              <.badge :if={@plan.mode == "plan"} tone="plan" icon="list-checks" id={"plan-indicator-#{@dom_key}"}>Plan</.badge>
            </div>
            <div class="ml-auto flex shrink-0 items-center gap-0.5">
              <button
                type="button"
                id={"plan-toggle-#{@dom_key}"}
                class={["btn btn-ghost btn-sm", @plan.mode == "plan" && "text-plan"]}
                phx-click="toggle-plan"
                aria-label="Plan mode"
                aria-pressed={to_string(@plan.mode == "plan")}
                title="Toggle plan mode (⌘⇧P)"
                data-requires-connection
              >
                <.icon name="list-checks" class="h-3.5 w-3.5" /><span class="hidden lg:inline">Plan</span>
              </button>
              <button
                type="button"
                class="btn btn-ghost btn-icon btn-sm hidden md:inline-flex"
                phx-click="toggle-split"
                aria-label={if @split, do: "Close split view", else: "Open split view"}
                title="Split view (⌘\\)"
              >
                <.icon name="columns" class="h-4 w-4" />
              </button>
              <button
                type="button"
                id={"fork-#{@dom_key}"}
                class="btn btn-ghost btn-icon btn-sm"
                phx-click="fork"
                aria-label="Fork session"
                title="Fork session"
                data-requires-connection
              >
                <.icon name="git-fork" class="h-4 w-4" />
              </button>
              <button
                type="button"
                class={["btn btn-ghost btn-icon btn-sm", @inspector_open && "bg-surface-2 text-fg"]}
                phx-click="toggle-inspector"
                aria-label="Toggle inspector"
                aria-pressed={to_string(@inspector_open)}
                title="Inspector (⌘I)"
              >
                <.icon name="panel-right" class="h-4 w-4" />
              </button>
              <.dropdown id={"more-#{@dom_key}"} label="More session actions">
                <:trigger>
                  <span class="btn btn-ghost btn-icon btn-sm"><.icon name="more-horizontal" class="h-4 w-4" /></span>
                </:trigger>
                <button type="button" role="menuitem" class="menu-item" phx-click="fork" phx-value-split="true">
                  <.icon name="columns" class="h-3.5 w-3.5" /> Fork into split
                </button>
                <button type="button" role="menuitem" class="menu-item" phx-click="set-pinned" phx-value-value={to_string(!@meta.pinned)}>
                  <.icon name="pin" class="h-3.5 w-3.5" /> {if @meta.pinned, do: "Unpin", else: "Pin"}
                </button>
                <button type="button" role="menuitem" class="menu-item" phx-click="set-archived" phx-value-value={to_string(!@meta.archived)}>
                  <.icon name="archive" class="h-3.5 w-3.5" /> {if @meta.archived, do: "Restore", else: "Archive"}
                </button>
                <div class="my-1 border-t border-line"></div>
                <a role="menuitem" class="menu-item" href={"/sessions/#{URI.encode_www_form(@session_key)}/export/markdown"}>
                  <.icon name="download" class="h-3.5 w-3.5" /> Export Markdown
                </a>
                <a role="menuitem" class="menu-item" href={"/sessions/#{URI.encode_www_form(@session_key)}/export/json"}>
                  <.icon name="download" class="h-3.5 w-3.5" /> Export JSON
                </a>
                <.link role="menuitem" class="menu-item" navigate={"/sessions/#{URI.encode_www_form(@session_key)}"}>
                  <.icon name="external-link" class="h-3.5 w-3.5" /> Open in session manager
                </.link>
                <button :if={@role == "secondary"} type="button" role="menuitem" class="menu-item" phx-click="close-pane">
                  <.icon name="x" class="h-3.5 w-3.5" /> Close pane
                </button>
              </.dropdown>
            </div>
          </div>

          <%!-- Routing toolbar: model, thinking, tools, context --%>
          <div class="flex h-8 min-w-0 items-center gap-1 border-t border-line/60 px-2 text-xs sm:px-3">
            <button
              type="button"
              id={"model-picker-btn-#{@dom_key}"}
              class="btn btn-ghost btn-sm h-6 max-w-[14rem] gap-1 px-1.5 font-mono text-2xs"
              phx-click="open-model-picker"
              title="Model (⌘⇧M)"
            >
              <.icon name="cpu" class="h-3 w-3" />
              <span class="truncate">{@meta.model || "default model"}</span>
              <.icon name="chevron-down" class="h-3 w-3 text-subtle" />
            </button>
            <.dropdown id={"thinking-#{@dom_key}"} label="Thinking level" align="start">
              <:trigger>
                <span class="btn btn-ghost btn-sm h-6 gap-1 px-1.5 text-2xs" title="Thinking level (⇧Tab in composer)">
                  <.icon name="brain" class="h-3 w-3" /> {@meta.thinking_level || "thinking: default"}
                  <.icon name="chevron-down" class="h-3 w-3 text-subtle" />
                </span>
              </:trigger>
              <button
                :for={level <- @thinking_levels}
                type="button"
                role="menuitemradio"
                aria-checked={to_string(@meta.thinking_level == level)}
                class="menu-item"
                phx-click="set-thinking"
                phx-value-level={level}
              >
                <.icon name={if @meta.thinking_level == level, do: "check", else: "dot"} class="h-3.5 w-3.5" />
                {level}
              </button>
            </.dropdown>
            <.dropdown id={"tools-#{@dom_key}"} label="Tool policy" align="start" menu_class="w-64">
              <:trigger>
                <span class="btn btn-ghost btn-sm h-6 gap-1 px-1.5 text-2xs" title="Tool and approval policy">
                  <.icon name={if @tool_policy.ask, do: "shield-check", else: "wrench"} class="h-3 w-3" />
                  {State.profile_label(@tool_policy.profile)}{if @tool_policy.ask, do: " · ask"}
                  <.icon name="chevron-down" class="h-3 w-3 text-subtle" />
                </span>
              </:trigger>
              <p class="px-2 pb-1 pt-1.5 text-2xs font-semibold uppercase tracking-wide text-subtle">Tool access</p>
              <button
                :for={{id, label, hint} <- @tool_profiles}
                type="button"
                role="menuitemradio"
                aria-checked={to_string(@tool_policy.profile == id)}
                class="menu-item items-start"
                phx-click="set-tool-profile"
                phx-value-profile={id}
              >
                <.icon name={if @tool_policy.profile == id, do: "check", else: "dot"} class="mt-0.5 h-3.5 w-3.5" />
                <span><span class="block">{label}</span><span class="block text-2xs text-subtle">{hint}</span></span>
              </button>
              <div class="my-1 border-t border-line"></div>
              <button
                type="button"
                role="menuitemradio"
                aria-checked={to_string(@tool_policy.ask)}
                class="menu-item"
                phx-click="toggle-ask"
              >
                <.icon name={if @tool_policy.ask, do: "check", else: "dot"} class="h-3.5 w-3.5" />
                Ask before commands &amp; edits
              </button>
            </.dropdown>
            <div class="flex-1"></div>
            <span :if={@run.status == :running && @run.started_at_ms} class="hidden items-center gap-1 text-2xs tabular-nums text-subtle sm:flex">
              <.icon name="clock" class="h-3 w-3" />
              <span id={"elapsed-#{@dom_key}"} phx-hook="Countdown" data-since={@run.started_at_ms}></span>
            </span>
            <button
              type="button"
              id={"context-gauge-#{@dom_key}"}
              class="btn btn-ghost btn-sm h-6 gap-1.5 px-1.5 text-2xs tabular-nums"
              phx-click="inspector-tab"
              phx-value-tab="context"
              title="Context window"
            >
              <span class="relative h-1.5 w-12 overflow-hidden rounded-full bg-surface-2" aria-hidden="true">
                <span class={["absolute inset-y-0 left-0 rounded-full", gauge_tone(@ctx_pct)]} style={"width: #{min(@ctx_pct || 0, 100)}%"}></span>
              </span>
              {if @ctx_pct, do: Inspector.format_percent(@ctx_pct), else: "Context: unknown"}
            </button>
          </div>
        </header>

        <%!-- Transcript --%>
        <div
          id={"scroller-#{@dom_key}"}
          class="relative min-h-0 flex-1 overflow-y-auto scroll-thin"
          phx-hook="ChatScroll"
        >
          <div class="mx-auto w-full max-w-3xl px-3 pb-6 pt-4 sm:px-5">
            <.callout :if={@history_error} tone="warning" title="History unavailable" class="mb-3">
              {@history_error}
            </.callout>
            <.callout :if={@state_notice} id={"state-notice-#{@dom_key}"} tone="warning" title="Session state unavailable" class="mb-3">
              {@state_notice}
            </.callout>
            <div :if={@history_loaded? && @transcript_empty? && @approvals == []} class="py-10">
              <.empty_state icon="message-square" title="Start the conversation" description="Ask Lemon to read, change or run something in this workspace. Use Plan mode to get a reviewed plan first." />
            </div>
            <div id={"transcript-#{@dom_key}"} class="transcript space-y-3" phx-update="stream" role="log" aria-live="polite" aria-relevant="additions">
              <Components.item :for={{dom_id, item} <- @streams.items} dom_id={dom_id} item={item} />
            </div>

            <div :if={@approvals != [] or @approval_notice} class="mt-3 space-y-3" id={"approvals-#{@dom_key}"}>
              <p :if={@approval_notice} id={"approval-notice-#{@dom_key}"} role="status" class="approval-notice ml-9 text-xs text-muted">
                {@approval_notice}
              </p>
              <Components.approval_card :for={approval <- @approvals} approval={approval} />
            </div>

            <div :if={@run.status in [:running, :stopping]} class="ml-9 mt-3 flex items-center gap-2 text-xs text-muted" id={"run-line-#{@dom_key}"}>
              <.spinner class="h-3.5 w-3.5" label="Working" />
              <span>{if @run.status == :stopping, do: "Stopping…", else: "Working…"}</span>
              <span :if={@run.model} class="font-mono text-subtle">{@run.model}</span>
            </div>
          </div>
          <button
            type="button"
            class="jump-latest btn btn-secondary btn-sm absolute bottom-3 left-1/2 hidden -translate-x-1/2 shadow-pop"
            data-jump-latest
          >
            <.icon name="arrow-up" class="h-3.5 w-3.5 rotate-180" /> Latest
          </button>
        </div>

        <%!-- Composer --%>
        <div class="shrink-0 border-t border-line bg-surface/60 px-3 pb-3 pt-2 safe-bottom sm:px-5">
          <div class="mx-auto w-full max-w-3xl space-y-2">
            <Setup.gate :if={!@setup_ready?} state={@setup_state} />
            <.callout :if={@run.status == :unavailable} id={"run-unavailable-#{@dom_key}"} tone="warning" title="Run status unavailable">
              Lemon could not confirm whether this session is running. Check status before sending another message.
              <:actions>
                <.button size="sm" icon="refresh" phx-click="refresh-run-status">Check status</.button>
              </:actions>
            </.callout>
            <div
              :if={@control_notice}
              id={"control-notice-#{@dom_key}"}
              role={tone_role(@control_notice.tone)}
              class={["flex items-start gap-2 rounded-md border px-2.5 py-1.5 text-xs", tone_class(@control_notice.tone)]}
            >
              <span class="flex-1">{@control_notice.text}</span>
              <button type="button" class="opacity-70 hover:opacity-100" phx-click="dismiss-notice" aria-label="Dismiss">
                <.icon name="x" class="h-3 w-3" />
              </button>
            </div>
            <ul :if={@queued != []} id={"queued-#{@dom_key}"} class="space-y-1" aria-label="Queued follow-ups">
              <li :for={item <- @queued} class="flex items-center gap-2 rounded-md border border-dashed border-line-strong px-2.5 py-1 text-xs text-muted">
                <.icon name="clock" class="h-3 w-3" /><span class="font-medium text-fg">Queued</span>
                <span class="min-w-0 flex-1 truncate">{item.text}</span>
              </li>
            </ul>

            <form
              id={"composer-form-#{@dom_key}"}
              phx-change="composer-change"
              phx-submit="send"
              class="rounded-xl border border-line bg-surface shadow-sm transition-colors focus-within:border-ring focus-within:ring-2 focus-within:ring-ring/25"
            >
              <input type="hidden" name="chat[mode]" value={if @run.status in [:running, :stopping], do: @control_mode, else: "collect"} />
              <div :if={@run.status in [:running, :stopping]} class="flex items-center gap-2 border-b border-line/70 px-2 py-1.5">
                <div class="segmented" role="group" aria-label="Message mode while running" id={"modes-#{@dom_key}"}>
                  <button
                    :for={{mode, label, hint} <- [{:followup, "Follow-up", "Queue a separate turn after the current run finishes."}, {:steer, "Steer", "Add guidance to the work in progress."}, {:redirect, "Redirect", "Replace the pending direction while keeping completed tool work."}]}
                    type="button"
                    phx-click="set-mode"
                    phx-value-mode={mode}
                    aria-pressed={to_string(@control_mode == mode)}
                    title={hint}
                  >
                    {label}
                  </button>
                </div>
                <span class="hidden truncate text-2xs text-subtle sm:inline">
                  {case @control_mode do
                    :followup -> "Runs after the current work finishes"
                    :steer -> "Adds guidance to the running work"
                    :redirect -> "Changes direction, keeps completed tool work"
                  end}
                </span>
              </div>

              <ul :if={@uploads.files.entries != []} class="flex flex-wrap gap-1.5 px-2.5 pt-2" aria-label="Attachments">
                <li
                  :for={entry <- @uploads.files.entries}
                  id={"upload-#{entry.ref}"}
                  class="flex max-w-[14rem] items-center gap-1.5 rounded-md border border-line bg-surface-2 px-2 py-1 text-xs"
                >
                  <.icon name={if Uploads.image?(entry), do: "image", else: "file"} class="h-3.5 w-3.5 shrink-0 text-subtle" />
                  <span class="min-w-0 truncate">{entry.client_name}</span>
                  <span :if={!entry.done?} class="tabular-nums text-subtle">{entry.progress}%</span>
                  <span :for={err <- upload_errors(@uploads.files, entry)} class="text-danger">{Uploads.error_text(err)}</span>
                  <button type="button" phx-click="cancel-upload" phx-value-ref={entry.ref} aria-label={"Remove #{entry.client_name}"} class="text-subtle hover:text-fg">
                    <.icon name="x" class="h-3 w-3" />
                  </button>
                </li>
              </ul>
              <p :for={err <- upload_errors(@uploads.files)} class="px-2.5 pt-1 text-xs text-danger">{Uploads.error_text(err)}</p>

              <label for={"composer-#{@dom_key}"} class="sr-only">Message</label>
              <textarea
                id={"composer-#{@dom_key}"}
                name="chat[prompt]"
                rows="1"
                phx-hook="Composer"
                phx-debounce="300"
                data-pane={@dom_key}
                placeholder={placeholder(assigns)}
                disabled={composer_disabled?(assigns)}
                class="block max-h-72 min-h-[2.75rem] w-full resize-none border-0 bg-transparent px-3 py-2.5 text-[13.5px] leading-relaxed text-fg placeholder:text-subtle focus:outline-none focus:ring-0 disabled:cursor-not-allowed disabled:opacity-60"
              >{@draft}</textarea>

              <div class="flex items-center gap-1 px-1.5 pb-1.5">
                <label
                  :if={@run.status not in [:running, :stopping]}
                  class={["btn btn-ghost btn-icon btn-sm cursor-pointer", composer_disabled?(assigns) && "pointer-events-none opacity-50"]}
                  title="Attach files or images (or paste / drop)"
                >
                  <.icon name="paperclip" class="h-4 w-4" />
                  <span class="sr-only">Attach files</span>
                  <.live_file_input upload={@uploads.files} class="sr-only" />
                </label>
                <span class="hidden items-center gap-1 text-2xs text-subtle md:flex">
                  <.kbd keys="enter" /> send <.kbd keys="shift+enter" /> newline
                  <span :if={@run.status == :running}>· <.kbd keys="mod+enter" /> steer</span>
                </span>
                <p :if={@submit_error} id={"submit-error-#{@dom_key}"} role="alert" class="min-w-0 flex-1 whitespace-normal break-words px-1 text-xs text-danger" title={@submit_error}>
                  {@submit_error}
                </p>
                <div :if={!@submit_error} class="flex-1"></div>
                <.button
                  :if={@run.status in [:running, :stopping]}
                  id={"stop-#{@dom_key}"}
                  size="sm"
                  variant="danger-soft"
                  icon="square"
                  phx-click="stop"
                  mutation
                  disabled={@run.status == :stopping}
                  title="Stop (⌘.)"
                >
                  {if @run.status == :stopping, do: "Stopping", else: "Stop"}
                </.button>
                <.button
                  type="submit"
                  id={"send-#{@dom_key}"}
                  size="sm"
                  variant="primary"
                  icon="send"
                  mutation
                  disabled={composer_disabled?(assigns)}
                >
                  {send_label(assigns)}
                </.button>
              </div>
            </form>
          </div>
        </div>
      </section>

      <%!-- Inspector --%>
      <aside
        :if={@inspector_open}
        id={"inspector-#{@dom_key}"}
        class="inspector fixed inset-0 z-40 flex flex-col bg-surface md:static md:z-auto md:w-80 md:shrink-0 md:border-l md:border-line lg:w-[22rem]"
        aria-label="Inspector"
      >
        <div class="flex h-11 shrink-0 items-center gap-2 border-b border-line px-3">
          <h2 class="text-[13px] font-semibold">Inspector</h2>
          <button type="button" class="btn btn-ghost btn-icon btn-sm ml-auto" phx-click="close-inspector" aria-label="Close inspector">
            <.icon name="x" class="h-4 w-4" />
          </button>
        </div>
        <.tabs active={@inspector_tab} label="Inspector sections" class="shrink-0 px-3">
          <:tab :for={{id, label, _icon} <- @tabs} id={id} label={label} click="inspector-tab" />
        </.tabs>
        <div class="min-h-0 flex-1 overflow-y-auto p-3 scroll-thin" role="tabpanel">
          <Inspector.tab
            tab={@inspector_tab}
            dom_key={@dom_key}
            session_key={@session_key}
            cwd={@cwd}
            agent_id={@agent_id}
            meta={@meta}
            run={@run}
            last_run_id={@last_run_id}
            context={@context}
            compacting={@compacting}
            plan={@plan}
            todos={@todos}
            processes={@processes}
            subagents={@subagents}
          />
        </div>
      </aside>

      <%!-- Model picker --%>
      <.modal :if={@model_picker} id={"model-picker-#{@dom_key}"} show title="Choose a model" description="Applies to this session from the next run." on_cancel={JS.push("close-model-picker")}>
        <form id={"model-filter-#{@dom_key}"} phx-change="model-filter" phx-submit="model-filter" class="mb-3">
          <input
            name="filter"
            value={@model_filter}
            class="input"
            placeholder="Filter models…"
            autocomplete="off"
            aria-label="Filter models"
            phx-mounted={JS.focus()}
          />
        </form>
        <div :if={@models == :loading} class="flex items-center gap-2 py-6 text-xs text-muted"><.spinner /> Loading models…</div>
        <.callout :if={match?({:error, _}, @models)} tone="warning">{elem(@models, 1)}</.callout>
        <ul :if={is_list(@models)} role="listbox" aria-label="Models" class="max-h-[50vh] space-y-px overflow-y-auto scroll-thin" phx-hook="ListNav" id={"model-list-#{@dom_key}"}>
          <li :for={model <- filtered_models(@models, @model_filter)}>
            <button
              type="button"
              role="option"
              aria-selected={to_string(current_model?(@meta, model))}
              class="menu-item justify-between"
              phx-click="pick-model"
              phx-value-model={State.model_value(model)}
            >
              <span class="min-w-0">
                <span class="block truncate font-mono text-xs">{model.provider}:{model.id}</span>
                <span class="block truncate text-2xs text-subtle">
                  {model.name}{if model.context_window, do: " · #{compact_number(model.context_window)} ctx"}{if model.thinking, do: " · thinking"}{if model.vision, do: " · vision"}
                </span>
              </span>
              <.icon :if={current_model?(@meta, model)} name="check" class="h-3.5 w-3.5 text-accent-text" />
            </button>
          </li>
          <li :if={filtered_models(@models, @model_filter) == []} class="py-4 text-center text-xs text-muted">No models match.</li>
        </ul>
      </.modal>

      <.confirm_dialog
        :if={@plan_exit_confirm}
        id={"plan-exit-#{@dom_key}"}
        title="Exit plan mode?"
        description="This exits plan mode without approving the plan. The agent asks before executing any plan."
        confirm_label="Exit without approving"
        confirm_event="confirm-plan-exit"
        cancel_event="cancel-plan-exit"
        tone="primary"
      />

      <div
        :if={@toast}
        id={"toast-#{@toast.id}"}
        role="status"
        phx-hook="AutoDismiss"
        phx-click="dismiss-toast"
        class={["pointer-events-auto fixed left-1/2 top-16 z-50 flex max-w-[min(28rem,calc(100vw-2rem))] -translate-x-1/2 cursor-pointer items-center gap-2 rounded-lg border bg-elevated px-3 py-2 text-[13px] shadow-pop animate-slide-up", tone_class(@toast.tone)]}
      >
        <span class="text-fg">{@toast.text}</span>
      </div>
    </div>
    """
  end

  defp status_badge(assigns) do
    ~H"""
    <span
      :if={@run.status == :running}
      id={"run-status-#{@dom_key}"}
      class="badge badge-info"
      role="status"
    >
      <.status_dot tone="info" pulse /> Running
    </span>
    <span :if={@run.status == :stopping} id={"run-status-#{@dom_key}"} class="badge badge-warning" role="status">
      <.icon name="loader" class="h-3 w-3 animate-spin" /> Stopping
    </span>
    <span :if={@run.status == :unavailable} id={"run-status-#{@dom_key}"} class="badge badge-warning" role="status">
      <.icon name="alert-triangle" class="h-3 w-3" /> Status unavailable
    </span>
    <span :if={@approvals != []} class="badge badge-warning">
      <.icon name="shield-alert" class="h-3 w-3" /> Needs approval
    </span>
    """
  end

  defp filtered_models(models, filter) do
    filter = String.downcase(String.trim(filter))

    models
    |> Enum.filter(fn model ->
      filter == "" or
        String.contains?(String.downcase("#{model.provider}:#{model.id} #{model.name}"), filter)
    end)
    |> Enum.take(200)
  end

  defp current_model?(meta, model) do
    meta.model in [model.id, State.model_value(model), "#{model.provider}/#{model.id}"]
  end

  defp context_percent(%{data: %{"percentUsed" => pct}}) when is_number(pct), do: pct
  defp context_percent(_), do: nil

  defp gauge_tone(pct) when is_number(pct) and pct >= 90, do: "bg-danger"
  defp gauge_tone(pct) when is_number(pct) and pct >= 70, do: "bg-warning"
  defp gauge_tone(_), do: "bg-accent"

  defp run_state(%{approvals: [_ | _]}), do: "approval"
  defp run_state(%{run: %{status: status}}) when status in [:running, :stopping], do: "running"
  defp run_state(_), do: "idle"

  defp placeholder(%{run: %{status: :running}, control_mode: :followup}),
    do: "Queue a follow-up for after this run…"

  defp placeholder(%{run: %{status: :running}, control_mode: :steer}),
    do: "Steer the current run…"

  defp placeholder(%{run: %{status: :running}, control_mode: :redirect}),
    do: "Redirect: what should Lemon do instead?"

  defp placeholder(%{run: %{status: :stopping}}), do: "Waiting for the run to stop…"
  defp placeholder(%{run: %{status: :unavailable}}), do: "Check run status before sending…"

  defp placeholder(%{plan: %{mode: "plan"}}),
    do: "Describe what to plan… (read-only until you approve)"

  defp placeholder(_), do: "Ask Lemon to do work…"

  defp send_label(%{run: %{status: status}, control_mode: mode})
       when status in [:running, :stopping] do
    case mode do
      :followup -> "Queue"
      :steer -> "Steer"
      :redirect -> "Redirect"
    end
  end

  defp send_label(%{run: %{status: :unavailable}}), do: "Check status first"
  defp send_label(_), do: "Send"

  defp composer_disabled?(assigns),
    do: not assigns.setup_ready? or assigns.run.status == :unavailable

  defp tone_class(:success), do: "border-success/30 bg-success/[0.07] text-success"
  defp tone_class(:info), do: "border-info/30 bg-info/[0.07] text-info"
  defp tone_class(:warning), do: "border-warning/30 bg-warning/[0.07] text-warning"
  defp tone_class(_), do: "border-danger/30 bg-danger/[0.07] text-danger"

  defp tone_role(tone) when tone in [:warning, :danger], do: "alert"
  defp tone_role(_), do: "status"

  defp short_title(key) do
    case SessionKey.parse(key) do
      %{kind: :main, agent_id: agent} ->
        "#{agent} · main"

      %{agent_id: agent} ->
        "#{agent} · #{key |> String.split(":") |> List.last() |> String.slice(0, 12)}"

      _ ->
        String.slice(key, 0, 40)
    end
  rescue
    _ -> String.slice(key, 0, 40)
  end
end
