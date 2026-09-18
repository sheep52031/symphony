defmodule SymphonyElixir.ModelPolicy do
  @moduledoc """
  Resolves an issue to an owner-approved logical model tier.

  Provider discovery is deliberately outside this module. A model is selectable only when the
  hash-pinned catalog marks its entitlement, cost boundary, capability order, backend, and probe
  evidence as approved. Tracker retries never influence the selected tier; only the issue state
  can request the single configured promotion.
  """

  alias SymphonyElixir.{Config, Workflow}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Tracker.Issue

  @catalog_schema "symphony/model-entitlement-catalog/v1"
  @receipt_schema "symphony/model-selection-receipt/v1"
  @attestation_receipt_schema "symphony/model-backend-attestation-receipt/v1"
  @policy_authorization_schema "symphony/model-policy-authorization/v1"
  @catalog_sha256_pin_env "SYMPHONY_MODEL_CATALOG_SHA256_PIN"
  @policy_sha256_pin_env "SYMPHONY_MODEL_POLICY_SHA256_PIN"
  @supported_backends ["codex", "pi"]

  @type selection :: %{
          tier: String.t(),
          rank: non_neg_integer(),
          provider: String.t(),
          model: String.t(),
          reasoning: String.t(),
          catalog_revision: String.t(),
          catalog_sha256: String.t(),
          policy_authorization_sha256: String.t(),
          entitlement_evidence: String.t(),
          cost_boundary: String.t(),
          probe_receipt: String.t(),
          backend: String.t(),
          issue_state: String.t(),
          promoted: boolean(),
          promotion_reason: String.t()
        }

  @spec resolve(Issue.t(), String.t() | atom(), Schema.t()) ::
          {:ok, selection() | nil} | {:error, term()}
  def resolve(%Issue{} = issue, backend, settings \\ Config.settings!()) do
    backend_name = normalize_backend(backend)
    policy = settings.model_policy

    cond do
      policy.enabled != true ->
        {:ok, nil}

      backend_name not in @supported_backends ->
        {:error, {:model_policy_backend_unsupported, backend_name}}

      true ->
        with {:ok, issue_state} <- normalize_issue_state(issue.state),
             :ok <- validate_policy_owner_pin(policy, backend_name),
             :ok <- validate_owner_pin(policy.catalog_sha256),
             {:ok, catalog} <- load_catalog(policy),
             {:ok, baseline} <- approved_tier(catalog, policy.baseline_tier),
             {:ok, escalation} <- approved_tier(catalog, policy.escalation_tier),
             :ok <- validate_escalation_step(catalog, baseline, escalation),
             {:ok, selected, promoted, reason} <-
               select_tier(baseline, escalation, issue_state, policy),
             :ok <- backend_entitled(selected, backend_name) do
          {:ok,
           %{
             tier: selected["tier"],
             rank: selected["rank"],
             provider: selected["provider"],
             model: selected["model"],
             reasoning: selected["reasoning"],
             catalog_revision: catalog["revision"],
             catalog_sha256: policy.catalog_sha256,
             policy_authorization_sha256: authorization_sha256(policy, backend_name),
             entitlement_evidence: get_in(selected, ["entitlement", "evidence"]),
             cost_boundary: selected["cost_boundary"],
             probe_receipt: get_in(selected, ["probe", "receipt"]),
             backend: backend_name,
             issue_state: issue.state,
             promoted: promoted,
             promotion_reason: reason
           }}
        end
    end
  end

  @spec validate_runtime_requirements(String.t() | atom(), Schema.t()) :: :ok | {:error, term()}
  def validate_runtime_requirements(backend, %Schema{model_policy: %{enabled: true}} = settings) do
    case normalize_backend(backend) do
      "pi" -> validate_pi_isolation(settings)
      _ -> :ok
    end
  end

  def validate_runtime_requirements(_backend, %Schema{}), do: :ok

  @spec validated_settings(Schema.t()) :: {:ok, Schema.t()} | {:error, term()}
  def validated_settings(%Schema{model_policy: %{enabled: true}} = settings) do
    with {:ok, catalog} <- validate_enabled_settings(settings) do
      settings = put_in(settings.model_policy.catalog, catalog)
      {:ok, put_in(settings.model_policy.catalog_snapshot_sha256, settings.model_policy.catalog_sha256)}
    end
  end

  def validated_settings(%Schema{} = settings), do: {:ok, settings}

  @spec validate_settings(Schema.t()) :: :ok | {:error, term()}
  def validate_settings(%Schema{} = settings) do
    case validated_settings(settings) do
      {:ok, _settings} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec validate_reload(Schema.t(), Schema.t()) :: :ok | {:error, term()}
  def validate_reload(
        %Schema{model_policy: %{enabled: true}},
        %Schema{model_policy: %{enabled: false}}
      ),
      do: {:error, :model_policy_disable_requires_restart}

  def validate_reload(%Schema{}, %Schema{}), do: :ok

  @spec authorization_sha256(Schema.t()) :: String.t()
  def authorization_sha256(%Schema{model_policy: policy, agent: %{backend: backend}}),
    do: authorization_sha256(policy, backend)

  @spec authorization_sha256(map(), String.t() | atom() | nil) :: String.t()
  def authorization_sha256(policy, backend) when is_map(policy) do
    [
      @policy_authorization_schema,
      Map.get(policy, :enabled, false),
      normalize_backend(backend),
      Map.get(policy, :catalog_sha256),
      Map.get(policy, :baseline_tier),
      Map.get(policy, :escalation_tier),
      canonical_states(Map.get(policy, :baseline_states, [])),
      canonical_states(Map.get(policy, :promotion_states, []))
    ]
    |> Enum.map(&length_prefixed/1)
    |> IO.iodata_to_binary()
    |> sha256()
  end

  defp validate_enabled_settings(%Schema{} = settings) do
    backend = settings.agent.backend
    policy = settings.model_policy

    with :ok <- validate_policy_owner_pin(policy, backend),
         :ok <- validate_owner_pin(policy.catalog_sha256),
         {:ok, catalog} <- load_catalog(policy),
         {:ok, baseline} <- approved_tier(catalog, policy.baseline_tier),
         {:ok, escalation} <- approved_tier(catalog, policy.escalation_tier),
         :ok <- validate_escalation_step(catalog, baseline, escalation),
         :ok <- backend_entitled(baseline, backend),
         :ok <- backend_entitled(escalation, backend),
         :ok <- validate_unpinned_commands(settings) do
      {:ok, catalog}
    end
  end

  @spec receipt_directory(Schema.t()) :: Path.t()
  def receipt_directory(settings) do
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()

    root =
      case settings.worker.ssh_hosts do
        hosts when is_list(hosts) and hosts != [] -> workflow_dir
        _ -> Path.expand(settings.workspace.root, workflow_dir)
      end

    Path.join(root, ".symphony/model-selection-receipts")
  end

  @spec recover_backend_attestation_receipt(Path.t() | nil, Schema.t()) :: Path.t() | nil
  def recover_backend_attestation_receipt(nil, _settings), do: nil

  def recover_backend_attestation_receipt(selection_receipt_path, settings)
      when is_binary(selection_receipt_path) do
    directory = Path.expand(receipt_directory(settings))
    expanded_selection_receipt = Path.expand(selection_receipt_path)

    if Path.dirname(expanded_selection_receipt) == directory do
      prefix = Path.basename(expanded_selection_receipt, ".json") <> "-attestation-*.json"

      directory
      |> Path.join(prefix)
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.sort()
      |> List.last()
    end
  end

  @spec persist_selection_receipt(Path.t(), Issue.t(), non_neg_integer() | nil, selection() | nil) ::
          {:ok, Path.t() | nil} | {:error, term()}
  def persist_selection_receipt(workspace, issue, attempt, selection) do
    persist_selection_receipt(workspace, issue, attempt, selection, Config.settings!())
  end

  @spec persist_selection_receipt(
          Path.t(),
          Issue.t(),
          non_neg_integer() | nil,
          selection() | nil,
          Schema.t()
        ) :: {:ok, Path.t() | nil} | {:error, term()}
  def persist_selection_receipt(_workspace, _issue, _attempt, nil, _settings), do: {:ok, nil}

  def persist_selection_receipt(workspace, %Issue{} = issue, attempt, %{} = selection, settings)
      when is_binary(workspace) do
    receipt = %{
      "schema_version" => @receipt_schema,
      "outcome" => "selected",
      "attempt" => normalize_attempt(attempt),
      "selected_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "workspace_path" => workspace,
      "issue" => %{
        "id" => issue.id,
        "identifier" => issue.identifier,
        "state" => issue.state,
        "title" => issue.title
      },
      "selection" => stringify_selection(selection)
    }

    encoded = Jason.encode_to_iodata!(receipt, pretty: true)
    receipt_sha256 = encoded |> IO.iodata_to_binary() |> sha256()

    directory = receipt_directory(settings)

    path =
      Path.join(
        directory,
        "#{safe_receipt_component(issue.identifier)}-attempt-#{pad_attempt(attempt)}-#{receipt_sha256}.json"
      )

    temporary = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(directory),
         :ok <- File.write(temporary, encoded, [:exclusive]),
         :ok <- File.rename(temporary, path) do
      {:ok, path}
    else
      {:error, reason} ->
        File.rm(temporary)
        {:error, {:model_selection_receipt_write_failed, reason}}
    end
  rescue
    error in [ArgumentError, File.Error] -> {:error, {:model_selection_receipt_write_failed, error}}
  end

  @spec persist_backend_attestation(
          Path.t() | nil,
          String.t() | atom(),
          selection() | nil,
          map() | nil,
          map(),
          Schema.t()
        ) :: {:ok, Path.t() | nil} | {:error, term()}
  def persist_backend_attestation(_selection_receipt_path, _backend, nil, _actual, _runtime, _settings),
    do: {:ok, nil}

  def persist_backend_attestation(
        _selection_receipt_path,
        _backend,
        %{} = selection,
        _actual,
        _runtime,
        %Schema{model_policy: %{enabled: false}}
      )
      when map_size(selection) > 0,
      do: {:ok, nil}

  def persist_backend_attestation(
        nil,
        _backend,
        %{} = selection,
        _actual,
        _runtime,
        _settings
      )
      when map_size(selection) > 0,
      do: {:error, {:model_attestation_receipt_missing, :selection_receipt_path}}

  def persist_backend_attestation(
        selection_receipt_path,
        backend,
        %{} = selection,
        %{} = actual,
        %{} = runtime,
        settings
      )
      when is_binary(selection_receipt_path) and map_size(selection) > 0 do
    directory = receipt_directory(settings)
    expanded_directory = Path.expand(directory)
    expanded_selection_receipt = Path.expand(selection_receipt_path)

    cond do
      Path.dirname(expanded_selection_receipt) != expanded_directory ->
        {:error,
         {:model_attestation_receipt_path_untrusted,
          %{
            selection_receipt_path: expanded_selection_receipt,
            receipt_directory: expanded_directory
          }}}

      not File.regular?(expanded_selection_receipt) ->
        {:error, {:model_attestation_receipt_missing, expanded_selection_receipt}}

      true ->
        persist_backend_attestation_receipt(
          directory,
          expanded_selection_receipt,
          backend,
          selection,
          actual,
          runtime
        )
    end
  end

  def persist_backend_attestation(path, _backend, %{}, actual, _runtime, _settings),
    do: {:error, {:model_attestation_receipt_invalid, %{path: path, actual: actual}}}

  defp persist_backend_attestation_receipt(
         directory,
         selection_receipt_path,
         backend,
         selection,
         actual,
         runtime
       ) do
    case File.read(selection_receipt_path) do
      {:ok, selection_receipt_bytes} ->
        receipt = %{
          "schema_version" => @attestation_receipt_schema,
          "outcome" => "attested",
          "attested_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "backend" => normalize_backend(backend),
          "selection_receipt_path" => selection_receipt_path,
          "selection_receipt_sha256" => sha256(selection_receipt_bytes),
          "selection" => stringify_selection(selection),
          "actual" => stringify_keys(actual),
          "runtime" => stringify_keys(runtime)
        }

        encoded = Jason.encode_to_iodata!(receipt, pretty: true)
        receipt_sha256 = encoded |> IO.iodata_to_binary() |> sha256()

        path =
          Path.join(
            directory,
            "#{Path.basename(selection_receipt_path, ".json")}-attestation-#{receipt_sha256}.json"
          )

        temporary = "#{path}.tmp-#{System.unique_integer([:positive])}"
        write_backend_attestation_receipt(temporary, path, directory, encoded)

      {:error, reason} ->
        {:error, {:model_attestation_receipt_read_failed, reason}}
    end
  end

  defp write_backend_attestation_receipt(temporary, path, directory, encoded) do
    with :ok <- File.mkdir_p(directory),
         :ok <- File.write(temporary, encoded, [:exclusive]),
         :ok <- File.rename(temporary, path) do
      {:ok, path}
    else
      {:error, reason} ->
        File.rm(temporary)
        {:error, {:model_attestation_receipt_write_failed, reason}}
    end
  end

  @spec receipt_selection(selection() | nil) :: map() | nil
  def receipt_selection(nil), do: nil
  def receipt_selection(%{} = selection), do: stringify_selection(selection)

  defp load_catalog(%{
         catalog: %{} = catalog,
         catalog_sha256: catalog_sha256,
         catalog_snapshot_sha256: catalog_sha256
       }),
       do: {:ok, catalog}

  defp load_catalog(policy) do
    path = catalog_path(policy.catalog_path)

    with {:ok, bytes} <- File.read(path),
         actual_sha256 <- sha256(bytes),
         :ok <- verify_catalog_digest(policy.catalog_sha256, actual_sha256),
         {:ok, decoded} <- Jason.decode(bytes),
         {:ok, catalog} <- validate_catalog(decoded) do
      {:ok, catalog}
    else
      {:error, %Jason.DecodeError{} = reason} ->
        {:error, {:model_catalog_invalid_json, path, reason.position}}

      {:error, reason} when reason in [:enoent, :eacces, :eisdir] ->
        {:error, {:model_catalog_unreadable, path, reason}}

      {:error, _reason} = error ->
        error
    end
  end

  defp validate_pi_isolation(settings) do
    case System.find_executable("bwrap") do
      nil ->
        {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}}

      bwrap ->
        probe_root =
          Path.join(
            controller_workspace_root(settings),
            ".symphony-model-policy-probe-#{System.unique_integer([:positive])}"
          )

        workspace = Path.join(probe_root, "workspace")
        workspace_evidence = Path.join(workspace, "evidence")
        evidence_directory = Path.join(probe_root, "evidence")
        marker = Path.join(evidence_directory, "controller-only-marker")

        try do
          with :ok <- File.mkdir_p(workspace_evidence),
               :ok <- File.mkdir_p(evidence_directory),
               :ok <- File.write(marker, "controller-only") do
            args = [
              "--die-with-parent",
              "--new-session",
              "--unshare-pid",
              "--ro-bind",
              "/",
              "/",
              "--dev-bind",
              "/dev",
              "/dev",
              "--proc",
              "/proc",
              "--bind",
              workspace,
              workspace,
              "--bind",
              evidence_directory,
              workspace_evidence,
              "--tmpfs",
              workspace_evidence,
              "--chdir",
              workspace,
              "/bin/sh",
              "-c",
              "test ! -e evidence/controller-only-marker"
            ]

            case System.cmd(bwrap, args, stderr_to_stdout: true) do
              {_output, 0} -> :ok
              {_output, _status} -> {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}}
            end
          else
            {:error, _reason} ->
              {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}}
          end
        after
          File.rm_rf(probe_root)
        end
    end
  end

  defp catalog_path(path) when is_binary(path) do
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()
    Path.expand(path, workflow_dir)
  end

  defp verify_catalog_digest(expected, actual) when expected == actual, do: :ok

  defp verify_catalog_digest(expected, actual),
    do: {:error, {:model_catalog_digest_mismatch, expected, actual}}

  defp validate_catalog(
         %{
           "schema_version" => @catalog_schema,
           "revision" => revision,
           "tiers" => tiers
         } = catalog
       )
       when is_binary(revision) and is_list(tiers) do
    cond do
      String.trim(revision) == "" ->
        {:error, {:model_catalog_invalid, :revision}}

      tiers == [] ->
        {:error, {:model_catalog_invalid, :tiers_empty}}

      true ->
        with :ok <- validate_tiers(tiers),
             :ok <- unique_field(tiers, "tier"),
             :ok <- unique_field(tiers, "rank") do
          {:ok, catalog}
        end
    end
  end

  defp validate_catalog(_catalog), do: {:error, {:model_catalog_invalid, :schema}}

  defp validate_tiers(tiers) do
    tiers
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {tier, index}, :ok ->
      case validate_tier(tier) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:model_catalog_invalid_tier, index, reason}}}
      end
    end)
  end

  defp validate_tier(%{} = tier) do
    required_strings = ["tier", "provider", "model", "reasoning"]

    cond do
      Enum.any?(required_strings, &(not present_string?(tier[&1]))) ->
        {:error, :identity}

      not is_integer(tier["rank"]) or tier["rank"] < 0 ->
        {:error, :rank}

      not is_list(tier["backends"]) or tier["backends"] == [] or
          Enum.any?(tier["backends"], &(&1 not in @supported_backends)) ->
        {:error, :backends}

      get_in(tier, ["entitlement", "status"]) == "approved" ->
        validate_approved_tier(tier)

      true ->
        :ok
    end
  end

  defp validate_tier(_tier), do: {:error, :shape}

  defp validate_approved_tier(tier) do
    cond do
      not present_string?(get_in(tier, ["entitlement", "evidence"])) ->
        {:error, :entitlement_evidence}

      not present_string?(tier["cost_boundary"]) ->
        {:error, :cost_boundary}

      get_in(tier, ["probe", "status"]) != "passed" ->
        {:error, :probe_status}

      not present_string?(get_in(tier, ["probe", "receipt"])) ->
        {:error, :probe_receipt}

      true ->
        :ok
    end
  end

  defp unique_field(tiers, field) do
    values = Enum.map(tiers, &Map.get(&1, field))
    if Enum.uniq(values) == values, do: :ok, else: {:error, {:model_catalog_duplicate, field}}
  end

  defp approved_tier(catalog, tier_name) do
    case Enum.find(catalog["tiers"], fn tier ->
           tier["tier"] == tier_name and get_in(tier, ["entitlement", "status"]) == "approved"
         end) do
      nil -> {:error, {:model_tier_unavailable, tier_name}}
      tier -> {:ok, tier}
    end
  end

  defp validate_escalation_step(catalog, baseline, escalation) do
    intervening =
      catalog["tiers"]
      |> Enum.filter(fn tier ->
        get_in(tier, ["entitlement", "status"]) == "approved" and
          tier["rank"] > baseline["rank"] and tier["rank"] < escalation["rank"]
      end)

    cond do
      escalation["rank"] <= baseline["rank"] ->
        {:error, {:model_escalation_not_higher, %{baseline_tier: baseline["tier"], escalation_tier: escalation["tier"]}}}

      intervening != [] ->
        {:error,
         {:model_escalation_not_next_approved_tier,
          %{
            baseline_tier: baseline["tier"],
            escalation_tier: escalation["tier"],
            intervening_tiers: Enum.map(intervening, & &1["tier"])
          }}}

      true ->
        :ok
    end
  end

  defp select_tier(baseline, escalation, issue_state, policy) do
    cond do
      issue_state in (policy.baseline_states || []) ->
        {:ok, baseline, false, "baseline_tracker_state:#{issue_state}"}

      issue_state in (policy.promotion_states || []) ->
        {:ok, escalation, true, "formal_tracker_state:#{issue_state}"}

      true ->
        {:error, {:model_policy_state_not_authorized, issue_state}}
    end
  end

  defp backend_entitled(tier, backend) do
    if backend in tier["backends"] do
      :ok
    else
      {:error, {:model_backend_not_entitled, tier["tier"], backend}}
    end
  end

  defp validate_unpinned_commands(settings) do
    checks = [
      {:pi, settings.pi.command, ~r/(?:^|\s)--(?:provider|model|thinking)(?:=|\s)/u},
      {:codex, settings.codex.command, ~r/(?:^|\s)(?:-m|--model)(?:=|\s)|model(?:_provider|_reasoning_effort)?\s*=/u}
    ]

    case Enum.find(checks, fn {_backend, command, pattern} ->
           is_binary(command) and Regex.match?(pattern, command)
         end) do
      nil -> :ok
      {backend, _command, _pattern} -> {:error, {:model_pinned_in_backend_command, backend}}
    end
  end

  defp normalize_issue_state(state) when is_binary(state) do
    normalized = Schema.normalize_issue_state(state)
    if normalized == "", do: {:error, {:model_policy_invalid_issue_state, state}}, else: {:ok, normalized}
  end

  defp normalize_issue_state(state), do: {:error, {:model_policy_invalid_issue_state, state}}

  defp normalize_backend(backend) when is_atom(backend), do: Atom.to_string(backend)
  defp normalize_backend(backend) when is_binary(backend), do: backend |> String.trim() |> String.downcase()
  defp normalize_backend(backend), do: inspect(backend)

  defp normalize_attempt(attempt) when is_integer(attempt) and attempt >= 0, do: attempt
  defp normalize_attempt(_attempt), do: 0

  defp pad_attempt(attempt) do
    attempt |> normalize_attempt() |> Integer.to_string() |> String.pad_leading(4, "0")
  end

  defp controller_workspace_root(settings) do
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()
    Path.expand(settings.workspace.root, workflow_dir)
  end

  defp validate_policy_owner_pin(policy, backend) do
    expected_sha256 = authorization_sha256(policy, backend)

    case Config.model_policy_sha256_pin() do
      nil ->
        {:error, {:model_policy_owner_pin_missing, @policy_sha256_pin_env}}

      pin when pin == expected_sha256 ->
        :ok

      pin ->
        {:error, {:model_policy_owner_pin_mismatch, expected_sha256, pin}}
    end
  end

  defp validate_owner_pin(expected_sha256) do
    case Config.model_catalog_sha256_pin() do
      nil ->
        {:error, {:model_catalog_owner_pin_missing, @catalog_sha256_pin_env}}

      pin when pin == expected_sha256 ->
        :ok

      pin ->
        {:error, {:model_catalog_owner_pin_mismatch, expected_sha256, pin}}
    end
  end

  defp stringify_selection(selection) do
    Map.new(selection, fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), stringify_keys(nested)} end)
  end

  defp stringify_keys(value) when is_list(value), do: Enum.map(value, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp canonical_states(states) do
    states
    |> Enum.sort()
    |> Enum.map(&length_prefixed/1)
    |> IO.iodata_to_binary()
  end

  defp length_prefixed(value) do
    value = to_string(value)
    [Integer.to_string(byte_size(value)), ":", value, ";"]
  end

  defp safe_receipt_component(value) do
    value
    |> to_string()
    |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "unknown"
      safe -> safe
    end
  end

  defp present_string?(value), do: is_binary(value) and String.trim(value) != ""
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
