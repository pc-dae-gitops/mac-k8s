**Classification:** Internal
**Document Status:** Draft v0.16
**Review Status:** Unreviewed AI output

# Claude orchestration server

A small Python server, issue #118, that runs in the kind cluster next to the Claude agents' runners. It does two jobs:

- **It watches the agent's work.** It polls the open issues and pull requests the agent works on in the repositories
  it is configured for. When it looks as if something has been dropped, it nudges the agent, and it can take over the
  `merge` job of `.github/workflows/claude-agent.yaml`, so no Actions runner waits for up to 150 minutes per merge.
- **It is the agent's session store, issue #116.** It keeps the agent's latest Claude Code session for each issue and
  pull request on its volume, so the next run resumes the conversation, see `agent-session` in
  `.github/actions/claude-agent`.

- **It takes recovery actions for the agent, issue #136**, when they are turned on: restarts, deletes that Flux or a
  controller undo by recreating, Flux reconciles, and suspends and resumes. It never changes an object's settings,
  which change by pull request. See "The recovery actions API".
- **It starts the agent, issue #204.** Events on issues and pull requests come to it, it keeps them on activities,
  and it starts the agent's runs in order of priority, as the cluster has room, CI/CD first. See "Starting the agent".
- **It starts a waiting issue's agent for another agent, issue #267.** The agents' App's comments and labels don't
  start the agent, so an agent whose issue another waited on asks the server to start it. See "Starting the agent on
  another issue".
- **It gathers an alert's context, issue #251.** Before it starts the agent on an alert issue, it posts what the
  agent's first tool calls would otherwise gather: the pods, events, logs and Flux objects involved, and the recent
  merges. See "The alert context bundle".

It runs no Claude itself. It uses its own GitHub App, `pc-dae-claude-orchestrator`, so its comments appear as
`pc-dae-claude-orchestrator[bot]`, not as the agent.

| Path | What it is |
| ---- | ---------- |
| `claude_orchestrator/orchestrator.py` | The poll: nudges, reruns and merges |
| `claude_orchestrator/sessions.py` | The session store's API, its TokenReview check and its storage, and the actions API's route |
| `claude_orchestrator/actions.py` | The recovery actions: their checks, rate limits, notices and suspend reminders. Which verbs are on, and for which kinds, is in `config.py`, from `config.actions.allowed` and `kinds` |
| `claude_orchestrator/starts.py` | Starting the agent on another issue for an agent, issue #267: its checks, rate limits, notice and start event |
| `claude_orchestrator/activities.py` | The events API's checks and the activities it keeps on its volume, and the status API's answer |
| `claude_orchestrator/scheduler.py` | The scheduler: its rules, the cluster's room, the CI/CD holds, dispatching and following runs, notices and pauses |
| `claude_orchestrator/context.py` | The alert context bundle: the alert's labels, each section, their limits and the redaction |
| `claude_orchestrator/kube.py` | A small Kubernetes API client for the actions, the scheduler and the context bundle, with the server's own ServiceAccount token |
| `claude_orchestrator/github.py` | A small GitHub REST client: the App's installation tokens, ETag conditional requests and pagination |
| `claude_orchestrator/config.py` | Its configuration, the `config.json` the chart renders from its values |
| `claude_orchestrator/review.py` | The daily review: the digest from the transcripts, its own events and a New Relic sweep, the comparison with the previous one, and the daily issue |
| `tests` | pytest tests, against recorded GitHub API responses (`tests/fake.py`) and a local session store |
| `local-cluster/apps/claude-orchestrator/chart` | Its Helm chart: a StatefulSet with one replica and a PVC, a ClusterIP Service, a NetworkPolicy, the RBAC for TokenReviews, the scheduler's and the context bundle's read-only RBAC and, with `config.actions.enabled`, the actions' RBAC and ValidatingAdmissionPolicy |

## Where it runs: RUNNER_PREFIX

A server can run in the kind cluster and another in the EKS target cluster at the same time. Each acts only on the
repositories whose `RUNNER_PREFIX` Actions variable points at its own cluster, the same variable that picks where the
repositories' runners run, see "Where the runners run" in the top-level README and `bin/runner-prefix.sh`:

- Its `config.runnerPrefix` is the value that means "this cluster": `local`, the default, for the kind cluster's
  server, and `aws` for the EKS cluster's.
- Each poll, it reads each repository's effective `RUNNER_PREFIX`: the repository's variable, else the organisation's
  variable shared with the repository, the one its workflows see, else unset. Unset, `""` and `local` all mean `local`.
- When that isn't its `runnerPrefix`, it does nothing for the repository: no comments, notices, reruns or merges. It
  logs once when a repository moves in or out, e.g. `pc-dae-voters/voters: RUNNER_PREFIX is aws, managed by the aws
  cluster's server, not acting`.
- **It fails safe.** When it can't read the variable, e.g. an API error, or the App hasn't been given the Variables
  permission, it does nothing for the repository that poll and logs a warning. Two servers acting is worse than none
  acting for a few minutes.
- It reads the variable again just before each merge, so a switch made after a merge began stops this server merging.
  A merge in progress for a repository managed elsewhere is left as it is, with no merge and no comment, and the other
  server picks the pull request up from its approval, as after a restart. Its merge state doesn't move between the
  servers. If the repository later comes back, the merges this server hadn't finished are started again from their
  approvals, as the other server may have merged them meanwhile. A merge this server made and is still watching stays
  watched.
- **The session store keeps serving** whatever the variable is. Only runners in its own cluster reach it, through its
  NetworkPolicy and a TokenReview against its own cluster. The two clusters' stores are separate, so the first agent
  run on an issue after a switch starts a new conversation.

`setup.sh --target eks` and `eks-teardown.sh` switch every repository between the two by setting or removing the
organisation variable, and a repository's own variable wins. The kind cluster's server can stay running.

## What it does each poll

Every `pollSeconds`, 300 by default, it looks at each configured repository's open issues labelled `claude` and the
open pull requests the agent opened:

1. **A human's comment with no answer.** This is a comment, review or inline comment newer than the latest
   `handled-through` time in the agent's `<!-- claude-agent-status ... -->` comments, and older than
   `nudgeAfterMinutes` (15 by default). Only comments by people with write access count, as only they can start the
   agent.
   - When the agent's status comment says a run is going, there is nothing to do.
   - When a run of `claude.yaml` for it is queued, matched by its `display_title` and time, e.g. waiting for a runner,
     it posts one notice saying so, and edits that notice as things change rather than posting another.
   - When that run has had a job queued for longer than `queuedRerunMinutes` (10 by default), with none of its jobs in
     progress and no other run going for the issue or pull request, it cancels the run. Once it has cancelled, it
     reruns the run's cancelled jobs, up to `maxReruns` attempts. GitHub sometimes holds a job back from a runner scale
     set until another job arrives for it, see pc-dae-gitops/aws-eks-voters#156.
     - `authorise` passed, so it isn't rerun and keeps its outputs. The rerun answers the same comment, authorised as
       before.
     - When `authorise` itself is the job queued, a rerun would authorise the orchestrator's App, not the comment's
       author. So it only cancels the run, and the next poll nudges the agent, which starts a new run.
     - It only acts when the run is the only one going for the issue or pull request, so the rerun can't replace a
       newer run waiting in the agent job's `concurrency` group.
     - After `maxReruns` attempts, the notice says the job is still queued, for a human to check the runner scale set.
     - As it acts on a comment with no answer, it waits for `nudgeAfterMinutes` too. In a dry run, it logs
       `dry run, would cancel and rerun queued run <id> ...`.
   - When there is no run, it posts a **nudge**: a comment that mentions `@claude`, which starts the agent. It nudges
     once per comment. After that, a human takes it from there.
2. **A run that ended early.** The agent's status comment says it is working, but its workflow run failed, timed out
   or was cancelled, so its finish step never ran. It reruns the failed jobs up to `maxReruns` attempts (2 by
   default), then nudges the agent once.
3. **An approved pull request, for a repository with `merge: true`.** This is a pull request from the agent's
   `claude/` branches, approved at its head commit by someone with write access. It does what the merge job did:
   - takes an approval for the head only when it was submitted after the head arrived, issue #199: after the head's
     latest force-push, or its latest commit's committer date, by the pull request's timeline. After a force-push,
     e.g. the agent's rebase, GitHub reports an older review against the new head, its `commit_id` follows the head,
     and the ruleset's "Dismiss stale pull request approvals when new commits are pushed", which
     `bin/claude-agent-github.sh` turns on, doesn't dismiss it when the push leaves the pull request's diff as it was,
     so GitHub still shows it as approved. When the timeline can't be read it doesn't take the approval, and looks again
     next poll. When the approvers' latest approvals are all for an earlier head, it posts one `approve-again <sha>`
     comment per head, mentioning them, asking them to review the changes and approve again. With that comment, issue
     #202, it dismisses each of those carried-over approvals, with a message linking the comment, so GitHub shows
     "Review required" rather than "Approved", and requests the approvers' reviews again, so the pull request is in
     their review queue. A dry run only logs both. The same check stops a
     merge that gave up on time from resuming on such an approval
   - waits for the agent's runs on the pull request and on the issues it closes
   - waits for every workflow run on the approved commit, rerunning failures that look transient (a cancelled run,
     or a log that matches `transientPattern`), at most `maxReruns` times
   - before merging, compares the approved commit with the base branch's head, and when the base has changed one of
     the repository's `versionFiles` since the pull request's merge base, and the pull request changes it too, doesn't
     merge, issue #182. Its version checks ran against a base without that release, and GitHub still reports it
     mergeable when both sides set the same version. It posts a `nudge merge-version` asking the agent to rebase and
     raise the version again, notes it on the issues it closes, and a human approves again. When the compare fails it
     looks again each merge poll, and gives up with a notice `mergeGiveUpMinutes` after the approval. The compare
     lists at most 300 files, so a version file changed among more on the base can go unnoticed
   - before merging, also doesn't merge when the base branch has changed, since the pull request's merge base, a file
     the pull request changes too, or a file of the same component, issue #189. Each side's checks can pass alone and
     the combination fail, as #167 and #186 did. The components come from the repository's `componentsFile`, by
     default `.github/merge-components.json`, read from the base branch's head:
     `{"components": {"<name>": "<regex>" or ["<regex>", ...]}}`, Python regular expressions searched for in each
     changed file's path. This repository's is `bin/ci-changes.sh`'s groups, which `bin/ci-merge-components.sh` checks
     in CI and writes with `--write`. A repository without the file has only the files both sides changed checked, and
     an invalid file stops merges, with a notice once `mergeGiveUpMinutes` pass. It posts a `nudge merge-base` asking
     the agent to rebase, so its checks run again on the combined code, notes it on the issues it closes, and a human
     approves again. A clashing version file is reported as `nudge merge-version` instead
   - squash-merges with the approved commit as the required head, then deletes the branch
   - watches the runs on the default branch and, when one fails, raises an issue labelled `claude` for the agent
   - reports the merge on the issue each closed issue was raised from, its `<!-- claude-origin -->` marker
   When a check still fails after reruns, it nudges the agent on the pull request.
   - When the agent's runs or the workflow runs are still queued or in progress `mergeWaitMinutes` after the approval,
     e.g. while the runners are busy, it posts one `merge waiting` notice and keeps waiting, issue #165. It gives up
     only when they are still going `mergeGiveUpMinutes` after the approval. Even then, while the pull request is open
     at the approved commit and the approval hasn't been dismissed or replaced, it looks again each merge poll, and
     merges once the agent has finished and every run has passed, on two polls in a row, with no new approval. A run
     that fails meanwhile nudges the agent, as above.
   - It doesn't wait for the Claude reviewer's runs, `reviewerWorkflow`, from 0.18.0, issue #235: the approval cancels
     the review in progress, and a cancelled run would otherwise be rerun as transient.
   - When the pull request touches one of the repository's `selfPaths`, the server's own release, the new server
     checks its own rollout, issue #253, with `rolloutCheck: self`, the default:
     - before merging, the server records in `/data/state.json` what it expects: the files, and the version the merge
       releases, the repository's `selfVersionFile`, by default `images/claude-orchestrator/VERSION`, at the approved
       commit and then the merge commit
     - each merge poll after that, the server, the new one once it has replaced the one that merged, checks that it
       runs that version or a later one, from the `VERSION` file its image copies, that its HelmRelease,
       `rolloutHelmRelease` in its own namespace, is `Ready` at its latest generation and was released since the merge,
       or that the server started since it, and that it has advanced each merge in progress the state file had when it
       started
     - when they all pass, it posts a `merge rollout-ok` notice on the pull request, "rolled out x.y.z, N merges
       resumed", and no agent runs
     - only when the version runs but the rest hasn't passed within 10 minutes, or the version hasn't rolled out
       `rolloutTimeoutMinutes` after the merge, 90 by default to allow for CD and Flux image automation raising the
       pinned `imageTag`, it raises an issue labelled `claude` with what failed and what passed, asking the agent to
       check the new server rolled out and works
     - a restart mid-check carries on from the state file, and doesn't post the notice or raise the issue twice: it
       looks for the notice's marker, and lists the issues updated since the merge for the issue's. A merge the new
       server finds refused as the pull request is merged already, at the approved commit, carries on as merged
     - when the new server never starts it can't report: the configuration repository's Flux alert for the
       `claude-orchestrator` namespace's HelmRelease, which waits for the pod to be ready, and New Relic's
       `KubePodNotReady` and `KubePodCrashLooping` alerts cover that

     With `rolloutCheck: agent` it raises the issue after every such merge, once the merge's runs are watched, as
     before issue #253, asking the agent to check: its HelmRelease is `Ready`, its pod runs the new image, its startup
     log lines are there, and the merges in progress before the restart carry on.
4. **A pull request with merge conflicts, for a repository with `watch` on.** This is a pull request from the agent's
   `claude/` branches, approved or not, that GitHub reports `mergeable: false` for, i.e. `CONFLICTING`.
   - When GitHub is still working it out, `mergeable: null`, i.e. `UNKNOWN`, it looks again on the next poll.
   - When no agent run is going or queued for it, by its status comments or a `claude.yaml` run with its title, it
     nudges the agent to rebase on the base branch and resolve the conflicts.
   - It nudges once per head and base commit pair, its marker `nudge conflict <head>-<base>`, so it doesn't repeat
     each poll. When the base branch moves on and it conflicts again, it nudges again, unless the agent has already
     answered a nudge for the same head: a comment of the agent's, not its status comment or a report between agents,
     after the latest `nudge conflict <head>-` comment. The agent answered without rebasing, e.g. as a human must
     decide what happens to the pull request, and a new base commit doesn't change that, so it nudges again only when
     the head changes, issue #140. A merge in progress for it is still stopped, with a nudge, as it was approved since.
   - When it was approved, the nudge asks the agent to say a human must approve it again, as the rebase changes its
     head. A merge in progress for it is stopped with a notice, rather than waiting for checks it can't merge after.
   - In a dry run, it logs `dry run, would nudge <repo>#<number> to resolve conflicts with <base> at <sha>`.
5. **An alert still firing after the agent answered, for a repository with `watch` on, issue #144.** This is an open
   issue labelled `alertLabel` (`alert`) as well as `claude`. The alert workflow edits its "Still firing." comment
   each time the alert fires again rather than adding one, and its comments are an App's, so neither starts the agent.
   Without this, an alert stays stuck when a recovery action was refused by a rate limit, or the agent's
   fix didn't clear it.
   - It reads the newest still firing comment, an App's comment with the workflow's
     `<!-- alert-still-firing: first=... count=... -->` marker, and takes its updated time as when the alert last fired.
   - When that is more than `alertRenudgeMinutes` (60 by default, so a fix has had time to clear it) after the
     latest `handled-through` time in the agent's status comments, it nudges the agent to check whether its fix worked
     and carry on.
   - Not while an agent run is going or queued for the issue, by its status comments or a `claude.yaml` run with its
     title, nor while an open pull request's description refers to the issue, `#<number>`, `<owner>/<repo>#<number>`
     or its URL, as waiting for a merge isn't stuck. Nor before the agent has first answered, nor when a human's
     comment has no answer, as item 1 nudges for that.
   - It nudges once per still firing comment and count, its marker `nudge still-firing <comment id>-<count>`, and at
     most `alertRenudgeMax` times per issue (3 by default). After that it posts one notice, with the trigger phrase
     broken up, saying a human should look, and doesn't nudge about it again. `alertRenudgeMax: 0` turns it off.
   - In a dry run, it logs `dry run, would nudge <repo>#<number>, its alert still firing at <time> since the agent
     answered at <time>`.
6. **An issue for the agent when it gives up, issue #252.** The aim is that a human only approves pull requests, so
   each give-up also raises an issue for the agent, as well as its notice, which links the issue:
   - `merge`: a merge still waiting for the agent's runs or the workflow runs `mergeGiveUpMinutes` after its approval,
     or still unable to compare the pull request with its base branch by then.
   - `queuedRerun`: an agent run's job still queued after `maxReruns` cancels and reruns, or one it couldn't cancel.
   - `failedRerun`: an agent run still failing after `maxReruns` reruns. The agent is nudged on the item as before.
   - `stillFiring`: an alert still firing after `alertRenudgeMax` nudges.
   - The issue is raised on the repository of the issue or pull request it gave up on, labelled `label`, with the
     evidence, the runs and times, and its `<!-- claude-origin: <repo>#<number> -->` marker, so the agent reports back
     there with `report-origin`, and a `<!-- claude-give-up: <kind> <repo>#<number> -->` marker. Like the other issues
     it raises, it doesn't mention the trigger phrase: its author starts the agent.
   - One issue per kind and issue or pull request, its fingerprint, recorded in `/data/state.json` with the event it
     was raised for, e.g. the run and its attempt. The same event again does nothing. A new one nudges the agent on the
     issue while it is open, reopens it and nudges the agent when it closed less than `giveUpIssues.reopenHours` ago,
     as the alert workflow reopens an alert's issue, #245, and otherwise raises a new issue.
   - The label is what starts the agent, so a label that fails is tried again each poll until it is added. A recorded
     issue that has been deleted or transferred, a 404, is replaced with a new one.
   - At most `giveUpIssues.maxPerDay` issues, reopens and nudges a day, UTC. Past it, the notice is still posted,
     without a link, and the log has a `give_up_capped` warning.
   - `giveUpIssues.kinds.<kind>: false` turns a kind off, `giveUpIssues.enabled: false` all of them. A give-up on an
     issue that is itself a give-up issue never raises another.
   - In a dry run, it logs `dry run, would raise an issue on <repo>: <title>`.

The merges in progress are kept in `/data/state.json`, so a restart carries on. Everything else comes from GitHub's
markers each poll. The GET requests are conditional on their last ETag, so the repeated polls barely touch the rate
limit.

### Its logs

`LOG_FORMAT=json`, the chart's `logFormat: json` default, logs one JSON object per line, issue #252: `time`, UTC with
milliseconds, `level`, `logger` and `message`, and on warnings and errors a stable `event`, and an exception's traceback
in `exception`, in the same line. New Relic parses a JSON line into attributes, so its alerts can use `level`, `event`
and `exception`. The events:

| Event | When |
| --- | --- |
| `merge_give_up` | A merge gave up at `mergeGiveUpMinutes` |
| `rerun_give_up` | An agent run still queued or failing after `maxReruns` |
| `still_firing_give_up` | An alert still firing after `alertRenudgeMax` nudges |
| `rollout_check_failed` | The self rollout check after a self-merge failed, or timed out, and it raised the rollout issue, issue #253 |
| `give_up_issue`, `give_up_capped` | It raised a give-up issue, or didn't, for `giveUpIssues.maxPerDay` |
| `poll_exception` | An unexpected exception in a poll, a merge, or the scheduler, with its traceback |
| `github_error`, `kube_error` | A warning or error about a failed GitHub or Kubernetes API call |
| `no_github_app`, `config_error` | No App credentials, or a `LOG_FORMAT` it doesn't know, when it logs text |
| `<module>_warning`, `<module>_error` | Any other warning or error, by its module, e.g. `scheduler_warning` |

`LOG_FORMAT=text`, or unset, logs `<time> <level> <logger>: <message>` as before. `LOG_LEVEL` sets the level, `INFO` by
default.

### Its comments

- Every comment starts with a `<!-- claude-orchestrator: <kind> -->` marker.
- Only nudges and reports, `nudge ...` and `report ...`, mention `@claude`, as the first word of their second line.
- Every other comment, a **notice**, has the trigger phrase broken up, even inside a login it mentions.
- `authorise` in `claude-agent.yaml` lets the orchestrator App's comments start the agent only when they mention the
  trigger phrase. Its job `if` doesn't even start a runner for a notice. It lets the issues the orchestrator raises
  start the agent too.
- The tests check this rule for every comment in every test, see `tests/conftest.py`. `bin/ci-claude-actions.sh`
  checks `authorise` with nudges, notices and the orchestrator's issues.

## The session store API

| Request | Response |
| --- | --- |
| `GET /v1/sessions/<owner>/<repo>/<number>` | `200` with the gzipped transcript as the body, and its ID in the `Claude-Session-Id` header. `404` when there's none |
| `PUT /v1/sessions/<owner>/<repo>/<number>` | The body is the gzipped transcript, with the `Claude-Session-Id: <uuid>` and `Claude-Agent-Run-Id: <run id>` headers. `204` once it's stored |
| `GET /healthz` | `200` |

- **Auth:** `Authorization: Bearer <token>`, the runner pod's `claude-runner-sa` token, projected for the audience
  `claude-session-store`, see the arc-runners chart's `sessionStore`.
  - It is checked with a TokenReview for that audience.
  - Then the token's namespace and ServiceAccount are looked up in `config.repositories`, never parsed from the name.
    Each maps to the one repository it may use.
  - Any other repository, namespace, ServiceAccount or audience gets `403`, and a missing token gets `401`.
- **Validation:** the owner, repository and number are checked before the token, so a path such as `..` is rejected
  with `400` or `404`. So are a session ID that isn't a lower-case UUID, a body that isn't gzipped, and a body over
  `maxSessionMB` (64MB by default, `413`).
- **Storage:** sessions are kept under `/data/sessions/<owner>/<repo>/`:
  - `<number>.<session id>.gz` is the transcript, and `<number>.json` names the latest one.
  - Each is written to a temporary file and renamed, so a crash never leaves a half-written session.
  - Once a day, sessions for issues and pull requests closed more than `sessionRetentionDays` ago (30 by default) are
    removed.
- **Contents:** transcripts hold what the agent read. Only paths, sizes and status codes are logged, never their
  contents.

`bin/ci-claude-orchestrator.sh` runs the agent's own client, `agent-session`, against this server, so the two agree.

## Starting the agent: the events API and the scheduler, issue #204

The server, not each event's own workflow run, starts the Claude agent's runs, so it can run them in order of
priority and only as many as the cluster has room for. It doesn't replace `claude-agent.yaml`'s `authorise` job, which
still decides whether an event should start the agent at all.

1. **An event arrives.** A repository's `claude.yaml` calls `claude-agent.yaml` with `notify-orchestrator: true`. Once
   `authorise` has passed the event, the `notify` job, on the repository's general runners, sends a reference to it,
   never its text, to `POST /v1/events/<owner>/<repo>/<number>`, with `.github/actions/claude-notify`. On `2xx` the
   event is queued and the run ends, without starting an agent. On anything else it tries 5 times, 15 seconds apart,
   about a minute, then the run starts the agent itself, as before.
2. **It is stored on an activity.** The server keeps its activities in `/data/activities.json` on its volume. An
   activity is an issue together with the pull requests that close it: an event on a pull request that closes an issue, GitHub's
   closing issue references, e.g. `Closes #<issue>`, joins the issue's activity, so the agent's work on both is ordered and counted as one.
3. **The scheduler picks what runs.** Every 15 seconds, and as soon as an event arrives, it orders the queued
   activities by priority and starts as many as there is room for, with a `workflow_dispatch` of the repository's
   `claude.yaml`. The dispatch's inputs say which event the run is for: `event`, `action`, `number`, `object-id`,
   `sender` and `activity`. The run's `authorise` job reads that event back from GitHub, with `dispatched-event`, and
   checks it again, so a dispatch can't make the agent act on an event that never happened.
4. **It watches the run.** It finds the run it started, follows it until it finishes, and drops the events the run
   handled. Events that arrived while it ran start another run. A run that fails is retried once, `maxAttempts`, then
   it posts a notice on the issue.

### Priorities

The ConfigMap `claude-orchestrator-scheduler`, from the chart's `scheduler` values, holds its rules, so they can be
set in the configuration repository's `apps.yaml`. The server rereads it when it changes, without a restart, and keeps
its last good rules when the new ones are invalid.

- **Classes.** Each activity takes the first class whose `match` fits it: by default `alert` (priority 300, issues
  labelled `alert`), then `pull-request` (200), then `issue` (100), which matches everything else. `match` takes
  `labels`, any of them, `pullRequest`, `authors` and `titleRegex`. A class's `maxRuns` caps its runs at once.
- **Work already under way goes first.** An activity the agent has run on before, or that has a pull request, gets
  `addressedBoost`, 1000, on top. So the next event on an alert or issue already being worked on goes before a new
  alert, and a new alert before a new question.
- **Alerts take whatever room there is.** There is no limit on alerts but the overall `maxRuns`, 2 by default, and the
  cluster's room.

### Room in the cluster, and CI/CD first

- **Memory.** A run starts only when the cluster's free memory, its nodes' allocatable memory less every running or
  pending pod's requests, is at least `agentMemory` plus `reserveMemory`, the memory kept for CI/CD runner pods. With
  `readCluster: false` it doesn't read the cluster, and only `maxRuns` limits the runs.
- **CPU,** issue #260. No new run starts while the Ready nodes' CPU use, from the metrics-server's `metrics.k8s.io`, as
  `kubectl top node` shows it, over their allocatable CPU, is at or above `maxNodeCpu`, `70%` by default, nor until it
  has stayed below it for `cpuCalmSeconds`, 30, so a moment's dip doesn't start a run into a burst. Each run it has
  started that has no pod yet, or starts in the same tick, counts as `agentCpu`, 500m, on top of the reading, as the
  reading doesn't show its CPU yet, so one reading just under the limit doesn't start several runs. Queued runs then
  wait as `node CPU busy: 78% used, new runs wait below 70%`. Runs already going keep going. A Ready node without
  metrics yet, e.g. one that has just joined, is left out of the figure, and the capacity line names it. When no node
  has metrics, e.g. no metrics-server, CPU limits nothing, and `maxNodeCpu: ""` turns the limit off. The status API's and
  `agent-activities`' capacity line shows the CPU use next to the memory.
- **CI/CD holds.** No new run starts while:
  - a CI/CD job on the cluster's runners, in a repository it manages, has waited `ciQueuedSeconds` for a runner. The
    agent's own workflows and GitHub's hosted runners don't count
  - a pod in a CI/CD or agent runner namespace is `Pending`
  - for `postMergeHoldMinutes` after a merge the server made, until the merge's runs on the default branch have started
- **Notices.** When an activity has waited `notice.afterMinutes`, it posts one comment on the issue saying where it is
  in the queue and why, and edits it as that changes.

### Pausing a run, the last resort

The scheduler never cancels an agent run. When the first activity in the queue has waited `pause.afterMinutes` for
room, and a run on a lower priority activity has run for `pause.minRunMinutes`, it comments on that activity's issue
asking the agent to pause, at most `pause.maxPerHour` times an hour, and only one at a time. It never pauses a run to
make room for CI/CD. The agent reads the comment with `new-comments`, saves its work, says on the issue where it got
to, and stops. Once the run has finished, the scheduler queues a `resume` event, and the next run resumes the session.

### The status API

| Request | Response |
| --- | --- |
| `POST /v1/events/<owner>/<repo>/<number>` | The event's reference as JSON. `202` once stored, `503` while the scheduler isn't dispatching, e.g. it is off or `dryRun`, or it can't read the repository's `RUNNER_PREFIX`, and `403` when the repository is managed by another cluster |
| `GET /v1/activities` | Every activity running, waiting or paused, with its class, priority, place in the queue, why it waits and its run, and the holds and the cluster's room |
| `GET /v1/activities/<owner>/<repo>/<number>` | The activity that issue or pull request belongs to, `404` when there is none |

- The events API is authorised like the session store, with a TokenReview, for the audience
  `claude-orchestrator-events`: the token of the repository's `eventsNamespace`'s `eventsServiceAccount`, its general
  runners' `arc-runner-sa`, projected by the arc-runners chart's `orchestratorEvents`. Each maps to one repository.
- The status API needs no token, as it shows only what the issues already show. Add `?format=text` for a table.
  The NetworkPolicy lets in the Claude runner namespaces, the `eventsNamespace`s and `networkPolicy.statusFrom`.
- The agent reads it with `agent-activities`, see `.github/actions/claude-agent`, to see what other agents are working
  on and comment on their issues.
- While the scheduler has a run going or queued on an issue, the poll doesn't nudge it.

### Turning it on for a repository

1. Deploy this release, with `scheduler.enabled: true`, the default, and `dryRun: false`.
2. Set `eventsNamespace: arc-<owner>-<repository>-runners` on the repository in `config.repositories`.
3. Turn on `orchestratorEvents` in the arc-runners release of the repository's general runners, with
   `url: http://claude-orchestrator.claude-orchestrator.svc:8080`.
4. In the repository's `claude.yaml`, add the `workflow_dispatch` inputs and `notify-orchestrator: true`, as this
   repository's does.

Until all four are done, the notify job falls back and the agent starts directly. **To roll back,** remove
`notify-orchestrator: true`, or set `scheduler.enabled: false`, which makes the events API answer `503`.

## Starting the agent on another issue, issue #267

An issue often waits on another: pc-dae-voters/voters#71 waited for #69's pull request to merge. When the merge job
reported the merge on the issue they were raised from, its agent couldn't start #71's: the agents' App's comments don't
start the agent, except its reports, and authorise refuses its labels, so a human had to mention the agent there. Now
the agent asks this server, with the MCP tool `start_issue` or the script `start-issue`, which both call:

`POST /v1/start/<owner>/<repo>/<number>`, where `<number>` is the issue or pull request the agent is working on:

```json
{"issue": 71, "reason": "#72 has merged, the chat service #71 waited for it"}
```

- **Who may ask.** As for the recovery actions: a runner's projected token for the session store's audience, a
  TokenReview, and the repository the runner's namespace maps to. Only that repository's issues, and `<number>` must
  be an issue or pull request in it.
- **Which issues.** Only an open issue, not a pull request, with the agent's `label`, in a repository whose
  `RUNNER_PREFIX` is this server's, and not the asking issue itself. Not while the issue's activity is queued, or has a
  run starting or going: at most one queued activity an issue, `409`. A pull request's agent answers comments on it
  anyway, and another repository's issue hears through `report-origin`.
- **Rate limits,** in memory: 6 starts an hour a repository, and one an issue in 30 minutes, so two agents can't keep
  starting each other. A `429` says when to try again, and has `retryAfter`. An attempt that started nothing, as
  its notice couldn't be posted or its event stored, doesn't count.
- **The notice.** It posts a notice on the issue, `<!-- claude-orchestrator: start -->`, saying which issue asked and
  quoting the reason on one line, HTML escaped, with the trigger phrase broken up, so the notice itself never starts the
  agent. When the notice can't be posted, nothing is queued, `502`.
- **The start event.** It queues a `start` event on the issue's activity, its ID `start:<the notice's ID>`, and wakes the
  scheduler, whose priorities, holds and room in the cluster then decide when it runs, as for any event. The dispatch's
  `object-id` is the notice: `dispatched-event` reads it back from GitHub and checks it is on that issue, an issue, the
  sender's and starts with the marker, and `authorise` only takes a `start` event from the server's App, as a `resume`.
  The run's prompt links the notice and asks the agent to check what the issue waited for is done and carry on, resuming
  its session on the issue when there is one. The events API never takes a `start` event, so a notify job can't send
  one.
- **Off** while the scheduler isn't dispatching, e.g. `dryRun` or `scheduler.enabled: false`, `503`, and without the
  GitHub App, `404`. An older server answers `404` too, and `start-issue` says so.

| Status | When |
| --- | --- |
| `202` | Queued, `{"message", "activity", "notice"}`, the notice's URL |
| `400` | A bad body, a field other than `issue` and `reason`, the asking issue itself, or a pull request |
| `401`, `403` | No token, or another repository's runner's, as for the recovery actions. `403` too for a closed issue, one without the label, or a repository another cluster's server manages |
| `404` | No such issue, or no GitHub App |
| `409` | The issue's activity is queued, starting or running already: comment on it instead, without the trigger phrase |
| `429` | The rate limits above |
| `502`, `503` | GitHub failed, or the scheduler isn't dispatching, or `RUNNER_PREFIX` couldn't be read |

## The alert context bundle, issue #251

Every alert run used to spend its first 10 to 20 tool calls, and the tokens for their output, gathering the same
context. Now, when the scheduler is about to start the agent on an issue labelled `alertLabel` (`alert`), not a pull
request, it posts a notice on the issue, `<!-- claude-orchestrator: context -->`, with that context, and then starts the
run. `agent-policy.md`'s alert triage tells the agent to start from it, and fetch more only where it isn't enough.

- **What it is about** comes from the alert's labels, the alert workflow's Labels table in the issue's body, or a Flux
  alert's `**Object:**` line: the namespace, pod, container, Deployment, StatefulSet, DaemonSet, Job, node,
  HelmRelease and cluster, under Prometheus', New Relic's or OpenTelemetry's names, e.g. `namespace`, `namespaceName`
  or `k8s.namespace.name`. A value that isn't a valid Kubernetes name is ignored, so a label can't reach another API
  path.
- **Its sections**, each cut to `maxSectionChars` characters, and the whole to 60,000, under GitHub's comment limit:
  - **Pods:** the alert's pod, else the workload's pods, else the namespace's pods that aren't ready or have restarted,
    at most `maxPods`: phase, readiness, restarts, the last termination's reason, exit code and time, a waiting reason
  - **Events:** the namespace's, or for a node alert without a namespace the node's, in the last `eventsMinutes`,
    de-duplicated by type, reason, object and message with their counts added, warnings first, at most `maxEvents`
  - **Warning and error log lines:** only in `logNamespaces`, none by default, see "Pods' logs" below. Of `logPods` of
    those pods, each container's, or only the alert's container's, last `logTailLines` lines, and its previous
    instance's when it restarted: the last `logLines` that look like a warning or error
  - **HelmReleases and Kustomizations:** those in the namespace, targeting it or named by the alert, or, without a
    namespace, those not Ready anywhere: Ready status, reason, last transition and message, not Ready first
  - **Merges:** the pull requests merged in the last `mergesHours` on the configured repositories and
    `contextBundle.repositories`, at most `maxMerges` each
- **Quoting the cluster safely.** Everything it quotes is untrusted. Credentials are redacted: private keys, bearer and
  basic credentials, JWTs, GitHub, New Relic, AWS, Slack, OpenAI and Vault tokens, passwords in URLs, and the values of
  `password`, `secret`, `token`, `api_key`, `authorization` and the like, and email addresses, as personal data. Mentions
  get a zero-width space, the trigger phrase is broken up, as in every notice, `<!--` can't fake a marker, and backticks
  and table separators can't break the layout.
- **When.** Before the first run on the issue, and again before a later run once the last is `refreshMinutes` old, 30
  by default, `0` for only the first. It never holds a run back: when it can't build or post the bundle it logs why and
  starts the run, and the agent gathers the context itself. A section that fails says so, and the others are still
  gathered.
- **It doesn't hold the queue back.** It stops gathering once `deadlineSeconds`, 20 by default, have passed, and says
  which sections it didn't gather. It is built on a thread of its own, and the scheduler waits for it at most 5 seconds
  longer, so even a request that hangs, which the deadline can't interrupt, delays the other queued runs by no more.
  Then the run starts without it.
- **Which cluster.** It reads the server's own cluster, and only once `contextBundle.cluster` names it: until then, the
  default, the bundle has only the merges, as the alert may be another cluster's. An alert whose `cluster`,
  `clusterName` or `k8s.cluster.name` label names another cluster gets only the merges. An alert with none of those
  labels is taken to be this cluster's, and the bundle says so.
- **Read only.** With `contextBundle.enabled`, the default, the chart adds a ClusterRole that lists pods, events,
  HelmReleases and Kustomizations, and nothing else: no `get`, Secrets, ConfigMaps, watches, exec or writes.
  `enabled: false` removes it and the notices.
- **Pods' logs.** They are posted on a GitHub issue, and the redaction is pattern based, so a credential in an unusual
  form may get through. So the server reads logs only in the namespaces `contextBundle.logNamespaces` lists, an
  allowlist, empty by default: the chart adds a Role and RoleBinding in each that grant `get` on `pods/log` there, and
  nowhere else, and the code checks the list too. Each namespace must exist. List only application namespaces whose
  logs hold no credentials, e.g. `voters`, never `vault`, `external-secrets`, `flux-system`, `cert-manager` or the
  server's or the runners' own.
- `bin/ci-claude-orchestrator.sh` checks the ClusterRole's and the Roles' rules, and that there is no Role by default,
  and the admission test checks with `kubectl auth can-i` that the server's ServiceAccount can do that, and read logs
  only in its `logNamespaces`, and no more.
- Releases before 0.21.0 ignore `contextBundle` in `config.json`, so a configuration repository pinning an older
  `imageTag` still starts.

## The recovery actions API

Issue #136. Without it, the agent can only write commands "For a human to run" when something in the cluster needs
restarting or recreating now, and alert issues stall until a human runs them. With it, the agent's `cluster-action`, in
`.github/actions/claude-agent`, asks this server to do a narrow set of things. **The rule:** it may recreate or re-run
things, never change their settings, which change through pull requests that humans approve.

`POST /v1/actions/<owner>/<repo>/<number>`, where `<number>` is the issue or pull request the agent is working on:

```json
{"action": "restart", "kind": "Deployment", "namespace": "voters", "name": "sim-manager",
 "reason": "Stuck in CrashLoopBackOff after the database restarted, see the logs quoted on the issue"}
```

These are the built-in verbs, and the kinds each is on for by default. `config.actions.allowed` and `kinds` can change
which are on and for which kinds, see "Choosing the verbs and kinds".

| Action | Kinds | What it does |
| --- | --- | --- |
| `restart` | Deployment, StatefulSet, DaemonSet | Sets the pod template's `kubectl.kubernetes.io/restartedAt` annotation, as `kubectl rollout restart`, and nothing else |
| `delete` | Pod, Job, ReplicaSet, Deployment, StatefulSet, DaemonSet, Service | Deletes it, only when it has a controller owner or Flux's `kustomize.toolkit.fluxcd.io/name` or `helm.toolkit.fluxcd.io/name` label, so it is recreated. The delete is conditional on the uid it checked |
| `reconcile` | Kustomization, HelmRelease, GitRepository, OCIRepository, HelmRepository, HelmChart | Sets `reconcile.fluxcd.io/requestedAt`, as `flux reconcile` |
| `force` | HelmRelease | Sets `reconcile.fluxcd.io/requestedAt` and `reconcile.fluxcd.io/forceAt`, as `flux reconcile hr --force`, to reinstall with the values in Git |
| `suspend` | Kustomization, HelmRelease | Sets `spec.suspend: true`, with the annotations `claude-orchestrator/suspended-by: <owner>/<repo>#<number>` and `claude-orchestrator/suspended-at` |
| `resume` | Kustomization, HelmRelease | Sets `spec.suspend: false`, removes those annotations and requests a reconcile, **only** when `suspended-by` is there: what a human suspended stays suspended |
| `uninstall-without-hooks` | HelmRelease | Sets `spec.uninstall.disableHooks: true` and requests a reconcile, **only** when the HelmRelease is already being deleted, it has a `metadata.deletionTimestamp`, and its `Ready` condition's reason is `UninstallFailed`, issue #161. For a release Git no longer has, so a pull request can't set it, whose uninstall fails on a hook, e.g. a chart's invalid pre-delete hook Job. It changes only how an object already being deleted is removed. The notice warns that what the skipped hooks would have cleaned up, e.g. an operator's custom resources with its finalizer, is left behind. With `delete-custom-resources` on, it refuses while any of the custom resources that action deletes are still there, issue #164, so the uninstall can't remove their operator from under them. The server can't read custom resources, so it asks the API server for a dry run of each one's delete, `dryRun: [All]`, with the `delete` it already has, which changes nothing: a 404 means it has gone |
| `delete-custom-resources` | HelmRelease | Deletes the custom resources the release itself created, issue #163, under the same conditions as `uninstall-without-hooks`, so the operator still running removes their finalizers, and what they own, e.g. a VMSingle's Deployment and PVC, before `uninstall-without-hooks` removes the operator. Only those in the HelmRelease's `status.inventory`, in the release's namespace, `spec.targetNamespace` or its own, of a kind whose CRD is in the inventory too, so the release installed it, never Kubernetes' own or Flux's groups, `*.k8s.io` and `*.fluxcd.io`. Each kind's plural comes from the API's discovery document. Deletes are in the background, without a uid, as the server can't read custom resources. The answer lists each one: deleted, being deleted, waiting on its finalizers, already gone, or refused, and what it skipped and why. The agent asks again until every one has gone, then for `uninstall-without-hooks` |
| `delete-orphaned` | PushSecret, Job | Deletes an object a removed HelmRelease or Kustomization left behind, issue #242, e.g. a chart's Helm hook, which Helm doesn't delete on uninstall, such as observability's `claude-grafana-viewer-token` PushSecret, whose namespace's SecretStore has gone, so external-secrets logs errors on every retry. **Only** when it has Flux's `helm.toolkit.fluxcd.io/name` or `kustomize.toolkit.fluxcd.io/name` label, and every HelmRelease and Kustomization those labels name, with their `.../namespace` labels or the object's own namespace, no longer exists, when it has no owner references, which the garbage collector follows, and when deleting it deletes no data: a PushSecret only with `spec.deletionPolicy` `None` or unset, so the provider, e.g. Vault, keeps the value, and an ExternalSecret, when added to `kinds`, only with a `spec.target.creationPolicy` other than `Owner`, so its Secret isn't deleted with it. The delete is conditional on the uid it checked, with `propagationPolicy: Background`, so a Job's pods go too. The answer says which HelmReleases and Kustomizations it found gone. Namespaces and PVCs a removed app leaves are out of its reach, as they may hold data |

Everything else is refused:

- any other action, e.g. `patch`, `apply`, `scale`, `edit` or `rollback`, and any field in the body other than the five
  above, so a request can never carry a patch: the server builds each patch from the action
- a verb that `config.actions.allowed` leaves off, or a kind it doesn't list for that verb
- whatever the configuration says: Secrets, ConfigMaps, PersistentVolumeClaims, PersistentVolumes, ServiceAccounts,
  RBAC, Namespaces, CRDs and every cluster-scoped kind, and custom resources other than `delete-custom-resources`' own.
  Kustomizations, HelmReleases and other Flux objects can't be
  deleted either, as deleting one garbage-collects or uninstalls everything it manages, PVCs included
- anything in `actions.deniedNamespaces`, by default `kube-system`, `kube-public`, `kube-node-lease`, `flux-system`,
  `vault`, `external-secrets` and `kyverno`, and always the server's own namespace and every repository's runner
  namespace
- a delete of something with neither a controller owner nor Flux's labels, as nothing would recreate it

Its responses:

| Status | When |
| --- | --- |
| `200` | Done, or in a dry run what it would have done, `{"message", "dryRun", "action", "kind", "namespace", "name"}` |
| `400` | An action, kind or field not on the allowlist, or a bad name, namespace or reason |
| `401`, `403` | No token, or a token that isn't the repository's runner's, as for the session store. `403` too for a denied namespace, a delete nothing would undo, a `delete-orphaned` of an object without Flux's labels, with owner references, or whose delete would delete data, an issue that isn't open, a repository whose `RUNNER_PREFIX` is the other cluster's, or a change the cluster's RBAC or admission policy refused |
| `404` | Actions are off, or there's no such object, or, for `delete-custom-resources`, the inventory has no custom resources the release created in its namespace |
| `409` | The object's state doesn't allow it: already suspended, not suspended, suspended by a human, paused, or being deleted, or, for `uninstall-without-hooks` and `delete-custom-resources`, not being deleted or its uninstall not failed, for `uninstall-without-hooks` its hooks already off or the release's custom resources still there, issue #164, and for `delete-custom-resources` no `status.inventory`, and for `delete-orphaned` a HelmRelease or Kustomization its labels name still exists |
| `429` | More than `maxPerHour` actions for the repository in the last hour, or `maxPerObject` on one object in the last `perObjectWindowMinutes`. The message says when to try again |
| `502`, `503` | The Kubernetes or GitHub API failed, or `RUNNER_PREFIX` couldn't be read: it fails safe and doesn't act |

### Its guard rails

- **Off by default.** `actions.enabled: false`. When on, `actions.dryRun: true` by default: it checks everything, then
  logs and posts "Dry run: would have ..." notices without acting. The server's own `dryRun` makes it a dry run as well,
  and then it posts no notices either, it only logs them.
- **Audited.** Every request, allowed or refused, is logged with its action, object, repository, issue and status,
  never the token. Every action taken, or that would be in a dry run, posts a notice on the issue or pull request,
  `<!-- claude-orchestrator: action -->`, with the action, object, the agent's reason and the result. The reason is
  quoted on one line with HTML escaped, and the trigger phrase is broken up, so a notice never starts the agent.
- **Where it acts.** Only for an open issue or pull request in the repository the token's runner namespace maps to,
  only when the repository's `RUNNER_PREFIX` is this server's `runnerPrefix`, as for nudges and merges, and only in its
  own cluster.
- **Rate limits,** in memory, so a loop of restarts can't hide a real fault: `actions.maxPerHour` (10) an hour per
  repository, and `actions.maxPerObject` (1) per object in `actions.perObjectWindowMinutes` (1), i.e. once a minute,
  issue #144. A resume counts only against the repository's limit, as it undoes the agent's own suspend and can't
  loop. A refusal, `429`, says when to try again. The older `actions.maxPerObjectPerHour: N` still works, as
  `maxPerObject: N` in a 60 minute window, but can't be set with the two newer values.
- **Suspend reminders.** Each hour it lists the kinds `allowed.suspend` and `allowed.resume` name, by default
  Kustomizations and HelmReleases, for those with `claude-orchestrator/suspended-by`.
  When one has been suspended longer than `actions.suspendReminderHours` (24), it posts a reminder on its issue, then
  again every 24 hours until it is resumed. The reminders it has posted are kept in `/data/state.json`.
- **Least-privilege RBAC**, only with `actions.enabled`, rendered from `config.actions.allowed`: `get` on each kind
  it names, `list` on the kinds `suspend` and `resume` name, for the reminders, `patch` on the kinds the other verbs
  name, `delete` on the kinds `delete` and `delete-orphaned` name, and, with `delete-orphaned` on, `get` on
  HelmReleases and Kustomizations, to check they are gone. No Secrets, no `create` or `update`, no wildcards but one: with
  `delete-custom-resources` on, `delete` on every group, as RBAC can't name the groups a chart's CRDs will have. It is
  delete only, no `get` or `list`, so it reads nothing, and only granted with the admission policy, which narrows it to
  a release's custom resources.
  `bin/ci-claude-orchestrator.sh` checks exactly that, for the defaults and a custom `allowed`.
- **An admission policy.** RBAC can't limit which fields a patch changes, or which namespaces a ClusterRole reaches. So
  the chart adds a ValidatingAdmissionPolicy, `admissionPolicy.enabled: true` by default, that holds the server's
  ServiceAccount to the rule in the API server itself, whatever the server's code does. It refuses every create,
  subresource, cluster-scoped request and request in a denied namespace. It allows a delete only of the kinds
  `allowed.delete` names, never a Secret, ConfigMap, PVC, PV, Namespace or ServiceAccount, with a controller owner or
  Flux's labels, or, with `delete-custom-resources` on, of a custom resource, an API group with a dot outside
  `*.k8s.io` and `*.fluxcd.io`, with helm-controller's `helm.toolkit.fluxcd.io/name` label, or, with
  `delete-orphaned` on, of the kinds it names with Flux's labels, no owner references, and, for a PushSecret,
  `spec.deletionPolicy` `None` or unset, for an ExternalSecret a `spec.target.creationPolicy` other than `Owner`. A
  policy can't read other objects, so that the HelmRelease or Kustomization is gone only the server checks. It never
  allows a delete of a PushSecret whose `spec.deletionPolicy` isn't `None`, by any verb, as it would delete the value
  it pushed from the provider. And an update only when it changes nothing but the restart, reconcile and
  suspend fields above, for the kinds `allowed` names for each, or a HelmRelease's `spec.uninstall.disableHooks` to `true` when it is already being deleted,
  never labels, finalizers or owner references. It is a native Kubernetes policy, not a Kyverno
  one, so it holds even when Kyverno's webhook is down, and it needs Kubernetes 1.30 or later.
  `bin/test/claude-orchestrator-admission-test.sh` runs the server's actions, and a list of requests it must refuse,
  against a real API server with the chart's RBAC and policy.

### Choosing the verbs and kinds

Issue #166: the verbs and their checks are in the image, but which are on, and for which kinds, is configuration, so a
reviewed values change, not a new image, widens or narrows them. A change to `config` rolls the server's pod, through
its `checksum/config` annotation, and the chart renders the actions RBAC and admission policy from the same values.

- `actions.kinds` maps each kind the actions may name to its API path, plural and short names, e.g.
  `Certificate: {api: /apis/cert-manager.io/v1, plural: certificates, aliases: [cert]}`. The chart's defaults are the
  14 kinds above, an entry adds a kind or replaces one.
- `actions.allowed` maps each built-in verb to the kinds it is on for. A verb that is left out, `[]` or `null`, is off.
  It can't add a verb, and each verb is only valid for some kinds, judged on the kind's API group and plural, never its
  name, so renaming a kind can't widen a verb:

  | Verb | Valid for |
  | --- | --- |
  | `restart` | Deployments, StatefulSets and DaemonSets, `apps/v1` |
  | `delete`, `delete-orphaned` | Any namespaced kind but Secrets, ConfigMaps, PVCs, PVs, Namespaces, ServiceAccounts, nodes, resource quotas, limit ranges, the RBAC, admission, API extension, certificate, storage, `policy` and `kyverno.io` groups, and Flux objects |
  | `reconcile`, `suspend`, `resume` | Flux objects, a `*.toolkit.fluxcd.io` group |
  | `force`, `uninstall-without-hooks`, `delete-custom-resources` | HelmReleases, `helm.toolkit.fluxcd.io` |

- An unknown verb or kind, a kind a verb isn't valid for, a malformed `kinds` entry, or an `actions.deniedNamespaces`
  that leaves out one of the seven defaults, fails `helm template` and the server's startup, rather than being ignored.
- `config.json` leaves out `actions.kinds` and `actions.allowed` while they are the chart's defaults, and the server
  applies the same defaults itself, issue #183. The configuration repositories render the chart from `main` but run the
  image at the `imageTag` they pin, and releases before 0.10.0 reject both keys, so this keeps an older pinned image
  starting until someone sets one of them. Set them only once the pinned `imageTag` is 0.10.0 or later. A key a later
  release adds to `config.actions` goes in the chart's `claude-orchestrator.newActionDefaults`, in `_helpers.tpl`, the
  same way. `bin/ci-claude-orchestrator-compat.sh` loads the chart's rendered config with every release's server from
  0.8.0, its `OLDEST_RELEASE`, below the current version; raise that once no configuration repository pins an older one.

For example, to let the agent delete Flux-managed cert-manager Certificates, and turn `force` off:

```yaml
config:
  actions:
    kinds:
      Certificate: {api: /apis/cert-manager.io/v1, plural: certificates, aliases: [cert]}
    allowed:
      delete: [Pod, Job, ReplicaSet, Deployment, StatefulSet, DaemonSet, Service, Certificate]
      force: null
```

### Turning it on

1. In the configuration repository's `apps.yaml`, set `config.actions.enabled: true` for the server, leaving
   `dryRun: true`, and check the "would ..." notices and the log, `kubectl logs -n claude-orchestrator
   claude-orchestrator-0 | grep action`.
2. Then set `config.actions.dryRun: false`. The runner scale sets need `sessionStore.enabled: true`, as `cluster-action`
   uses the session store's URL and token.

## The daily review, issue #250

With `config.dailyReview.enabled`, once a day at `time`, UTC, the server builds a digest of the last 24 hours in code,
so one agent run, not every run, spends tokens on deciding what to improve:

- **The agent's activity**, from the session store's transcripts saved in the window, only the entries in it: tokens,
  input, output, cache read and cache write, per issue or pull request, per repository and per scheduler class, the
  runs, estimated from gaps of over 30 minutes, the most common Bash command shapes, normalised, e.g.
  `kubectl get hr -n <ns>` or `gh issue view <n> --comments`, without here-documents' bodies and redirections, the
  tool-call sequences of three repeated in two or more sessions, and the largest tool outputs by size. It keeps counts,
  sizes and shapes, never what a tool returned or the agent wrote.
- **Its own events**, which the poll and the recovery actions append to `/data/daily-review/events.jsonl`, kept 8
  days: `cluster-action` calls by action, object and status, nudges by kind, reruns, cancelled queued runs,
  approve-again comments and merge give-ups.
- **An observability sweep**, when `newRelic.accountId` and `cluster` are set and the key is there: the chart mounts
  `newRelicApiKeySecret` at `/etc/claude-orchestrator-newrelic`, optional, and `NEW_RELIC_API_KEY_FILE` names the
  key's file, which the server reads at each review, so a Secret that syncs after the pod started is used without a
  restart, `NEW_RELIC_API_KEY` when there is no file. FACET queries on NerdGraph, as `nr-query` makes them, narrowed
  to the cluster, for error logs by namespace and container, never a log line, container restarts, OOMKills, Pending
  pods, `NrAiIncident` counts by condition and PVC usage. A failing query is noted in the digest, the rest still run.

Each digest is stored as `/data/daily-review/<date>.json`, 30 kept, and compared with the previous one: the issue
marks new command shapes, sequences and observability rows, and shows what changed and what has gone. The Markdown is
at most 20,000 characters, a few KB in practice.

It then opens an issue on `repo`, the first repository by default, titled `Orchestrator daily review, <date>`, labelled
`daily-review` and `model:<model>`, then the agent's label, as the rollout check does. When a review issue it opened
is still open, it updates that one's title and body instead, and nudges it. The issue's instructions ask the agent to
decide where each pattern belongs, the server's code, a runner-image tool, a CI check, the policy's text or an
investigation, search the open issues first, raise at most `maxIssues` issues with `raise-issue`, each with the
pattern, how often it happened, its token cost, the evidence and the change it proposes, make no change itself, and
close the daily issue with a summary.

The scheduler gets a `daily-review` class, matching the label, at `priority`, 50 by default, before the last class,
unless its rules already have one of that name, with `maxRuns: 1`. As it is below `issue`, 100, the review runs only
when nothing else waits, and it gets no `addressedBoost`, even on an issue it reused. With the server's `dryRun` or
`dailyReview.dryRun`, it logs the digest, stores it and opens no issue. It runs once a day: when opening or updating
the issue fails, e.g. GitHub answers 502, it tries again with the stored digest every 30 minutes, 4 tries in all,
then logs that the day is skipped. A review that fails for any other reason logs why and runs again the next day.

**What the issue shows.** The issue is as public as `repo`: pc-dae-gitops/mac-k8s is public. The digest holds counts,
sizes, the issue and pull request numbers, scheduler classes, command shapes, the objects `cluster-action` named,
e.g. `Deployment/apps/api`, and New Relic's namespace, container, PVC and alert condition names, as the agent's
comments and alert issues there already do. It never holds a tool's output, the agent's text, a log line or a
`cluster-action` reason. A command shape keeps subcommand words only for known programs, e.g. `gh pr view` or
`kubectl get hr`, every other argument becomes `<v>`, `<n>`, `<path>` or `<url>`, and a flag's value is always a
placeholder. To keep even those names out of a public repository, set `repo` to a private one the server watches.

## The MCP server for the agent, issue #259

The server also serves the agent an MCP server, at `POST /mcp` on the same port, over MCP's streamable HTTP transport
with the Python `mcp` SDK, 2.3.0. It is stateless and answers JSON rather than SSE streams: no tool sends the client
requests or progress, so a request needs no session and any of the server's threads can serve the next. The SDK's
session manager runs on an asyncio loop in a thread of its own, and the standard library's HTTP server hands each
request to it as one ASGI call, see `mcp_server.py`.

**Who may use it.** The same as the recovery actions: a runner's projected ServiceAccount token for the session store's
audience, checked with a TokenReview before the SDK sees the request, and the runner's namespace and ServiceAccount
must map to a repository. Without a valid token it answers 401, with one whose namespace serves no repository 403.
Every tool acts for that repository, whatever a request names. The NetworkPolicy is the one the other APIs have.

**Its tools**, in `tools.py`, each with a typed input schema, and enums for the actions and kinds from the server's own
`actions.allowed`, so the agent never calls an action the running server doesn't have:

| Tool | What it does |
| --- | --- |
| `cluster_action` | A recovery action, through the recovery actions API's own checks, rate limits and notices. Its description holds the guidance that was in the agent's policy |
| `activities`, `activity` | The status API: every activity, or the one an issue or pull request belongs to |
| `issue_context` | The latest alert context bundle posted on the issue, or, with `refresh`, one gathered now and not posted, at most once a minute an issue, when `contextBundle` is on |
| `recent_actions` | The recovery actions taken, or in a dry run that would have been, in the last 1 to 72 hours, by namespace, kind and name, newest first, with the issue that asked. Kept in memory, the last 500, since the server started |
| `daily_digest` | The latest daily review digest, Markdown or JSON, when `dailyReview` is on |
| `start_issue` | Starts the agent on another issue of the repository that waited on what the agent followed, issue #267, through the start API's checks, rate limits and notice, see "Starting the agent on another issue". When the server has a GitHub App |

A refusal is a tool error whose structured content is `{"error": {"status", "message"}}`, with the HTTP status the
API would answer, and, for a 429, `retryAfter`, when to try again. The recovery actions API's own 429 answers have
`retryAfter` too. A tool that fails logs why and answers a 500 error, never a traceback.

**The agent's side.** `.github/actions/claude-agent/mcp-config` adds it as the `orchestrator` server when the runner
has `CLAUDE_AGENT_SESSION_STORE_URL` and `CLAUDE_AGENT_SESSION_TOKEN_FILE`, and the server answers `/mcp` with 401 to
a request without a token, so an older server, which answers 404, leaves the agent with the scripts.
`CLAUDE_AGENT_ORCHESTRATOR_MCP=false` in the runner scale set's environment leaves it out. Its `headersHelper`,
`orchestrator-mcp-headers`, reads the token when Claude Code connects, it is never written to the configuration. The
scripts `cluster-action`, `agent-activities` and `agent-session` still work, for humans, CI and an older server.

**What it costs.** Claude Code defers MCP tools until the agent searches for one, tool search, on by default, so each
request carries only the seven tools' names and the server's instructions, a few dozen tokens. Their full definitions,
about 6.9KB, are loaded once in a run that uses them. The recovery actions' guidance moved from the agent's policy,
which every request carries, to `cluster_action`'s description, 2.6KB less policy in every request.

## Configuration

The chart's `config` values become `/etc/claude-orchestrator/config.json`. The main ones:

| Value | Default | What it does |
| --- | --- | --- |
| `dryRun` | `true` | Logs what it would do, without commenting, rerunning or merging. The session store works either way |
| `runnerPrefix` | `local` | The `RUNNER_PREFIX` value that means this cluster, `local` for the kind cluster, `aws` for the EKS cluster's server. `""` is `local` too |
| `repositories` | `[]` | `{repo, namespace, serviceAccount: claude-runner-sa, watch: true, merge: false, selfPaths: [], versionFiles: [VERSION, "*/VERSION"], componentsFile: .github/merge-components.json}` for each repository. `namespace` is its Claude agent runner scale set's. `selfPaths`, path prefixes of the server's own release, raise a rollout check after a merge touching one. `versionFiles`, default `["VERSION", "*/VERSION"]`, glob patterns where `*` also matches `/`, of its image version files: a pull request changing one its base has also changed since its merge base isn't merged, issue #182, `[]` turns that off. `componentsFile`, a JSON file in the repository grouping its files into components: a pull request changing a file, or a component's files, its base has also changed since its merge base isn't merged, issue #189. Without the file only the same files count, `""` turns that off |
| `repositories[].eventsNamespace`, `eventsServiceAccount` | none, `arc-runner-sa` | The namespace and ServiceAccount of the repository's general runners, which may send its events, see "Starting the agent". Only rendered when set, as releases before 0.17.0 reject it |
| `schedulerFile`, `eventsAudience` | `/etc/claude-orchestrator-scheduler/scheduler.json`, `claude-orchestrator-events` | Where the scheduler's rules are, from the chart's `scheduler` values, and the events API's token audience |
| `pollSeconds`, `mergePollSeconds` | `300`, `60` | How often it polls, and how often it moves merges in progress on |
| `nudgeAfterMinutes`, `lookbackHours` | `15`, `72` | How long a comment can go unanswered, and how far back it looks |
| `reviewerWorkflow` | `claude-review.yaml` | The repositories' workflow that calls `claude-reviewer.yaml`. A merge doesn't wait for its runs, or rerun them: an approval cancels the review in progress, issue #235, and a review is advice, not a check. `""` waits for them like any other run |
| `rolloutCheck`, `rolloutTimeoutMinutes`, `rolloutHelmRelease` | `self`, `90`, `claude-orchestrator` | How a merge touching a repository's `selfPaths` is checked, issue #253: `self`, the new server checks its version, its HelmRelease and the resumed merges and raises an issue only when that fails or the version hasn't rolled out in `rolloutTimeoutMinutes`, or `agent`, an issue after every such merge. The chart adds a Role that only gets `rolloutHelmRelease` in its namespace, `""` skips that check. `repositories[].selfVersionFile`, by default `images/claude-orchestrator/VERSION`, is the file whose text at the merge commit is the version the merge releases |
| `maxReruns`, `mergeWaitMinutes`, `mergeWatchMinutes` | `2`, `60`, `60` | As the merge job's inputs. `maxReruns` also caps the reruns of a queued run |
| `mergeGiveUpMinutes` | `360` | How long after an approval runs still going make it give up waiting, at least `mergeWaitMinutes`. Past `mergeWaitMinutes` it only posts a notice. A merge that gave up still merges once its runs pass |
| `queuedRerunMinutes` | `10` | How long the agent's run for an unanswered comment can have a job queued before it is cancelled and rerun. `0` turns it off |
| `alertLabel`, `alertRenudgeMinutes`, `alertRenudgeMax` | `alert`, `60`, `3` | Alert issues still firing this long after the agent answered are nudged, up to this many times per issue, then a notice asks a human to look. `alertRenudgeMax: 0` turns it off |
| `giveUpIssues.enabled`, `maxPerDay`, `reopenHours` | `true`, `10`, `24` | Issues for the agent when it gives up, see "What it does each poll" item 6: at most `maxPerDay` a day, reopening one closed less than `reopenHours` ago |
| `giveUpIssues.kinds` | `{merge, queuedRerun, failedRerun, stillFiring}`, all `true` | Turns each kind of give-up issue on or off |
| `actions.enabled`, `actions.dryRun` | `false`, `true` | The recovery actions API, and whether it only says what it would do |
| `actions.deniedNamespaces` | the system's, Flux's, Vault's, External Secrets' and Kyverno's | Namespaces it never acts in, as well as its own and the runners'. A list of your own must still name the seven defaults |
| `actions.kinds` | the 14 kinds above | Each kind the actions may name: `{api, plural, aliases}` |
| `actions.allowed` | the table above | Each built-in verb that is on, and the kinds it is on for |
| `actions.maxPerHour` | `10` | Its rate limit per repository, actions an hour |
| `actions.maxPerObject`, `actions.perObjectWindowMinutes` | `1`, `1` | Its rate limit per object: this many actions in this many minutes, once a minute by default |
| `actions.suspendReminderHours` | `24` | How long a suspend lasts before a reminder on its issue |
| `contextBundle.enabled`, `refreshMinutes` | `true`, `30` | The alert context bundle and its read-only ClusterRole, and how old the last must be before a later run gets another, `0` for only the first run |
| `contextBundle.maxSectionChars` | `4000` | Each section's limit, 200 to 10,000 characters |
| `contextBundle.eventsMinutes`, `maxEvents` | `60`, `25` | How far back its events go, and how many distinct ones it lists |
| `contextBundle.maxPods`, `logPods`, `logLines`, `logTailLines` | `10`, `3`, `20`, `500` | The pods it lists, those whose logs it reads, and the warning and error lines of each container's last lines it shows |
| `contextBundle.logNamespaces` | `[]` | The only namespaces whose pods' logs it reads, each with a Role granting `get` on `pods/log` |
| `contextBundle.mergesHours`, `maxMerges`, `repositories` | `24`, `15`, `[]` | The merges it lists, on the configured repositories and these app repositories, `owner/name` |
| `contextBundle.cluster` | `""` | This cluster's name. Until it is set, the bundle reads nothing from the cluster, only the merges. An alert for another cluster gets only the merges |
| `contextBundle.deadlineSeconds` | `20` | How long it may take, 1 to 120 seconds, the scheduler waits at most 5 more |
| `dailyReview.enabled`, `dryRun` | `false`, `false` | The daily review, see above, and whether it only logs its digest. Left out of `config.json` while off |
| `dailyReview.time`, `repo` | `06:00`, `""` | When it runs, `HH:MM` UTC, and the repository its issue is opened on, the first when empty |
| `dailyReview.maxIssues`, `model`, `priority` | `3`, `sonnet`, `50` | The most issues its agent run may raise, the `model:<name>` label for its run, `""` for the workflow's default, and its scheduler class's priority |
| `dailyReview.newRelic.accountId`, `region`, `cluster` | `""`, `US`, `""` | The New Relic account, `US` or `EU`, and the cluster's name there, for the observability sweep, with the chart's `newRelicApiKeySecret`, `{name, key: new_relic_api_key}` |

The App's ID and private key come from the `claude-orchestrator-github-app` Secret, in its `github_app_id` and
`github_app_private_key` keys. It needs no installation IDs, as it looks each repository's installation up with the
App's JWT. Without the Secret, only the session store runs.

The chart's `logFormat`, `json` by default or `text`, sets `LOG_FORMAT`, see "Its logs". The chart refuses any other
value. An image older than 0.20.0 ignores it and logs text.

## Deploying it

1. **Create the GitHub App** `pc-dae-claude-orchestrator`, with no webhook, and these repository permissions:
   - Actions: read and write, to rerun jobs
   - Contents: read and write, to merge and delete the merged branch
   - Pull requests: read and write, to merge and comment
   - Issues: read and write, to comment and raise issues for failed runs
   - Checks: read, for the failed jobs' annotations
   - Variables: read, for the repository's and organisation's `RUNNER_PREFIX`, see "Where it runs"
   - Metadata: read

   An installation made before Variables: read was added must accept the new permission, in the organisation's
   Settings, GitHub Apps, `pc-dae-claude-orchestrator`, Review request. Until it does, the server can't read
   `RUNNER_PREFIX`, so it does nothing for the repositories, only the session store works.

   Install it on the repositories it watches, and on those whose issues it reports merges to. Generate a private key.
2. **Add its credentials** to `~/.bash_creds.sh`:

   ```bash
   export GITHUB_CLAUDE_ORCHESTRATOR_APP_ID=<the App ID>
   export GITHUB_CLAUDE_ORCHESTRATOR_APP_PRIVATE_KEY="$(cat <path to the .pem>)"
   ```

3. **Add the app** to the configuration repository's `local-cluster/apps/inputs/apps.yaml`. Then run `deploy-apps.sh`,
   which writes the App's credentials to Vault at `apps/claude-orchestrator/claude-orchestrator-github-app`. For
   example:

   ```yaml
   - name: claude-orchestrator
     namespace: claude-orchestrator
     source:
       sourceSecret: gitops-read
     secrets:
       claude-orchestrator-github-app:
         github_app_id: ${GITHUB_CLAUDE_ORCHESTRATOR_APP_ID}
         github_app_private_key: ${GITHUB_CLAUDE_ORCHESTRATOR_APP_PRIVATE_KEY}
       gitops-read:
         username: git
         password: ${GITHUB_TOKEN_GITOPS_READ}
     releases:
       - name: claude-orchestrator
         chart: ./local-cluster/apps/claude-orchestrator/chart
         values:
           storageClass: ${storageClass}
           config:
             dryRun: true
             repositories:
               - repo: pc-dae-gitops/mac-k8s
                 namespace: claude-pc-dae-gitops-mac-k8s
   ```

4. **Read its log** while it runs in dry-run mode: `kubectl logs -n claude-orchestrator claude-orchestrator-0`. It logs
   each thing it would do once. When that looks right, set `dryRun: false`.
5. **Turn on the session store** for each Claude agent runner scale set in `apps.yaml`, with
   `sessionStore.enabled: true` and `sessionStore.url: http://claude-orchestrator.claude-orchestrator.svc:8080`.

For a dry run from a laptop, poll once with a token that can read the repositories:
`GITHUB_TOKEN="$(gh auth token)" python -m claude_orchestrator --config config.json --once --dry-run`.

## Switching a repository's merges over

The merge job and the server must never both merge, so switch one repository at a time:

1. In the repository's `.github/workflows/claude.yaml`, pass `merge-on-approval: false` to `claude-agent.yaml`, and
   merge that. From then on, approvals don't start the merge job.
2. In `apps.yaml`, set `merge: true` for the repository. Until this deploys, approved pull requests wait. Approve again
   afterwards, or merge by hand.

**To roll back,** do it in the reverse order: set `merge: false` first, then remove `merge-on-approval: false`.

## Testing it

```bash
make test                      # pytest in a virtual environment
../../bin/ci-claude-orchestrator.sh   # everything CI runs: pytest, hadolint, the chart, the session, actions and status clients
../../bin/test/claude-orchestrator-admission-test.sh  # the actions' RBAC and admission policy, against envtest's API server
../../bin/ci-claude-orchestrator-compat.sh   # every earlier release from 0.8.0 loads the config the chart renders
```

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, through claude-code-action in GitHub Actions |
| Human Accountable | Paul Carlton |
| Date of Generation | 22 December 2026, updated 23, 26, 27, 28 and 29 December 2026 and 01 and 02 January 2027 |
| Document Status | Draft v0.16 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The maintainers of pc-dae-gitops/mac-k8s and its configuration repositories |
| Personal Data | No |
| Known Limitations | Tested with recorded GitHub API responses, a local session store, and a read-only dry run against pc-dae-gitops/mac-k8s. Not yet run in the cluster or with the orchestrator GitHub App, which doesn't exist yet. The RUNNER_PREFIX checks are tested with recorded API responses, not with servers running in both clusters. The recovery actions are tested with a fake Kubernetes API, and their RBAC and admission policy against envtest's kube-apiserver with stand-in Flux CRDs, not yet in the kind or EKS cluster. The scheduler, issue #204, is tested with recorded GitHub API responses and a fake Kubernetes API, and `claude-agent.yaml`'s dispatched runs with a stubbed `gh`, not yet with a real `workflow_dispatch`. The give-up issues and JSON logs, issue #252, are tested with recorded GitHub API responses and the server run once without credentials, not yet in the cluster, and New Relic's parsing of the JSON lines is inferred from Flux's JSON logs there, which it does parse. The alert context bundle, issue #251, is tested with recorded Kubernetes and GitHub API responses, and its RBAC against envtest's kube-apiserver, not yet in a cluster; its redaction is pattern based, so a credential in an unusual form may get through. The daily review, issue #250, is tested with recorded sample transcripts, recorded GitHub and NerdGraph responses and one real Claude Code transcript, not yet in the cluster or against New Relic; its runs per issue are estimated from gaps of over 30 minutes in a session's transcript, as the session store keeps one transcript per issue or pull request, and the observability queries' attributes, e.g. `lastTerminatedExitReason`, are New Relic's Kubernetes integration's as documented, not checked against the account. The self rollout check, issue #253, is tested with recorded GitHub API responses and a fake Kubernetes API, not yet through a real self-merge. Starting another issue, issue #267, is tested with recorded GitHub API responses, and `start-issue` and the MCP tool against a local server with a stub TokenReview, not yet with a real `workflow_dispatch` of a `start` event. The MCP server, issue #259, is tested with the SDK's own client, both its 2026 and handshake protocol versions, and with `curl` against a local server with a stub TokenReview, not yet in the cluster or from Claude Code; its token cost is estimated from the definitions' size and Claude Code's documented tool search, as the token counting API wasn't available to the agent |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Issue #118, Orchestration server that nudges the Claude agent and merges approved pull requests, and its comments | Conversation | pc-dae-gitops/mac-k8s, Paul Carlton and the Claude agent | 22 December 2026 | Internal | The requirements, the session store API and the decision to use a separate GitHub App |
| IDR-006 | Issue #120, Let the Claude orchestrator run in both the kind and EKS clusters, managing each repository where RUNNER_PREFIX points | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, for pc-dae-gitops/aws-eks-voters#153 | 23 December 2026 | Internal | The RUNNER_PREFIX rules, the fail-safe behaviour and the Variables permission |
| IDR-007 | `bin/runner-prefix.sh` and the top-level README's "Where the runners run" | Source code | pc-dae-gitops/mac-k8s | 23 December 2026 | Internal | How `RUNNER_PREFIX` is set and how `""` and `local` are treated |
| IDR-002 | `.github/workflows/claude-agent.yaml` and `.github/actions/claude-agent` | Source code | pc-dae-gitops/mac-k8s | 22 December 2026 | Internal | The merge job's behaviour, the status comment markers and the session client, which the server reimplements or serves |
| IDR-003 | `local-cluster/apps/arc-runners/chart`, `local-cluster/resourcesets/apps.yaml`, `bin/deploy-apps.sh` | Source code | pc-dae-gitops/mac-k8s | 22 December 2026 | Internal | How apps, their secrets and the runners' session store tokens are deployed |
| IDR-004 | `local-cluster/apps/inputs/apps.yaml` | Configuration | pc-dae-gitops/aws-eks-voters | 22 December 2026 | Internal | The Claude agent apps' entries, for the deployment example |
| IDR-008 | Issue #136, Claude orchestrator: an audited recovery-actions API for the agent, raised from pc-dae-gitops/aws-eks-voters#230 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, for Paul Carlton's request in pc-dae-gitops/aws-eks-voters#230 | 26 December 2026 | Internal | The recovery actions' design, allowlist and guard rails |
| IDR-009 | The kind cluster's Flux, Kyverno and Kubernetes versions and API resources | Cluster state | `kubectl` in the kind cluster, read only | 26 December 2026 | Internal | The Flux API versions the actions use, and the Kubernetes version envtest runs |
| IDR-010 | Issue #144, Claude orchestrator: nudge the agent when an alert issue is still firing after it answered, raised from #143 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 27 December 2026 | Internal | The re-nudge rules, its limits and the cases its tests cover |
| IDR-012 | Paul Carlton's comment on issue #144, asking for the orchestrator's rate limit to be configurable, by default once a minute | Conversation | pc-dae-gitops/mac-k8s, Paul Carlton | 27 December 2026 | Internal | The per-object rate limit's window and its default |
| IDR-011 | `.github/actions/alert-issues/alert_issues.py` and `alerts/README.md` | Source code | pc-dae-gitops/mac-k8s | 27 December 2026 | Internal | The still firing comment's marker, its edits and which App posts it |
| IDR-013 | Issue #183, "claude-orchestrator chart: don't render config keys an older pinned image rejects", raised from pc-dae-gitops/aws-eks-voters#320, and Paul Carlton's comment choosing both of its options | Conversation | pc-dae-gitops/mac-k8s, the Claude agent and Paul Carlton | 28 December 2026 | Internal | Why the 0.8.0 server rejected the chart's config, leaving default keys out of it, and the check against earlier releases |
| IDR-014 | Issue #199, "Orchestrator: a review's commit_id follows a force-pushed head, so don't take it as approval of the new head, and tell the approver to approve again", raised from pc-dae-gitops/aws-eks-voters#367 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 28 December 2026 | Internal | The stale approval problem, its evidence on aws-eks-voters#358 and #352, the head arrival check and the approve again comment |
| IDR-015 | The default branch rulesets of pc-dae-gitops/mac-k8s and pc-dae-gitops/aws-eks-voters, `GET /repos/{repo}/rules/branches/main` | Configuration | GitHub, read with the agent's token | 28 December 2026 | Internal | That both already dismiss stale approvals on push, so GitHub kept these approvals as their diffs didn't change |
| IDR-016 | Issue #202, "Orchestrator and agent: dismiss an approval a rebase carried over and re-request the reviewer's review", raised from pc-dae-gitops/aws-eks-voters#377 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 29 December 2026 | Internal | Dismissing carried-over approvals and requesting the approvers' reviews again with the approve-again comment, and its tests |
| IDR-017 | Issue #204, "Design for orchestrator driven agent management" | Conversation | pc-dae-gitops/mac-k8s, Paul Carlton | 29 December 2026 | Internal | The events API, the activities, the scheduler's priorities, capacity and CI/CD holds, pausing, the status API and the fallback |
| IDR-018 | Closed pull requests #177 and #193, the earlier designs for queueing the agent's runs and an intake events API | Source code | pc-dae-gitops/mac-k8s, the Claude agent | 29 December 2026 | Internal | The events API's TokenReview mapping, the arc-runners chart's projected token and the notify client, reused here |
| IDR-019 | Issue #252, "Orchestrator: raise issues for the agent on give-ups, JSON logs, and an alert on Orchestrator errors", raised from #249, point 3 of its proposal, approved by Paul Carlton | Conversation | pc-dae-gitops/mac-k8s, the Claude agent and Paul Carlton | 01 January 2027 | Internal | The give-up kinds, the fingerprint, cap and per-kind switches, the JSON log fields and events, and the alert |
| IDR-020 | New Relic Log attributes of the `claude-orchestrator` namespace and of the cluster's JSON logs, `nr-query` | Observability data | New Relic account 8638414, read only | 01 January 2027 | Internal | That the orchestrator's lines have only `message` today, and that New Relic parses a JSON line's `level` |
| IDR-021 | Issue #251, "Orchestrator: attach a pre-gathered context bundle to alert issues before the agent starts", raised from #249 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, approved by Paul Carlton in #249 | 01 January 2027 | Internal | The bundle's sections, size limits, redaction, read-only RBAC, the policy change and the tests |
| IDR-022 | `.github/actions/alert-issues/alert_issues.py` and alert issues on pc-dae-gitops/aws-eks-voters, e.g. #480 | Source code | pc-dae-gitops/mac-k8s and pc-dae-gitops/aws-eks-voters | 01 January 2027 | Internal | The Labels table and Flux Object line the bundle reads the alert's labels from |
| IDR-023 | Issue #250, "Orchestrator daily review: digest of agent activity, token use and an observability sweep, for one low-priority agent run", raised from issue #249 and approved there by Paul Carlton | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 01 January 2027 | Internal | The daily review's digest, its comparison, its issue, the scheduler class, its configuration and its tests |
| IDR-024 | The agent's own Claude Code transcript for issue #250 | Conversation | The Claude agent's run on the runner | 01 January 2027 | Internal | Checking the transcript reader and the command shapes against Claude Code's real JSONL format, only counts and shapes were looked at |
| IDR-025 | `.github/actions/claude-agent/nr-query` and `select-model` | Source code | pc-dae-gitops/mac-k8s | 01 January 2027 | Internal | The NerdGraph query the sweep makes, and the `model:<name>` label the daily issue carries |
| IDR-026 | Issue #253, "Orchestrator: verify its own rollout after a self-merge, and start an agent only when the check fails", raised from #249 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, approved by Paul Carlton on #249 | 01 January 2027 | Internal | The self rollout check's design, its settings and the cases its tests cover |
| IDR-027 | The kind cluster's `claude-orchestrator` HelmRelease, pod and Flux Alerts, and New Relic's alert incidents | Cluster state | `kubectl` in the kind cluster and `nr-query`, read only | 01 January 2027 | Internal | The HelmRelease's name, conditions and history, and that Flux and New Relic alerts already cover a server that never starts |
| IDR-028 | Issue #259, "Orchestrator MCP server for the agent", raised from #249, point 5 of its proposal, approved by Paul Carlton, and #254, which it replaces | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 01 January 2027 | Internal | The tools, the authentication, the cost measurement and the tests |
| IDR-029 | The Python MCP SDK, `mcp` 2.3.0, its package and documentation | Source code | PyPI, modelcontextprotocol/python-sdk | 01 January 2027 | Public | The low-level server, the stateless streamable HTTP session manager and the client the tests use |
| IDR-031 | Issue #267, "Let an agent start a waiting issue's agent, e.g. after the issue it waited on has merged", raised from pc-dae-voters/voters#66 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent | 02 January 2027 | Internal | The problem, the start API's limits, its notice and the policy change |
| IDR-030 | Claude Code's MCP documentation, "Scale with MCP tool search" and "Configure tool search", https://code.claude.com/docs/en/mcp | Web page | Anthropic | 01 January 2027 | Public | That MCP tools are deferred by default, which decides the tools' per-request cost |
| IDR-031 | The orchestration server's notices and refusals quoted on issues, e.g. pc-dae-gitops/aws-eks-voters#270, found with GitHub's search | Conversation | pc-dae-gitops/mac-k8s, pc-dae-gitops/aws-eks-voters and pc-dae-voters/voters | 01 January 2027 | Internal | The evidence on malformed and rate-limited `cluster-action` calls |
| IDR-005 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | GitHub's REST API, including `workflow_dispatch`, Kubernetes TokenReviews, RBAC, ValidatingAdmissionPolicy and CEL, Flux's reconcile annotations and Python's standard library |
