**Classification:** Internal
**Document Status:** Draft v0.4
**Review Status:** Unreviewed AI output

# Design: the orchestrator schedules the Claude agent's runs

Issue #174, raised from pc-dae-gitops/aws-eks-voters#328. Paul Carlton accepted this design on #174
([comment](https://github.com/pc-dae-gitops/mac-k8s/issues/174#issuecomment-8158183037)), with running runs asked to
pause rather than cancelled, see "Pausing a run". Nothing in it is built yet. "Delivery" lists the steps.

Draft v0.1 compared three options: a fixed pool of agent workers, a queue in the orchestrator that dispatches runs to
the existing runner pods, and a queue that creates a pod per job. It recommended the second. On #174
([comment](https://github.com/pc-dae-gitops/mac-k8s/issues/174#issuecomment-8151210643)), Paul Carlton chose to have
the orchestrator manage the agents, and asked for more than v0.1 had:

- Actions jobs send each event to the orchestrator. It stores the event, answers 2xx, and comments on the issue or pull
  request that it is dealing with it.
- It starts and cancels agent runs, so that work is done in the right order.
- It finds duplicate and related items.
- It comments on issues and pull requests to pass messages to the agent runs it started.
- Its rules live in a ConfigMap, and it rereads them when the ConfigMap changes, without a restart.
- It takes the resources that are free into account.

This version is the design for that, with Paul Carlton's decisions in "Decisions". The options v0.1 compared are summarised in "Options considered" at the end.

## The problem

Each Claude agent run is its own ARC runner pod, on its repository's `claude-<owner>-<repository>` runner scale set.
Four scale sets, at `maxRunners: 2` each, can run eight agent pods at once. Each one requests 1536Mi with its BuildKit
sidecar, after pc-dae-gitops/aws-eks-voters#329. Nothing limits agent runs across scale sets. ARC counts per scale set,
the orchestrator doesn't count them at all, and a ResourceQuota only covers one namespace.

- **Alerts start most runs.** 61 of the 71 issues opened on pc-dae-gitops/aws-eks-voters between 27 and 28 December
  were `alert` issues, and each one starts an agent run.
- **The runs feed themselves.** Alerts about runner pods Pending for memory, e.g. pc-dae-gitops/aws-eks-voters#324 and
  #326, each started another agent pod that competed for the same memory.
- **More than agent runs take agent pods.** The `authorise` job of `claude-agent.yaml`, which only asks the GitHub API
  a question, runs on the Claude scale set. So does every Claude reviewer run, `claude-reviewer.yaml`, and the alert
  workflow's recovery job, `alert-issues.yaml`.
- **CI, CD and the agent's own runs wait.** On the kind node, CD and CI runner pods waited Pending with
  `Insufficient memory`, one CD release for over an hour, see #171 and pc-dae-gitops/aws-eks-voters#328. The run
  answering this design's own review waited 45 minutes for a runner, and the orchestrator cancelled and reran it
  twice.

At about 12:25 UTC on 28 December the kind node, `local-control-plane`, had 15442Mi allocatable, and 14866Mi (96%) of
it was requested. Two agent pods were Running and three more were Pending.

## What the design must keep

- **Every authorised event gets answered.** No comment, review, report or alert is dropped. A plain workflow
  `concurrency` group across issues doesn't do this: GitHub keeps one pending run per group and cancels the others,
  see #173.
- **One run at a time per issue or pull request.** Today the agent job's `concurrency` group does this.
- **Per-repository scoping.** A run gets a GitHub token for its own repository only. Its session store and
  `cluster-action` calls are checked against that repository, and the agent policy depends on this.
- **A fresh pod for each run.** The agent runs with `sudo` and without permission prompts, so nothing a run leaves
  behind may reach the next one.
- **A human can follow a run.** The status comment links the run's log.
- **Each cluster acts only for the repositories whose `RUNNER_PREFIX` points at it**, as the orchestrator does today.

So the agent keeps running in the existing per-repository runner pods, started as GitHub Actions runs. The
orchestrator decides **when** each run starts, and whether it starts at all.

## Overview

```text
 GitHub event ──> intake job ──POST /v1/events──> orchestrator ──workflow_dispatch──> agent run
 (comment,        (general         (2xx, stored)  │  rules (ConfigMap, reloaded)     (claude-* runner pod,
  review, issue,   runners, a few                 │  queue, on its volume             as today)
  alert, report)   seconds)                       │  cluster resources (read only)        │
                                                  │                                        │
                                                  ├── comments: acknowledgement, messages ─┤ new-comments
                                                  └── asks runs to pause, frees slots <────┘ POST .../done
```

1. An event starts a small **intake job** on the repository's general runners. It authorises the sender as
   `authorise` does today, sends the event to the orchestrator and exits.
2. The orchestrator **stores** the event, answers `202`, and adds it to the issue or pull request's **item** in the
   queue. It posts one **acknowledgement comment** per item, and edits it as the item moves through the queue.
3. Its **rules**, from a ConfigMap, decide the item's class and priority, and whether it is a duplicate of, or
   related to, another item.
4. Its **scheduler** starts the highest priority item that may run when there is a free slot and enough free memory
   in the cluster. It starts the item with a `workflow_dispatch` of the repository's agent workflow.
5. While a run goes, the orchestrator **passes it messages** as marked comments, which the agent reads with
   `new-comments`. It **asks a running run to pause** when more important work needs its slot. The run stops at a
   clean point and resumes later from its saved session. It **cancels** only runs still waiting in GitHub's queue for a
   runner, which haven't started.
6. The run tells the orchestrator when it ends, and the orchestrator frees the slot and starts the next item.

## Intake

`claude.yaml`'s triggers stay as they are, so GitHub still delivers every event. The reusable workflow's first job,
`intake`, replaces `authorise`:

- **It runs on `<owner>-<repository>-runners`**, the general runner scale set, for a few seconds in a 1Gi CI pod,
  not a 1536Mi agent pod. Moving `authorise` off the Claude scale sets is worth doing on its own.
- **It authorises as today:** the sender's permission on the repository, and the agents' and orchestrator's own
  markers.
- **It calls `POST /v1/events/<owner>/<repo>/<number>`** with the event's name and action, its sender, the comment,
  review or issue ID and URL, its time, and the workflow run's ID. It sends no comment bodies: the orchestrator reads
  those from the GitHub API with its own App, so a job can't put words in the agent's mouth.
- **Authentication** is as for the session store: a ServiceAccount token projected for the audience
  `claude-orchestrator-events`, checked with a TokenReview. The token's namespace and ServiceAccount are looked up in
  `config.repositories`. The general runners' namespaces, `arc-<owner>-<repository>-runners`, are added to that
  mapping and to the NetworkPolicy.
- **It is idempotent.** The event's ID is the key, so a rerun of the intake job doesn't add the event twice.
- **The orchestrator answers `202`** once the event is on its volume, and the job ends. It answers `403` for a
  repository managed by the other cluster's server, see `RUNNER_PREFIX`, and the job fails, so it shows.
- **When the orchestrator doesn't answer**, after three tries over a minute, the job falls back to starting the agent
  job directly, as today, and writes a warning. An outage of the orchestrator then never stops the agent, but it
  doesn't limit the runs either. `fallback: direct | fail` in the rules chooses this, `direct` by decision 4, see "Decisions".

## Items and the queue

An **item** is an issue or pull request with events waiting for the agent. It has a state:

| State | Meaning |
| --- | --- |
| `queued` | Waiting for a slot, for memory, or for a related item |
| `held` | A duplicate or related item is being worked on, see "Duplicates and related items" |
| `dispatched` | The orchestrator has started the agent workflow, and its job is waiting for a runner |
| `running` | The agent job has started |
| `pausing` | The orchestrator has asked the run to pause, see "Pausing a run". It keeps its slot until the run ends |
| `paused` | The run paused cleanly. The item is back in the queue at its old place, and its next run resumes the session |
| `done` | The run ended, and there are no new events since it started |

- **Events join their item.** A new event for a `queued` or `held` item joins it, and the item takes the higher of the
  two priorities. Nothing is lost: the run reads every comment since its last run with `new-comments`.
- **An event for a `dispatched` or `running` item** is passed to that run as a message, see "Messages to the agent's
  runs". If the run has finished by the time it would read it, the item goes back to `queued`.
- **One run per item.** The agent job's `concurrency` group stays, as a backstop.
- **Persistence.** The queue, the items and their events are saved to the volume, as `state.json` is now, and written
  to a temporary file and renamed, so a restart loses nothing.
- **What it replaces.** Today's nudges, comments that mention `@claude` to start a run for an unanswered comment, and
  the reruns of runs queued too long, become items in the queue. The orchestrator no longer needs to start the agent
  by commenting.

## Rules

The rules are in a ConfigMap, `claude-orchestrator-rules`, as `rules.yaml`, separate from `config.json`, which keeps
the repositories, the App and the APIs.

- **Reloading.** It is mounted as a volume, not with `subPath`, so the kubelet updates the file within about a minute
  of the ConfigMap changing. The orchestrator checks the file's content hash each tick. When it changes, it parses and
  validates the new rules, logs the change, and uses them from the next decision. **Invalid rules are refused**: it
  keeps the last good ones, logs why, and sets a metric, so a mistake in the ConfigMap never stops the queue.
- **Where they come from.** The chart renders the ConfigMap from `rules:` in its values. The configuration
  repository's `apps.yaml` sets them per cluster, so a change is a reviewed pull request, as for any other setting.
- **Validation in CI.** `bin/ci-claude-orchestrator.sh` loads the chart's default rules and the example rules below
  with the orchestrator's own parser, and runs the scheduling tests against them.

An example, with the defaults suggested for the kind cluster:

```yaml
# The classes, highest priority first. The first rule that matches an event gives its class
classes:
  - name: finishing
    # Reports on the agent's own pull requests: failed checks, conflicts, the merge job's reports
    match:
      - {event: issue_comment, author: agent-app, bodyStartsWith: "<!-- claude-agent-report", on: agent-pull-request}
      - {event: pull_request_review, author: claude-reviewer, on: agent-pull-request}
    priority: 100
  - name: human
    match:
      - {author: human}
    priority: 80
  - name: agents
    # Issues other agents raised, and reports on the issues they were raised from
    match:
      - {event: issues, action: opened, author: agent-app}
      - {event: issue_comment, author: agent-app, bodyStartsWith: "<!-- claude-agent-report"}
    priority: 60
  - name: alert
    match:
      - {label: alert}
    priority: 40
    limit: 1                 # at most one alert run at a time, #173
# An item waiting longer than this goes up by one class, so alerts aren't starved while humans are busy
ageing:
  minutes: 30
# The capacity
slots: 2                     # agent runs at once, across every repository this server manages
resources:
  podMemory: 1536Mi          # what one agent run requests, runner and BuildKit sidecar
  reserveMemory: 1536Mi      # kept free for CD and CI, on top of podMemory
  waitForPendingIn: ["^cd-", "^arc-"]   # don't start a run while these namespaces have pods Pending
# Duplicates and related items
duplicates:
  - name: same-alert
    match: {label: alert}
    key: "{alertname}/{namespace}/{workload}"   # from the alert issue's labels
    action: hold             # hold: run after the first one, if still open; merge: comment and close as a duplicate
  - name: runner-memory
    # Alerts about runner pods Pending for memory are the cluster being busy, not a fault each needs a run for
    match: {label: alert, alertname: KubePodNotReady, namespace: "^(arc|cd|claude)-"}
    key: "runner-memory"
    action: hold
related:
  - pull-request-closes-issue   # an agent's pull request and the issue it closes are one unit
  - claude-origin               # an issue raised from another is related to its origin
preempt:
  cancelQueuedRuns: true     # cancel a dispatched run still waiting for a runner when a higher priority item needs its slot
  pauseRunningRuns: true     # ask a running run of a lower class to pause cleanly, it resumes later from its session
  pauseGraceMinutes: 20      # how long to wait for a run to pause before asking another one
  maxPausesPerItem: 2        # an item paused this often isn't asked again, so it can't be starved
  whenClosed: finish         # an item closed while its run goes, e.g. the alert resolved: ask the run to finish up
fallback: direct             # when the intake job can't reach the orchestrator: direct or fail
acknowledge: true            # post the acknowledgement comment
```

The matchers are a small fixed vocabulary: `event`, `action`, `author` (`human`, `agent-app`, `orchestrator-app` or
`claude-reviewer`), `label`, `repository`, `on` (`issue`, `pull-request` or `agent-pull-request`), `bodyStartsWith`,
and the alert's labels. Regular expressions are allowed only where noted. There is no expression language to evaluate,
so a ConfigMap edit can't run code in the orchestrator.

## Scheduling

Each tick, every 15 seconds and whenever an event arrives or a run ends, the scheduler:

1. **Counts the slots in use:** items `dispatched` or `running`. It confirms them against the Actions API, to catch a
   run that ended without calling `done`.
2. **Reads the cluster's resources**, see "Resources".
3. **Orders the `queued` items** by priority, with ageing, then by the time of their oldest event.
4. **Starts the first one that may run.** It must have a free slot, be within its class's `limit`, have enough free
   memory, and not be held by a related item that is running. It starts it with `workflow_dispatch` on the
   repository's agent workflow, as its own App, with `number`, `item` and `event` inputs. Its `run-name` includes the
   item's ID, so the orchestrator finds the run it started. It repeats until nothing more may start.

The agent workflow gets a `workflow_dispatch` trigger. The `claude-agent` action reads the issue or pull request number
and the events from those inputs, rather than from the event payload, when it was dispatched. Its last step calls
`POST /v1/events/<owner>/<repo>/<number>/done` with the run ID, as `agent-session` already calls the session store.

### Cancelling a run that hasn't started

A dispatched run still waiting for a runner, when a higher priority item is waiting for its slot and
`preempt.cancelQueuedRuns` is on: the orchestrator cancels the run and puts its item back in the queue, ahead of others
in its class. Nothing is lost, because the agent hadn't started. This is the only run the orchestrator cancels.

### Pausing a run

The orchestrator never cancels a run that has started. Stopping an agent part way through a change can leave a branch
half pushed or a comment unanswered. Instead, as Paul Carlton asked, it asks the run to pause, and the agent decides
when it is safe to stop.

1. **When.** A higher priority item has waited for a slot, or for memory, for a tick, `preempt.pauseRunningRuns` is
   on, and a run of a lower class is going. It picks the run of the lowest class, and of those the one that started
   last. It never asks a `finishing` run, a run already `pausing`, or one whose item has paused `maxPausesPerItem`
   times.
2. **The request.** A message comment on the run's item, marked `<!-- claude-orchestrator: message pause -->`, naming
   the item that needs the slot. The item goes to `pausing` and its acknowledgement comment says so.
3. **The agent pauses cleanly.** It sees the request the next time it runs `new-comments`, or while `wait-checks`
   polls, which then exits as it does for a human's comment. It finishes the step it is on, then:
   - commits and pushes its work in progress to its branch, with `[skip ci]` in the commit message, so the push
     doesn't start CI runs that would take the memory it is freeing
   - posts a comment on the item saying what it has done and what is left, so a human can follow it
   - ends the run. The run's last steps save its Claude Code session, as they do now, and call `done` with
     `paused: true`. The status comment says the run paused and will resume.
4. **It resumes.** The item goes back in the queue at the place it had, with its class and the time of its oldest
   event, so it runs again as soon as the work that pushed it out allows. The next run resumes the saved session, as
   resumed runs do now, checks out its branch and carries on.
5. **If it doesn't pause** within `pauseGraceMinutes`, e.g. it is in a long build, the orchestrator leaves it. It
   doesn't cancel it, and it asks the next candidate, if there is one. The run still ends within `timeout-minutes`.

**An item closed while its run goes**, e.g. the alert workflow closed an alert issue because the alert resolved: with
`preempt.whenClosed: finish`, the orchestrator sends a message saying so, and the agent finishes up, e.g. confirms the
alert cleared and stops, rather than being cancelled.

Each pause request and cancel edits the item's acknowledgement comment to say why.

## Resources

The orchestrator gets read-only access to nodes and pods: `get`, `list` and `watch` on `nodes` and `pods`, cluster
wide. This is added to its ClusterRole, and nothing else changes. Each tick it works out, per node, allocatable memory
minus the memory requests of the pods that aren't finished, as the scheduler does.

- **It starts a run only when** some node has `podMemory + reserveMemory` free, and no pod is Pending in the
  namespaces that `waitForPendingIn` names, the CD and CI runners, which have priority over the agents.
- **It doesn't replace the scheduler**: the pod's requests still decide where it runs. It only stops the orchestrator
  from starting runs whose pods would wait Pending and hold back CD and CI.
- **On EKS**, where a cluster autoscaler can add nodes, `resources` can be left out, so only `slots` limits the runs.
- **The acknowledgement comment says why an item waits**, e.g. "waiting for memory: 1.1Gi free, a run needs 1.5Gi and
  1.5Gi is kept for CD and CI".

## Duplicates and related items

- **Duplicates** share a `key` from a `duplicates` rule. For alerts, the key is built from the alert issue's labels,
  which the alert workflow writes into the issue. The first item runs. The others are:
  - `hold`: held, and the orchestrator comments on each, linking the first. When the first run ends, a held item
    still open goes back to `queued`, and its run is told about the first one's outcome, so it can usually just
    confirm and close.
  - `merge`: the orchestrator comments with a link to the first, and the agent's run for the first one is told about
    it. The alert workflow closes the issue when the alert resolves, as it does now.
- **Related items** are run one at a time, as if they were one item: an agent's pull request and the issue it closes,
  and an issue and the issues raised from it with a `claude-origin` marker in the same repository. When one of them is
  running, an event for another is passed to that run as a message, and queued for its own run afterwards.
- **The orchestrator never closes an issue or pull request itself.** Closing a duplicate is left to the alert
  workflow, the agent, or a human.

## Messages to the agent's runs

The orchestrator talks to a run with comments on the item, marked `<!-- claude-orchestrator: message -->`. They never
mention the trigger phrase, so they don't start runs.

- **`new-comments` prints them**, as it does the agents' reports. It doesn't today: it skips bot comments other than
  the reviewer's and the reports. So the agent reads them between steps and while `wait-checks` polls.
- **They are for:** a request to pause, see "Pausing a run", a new event on a related or duplicate item ("alert #412 fired for the same pod, treat it as the
  same cause"), a change of state the run should know about ("this issue was closed by the alert workflow, the alert
  has resolved"), and resource pressure ("CD for your merged fix is waiting for memory, don't start an image build
  now").
- **`wait-checks` exits for them**, with its exit code for new comments, 4, so a pause request reaches a run that is
  waiting for CI, where most runs spend their longest waits.
- **The agent policy** gets a rule for them: act on them as on an agent's report, pause cleanly when asked, and answer
  a human's comment that one points to as usual.

## The acknowledgement comment

One comment per item, marked `<!-- claude-orchestrator: item -->`. The orchestrator posts it when the item's first
event arrives and edits it after that, so it doesn't add a comment for every event:

> Received [a comment by `paul-carlton`](#). Queued: class human, 1 ahead of it, 2 of 2 slots in use. Waiting for
> memory: 1.1Gi free, a run needs 1.5Gi and 1.5Gi is kept for CD and CI.

It then says `dispatched` with the run's link, `held` with the item it waits for, `pausing` or `paused` and for
which item, or `cancelled` and why. The agent's
own status comment, with the run's log, is unchanged. Edits notify nobody, which is right for a progress note. Anything
a human must act on still goes in a new comment.

## Visibility

- **The run's log** stays in GitHub Actions, linked from the agent's status comment, as today.
- **`GET /v1/queue`**, in the cluster, lists the items, their state and why each waits, for `kubectl port-forward` and
  for the agent when it triages an alert about the runners.
- **Metrics** on `/metrics`, for the cluster's Prometheus: items by state and class, slots in use, free memory as the
  orchestrator sees it, dispatches, pause requests and how long runs took to pause, cancels, the rules' hash and whether the last reload was refused. A Grafana panel
  in the observability repository can show them, as a separate issue there.

## What stays the same

- **Isolation.** A fresh pod per run, from the repository's own scale set, with its own namespace,
  `claude-runner-sa`, checkout, `sudo` installs, scratch files and App token for one repository.
- **Cluster access.** The arc-runners chart's `clusterReader`, `targetReader` and `sessionStore` mounts, and the
  Grafana URL and token per scale set in the configuration repository's `apps.yaml`.
- **Image builds.** The rootless BuildKit sidecar, `runner.buildkit`, with its cache in an `emptyDir` that goes with
  the pod.

## What the orchestrator needs

- **Its GitHub App** needs Actions read and write on each repository, to dispatch runs and cancel those that haven't started. It already has
  Issues and Pull requests write, for its comments.
- **Its ClusterRole** gets `get`, `list` and `watch` on `nodes` and `pods`.
- **Its NetworkPolicy** lets the general runners' namespaces reach the events API.
- **The agent's workflows** get the `intake` job and a `workflow_dispatch` trigger. This is a change to
  `claude-agent.yaml`, the agent's own workflow, so its trigger checks must stay as strict as `authorise`'s are now.

## Sizing

On the kind node, from `bin/ci-local-memory.sh` in the configuration repository and the Memory section of its README:
13.5Gi allocatable on a 16GB Docker VM, of which the pods that always run request 7.0Gi, leaving about 6.5Gi for
runners. The live node, with more memory, had 15442Mi allocatable.

| Pods | Request each | Count | Total |
| --- | --- | --- | --- |
| Claude agent runs, `slots` | 1536Mi | 2 | 3Gi |
| CD runner | 1536Mi | 1 | 1.5Gi |
| CI runners | 1Gi | 2 | 2Gi |
| | | | 6.5Gi |

- **kind: `slots: 2`, alerts limited to 1.** One slot is then always free for humans and other agents. The memory check
  holds runs back when CD and CI need more than this table.
- **EKS: `slots` from the node group's size**, set in `apps.yaml`.
- `maxRunners` on each Claude scale set stays at 2, so one repository can use both slots when the others are quiet.
  The scale sets' `minRunners: 0` means no memory is held while the agents are idle.

## Delivery

Each step is a pull request, can be rolled back on its own, and is switched on per repository with a `queue: true`
input on `claude-agent.yaml`. pc-dae-gitops/aws-eks-voters goes first, as it has most of the alerts.

1. **Intake.** The `intake` job on the general runners, the events API, the store and the acknowledgement comment.
   The scheduler is in dry-run mode: it logs what it would start, and the agent still starts directly. This tests the
   rules on real events.
2. **Rules.** The rules ConfigMap, its reload, validation and CI check.
3. **The scheduler.** `workflow_dispatch`, slots, class limits and `done`, for one repository, then all of them. With
   `alert: 1` it covers #173 across every repository the server manages. Pull request #178, open as this is written,
   meets #173 sooner, per repository, with a queue kept in alert issues' labels and `alert-slot` and `alert-release`
   jobs on the general runners. Keep it until this step is on for a repository, then turn it off there with
   `alert-concurrency: 0`, and remove it once every repository has moved.
4. **Resources.** The nodes and pods RBAC and the memory check.
5. **Duplicates and related items.**
6. **Messages to the agent's runs**, with the `new-comments` and agent policy changes.
7. **Pausing and cancelling.** The pause request and the `paused` state, the `new-comments` and `wait-checks`
   changes, the agent policy's rule to pause cleanly, the status comment's paused outcome, and cancelling runs that
   haven't started.
8. **Metrics and `GET /v1/queue`**, and an issue on the observability repository for the panel.

The nudges and queued-run reruns are kept until step 3 is on for every repository, then removed. Rollback at any step
is `queue: false`, and the agent starts directly, as today.

## Decisions

Paul Carlton answered the questions v0.2 asked on #174
([comment](https://github.com/pc-dae-gitops/mac-k8s/issues/174#issuecomment-8158183037)): "This is ok", with a change
to the third.

1. **The design as a whole**: accepted, so its steps can be raised as issues.
2. **The default rules**: as above, the classes and their order, `slots: 2`, `alert: 1`, a 1536Mi memory reserve and
   30 minutes of ageing.
3. **Running runs are never cancelled.** The orchestrator asks them to pause cleanly, and they resume from their saved
   session, see "Pausing a run". This replaces v0.2's suggestion to cancel a run whose item closed before it did
   anything.
4. **When the orchestrator doesn't answer**, the intake job starts the run directly, `fallback: direct`.
5. **Duplicates of alerts** are held, `action: hold`.
6. **The Claude reviewer's runs** go through the same queue, in the `agents` class.

## Options considered

Draft v0.1 compared three ways to cap the runs. Paul Carlton chose the orchestrator-managed one on #174.

| | 1. Fixed pool | 2. Queue, dispatch to ARC (this design) | 3. Queue, pod per job |
| --- | --- | --- | --- |
| Memory cap across repositories | Yes, N pods | Yes, N runs and the memory check | Yes, N pods |
| Memory when idle | N × 1536Mi always reserved | None | None |
| A fresh pod for each run | Only if the pod is replaced after each job | Yes, as today | Yes |
| Where the agent App's private key lives | In the cluster, for every repository | In each repository's Actions secrets, as today | In the cluster, for every repository |
| Run log | Must be built, e.g. through Loki | The Actions run log, as today | Must be built, e.g. through Loki |
| The `claude-agent` action | Rewritten to run outside Actions | Unchanged, apart from new inputs | Rewritten to run outside Actions |
| Fallback if the orchestrator is down | None | Run directly, as today | None |

A fixed pool only stays safe if each worker's pod is replaced after every job, as the agent runs with `sudo`. Then it
is option 3 with its memory held while idle.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, through claude-code-action in GitHub Actions |
| Human Accountable | Paul Carlton |
| Date of Generation | 28 December 2026, updated the same day for Paul Carlton's choice of design, for pull request #178, and for his decisions |
| Document Status | Draft v0.4 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The maintainers of pc-dae-gitops/mac-k8s and its configuration repositories |
| Personal Data | No |
| Known Limitations | A design proposal, nothing in it is built or tested. The memory figures are a snapshot of the kind node at about 12:25 UTC on 28 December 2026 and the configuration repository's figures for a 16GB Docker VM, and change with every chart and value change. The rules' schema is a sketch for review, not final. It hasn't checked whether GitHub's workflow dispatch API returns the run it started, so it finds the run by the item ID in its name. EKS sizing isn't worked out, as the EKS cluster doesn't exist at the moment. Paul Carlton's comment ends at "The Orchestrator should be sensitive to resources available", so this may not cover all he meant |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Paul Carlton's comment on issue #174, choosing an orchestrator that manages the Claude agents | Conversation | pc-dae-gitops/mac-k8s, Paul Carlton | 28 December 2026 | Internal | The design's requirements: intake, acknowledgement, starting and cancelling runs, duplicates, messages, rules in a reloaded ConfigMap and resource awareness |
| IDR-012 | Paul Carlton's comment on issue #174, accepting the design and asking for runs to be paused rather than cancelled | Conversation | pc-dae-gitops/mac-k8s, Paul Carlton | 28 December 2026 | Internal | The decisions, and the design of pausing a run |
| IDR-002 | Issue #174, Design: a fixed pool of Claude agent workers fed by a queue, instead of a runner pod per run | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, for pc-dae-gitops/aws-eks-voters#328 | 28 December 2026 | Internal | The questions the design answers |
| IDR-003 | pc-dae-gitops/aws-eks-voters#328 and its comments, including Paul Carlton's proposal of a Claude server StatefulSet | Conversation | pc-dae-gitops/aws-eks-voters, Paul Carlton and the Claude agent | 28 December 2026 | Internal | The problem, its evidence, the goal of stable, capped memory use and prioritised work |
| IDR-004 | Issue #173, Run alert-triggered Claude agent runs one at a time per cluster, without dropping alerts | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 28 December 2026 | Internal | Why a workflow `concurrency` group drops events, and the alert class's limit |
| IDR-011 | Pull request #178, Run alert issues' agent runs one at a time, queueing the rest without dropping any | Source code | pc-dae-gitops/mac-k8s, the Claude agent | 28 December 2026 | Internal | The label-based alert queue that meets #173 before the scheduler does, and how to retire it |
| IDR-005 | `.github/workflows/claude-agent.yaml`, `claude.yaml`, `claude-reviewer.yaml`, `alert-issues.yaml` and `.github/actions/claude-agent`, including `new-comments` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | Which jobs run on the Claude scale sets, the per-issue `concurrency` group, the `authorise` checks, and which comments `new-comments` prints |
| IDR-006 | `images/claude-orchestrator`, its README and code, and its chart, `local-cluster/apps/claude-orchestrator/chart` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | The session store's authentication, the state file, the nudges and queued-run reruns, how its config is loaded and mounted |
| IDR-007 | `local-cluster/apps/arc-runners/chart` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | The runner pods' mounts and the BuildKit sidecar |
| IDR-008 | `local-cluster/apps/inputs/apps.yaml` and README.md's Memory section | Configuration | pc-dae-gitops/aws-eks-voters | 28 December 2026 | Internal | The Claude, CI and CD scale sets' sizes, priorities and `maxRunners`, and the node's memory budget |
| IDR-009 | The kind cluster's node and runner pods | Cluster state | `kubectl` in the kind cluster, read only | 28 December 2026 | Internal | The node's allocatable and requested memory, and the agent pods Running and Pending |
| IDR-010 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | GitHub Actions' `workflow_dispatch`, run cancellation and `concurrency`, Kubernetes scheduling, ConfigMap volume updates, StatefulSets and `emptyDir` volumes |
