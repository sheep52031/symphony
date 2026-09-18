defmodule SymphonyElixir.AgentRunner do
  @moduledoc """
  Executes a single tracker work item in its workspace with the configured execution backend.
  """

  require Logger

  alias SymphonyElixir.{
    AgentBackend,
    Config,
    ModelPolicy,
    PromptBuilder,
    Tracker,
    Workflow,
    Workspace
  }

  alias SymphonyElixir.Tracker.Issue

  @type worker_host :: String.t() | nil

  @doc false
  @spec continue_with_issue_for_test(Issue.t(), ([String.t()] -> term())) ::
          {:continue, Issue.t()} | {:done, Issue.t()} | {:error, term()}
  def continue_with_issue_for_test(%Issue{} = issue, issue_state_fetcher)
      when is_function(issue_state_fetcher, 1) do
    continue_with_issue?(issue, issue_state_fetcher)
  end

  @spec run(map(), pid() | nil, keyword()) :: :ok | no_return()
  def run(issue, codex_update_recipient \\ nil, opts \\ []) do
    config_snapshot = Keyword.get(opts, :config_snapshot, Config.settings!())
    opts = Keyword.put_new(opts, :config_snapshot, config_snapshot)

    # The orchestrator owns host retries so one worker lifetime never hops machines.
    worker_host = selected_worker_host(Keyword.get(opts, :worker_host), config_snapshot.worker.ssh_hosts)

    case prepare_model_policy(issue, opts, config_snapshot) do
      {:ok, opts} ->
        Logger.info("Starting agent run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

        case run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.error("Agent run failed for #{issue_context(issue)}: #{inspect(reason)}")
            raise RuntimeError, "Agent run failed for #{issue_context(issue)}: #{inspect(reason)}"
        end

      {:error, reason} ->
        Logger.error("Agent policy preflight failed for #{issue_context(issue)}: #{inspect(reason)}")
        raise RuntimeError, "Agent policy preflight failed for #{issue_context(issue)}: #{inspect(reason)}"
    end
  end

  defp prepare_model_policy(issue, opts, config_snapshot) do
    backend_name = Keyword.get(opts, :backend, config_snapshot.agent.backend)
    supplied_selection = Keyword.get(opts, :model_selection)
    supplied_receipt_path = Keyword.get(opts, :model_selection_receipt_path)

    with {:ok, expected_selection} <- ModelPolicy.resolve(issue, backend_name, config_snapshot),
         :ok <- ModelPolicy.validate_runtime_requirements(backend_name, config_snapshot),
         :ok <- validate_supplied_selection(expected_selection, supplied_selection),
         {:ok, receipt_path} <-
           ensure_selection_receipt(
             issue,
             Keyword.get(opts, :attempt),
             expected_selection,
             supplied_receipt_path,
             config_snapshot
           ) do
      {:ok,
       opts
       |> Keyword.put(:model_selection, expected_selection)
       |> Keyword.put(:model_selection_receipt_path, receipt_path)}
    end
  end

  defp validate_supplied_selection(expected, expected), do: :ok

  defp validate_supplied_selection(expected, supplied),
    do: {:error, {:model_policy_selection_mismatch, %{expected: expected, supplied: supplied}}}

  defp ensure_selection_receipt(_issue, _attempt, nil, nil, _config_snapshot), do: {:ok, nil}

  defp ensure_selection_receipt(_issue, _attempt, _selection, path, _config_snapshot)
       when is_binary(path) do
    if File.regular?(path) do
      {:ok, path}
    else
      {:error, {:model_selection_receipt_missing, path}}
    end
  end

  defp ensure_selection_receipt(issue, attempt, selection, nil, config_snapshot) do
    workspace = planned_workspace_path(issue, config_snapshot)
    ModelPolicy.persist_selection_receipt(workspace, issue, attempt, selection, config_snapshot)
  end

  defp planned_workspace_path(%Issue{} = issue, config_snapshot) do
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()
    workspace_root = Path.expand(config_snapshot.workspace.root, workflow_dir)
    Path.join(workspace_root, Workspace.workspace_key(issue))
  end

  defp run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
    Logger.info("Starting worker attempt for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    config_snapshot = Keyword.get(opts, :config_snapshot, Config.settings!())

    case Workspace.create_for_issue(issue, worker_host, config_snapshot) do
      {:ok, workspace} ->
        send_worker_runtime_info(codex_update_recipient, issue, worker_host, workspace)

        try do
          with :ok <- Workspace.run_before_run_hook(workspace, issue, worker_host, config_snapshot) do
            run_agent_turns(workspace, issue, codex_update_recipient, opts, worker_host)
          end
        after
          Workspace.run_after_run_hook(workspace, issue, worker_host, config_snapshot)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp agent_message_handler(recipient, issue, backend_name) do
    fn message ->
      send_codex_update(recipient, issue, Map.put_new(message, :backend, backend_name))
    end
  end

  defp send_codex_update(recipient, %Issue{id: issue_id}, message)
       when is_binary(issue_id) and is_pid(recipient) do
    send(recipient, {:codex_worker_update, issue_id, message})
    :ok
  end

  defp send_codex_update(_recipient, _issue, _message), do: :ok

  defp send_worker_runtime_info(recipient, %Issue{id: issue_id}, worker_host, workspace)
       when is_binary(issue_id) and is_pid(recipient) and is_binary(workspace) do
    send(
      recipient,
      {:worker_runtime_info, issue_id,
       %{
         worker_host: worker_host,
         workspace_path: workspace
       }}
    )

    :ok
  end

  defp send_worker_runtime_info(_recipient, _issue, _worker_host, _workspace), do: :ok

  defp run_agent_turns(workspace, issue, codex_update_recipient, opts, worker_host) do
    config_snapshot = Keyword.get(opts, :config_snapshot, Config.settings!())
    max_turns = Keyword.get(opts, :max_turns, config_snapshot.agent.max_turns)
    issue_state_fetcher = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issues_by_ids/1)

    with {:ok, backend} <- resolve_backend(opts),
         {:ok, model_selection} <- resolve_model_selection(issue, backend, opts),
         {:ok, selection_receipt_path} <-
           selection_receipt_path(
             workspace,
             issue,
             Keyword.get(opts, :attempt),
             model_selection,
             config_snapshot,
             Keyword.get(opts, :model_selection_receipt_path)
           ),
         :ok <-
           send_model_selection_update(
             codex_update_recipient,
             issue,
             backend,
             model_selection,
             selection_receipt_path
           ),
         {:ok, session} <-
           backend.start_session(
             workspace,
             worker_host: worker_host,
             issue: issue,
             model_selection: model_selection,
             model_selection_receipt_path: selection_receipt_path,
             config_snapshot: config_snapshot,
             backend_command: Keyword.get(opts, :backend_command)
           ) do
      try do
        with :ok <- send_backend_session_update(codex_update_recipient, issue, backend, session) do
          pinned_opts =
            opts
            |> Keyword.put(:model_selection, model_selection)
            |> Keyword.put(:model_selection_receipt_path, selection_receipt_path)

          do_run_agent_turns(
            %{
              backend: backend,
              app_session: session,
              workspace: workspace,
              issue: issue,
              recipient: codex_update_recipient,
              opts: pinned_opts,
              issue_state_fetcher: issue_state_fetcher,
              max_turns: max_turns
            },
            1
          )
        end
      after
        backend.stop_session(session)
      end
    end
  end

  defp do_run_agent_turns(
         %{
           backend: backend,
           app_session: app_session,
           workspace: workspace,
           issue: issue,
           recipient: codex_update_recipient,
           opts: opts,
           issue_state_fetcher: issue_state_fetcher,
           max_turns: max_turns
         } = context,
         turn_number
       ) do
    prompt = build_turn_prompt(issue, opts, turn_number, max_turns)

    with {:ok, turn_session} <-
           backend.run_turn(
             app_session,
             prompt,
             issue,
             on_message: agent_message_handler(codex_update_recipient, issue, backend_name(backend)),
             attempt: Keyword.get(opts, :attempt),
             turn_number: turn_number
           ) do
      Logger.info("Completed agent run for #{issue_context(issue)} session_id=#{turn_session[:session_id]} workspace=#{workspace} turn=#{turn_number}/#{max_turns}")

      case continue_with_issue?(issue, issue_state_fetcher) do
        {:continue, refreshed_issue} when turn_number < max_turns ->
          Logger.info("Continuing agent run for #{issue_context(refreshed_issue)} after normal turn completion turn=#{turn_number}/#{max_turns}")

          do_run_agent_turns(
            %{context | issue: refreshed_issue},
            turn_number + 1
          )

        {:continue, refreshed_issue} ->
          Logger.info("Reached agent.max_turns for #{issue_context(refreshed_issue)} with issue still active; returning control to orchestrator")

          :ok

        {:done, _refreshed_issue} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp resolve_backend(opts) do
    config_snapshot = Keyword.get(opts, :config_snapshot, Config.settings!())
    backend_name = Keyword.get(opts, :backend, config_snapshot.agent.backend)
    AgentBackend.resolve(backend_name)
  end

  defp resolve_model_selection(_issue, _backend, opts) do
    case Keyword.fetch(opts, :model_selection) do
      {:ok, selection} -> {:ok, selection}
      :error -> {:ok, nil}
    end
  end

  defp selection_receipt_path(_workspace, _issue, _attempt, nil, _config_snapshot, _path),
    do: {:ok, nil}

  defp selection_receipt_path(
         _workspace,
         _issue,
         _attempt,
         _selection,
         _config_snapshot,
         path
       )
       when is_binary(path),
       do: {:ok, path}

  defp selection_receipt_path(workspace, issue, attempt, selection, config_snapshot, nil) do
    ModelPolicy.persist_selection_receipt(workspace, issue, attempt, selection, config_snapshot)
  end

  defp send_model_selection_update(_recipient, _issue, _backend, nil, nil), do: :ok

  defp send_model_selection_update(recipient, issue, backend, selection, receipt_path) do
    send_codex_update(recipient, issue, %{
      event: :model_selection_pinned,
      payload: ModelPolicy.receipt_selection(selection),
      model_selection: selection,
      model_selection_receipt_path: receipt_path,
      receipt_path: receipt_path,
      timestamp: DateTime.utc_now(),
      backend: backend_name(backend)
    })
  end

  defp send_backend_session_update(_recipient, _issue, _backend, %{model_attestation_receipt_path: nil}),
    do: :ok

  defp send_backend_session_update(recipient, issue, backend, session) do
    ack_ref = make_ref()

    send_codex_update(recipient, issue, %{
      event: :backend_session_started,
      model_selection: Map.get(session, :model_selection),
      model_selection_receipt_path: Map.get(session, :model_selection_receipt_path),
      model_attestation_receipt_path: Map.get(session, :model_attestation_receipt_path),
      session_id: Map.get(session, :session_id),
      timestamp: DateTime.utc_now(),
      backend: backend_name(backend),
      model_attestation_ack_ref: ack_ref,
      model_attestation_ack_pid: self()
    })

    await_backend_session_ack(recipient, ack_ref)
  end

  defp await_backend_session_ack(recipient, _ack_ref) when not is_pid(recipient), do: :ok

  defp await_backend_session_ack(_recipient, ack_ref) do
    receive do
      {:model_attestation_update_ack, ^ack_ref, :ok} -> :ok
      {:model_attestation_update_ack, ^ack_ref, {:error, reason}} -> {:error, reason}
    after
      5_000 -> {:error, :model_attestation_update_ack_timeout}
    end
  end

  defp backend_name(SymphonyElixir.Codex.AppServer), do: :codex
  defp backend_name(SymphonyElixir.Pi.Backend), do: :pi

  defp build_turn_prompt(issue, opts, 1, _max_turns), do: PromptBuilder.build_prompt(issue, opts)

  defp build_turn_prompt(_issue, _opts, turn_number, max_turns) do
    """
    Continuation guidance:

    - The previous Codex turn completed normally, but the tracker work item is still in an active state.
    - This is continuation turn ##{turn_number} of #{max_turns} for the current agent run.
    - Resume from the current workspace and workpad state instead of restarting from scratch.
    - The original task instructions and prior turn context are already present in this thread, so do not restate them before acting.
    - Focus on the remaining ticket work and do not end the turn while the issue stays active unless you are truly blocked.
    """
  end

  defp continue_with_issue?(%Issue{id: issue_id} = issue, issue_state_fetcher) when is_binary(issue_id) do
    case issue_state_fetcher.([issue_id]) do
      {:ok, [%Issue{} = refreshed_issue | _]} ->
        if active_issue_state?(refreshed_issue.state) and issue_routable?(refreshed_issue) do
          {:continue, refreshed_issue}
        else
          {:done, refreshed_issue}
        end

      {:ok, []} ->
        {:done, issue}

      {:error, reason} ->
        {:error, {:issue_state_refresh_failed, reason}}
    end
  end

  defp continue_with_issue?(issue, _issue_state_fetcher), do: {:done, issue}

  defp active_issue_state?(state_name) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)

    Config.settings!().tracker.active_states
    |> Enum.any?(fn active_state -> normalize_issue_state(active_state) == normalized_state end)
  end

  defp active_issue_state?(_state_name), do: false

  defp issue_routable?(%Issue{} = issue) do
    Issue.routable?(issue, Config.settings!().tracker.required_labels)
  end

  defp selected_worker_host(nil, []), do: nil

  defp selected_worker_host(preferred_host, configured_hosts) when is_list(configured_hosts) do
    hosts =
      configured_hosts
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case preferred_host do
      host when is_binary(host) and host != "" -> host
      _ when hosts == [] -> nil
      _ -> List.first(hosts)
    end
  end

  defp worker_host_for_log(nil), do: "local"
  defp worker_host_for_log(worker_host), do: worker_host

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
