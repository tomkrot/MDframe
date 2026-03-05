# Parallel Execution Guide

## How It Works

The `azure-pipelines.yml` defines two jobs (`ExportSet1` and `ExportSet2`) inside a single stage. In Azure DevOps, jobs within the same stage run in parallel by default unless you add `dependsOn` constraints.

Each job:
1. Checks out the repository
2. Installs M365DSC dependencies
3. Cleans DSC aliases
4. Runs `Export-M365Config.ps1` with its own config file and output filename
5. Compiles the export to MOF
6. Converts DSC export to per-resource-type YAML (DSCParser)
7. Publishes its artifacts independently

A second stage (`Consolidate`) waits for both jobs to finish, then merges the summaries into a single artifact.

## Running Two Agents on One Machine

Azure DevOps schedules parallel jobs across available agents in a pool. One agent can only run one job at a time. To achieve true parallelism on a single VM, you need two agent instances.

### Setup Steps

1. **Install the first agent normally:**

```powershell
# Agent 1
mkdir C:\agent1
cd C:\agent1
# Download and configure agent
.\config.cmd --pool "M365DSC-AgentPool" --agent "M365-Agent-01" --work "_work1"
```

2. **Install the second agent in a separate directory:**

```powershell
# Agent 2
mkdir C:\agent2
cd C:\agent2
# Download and configure agent (same pool, different name and work folder)
.\config.cmd --pool "M365DSC-AgentPool" --agent "M365-Agent-02" --work "_work2"
```

3. **Register both as Windows services:**

```powershell
# In each agent directory
.\svc.cmd install
.\svc.cmd start
```

4. **Update the pipeline** to use your self-hosted pool:

```yaml
pool:
  name: 'M365DSC-AgentPool'
```

### Resource Considerations

Running two exports simultaneously on the same machine will roughly double the resource usage:
- **CPU**: M365DSC export is moderately CPU-intensive. Ensure the VM has at least 4 vCPUs.
- **Memory**: Each export process can use 2-4 GB. Allocate at least 8 GB RAM.
- **Disk**: Each job uses its own work directory, so disk I/O is distributed.
- **Network/API**: Both jobs hit Microsoft Graph APIs concurrently. This is the main concern as API throttling may slow both exports. The component sets are split by workload to minimize overlap.

### Alternative: Single Agent Sequential

If you only have one agent, the pipeline still works correctly. Azure DevOps will queue one job and run the other first. The Consolidate stage waits for both to finish regardless.

This is simpler to manage and avoids API throttling, at the cost of roughly doubling the total pipeline time.

## Switching Between Modes

### Run only Set 1

Trigger the pipeline with parameter `runSet2 = false`, or comment out the `ExportSet2` job in the YAML.

### Run only Set 2

Trigger the pipeline with parameter `runSet1 = false`.

### Add a Third Set

1. Create `config/ExportSettings-Set3.psd1` with a new component list
2. Duplicate one of the job blocks in the pipeline YAML
3. Update variables (`setName`, `configFile`, `outputFolder`, `FileName`)
4. Add a download step in the Consolidate stage for the new artifact
5. Register a third agent instance if you want all three in parallel

## Troubleshooting

**Both jobs start but one immediately fails**: Check that the config file path is correct and the file exists in the repo.

**API throttling errors**: Microsoft Graph has per-tenant rate limits. If you see 429 responses, either reduce `MaxProcesses` in the config files or stagger the jobs with `dependsOn`.

**Agent capacity issues**: Monitor VM memory and CPU during parallel runs. If the machine is undersized, switch to sequential mode by adding `dependsOn: ExportSet1` to the `ExportSet2` job definition.
