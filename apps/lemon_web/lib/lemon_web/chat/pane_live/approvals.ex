defmodule LemonWeb.Chat.PaneLive.Approvals do
  @moduledoc """
  Approval state management, snapshot installation, live bus events, and
  operator resolution for `LemonWeb.Chat.PaneLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias LemonWeb.Chat.{Backend, Components}
  alias LemonWeb.Rpc

  @approvals_unavailable "Approval status is unavailable."

  def load(key) do
    case Backend.pending_approvals(key) do
      {:ok, pending} -> full_approvals(pending)
      {:error, _} -> []
    end
  end

  def full_approvals(pending) do
    pending
    |> Enum.map(&Components.approval_view/1)
    |> Enum.filter(&is_binary(&1.id))
    |> Enum.sort_by(& &1.requested_at_ms)
  end

  # The snapshot decides which approvals are pending (session, run lineage,
  # expiry); each card keeps the full event or `exec.approvals.get` record with
  # its command, path, arguments and plan. The snapshot's own projection is
  # bounded, so an id without a full record, or a cut collection, rereads the
  # full records; a card left with a truncated projection cannot be approved.
  def install(socket, %{"status" => "ok", "items" => items} = collection)
      when is_list(items) do
    full =
      for %{partial?: false} = card <- socket.assigns.approvals, into: %{}, do: {card.id, card}

    cards =
      items
      |> Enum.map(&Map.put(Components.approval_view(&1), :partial?, true))
      |> Enum.filter(&is_binary(&1.id))
      |> Enum.map(&Map.get(full, &1.id, &1))

    notice = socket.assigns.approval_notice

    socket =
      assign(socket,
        approvals: cards,
        approval_notice: if(notice != @approvals_unavailable, do: notice)
      )

    if collection["truncated"] == true or Enum.any?(cards, & &1.partial?),
      do: complete(socket, collection["truncated"] == true),
      else: socket
  end

  # An unavailable approval owner must never preserve actionable cards.
  def install(socket, _collection),
    do: assign(socket, approvals: [], approval_notice: @approvals_unavailable)

  # Replaces bounded cards with their full records. `unlisted?` also adds
  # pending approvals a cut snapshot collection could not list.
  def complete(socket, unlisted? \\ false) do
    case Backend.pending_approvals(socket.assigns.session_key) do
      {:ok, pending} ->
        full = Map.new(full_approvals(pending), &{&1.id, &1})
        cards = socket.assigns.approvals
        shown = MapSet.new(cards, & &1.id)

        extra =
          if unlisted?,
            do: full |> Map.values() |> Enum.reject(&MapSet.member?(shown, &1.id)),
            else: []

        cards = Enum.map(cards, &Map.get(full, &1.id, &1)) ++ extra
        assign(socket, :approvals, Enum.sort_by(cards, & &1.requested_at_ms))

      {:error, _} ->
        socket
    end
  end

  # The pending store, not the rendered list, decides whether an approval
  # belongs to this session, so a forged id for another session is refused.
  def resolve(socket, id, decision, success_text) do
    key = socket.assigns.session_key

    pending? =
      case Backend.pending_approvals(key) do
        {:ok, pending} -> Enum.any?(pending, &(&1["id"] == id))
        {:error, _} -> :unavailable
      end

    case pending? do
      true ->
        case Backend.resolve_approval(id, decision) do
          :ok ->
            socket
            |> drop(id)
            |> assign(:approval_notice, success_text || decision_text(decision))

          {:error, error} ->
            assign(socket, :approval_notice, Rpc.message(error))
        end

      false ->
        socket
        |> drop(id)
        |> assign(:approval_notice, "That approval is no longer pending for this session.")

      :unavailable ->
        assign(socket, :approval_notice, "Lemon could not check that approval. Try again.")
    end
  end

  def drop(socket, id),
    do: assign(socket, :approvals, Enum.reject(socket.assigns.approvals, &(&1.id == id)))

  def on_requested(socket, payload) do
    approval = Components.approval_view(payload)

    cond do
      payload["sessionKey"] != socket.assigns.session_key ->
        socket

      not is_binary(approval.id) ->
        socket

      Enum.any?(socket.assigns.approvals, &(&1.id == approval.id)) ->
        socket

      true ->
        assign(socket, approvals: socket.assigns.approvals ++ [approval], approval_notice: nil)
    end
  end

  def on_resolved(socket, payload) do
    id = payload["approvalId"]

    if Enum.any?(socket.assigns.approvals, &(&1.id == id)) do
      socket
      |> drop(id)
      |> assign(:approval_notice, resolved_elsewhere(payload["decision"]))
    else
      socket
    end
  end

  defp decision_text("approve_once"), do: "Approved once."
  defp decision_text("approve_session"), do: "Approved for this session."
  defp decision_text("approve_global"), do: "Approved for all future matching calls."
  defp decision_text("deny"), do: "Denied. Lemon will not run that tool call."

  defp resolved_elsewhere("timeout"), do: "An approval request expired."
  defp resolved_elsewhere("expired"), do: "An approval request expired because its run ended."
  defp resolved_elsewhere("cancelled"), do: "An approval request was withdrawn."
  defp resolved_elsewhere(_), do: "An approval was answered elsewhere."
end
