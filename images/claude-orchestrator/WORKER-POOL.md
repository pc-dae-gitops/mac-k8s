**Classification:** Internal
**Document Status:** Draft v0.1
**Review Status:** Unreviewed AI output

# Design: capping Claude agent runs with a queue, or a fixed pool of agent workers

Issue #174, raised from pc-dae-gitops/aws-eks-voters#328. This is a proposal for a human to decide on. Nothing in it
is built yet. It compares a fixed pool of Claude agent workers, as asked for on #328, with two other ways to get the
same result. It recommends one of them, and answers the questions the issue asks for each.

## The problem

Each Claude agent run is its own ARC runner pod, on its repository's `claude-<owner>-<repository>` runner scale set.
Four scale sets, at `maxRunners: 2` each, can run eight agent pods at once. Each one requests 1536Mi with its BuildKit
sidecar, after pc-dae-gitops/aws-eks-voters#329. Nothing limits agent runs across scale sets. ARC counts per scale set,
the orchestrator doesn't count them at all, and a ResourceQuota only covers one namespace.

- **Alerts start most runs.** 61 of the 71 issues opened on pc-dae-gitops/aws-eks-voters since 27 December were
  `alert` issues, and each one starts an agent run.
- **The runs feed themselves.** Alerts about runner pods Pending for memory, e.g. pc-dae-gitops/aws-eks-voters#324 and
  #326, each started another agent pod that competed for the same memory.
- **More events take agent pods than just agent runs.** The `authorise` job of `claude-agent.yaml`, which only asks
  the GitHub API a question, runs on the Claude scale set. So does every Claude reviewer run, `claude-reviewer.yaml`,
  and the alert workflow's recovery job, `alert-issues.yaml`.
- **CI and CD starve.** On the kind node, CD and CI runner pods waited Pending with `Insufficient memory`, one CD
  release for over an hour, see #171 and pc-dae-gitops/aws-eks-voters#328.

At about 12:25 UTC on 28 December the kind node, `local-control-plane`, had 15442Mi allocatable, and 14866Mi (96%) of
it was requested. Two agent pods were Running and three more were Pending.

## What any design must keep

- **Every authorised event gets answered.** No comment, review, report or alert is dropped. A plain workflow
  `concurrency` group across issues doesn't do this: GitHub keeps one pending run per group and cancels the others,
  see #173.
- **One run at a time per issue or pull request**, as the agent job's `concurrency` group does today.
- **Per-repository scoping.** A run gets a GitHub token for its own repository only. Its session store and
  `cluster-action` calls are checked against that repository, and the agent policy depends on this.
- **A human can follow a run**: the status comment links the run's log.
- **Each cluster acts only for the repositories whose `RUNNER_PREFIX` points at it**, as the orchestrator does today.

## The options

### Option 1: a fixed pool of agent workers, a StatefulSet

This is the design #328 asks about. A StatefulSet, `claude-worker`, runs N replicas. Each one runs a loop: it takes the
next job from a queue in the orchestrator, runs Claude Code for it, and reports back. A small Actions job, on the
general runners, puts each event on the queue.

### Option 2: a queue in the orchestrator that dispatches agent runs to the existing runner pods

The orchestrator keeps the queue and a global count of running agent runs. Each event's `authorise` job moves to the
repository's general runners. It puts the event on the queue and exits, so no pod waits. When a slot is free, the
orchestrator starts the run with a `workflow_dispatch` of the repository's agent workflow. That run takes an agent
runner pod, as today, and gives it back when it ends. The orchestrator never lets more than N runs go at once, across
every repository it manages.

### Option 3: a queue in the orchestrator that creates a pod per job

This is the same as option 1, but the orchestrator creates a fresh pod, or a Kubernetes Job, for each job rather than
keeping N pods running. No GitHub Actions runner is involved.

### How they compare

| | 1. Fixed pool | 2. Queue, dispatch to ARC | 3. Queue, pod per job |
| --- | --- | --- | --- |
| Memory cap across repositories | Yes, N pods | Yes, N runs | Yes, N pods |
| Memory when idle | N × 1536Mi always reserved | None | None |
| A fresh pod for each run | Only if the pod is replaced after each job, see "Isolation" | Yes, as today | Yes |
| Where the agent App's private key lives | In the cluster, for every repository | In each repository's Actions secrets, as today | In the cluster, for every repository |
| Run log | Must be built, e.g. through Loki | The Actions run log, as today | Must be built, e.g. through Loki |
| The `claude-agent` action | Rewritten to run outside Actions | Unchanged, apart from new inputs | Rewritten to run outside Actions |
| New privileges for the orchestrator | Hands out per-job credentials | Actions: write, to dispatch workflows | Creates pods in the agent namespaces, and hands out credentials |
| Effort | Large | Medium | Large |
| Fallback if the orchestrator is down | None | Run directly, as today | None |

## Recommendation

**Option 2.** It gives the memory cap and the priority order that #328 asks for, and it frees the memory when the
agents are idle, which on a 16GB laptop is better for CI and CD than a pool that always holds its memory. It keeps
everything the agent depends on today: a fresh pod for each run, the App key only in Actions secrets, per-repository
namespaces and ServiceAccounts, the Actions log and the status comment. And if the orchestrator is down, the old path
still works.

Option 1 fixes the memory use at a steady level, the main thing #328 asked for. But to be safe it has to replace each
worker's pod after every job. Then it is really option 3 with memory held while idle, and both need the agent action
rewritten to run outside Actions and the App key held in the cluster. If a human prefers option 1, its answers are
under each heading below, so the choice can be made from this note.

#173, one alert triage at a time, then becomes the first piece of option 2: the queue with only the `alert` class
limited, to one. If option 2 is chosen, #173 should be built as that first piece, so none of it is thrown away.

## The design questions

### Queue and priority

**Where the queue lives.** In the orchestrator, `images/claude-orchestrator`. It is one StatefulSet replica with a
volume, it already keeps the merge state, `state.json`, and the session store there, and it already sees every agent
run on the repositories it manages. One replica means no locking between servers. Each cluster's server queues only
the repositories whose `RUNNER_PREFIX` points at it, and refuses the others with `403`, as the session store and
actions APIs do.

**Putting a job on the queue (option 2).** `claude.yaml`'s events start the `authorise` job on the repository's
general runner scale set, `<owner>-<repository>-runners`, not the Claude one. The job runs for a few seconds in a 1Gi
CI pod rather than a 1536Mi agent pod. It does today's check, then calls
`POST /v1/queue/<owner>/<repo>/<number>` with the event's kind, the comment or review URL, the sender and the time,
and exits.

- **Authentication** is as for the session store: a ServiceAccount token projected for the audience
  `claude-orchestrator-queue`, checked with a TokenReview, its namespace and ServiceAccount looked up in
  `config.repositories`. The general runners' namespaces, `arc-<owner>-<repository>-runners`, are added to the
  mapping, and to the NetworkPolicy. A GitHub Actions OIDC token, checked against its `repository` claim, would also
  work from runners outside the cluster, at the cost of fetching GitHub's keys. The ServiceAccount token reuses the
  code that is already there.
- **The orchestrator decides the class** from the event and the issue, not from what the job says, so a job can't
  queue itself ahead of others.

**Starting a run.** When a slot is free, the orchestrator dispatches the repository's agent workflow with the
installation token of its own App. Events started by a GitHub App's token do start workflows, unlike those started
by `GITHUB_TOKEN`. `claude.yaml` gets a `workflow_dispatch` trigger with inputs `number`, `event` and `queue-id`, and a
`run-name` that includes `queue-id`, so the orchestrator can find the run it started. The `claude-agent` action reads
the issue or pull request and the comment from those inputs rather than from the event payload. The orchestrator's
App needs Actions write on each repository.

**Slots.** One slot per run, from dispatch until the run completes. The agent's last step calls
`POST /v1/queue/.../done`, as `agent-session` already calls the store. The orchestrator's poll checks the Actions API
as a backstop, every 30 seconds while runs are active, and frees the slot of a run that has completed, been cancelled,
or not started within `dispatchTimeoutMinutes`. A run that didn't start goes back on the queue.

**Order.** Highest class first, first in first out within a class:

| Class | Events | Why |
| --- | --- | --- |
| 0, finishing work | Merge-job and orchestrator reports on the agent's pull requests, e.g. failed checks or merge conflicts | Finishes work already in flight, so its CI and CD can run and free memory |
| 1, humans | Human comments, reviews and review comments, issues a human opened or labelled | A human is waiting |
| 2, agents | Issues other agents raised, `claude-agent-report` reports, Claude reviewer runs | Work another run is waiting on |
| 3, alerts | Issues labelled `alert`, and the orchestrator's still-firing nudges | Most of the load, and mostly transient |

- **Limits per class**, e.g. `alert: 1`, so alerts can never fill every slot, which is #173.
- **Ageing.** An entry goes up one class for every `ageMinutes` it waits, 30 by default, so alerts aren't starved
  while humans are busy.
- **One run per issue.** An entry for an issue or pull request that already has a run going waits until that run ends.
  The agent's `concurrency` group stays as a backstop.
- **Merging.** A new event for an issue that already has an entry on the queue joins that entry, at the higher of the
  two classes. Nothing is lost by this: the run reads every comment since the last run with `new-comments`.
- **Persistence.** The queue is saved to the volume, like `state.json`, so a restart doesn't lose it.

**Option 1 and 3.** The queue, classes and limits are the same. The worker, or the pod the orchestrator creates, takes
the job from the queue instead of a dispatched workflow.

### Isolation

**Option 2** keeps today's isolation: a fresh pod per run, from the repository's own scale set, with its own
namespace, `claude-runner-sa`, checkout, `sudo` installs, scratch files and App token for one repository.

**Options 1 and 3** run every repository's jobs on shared workers, so:

- **The pod must be replaced after each job.** Resetting the workspace in place isn't enough. The agent runs with
  `sudo`, so a job can change anything in the container. An `emptyDir` also survives a container restart, so
  restarting the container doesn't clear it either. For option 1, the orchestrator deletes the worker's pod when the
  job ends, and the StatefulSet makes a new one. That is option 3 with the memory held while idle.
- **Credentials are made per job.** The worker has no standing GitHub credentials. The orchestrator, which would then
  hold the agent App's private key, mints an installation token limited to the job's repository, plus the
  cross-repository issue tokens `mint-issue-tokens.sh` makes today, and gives them to that job only. The key could
  then write to every repository the App is installed on, so it would live in Vault, not in the pod spec. Today it is
  only in each repository's Actions secrets.
- **Per-repository checks change.** The session store and `cluster-action` map a runner's namespace and
  ServiceAccount to one repository. Shared workers have one ServiceAccount, so the orchestrator would give each job a
  token it signs, naming the repository and issue, and check that token instead.
- **Claude Code's OAuth token** is already shared by all four agent scale sets, so sharing it isn't new.

### Visibility

**Option 2** is unchanged: the dispatched run has its own Actions log, the status comment links it, and the
orchestrator's queued notice, which it already posts for runs waiting for a runner, says where the entry is in the
queue, e.g. "queued, 2 ahead, alerts are limited to one at a time".

**Options 1 and 3** need a replacement for the Actions log:

- The worker writes the run's log to stdout, labelled with the repository and issue. The cluster's otel collectors
  send it to Loki, and the status comment links a Grafana Explore query for it. This only works for people who can
  reach the cluster's Grafana, the kind cluster's is on a laptop.
- Or the small Actions job stays running and streams the worker's log into its own. That holds a general runner pod
  for as long as the agent runs, up to 120 minutes, which goes back to the problem the pool solves.

### Cluster access

**Option 2** is unchanged. The arc-runners chart still mounts `clusterReader`, `targetReader` and `sessionStore`, and
the configuration repository's `apps.yaml` still sets the Grafana URL and token per scale set.

**Options 1 and 3** need the same mounts on the worker pods. They are the same for every repository today: the
cluster reader is one ClusterRole, the target kubeconfig and AWS credentials are one Vault secret, and the Grafana
Viewer token is one value. So one set on the worker is enough, as long as the session store and `cluster-action`
check the job token from "Isolation" rather than the ServiceAccount.

### Image builds

**Option 2** is unchanged. Each agent pod has its rootless BuildKit sidecar, `runner.buildkit`, with its cache in an
`emptyDir` that goes with the pod.

**Options 1 and 3** have the same sidecar on each worker pod. Replacing the pod after each job also clears BuildKit's
cache, so no repository's build layers reach another's. The sidecar's 256Mi request counts towards N × 1536Mi.

### Sizing

On the kind node, from `bin/ci-local-memory.sh` in the configuration repository and the Memory section of its README:
13.5Gi allocatable on a 16GB Docker VM, of which the pods that always run request 7.0Gi, leaving about 6.5Gi for
runners. The live node, with more memory, had 15442Mi allocatable.

| Pods | Request each | Count | Total |
| --- | --- | --- | --- |
| Claude agent runs, N | 1536Mi | 2 | 3Gi |
| CD runner | 1536Mi | 1 | 1.5Gi |
| CI runners | 1Gi | 2 | 2Gi |
| | | | 6.5Gi |

- **kind: N = 2, alerts limited to 1.** One slot is then always free for humans and other agents, and one CD and two
  CI pods fit next to them without waiting.
- **EKS: N from the node group's size**, a value in `apps.yaml`. The node group can scale out, so there the limit is
  mostly about cost and Claude's own rate limits.
- `maxRunners` on each Claude scale set stays at 2, so one repository can use both slots when the others are quiet.
- `bin/ci-local-memory.sh` should count N agent pods, not one per scale set.

With option 1, N × 1536Mi is reserved even when the agents are idle, 3Gi on kind for N = 2. That is about a fifth of
the node, held from CI and CD most of the time.

### Migration

For option 2, a step at a time, each one reversible:

1. **Move `authorise` to the general runners**, in `claude-agent.yaml`, `claude-reviewer.yaml` and the alert workflow's
   recovery job where it doesn't need the agent's tools. This is worth doing anyway: it stops every comment taking a
   1536Mi pod for a few seconds.
2. **The queue API, in dry-run mode.** The orchestrator accepts entries, orders them, and logs what it would dispatch,
   without dispatching. `authorise` still starts the agent job directly. This tests the order against real traffic.
3. **One repository.** A `queue: true` input on `claude-agent.yaml`, set in pc-dae-gitops/aws-eks-voters's
   `claude.yaml` first, as it has most of the alerts. Its runs go through the queue, the other repositories' don't.
4. **Every repository**, then lower the Claude scale sets' `minRunners` and `maxRunners` if the queue makes them too
   high.
5. **Rollback** at any step: set `queue: false`, or turn off the orchestrator's queue. The runs start directly, as
   today. If the queue API doesn't answer, `authorise` starts the run directly and logs a warning, so an orchestrator
   outage never stops the agent. Whether to fail open like this, or wait, is a decision for a human, see below.

For options 1 and 3, keep the ARC agent scale sets running as the fallback until the workers have handled every kind
of event for a week, then move one repository at a time, as in step 3.

## Decisions for a human

1. **Which option**: 2, recommended, 1 as #328 suggested, or 3.
2. **N, and the per-class limits**, on kind and on EKS. Suggested: N = 2 and `alert: 1` on kind.
3. **The class order**, and whether the Claude reviewer should share the agent's slots or have its own limit.
4. **Fail open or closed** when the orchestrator doesn't answer: start the run anyway (suggested), or keep it in GitHub
   and retry.
5. **For options 1 and 3**: whether the agent App's private key may live in the cluster's Vault.

Once a human has chosen, the work can be split into issues, starting with step 1 of the migration and #173.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, through claude-code-action in GitHub Actions |
| Human Accountable | Paul Carlton |
| Date of Generation | 28 December 2026 |
| Document Status | Draft v0.1 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The maintainers of pc-dae-gitops/mac-k8s and its configuration repositories |
| Personal Data | No |
| Known Limitations | A design proposal, nothing in it is built or tested. The memory figures are a snapshot of the kind node at about 12:25 UTC on 28 December 2026 and the configuration repository's figures for a 16GB Docker VM, and change with every chart and value change. It hasn't checked whether GitHub's workflow dispatch API returns the run it started, so it finds the run by a `queue-id` in its name. EKS sizing isn't worked out, as the EKS cluster doesn't exist at the moment |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Issue #174, Design: a fixed pool of Claude agent workers fed by a queue, instead of a runner pod per run | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, for pc-dae-gitops/aws-eks-voters#328 | 28 December 2026 | Internal | The questions this note answers |
| IDR-002 | pc-dae-gitops/aws-eks-voters#328 and its comments, including Paul Carlton's proposal of a Claude server StatefulSet and the decision to raise this issue | Conversation | pc-dae-gitops/aws-eks-voters, Paul Carlton and the Claude agent | 28 December 2026 | Internal | The problem, its evidence, the goal of stable, capped memory use and prioritised work |
| IDR-003 | Issue #173, Run alert-triggered Claude agent runs one at a time per cluster, without dropping alerts | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 28 December 2026 | Internal | Why a workflow `concurrency` group drops events, and the alert class's limit |
| IDR-004 | `.github/workflows/claude-agent.yaml`, `claude.yaml`, `claude-reviewer.yaml`, `alert-issues.yaml` and `.github/actions/claude-agent` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | Which jobs run on the Claude scale sets, the per-issue `concurrency` group, the token minting and the action's steps |
| IDR-005 | `local-cluster/apps/arc-runners/chart` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | The runner pods' mounts, `clusterReader`, `targetReader`, `sessionStore`, and the BuildKit sidecar |
| IDR-006 | `images/claude-orchestrator`, its README and code | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | The session store's and actions API's authentication, the state file, the queued notices and `RUNNER_PREFIX` |
| IDR-007 | `local-cluster/apps/inputs/apps.yaml` and README.md's Memory section | Configuration | pc-dae-gitops/aws-eks-voters | 28 December 2026 | Internal | The Claude, CI and CD scale sets' sizes, priorities and `maxRunners`, and the node's memory budget |
| IDR-008 | The kind cluster's node and runner pods | Cluster state | `kubectl` in the kind cluster, read only | 28 December 2026 | Internal | The node's allocatable and requested memory, and the agent pods Running and Pending |
| IDR-009 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | GitHub Actions' `workflow_dispatch`, `concurrency` and OIDC tokens, and Kubernetes scheduling, StatefulSets and `emptyDir` volumes |
