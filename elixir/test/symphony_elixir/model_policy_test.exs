defmodule SymphonyElixir.ModelPolicyTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.ModelPolicy

  test "selects baseline for normal states and exactly one approved promotion for Rework" do
    {catalog_path, digest} = write_catalog!(catalog())

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: digest,
      model_baseline_tier: "baseline",
      model_promotion_states: [" Rework "]
    )

    settings = Config.settings!()

    todo = %Issue{id: "todo", identifier: "MT-1", title: "Baseline", state: "Todo"}
    rework = %Issue{id: "rework", identifier: "MT-2", title: "Escalate", state: "Rework"}

    assert {:ok,
            %{
              tier: "baseline",
              model: "gpt-baseline",
              reasoning: "high",
              promoted: false,
              catalog_revision: "owner-approved-2026-09-18"
            }} = ModelPolicy.resolve(todo, :pi, settings)

    assert {:ok, %{tier: "baseline"}} = ModelPolicy.resolve(todo, " PI ", settings)
    assert {:ok, %{tier: "baseline"}} = ModelPolicy.resolve(todo, :pi)

    assert {:ok,
            %{
              tier: "escalation",
              model: "gpt-escalation",
              reasoning: "xhigh",
              promoted: true,
              promotion_reason: "formal_tracker_state:rework"
            }} = ModelPolicy.resolve(rework, :pi, settings)
  end

  test "validates backend runtime requirements without provider discovery" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)

    assert :ok = ModelPolicy.validate_settings(settings)
    assert is_binary(ModelPolicy.authorization_sha256(settings))
    assert :ok = ModelPolicy.validate_runtime_requirements("codex", settings)
    assert :ok = ModelPolicy.validate_runtime_requirements(:pi, settings)

    previous_path = System.get_env("PATH")
    fake_bwrap_root = Path.join(System.tmp_dir!(), "symphony-fake-bwrap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(fake_bwrap_root)
    fake_bwrap = Path.join(fake_bwrap_root, "bwrap")
    File.write!(fake_bwrap, "#!/bin/sh\nexit 37\n")
    File.chmod!(fake_bwrap, 0o755)
    System.put_env("PATH", fake_bwrap_root)

    assert {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}} =
             ModelPolicy.validate_runtime_requirements(:pi, settings)

    System.put_env("PATH", previous_path)
    bad_root = Path.join(System.tmp_dir!(), "symphony-model-policy-probe-file-#{System.unique_integer([:positive])}")
    File.write!(bad_root, "not-a-directory")
    bad_settings = %{settings | workspace: %{settings.workspace | root: bad_root}}
    on_exit(fn -> File.rm(bad_root) end)

    assert {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}} =
             ModelPolicy.validate_runtime_requirements(:pi, bad_settings)

    System.put_env("PATH", Path.join(System.tmp_dir!(), "symphony-no-bwrap"))

    assert {:error, {:model_policy_evidence_isolation_unavailable, :pi, "bwrap"}} =
             ModelPolicy.validate_runtime_requirements(:pi, settings)

    on_exit(fn ->
      restore_env("PATH", previous_path)
      File.rm_rf(fake_bwrap_root)
    end)
  end

  test "owner pin is mandatory and must match the workflow digest" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)

    System.delete_env("SYMPHONY_MODEL_POLICY_SHA256_PIN")

    assert {:error, {:model_policy_owner_pin_missing, "SYMPHONY_MODEL_POLICY_SHA256_PIN"}} =
             ModelPolicy.validate_settings(settings)

    System.put_env(
      "SYMPHONY_MODEL_POLICY_SHA256_PIN",
      ModelPolicy.authorization_sha256(settings)
    )

    System.delete_env("SYMPHONY_MODEL_CATALOG_SHA256_PIN")

    assert {:error, {:model_catalog_owner_pin_missing, "SYMPHONY_MODEL_CATALOG_SHA256_PIN"}} =
             ModelPolicy.validate_settings(settings)

    different_digest = String.duplicate("f", 64)
    System.put_env("SYMPHONY_MODEL_CATALOG_SHA256_PIN", different_digest)

    assert {:error, {:model_catalog_owner_pin_mismatch, ^digest, ^different_digest}} =
             ModelPolicy.validate_settings(settings)
  end

  test "validated settings retain the last good catalog snapshot" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)
    issue = %Issue{id: "snapshot", identifier: "MT-SNAPSHOT", title: "Snapshot", state: "Todo"}

    assert {:ok, snapshot} = ModelPolicy.validated_settings(settings)
    File.write!(catalog_path, "not-json")

    assert {:ok, %{model: "gpt-baseline"}} = ModelPolicy.resolve(issue, :pi, snapshot)
  end

  test "keeps controller evidence local for remote workers and recovers attestations" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)
    remote_settings = %{settings | worker: %{settings.worker | ssh_hosts: ["worker-a"]}}
    workflow_dir = Workflow.workflow_file_path() |> Path.expand() |> Path.dirname()
    receipt_directory = ModelPolicy.receipt_directory(remote_settings)
    selection_path = Path.join(receipt_directory, "MT-REMOTE-attempt-0001-selection.json")
    attestation_path = Path.join(receipt_directory, "MT-REMOTE-attempt-0001-selection-attestation-deadbeef.json")

    refute String.starts_with?(receipt_directory, Path.expand(remote_settings.workspace.root))
    assert String.starts_with?(receipt_directory, workflow_dir)

    File.mkdir_p!(receipt_directory)
    File.write!(selection_path, "selection")
    File.write!(attestation_path, "attestation")

    assert ModelPolicy.recover_backend_attestation_receipt(selection_path, remote_settings) ==
             attestation_path

    File.rm_rf!(Path.dirname(receipt_directory))
  end

  test "enabled policy cannot be disabled by hot reload" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)
    disabled = %{settings | model_policy: %{settings.model_policy | enabled: false}}

    assert {:error, :model_policy_disable_requires_restart} =
             ModelPolicy.validate_reload(settings, disabled)

    assert :ok = ModelPolicy.validate_reload(disabled, settings)
  end

  test "owner policy pin binds the exact state-to-tier mapping" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)

    changed_mapping = %{
      settings
      | model_policy: %{settings.model_policy | promotion_states: ["human review"]}
    }

    assert {:error, {:model_policy_owner_pin_mismatch, expected, actual}} =
             ModelPolicy.validate_settings(changed_mapping)

    assert expected != actual
  end

  test "startup rejects inferred, misordered, or backend-ineligible escalation" do
    with_intermediate =
      catalog()
      |> update_in(["tiers"], fn tiers ->
        tiers = Enum.reject(tiers, &(&1["tier"] == "discovered-only"))
        [tier("intermediate", 1, "gpt-intermediate", "high") | tiers]
      end)

    {intermediate_path, intermediate_digest} = write_catalog!(with_intermediate)

    assert {:error, {:model_escalation_not_next_approved_tier, %{intervening_tiers: ["intermediate"]}}} =
             ModelPolicy.validate_settings(settings_for_catalog(intermediate_path, intermediate_digest))

    escalation_ineligible =
      catalog()
      |> update_in(["tiers"], fn tiers ->
        Enum.map(tiers, fn
          %{"tier" => "escalation"} = tier -> Map.put(tier, "backends", ["codex"])
          tier -> tier
        end)
      end)

    {ineligible_path, ineligible_digest} = write_catalog!(escalation_ineligible)

    assert {:error, {:model_backend_not_entitled, "escalation", "pi"}} =
             ModelPolicy.validate_settings(settings_for_catalog(ineligible_path, ineligible_digest))

    misordered =
      catalog()
      |> update_in(["tiers"], fn tiers ->
        Enum.map(tiers, fn
          %{"tier" => "baseline"} = tier -> Map.put(tier, "rank", 2)
          %{"tier" => "escalation"} = tier -> Map.put(tier, "rank", 1)
          %{"tier" => "discovered-only"} = tier -> Map.put(tier, "rank", 3)
        end)
      end)

    {misordered_path, misordered_digest} = write_catalog!(misordered)

    assert {:error, {:model_escalation_not_higher, %{baseline_tier: "baseline", escalation_tier: "escalation"}}} =
             ModelPolicy.validate_settings(settings_for_catalog(misordered_path, misordered_digest))
  end

  test "provider-visible or denied models never become selectable catalog tiers" do
    denied_catalog =
      catalog()
      |> put_in(["tiers"], [
        tier("baseline", 0, "gpt-baseline", "high"),
        %{
          "tier" => "visible-but-unverified",
          "rank" => 1,
          "provider" => "openai-codex",
          "model" => "gpt-discovered",
          "reasoning" => "xhigh",
          "backends" => ["pi"],
          "entitlement" => %{"status" => "unverified"}
        }
      ])

    {catalog_path, digest} = write_catalog!(denied_catalog)

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: digest
    )

    assert {:error, {:model_tier_unavailable, "escalation"}} = Config.validate!()
  end

  test "fails closed for a changed catalog, unsupported backend entitlement, and static command pin" do
    {catalog_path, digest} = write_catalog!(catalog())

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: String.duplicate("0", 64)
    )

    assert {:error, {:model_catalog_digest_mismatch, _, ^digest}} = Config.validate!()

    codex_only =
      catalog()
      |> update_in(["tiers"], fn tiers ->
        Enum.map(tiers, &Map.put(&1, "backends", ["codex"]))
      end)

    {codex_path, codex_digest} = write_catalog!(codex_only)

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      model_policy_enabled: true,
      model_catalog_path: codex_path,
      model_catalog_sha256: codex_digest
    )

    assert {:error, {:model_backend_not_entitled, "baseline", "pi"}} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: digest,
      pi_command: "pi --mode rpc --model gpt-escalation"
    )

    assert {:error, {:model_pinned_in_backend_command, :pi}} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "codex",
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: digest,
      codex_command: "codex --config model_provider=other app-server"
    )

    assert {:error, {:model_pinned_in_backend_command, :codex}} = Config.validate!()
  end

  test "pins the baseline for the whole attempt even if a continuation observes Rework" do
    test_root = Path.join(System.tmp_dir!(), "symphony-model-immutable-#{System.unique_integer([:positive])}")
    workspace_root = Path.join(test_root, "workspaces")
    pi_script = Path.join(test_root, "baseline-pi")
    File.mkdir_p!(test_root)
    write_runner_pi!(pi_script)
    {catalog_path, digest} = write_catalog!(catalog())

    write_workflow_file!(Workflow.workflow_file_path(),
      agent_backend: "pi",
      tracker_active_states: ["Todo", "In Progress", "Rework"],
      workspace_root: workspace_root,
      pi_command: pi_script,
      model_policy_enabled: true,
      model_catalog_path: catalog_path,
      model_catalog_sha256: digest
    )

    issue = %Issue{
      id: "immutable",
      identifier: "MT-IMMUTABLE",
      title: "Immutable",
      state: "Todo",
      dispatchable: true
    }

    calls = :counters.new(1, [])

    fetcher = fn _ids ->
      :counters.add(calls, 1, 1)
      call = :counters.get(calls, 1)

      case call do
        1 -> {:ok, [%{issue | state: "Rework"}]}
        _ -> {:ok, []}
      end
    end

    try do
      {:ok, selection} = ModelPolicy.resolve(issue, :pi, Config.settings!())

      assert :ok =
               AgentRunner.run(issue, nil,
                 attempt: 7,
                 max_turns: 2,
                 issue_state_fetcher: fetcher,
                 model_selection: selection
               )

      workspace = Path.join(workspace_root, issue.identifier)

      selection_path =
        workspace_root
        |> Path.join(".symphony/model-selection-receipts/MT-IMMUTABLE-*.json")
        |> Path.wildcard()
        |> Enum.find(&(not String.contains?(&1, "-attestation-")))

      selection_receipt = selection_path |> File.read!() |> Jason.decode!()
      assert selection_receipt["attempt"] == 7
      assert selection_receipt["selection"]["tier"] == "baseline"
      assert selection_receipt["selection"]["promoted"] == false

      attestation_path =
        workspace_root
        |> Path.join(".symphony/model-selection-receipts/MT-IMMUTABLE-*-attestation-*.json")
        |> Path.wildcard()
        |> List.first()

      attestation = attestation_path |> File.read!() |> Jason.decode!()
      assert attestation["backend"] == "pi"
      assert attestation["actual"]["model"] == "gpt-baseline"

      completion_receipts =
        Path.wildcard(Path.join(workspace, ".symphony/attempt-receipts/attempt-0007-turn-*.json"))
        |> Enum.map(&(File.read!(&1) |> Jason.decode!()))

      assert length(completion_receipts) == 2
      assert Enum.all?(completion_receipts, &(&1["model_selection"]["tier"] == "baseline"))
      assert Enum.all?(completion_receipts, &(&1["model_selection"]["model"] == "gpt-baseline"))
    after
      File.rm_rf(test_root)
    end
  end

  test "fails closed for malformed catalogs, invalid issues, and invalid backends" do
    valid_tier = tier("baseline", 0, "gpt-baseline", "high")

    cases = [
      {"not-json", :invalid_json},
      {Jason.encode!(%{"schema_version" => "wrong", "revision" => "r", "tiers" => [valid_tier]}), :invalid_schema},
      {Jason.encode!(%{
         "schema_version" => "symphony/model-entitlement-catalog/v1",
         "revision" => " ",
         "tiers" => [valid_tier]
       }), :blank_revision},
      {Jason.encode!(%{
         "schema_version" => "symphony/model-entitlement-catalog/v1",
         "revision" => "r",
         "tiers" => [42]
       }), :invalid_tier_shape},
      {Jason.encode!(%{
         "schema_version" => "symphony/model-entitlement-catalog/v1",
         "revision" => "r",
         "tiers" => [put_in(valid_tier, ["entitlement", "evidence"], "")]
       }), :missing_entitlement_evidence},
      {Jason.encode!(%{
         "schema_version" => "symphony/model-entitlement-catalog/v1",
         "revision" => "r",
         "tiers" => [tier("other", 0, "gpt-other", "high")]
       }), :missing_baseline}
    ]

    Enum.each(cases, fn {bytes, expected_case} ->
      {path, digest} = write_catalog_bytes!(bytes)
      settings = settings_for_catalog(path, digest)

      assert {:error, _reason} = ModelPolicy.validate_settings(settings),
             "expected #{expected_case} catalog to fail"
    end)

    missing_path = Path.join(Path.dirname(Workflow.workflow_file_path()), "missing-catalog.json")

    assert {:error, {:model_catalog_unreadable, ^missing_path, :enoent}} =
             ModelPolicy.validate_settings(settings_for_catalog(missing_path, String.duplicate("0", 64)))

    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)

    assert {:error, {:model_policy_invalid_issue_state, nil}} =
             ModelPolicy.resolve(%Issue{id: "bad", state: nil}, :pi, settings)

    assert {:error, {:model_policy_state_not_authorized, "human review"}} =
             ModelPolicy.resolve(%Issue{id: "bad-state", state: "Human Review"}, :pi, settings)

    assert {:error, {:model_policy_invalid_issue_state, "   "}} =
             ModelPolicy.resolve(%Issue{id: "blank-state", state: "   "}, :pi, settings)

    assert {:error, {:model_policy_backend_unsupported, "123"}} =
             ModelPolicy.resolve(%Issue{id: "bad", state: "Todo"}, 123, settings)
  end

  test "validates non-blank logical tier config" do
    assert {:error, {:invalid_workflow_config, errors}} =
             Schema.parse(%{
               "model_policy" => %{
                 "enabled" => true,
                 "catalog_path" => "catalog.json",
                 "catalog_sha256" => String.duplicate("a", 64),
                 "baseline_tier" => ""
               }
             })

    assert errors =~ "model_policy.baseline_tier can't be blank"
  end

  test "requires non-empty disjoint model state allowlists" do
    policy = %{
      "enabled" => true,
      "catalog_path" => "catalog.json",
      "catalog_sha256" => String.duplicate("a", 64)
    }

    assert {:error, {:invalid_workflow_config, empty_errors}} =
             Schema.parse(%{
               "model_policy" => Map.merge(policy, %{"baseline_states" => [], "promotion_states" => []})
             })

    assert empty_errors =~ "model_policy.baseline_states must include at least one state"
    assert empty_errors =~ "model_policy.promotion_states must include at least one state"

    assert {:error, {:invalid_workflow_config, overlap_errors}} =
             Schema.parse(%{
               "model_policy" =>
                 Map.merge(policy, %{
                   "baseline_states" => ["Todo", "Rework"],
                   "promotion_states" => [" rework "]
                 })
             })

    assert overlap_errors =~ "model_policy.promotion_states must not overlap baseline_states"
  end

  test "reports selection receipt persistence failures without leaving partial evidence" do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "symphony-model-receipt-failure-#{System.unique_integer([:positive])}"
      )

    workspace_root = Path.join(workspace, "root")
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)
    receipt_directory = Path.join(workspace_root, ".symphony/model-selection-receipts")
    File.mkdir_p!(Path.dirname(receipt_directory))
    File.write!(receipt_directory, "not-a-directory")
    issue = %Issue{id: "receipt-failure", identifier: "MT-FAIL", title: "Failure", state: "Todo"}

    try do
      assert {:error, {:model_selection_receipt_write_failed, :enotdir}} =
               ModelPolicy.persist_selection_receipt(workspace, issue, nil, %{tier: "baseline"})

      assert {:error, {:model_selection_receipt_write_failed, %ArgumentError{}}} =
               ModelPolicy.persist_selection_receipt(workspace, issue, nil, %{"invalid-key" => true})
    after
      File.rm_rf(workspace)
    end
  end

  test "fails closed when backend attestation evidence is missing or untrusted" do
    {catalog_path, digest} = write_catalog!(catalog())
    settings = settings_for_catalog(catalog_path, digest)
    selection = %{tier: "baseline"}
    actual = %{provider: "openai-codex", model: "gpt-baseline", reasoning: "high"}

    assert {:error, {:model_attestation_receipt_missing, :selection_receipt_path}} =
             ModelPolicy.persist_backend_attestation(
               nil,
               :codex,
               selection,
               actual,
               %{},
               settings
             )

    assert {:error, {:model_attestation_receipt_path_untrusted, _}} =
             ModelPolicy.persist_backend_attestation(
               "/tmp/selection.json",
               :codex,
               selection,
               actual,
               %{},
               settings
             )

    missing_path = Path.join(ModelPolicy.receipt_directory(settings), "missing-selection.json")

    assert {:error, {:model_attestation_receipt_missing, ^missing_path}} =
             ModelPolicy.persist_backend_attestation(
               missing_path,
               :codex,
               selection,
               actual,
               %{},
               settings
             )

    if match?({:unix, _}, :os.type()) do
      read_root = Path.join(System.tmp_dir!(), "symphony-model-policy-read-#{System.unique_integer([:positive])}")
      read_settings = %{settings | workspace: %{settings.workspace | root: read_root}}
      read_directory = ModelPolicy.receipt_directory(read_settings)
      File.mkdir_p!(read_directory)
      unreadable_path = Path.join(read_directory, "unreadable.json")
      File.write!(unreadable_path, "controller receipt")
      File.chmod!(unreadable_path, 0o000)

      on_exit(fn ->
        File.chmod(unreadable_path, 0o600)
        File.rm_rf(read_root)
      end)

      assert {:error, {:model_attestation_receipt_read_failed, _reason}} =
               ModelPolicy.persist_backend_attestation(
                 unreadable_path,
                 :codex,
                 selection,
                 actual,
                 %{},
                 read_settings
               )

      write_root = Path.join(System.tmp_dir!(), "symphony-model-policy-write-#{System.unique_integer([:positive])}")
      write_settings = %{settings | workspace: %{settings.workspace | root: write_root}}
      write_directory = ModelPolicy.receipt_directory(write_settings)
      File.mkdir_p!(write_directory)
      selection_path = Path.join(write_directory, "selection.json")
      File.write!(selection_path, "controller receipt")
      File.chmod!(write_directory, 0o555)

      on_exit(fn ->
        File.chmod(write_directory, 0o755)
        File.rm_rf(write_root)
      end)

      assert {:error, {:model_attestation_receipt_write_failed, _reason}} =
               ModelPolicy.persist_backend_attestation(
                 selection_path,
                 :codex,
                 selection,
                 actual,
                 %{},
                 write_settings
               )
    end

    assert {:error, {:model_attestation_receipt_invalid, %{actual: true}}} =
             ModelPolicy.persist_backend_attestation(
               missing_path,
               :codex,
               %{},
               true,
               %{},
               settings
             )
  end

  test "persists a content-bound selection receipt before backend execution" do
    workspace = Path.join(System.tmp_dir!(), "symphony-model-receipt-#{System.unique_integer([:positive])}")
    workspace_root = Path.join(workspace, "root")
    issue_workspace = Path.join(workspace_root, "MT-3")
    File.mkdir_p!(issue_workspace)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

    issue = %Issue{id: "receipt", identifier: "MT-3", title: "Receipt", state: "Rework"}

    selection = %{
      tier: "escalation",
      rank: 1,
      provider: "openai-codex",
      model: "gpt-escalation",
      reasoning: "xhigh",
      catalog_revision: "owner-approved-2026-09-18",
      catalog_sha256: String.duplicate("a", 64),
      entitlement_evidence: "owner-decision:1",
      cost_boundary: "subscription-only",
      probe_receipt: "probe:2",
      backend: "pi",
      issue_state: "Rework",
      promoted: true,
      promotion_reason: "formal_tracker_state:rework"
    }

    try do
      assert {:ok, nil} = ModelPolicy.persist_selection_receipt(issue_workspace, issue, nil, nil)
      assert ModelPolicy.receipt_selection(nil) == nil

      assert {:ok, receipt_path} =
               ModelPolicy.persist_selection_receipt(issue_workspace, issue, 4, selection)

      assert String.starts_with?(
               Path.expand(receipt_path),
               Path.expand(Path.join(workspace_root, ".symphony/model-selection-receipts"))
             )

      receipt = receipt_path |> File.read!() |> Jason.decode!()
      assert receipt["schema_version"] == "symphony/model-selection-receipt/v1"
      assert receipt["attempt"] == 4
      assert receipt["issue"]["state"] == "Rework"
      assert receipt["selection"]["model"] == "gpt-escalation"
      assert receipt["selection"]["catalog_sha256"] == String.duplicate("a", 64)
      assert receipt["selection"]["promotion_reason"] == "formal_tracker_state:rework"

      unsafe_identifier_issue = %{issue | id: "unsafe-receipt", identifier: "///"}

      assert {:ok, unsafe_identifier_path} =
               ModelPolicy.persist_selection_receipt(
                 issue_workspace,
                 unsafe_identifier_issue,
                 5,
                 selection
               )

      assert Path.basename(unsafe_identifier_path) =~ "unknown-attempt-0005-"
    after
      File.rm_rf(workspace)
    end
  end

  defp write_runner_pi!(path) do
    File.write!(path, """
    #!/bin/sh
    case " $* " in
      *" --provider openai-codex "*) ;;
      *) exit 31 ;;
    esac
    case " $* " in
      *" --model gpt-baseline "*) ;;
      *) exit 32 ;;
    esac
    case " $* " in
      *" --thinking high "*) ;;
      *) exit 33 ;;
    esac

    while IFS= read -r line; do
      id=$(printf '%s\\n' "$line" | sed -n 's/.*"id":"\\([^\"]*\\)".*/\\1/p')
      case "$line" in
        *'"type":"get_state"'*)
          printf '{"type":"response","id":"%s","success":true,"data":{"sessionId":"pi-baseline","thinkingLevel":"high","model":{"id":"gpt-baseline","provider":"openai-codex"}}}\\n' "$id"
          ;;
        *'"type":"set_session_name"'*)
          printf '{"type":"response","id":"%s","success":true}\\n' "$id"
          ;;
        *'"type":"prompt"'*)
          printf '%s\\n' '{"type":"agent_start"}'
          printf '%s\\n' '{"type":"agent_settled"}'
          printf '{"type":"response","id":"%s","success":true}\\n' "$id"
          ;;
        *'"type":"get_last_assistant_text"'*)
          printf '{"type":"response","id":"%s","success":true,"data":{"text":"done"}}\\n' "$id"
          ;;
        *'"type":"get_session_stats"'*)
          printf '{"type":"response","id":"%s","success":true,"data":{"tokens":{"input":1,"output":1,"total":2}}}\\n' "$id"
          ;;
        *) exit 34 ;;
      esac
    done
    """)

    File.chmod!(path, 0o755)
  end

  defp write_catalog!(contents) do
    write_catalog_bytes!(Jason.encode!(contents, pretty: true) <> "\n")
  end

  defp write_catalog_bytes!(bytes) do
    path =
      Path.join(
        Path.dirname(Workflow.workflow_file_path()),
        "model-catalog-#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, bytes)
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    {path, digest}
  end

  defp settings_for_catalog(path, digest) do
    settings = %Schema{
      agent: %Schema.Agent{backend: "pi"},
      model_policy: %Schema.ModelPolicy{
        enabled: true,
        catalog_path: path,
        catalog_sha256: digest,
        baseline_tier: "baseline",
        escalation_tier: "escalation",
        baseline_states: ["todo", "in progress"],
        promotion_states: ["rework"]
      },
      pi: %Schema.Pi{command: "pi --mode rpc"},
      codex: %Schema.Codex{command: "codex app-server"}
    }

    System.put_env("SYMPHONY_MODEL_CATALOG_SHA256_PIN", digest)
    System.put_env("SYMPHONY_MODEL_POLICY_SHA256_PIN", ModelPolicy.authorization_sha256(settings))
    settings
  end

  defp catalog do
    %{
      "schema_version" => "symphony/model-entitlement-catalog/v1",
      "revision" => "owner-approved-2026-09-18",
      "tiers" => [
        tier("baseline", 0, "gpt-baseline", "high"),
        %{
          "tier" => "discovered-only",
          "rank" => 1,
          "provider" => "openai-codex",
          "model" => "gpt-unverified",
          "reasoning" => "xhigh",
          "backends" => ["pi"],
          "entitlement" => %{"status" => "unverified"}
        },
        tier("escalation", 2, "gpt-escalation", "xhigh")
      ]
    }
  end

  defp tier(name, rank, model, reasoning) do
    %{
      "tier" => name,
      "rank" => rank,
      "provider" => "openai-codex",
      "model" => model,
      "reasoning" => reasoning,
      "backends" => ["pi", "codex"],
      "entitlement" => %{
        "status" => "approved",
        "evidence" => "owner-decision:#{name}"
      },
      "cost_boundary" => "subscription-only",
      "probe" => %{
        "status" => "passed",
        "receipt" => "probe:#{name}"
      }
    }
  end
end
