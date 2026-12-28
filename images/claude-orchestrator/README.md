**Classification:** Internal
**Document Status:** Draft v0.8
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

- **It takes the agent's events, issue #192**, step 1 of the agent scheduling design, `WORKER-POOL.md`: the intake job
  of `claude-agent.yaml` and `claude-reviewer.yaml` sends each event it authorises to the events API, with
  `queue: true`. The server stores it, classifies it, and works out which item it would start. Its scheduler is in
  dry-run mode: it only logs that, and the agent job still starts directly. See "The events API".

It runs no Claude itself. It uses its own GitHub App, `pc-dae-claude-orchestrator`, so its comments appear as
`pc-dae-claude-orchestrator[bot]`, not as the agent.

| Path | What it is |
| ---- | ---------- |
| `claude_orchestrator/orchestrator.py` | The poll: nudges, reruns and merges |
| `claude_orchestrator/sessions.py` | The session store's API, its TokenReview check and its storage, and the actions and events APIs' routes |
| `claude_orchestrator/events.py` | The events API's checks, its queue file, the built-in rules, the scheduler in dry-run mode and the acknowledgement comment |
| `claude_orchestrator/actions.py` | The recovery actions: their checks, rate limits, notices and suspend reminders. Which verbs are on, and for which kinds, is in `config.py`, from `config.actions.allowed` and `kinds` |
| `claude_orchestrator/kube.py` | A small Kubernetes API client for the actions, with the server's own ServiceAccount token |
| `claude_orchestrator/github.py` | A small GitHub REST client: the App's installation tokens, ETag conditional requests and pagination |
| `claude_orchestrator/config.py` | Its configuration, the `config.json` the chart renders from its values |
| `tests` | pytest tests, against recorded GitHub API responses (`tests/fake.py`) and a local session store |
| `local-cluster/apps/claude-orchestrator/chart` | Its Helm chart: a StatefulSet with one replica and a PVC, a ClusterIP Service, a NetworkPolicy, the RBAC for TokenReviews and, with `config.actions.enabled`, the actions' RBAC and ValidatingAdmissionPolicy |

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
     comment per head, mentioning them, asking them to review the changes and approve again. The same check stops a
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
   - When the merged pull request touched one of the repository's `selfPaths`, the server's own release, it raises an
     issue labelled `claude` once the merge's runs are watched, asking the agent to check the new server rolled out:
     its HelmRelease is `Ready`, its pod runs the new image, its startup log lines are there, and the merges in
     progress before the restart carry on. So an agent, not only the server that may just have been replaced, confirms
     the new one works.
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

The merges in progress are kept in `/data/state.json`, so a restart carries on. Everything else comes from GitHub's
markers each poll. The GET requests are conditional on their last ETag, so the repeated polls barely touch the rate
limit.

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

## The events API

Issue #192, step 1 of the agent scheduling design in `WORKER-POOL.md`, whose "Intake", "Items and the queue" and "The
acknowledgement comment" sections are its specification.

| Request | Response |
| --- | --- |
| `POST /v1/events/<owner>/<repo>/<number>` | A JSON object of at most 4KB: `id`, `event`, `action`, `sender`, `objectId`, `url`, `time`, `runId`, `runAttempt` and `workflow`, `agent` or `reviewer`. `202` once it is stored, with `duplicate: true` when it was already |

- **Who sends it:** `.github/actions/claude-intake`'s `send-event`, in the intake job, on the repository's general
  runners, `<owner>-<repository>-runners`, with `queue: true`. It never sends a comment's body, and the server refuses
  any field but these, so a job can't put words in the agent's mouth. The server reads what its rules need, the
  issue's labels and author and the agents' comments' markers, with its own App.
- **Auth:** the general runner's `arc-runner-sa` token, projected for the audience `claude-orchestrator-events`, see
  the arc-runners chart's `orchestratorEvents`. A TokenReview checks it, and its namespace and ServiceAccount must be a
  repository's `intakeNamespace` and `intakeServiceAccount` in `config.repositories`. A repository without an
  `intakeNamespace`, a Claude runner's token, or a session store token gets `403`.
- **Idempotent:** the event's `id` is the key, `issue_comment:<comment id>` for a comment, or
  `issues:<action>:run-<run id>` for an issue's event, which has no ID of its own. A rerun of the intake job adds
  nothing.
- **Which cluster:** a repository whose `RUNNER_PREFIX` is another cluster's gets `403`, and `503` when the variable
  can't be read, cached for five minutes.
- **Storage:** the items and their events are in `/data/queue.json`, written to a temporary file and renamed, as
  `state.json` is. Done items are forgotten after 14 days.
- **The scheduler, in dry-run mode:** every 15 seconds, and when an event arrives, it gives each new event a class,
  orders the queued items by class, with ageing, then by their oldest event, and logs what it would start with two
  slots and at most one `alert` run. It marks an item it would start done, as the agent job has started directly.
  The rules are built in, step 2 moves them to the `claude-orchestrator-rules` ConfigMap:

  | Class | Priority | Matches, tried in this order |
  | --- | --- | --- |
  | `agents` | 60 | Any event of the Claude reviewer's workflow, decision 6 |
  | `finishing` | 100 | On the agent's own pull request: an agents' report, or a Claude reviewer review |
  | `human` | 80 | An event by a human |
  | `alert` | 40, at most 1 at a time | An issue labelled `alertLabel`, `alert` |
  | `agents` | 60 | An issue the agents' or the orchestrator's App opened, an agents' report, or anything else of the orchestrator's App |
  | `other` | 20 | Anything else |

  `alert` is tried before the second `agents` rule, unlike the design's list, as the alert workflow opens alert issues
  with the agents' App. An item waiting 30 minutes goes up one class, and again every 30 minutes.
- **The acknowledgement comment:** with `acknowledge: true`, and `dryRun: false`, each agent item gets one comment,
  marked `<!-- claude-orchestrator: item -->`, posted on its first event and edited after that. It says what was
  received, the item's class and place in the queue, or when the scheduler would have started it. It never mentions
  the trigger phrase, so it starts nothing. The reviewer's items get none.

`bin/ci-claude-orchestrator.sh` runs the intake job's own client, `send-event`, against this server, so the two agree.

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
| `401`, `403` | No token, or a token that isn't the repository's runner's, as for the session store. `403` too for a denied namespace, a delete nothing would undo, an issue that isn't open, a repository whose `RUNNER_PREFIX` is the other cluster's, or a change the cluster's RBAC or admission policy refused |
| `404` | Actions are off, or there's no such object, or, for `delete-custom-resources`, the inventory has no custom resources the release created in its namespace |
| `409` | The object's state doesn't allow it: already suspended, not suspended, suspended by a human, paused, or being deleted, or, for `uninstall-without-hooks` and `delete-custom-resources`, not being deleted or its uninstall not failed, for `uninstall-without-hooks` its hooks already off or the release's custom resources still there, issue #164, and for `delete-custom-resources` no `status.inventory` |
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
  name, and `delete` on the kinds `delete` names. No Secrets, no `create` or `update`, no wildcards but one: with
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
  `*.k8s.io` and `*.fluxcd.io`, with helm-controller's `helm.toolkit.fluxcd.io/name` label, and an update only when it changes nothing but the restart, reconcile and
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
  13 kinds above, an entry adds a kind or replaces one.
- `actions.allowed` maps each built-in verb to the kinds it is on for. A verb that is left out, `[]` or `null`, is off.
  It can't add a verb, and each verb is only valid for some kinds, judged on the kind's API group and plural, never its
  name, so renaming a kind can't widen a verb:

  | Verb | Valid for |
  | --- | --- |
  | `restart` | Deployments, StatefulSets and DaemonSets, `apps/v1` |
  | `delete` | Any namespaced kind but Secrets, ConfigMaps, PVCs, PVs, Namespaces, ServiceAccounts, nodes, resource quotas, limit ranges, the RBAC, admission, API extension, certificate, storage, `policy` and `kyverno.io` groups, and Flux objects |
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

## Configuration

The chart's `config` values become `/etc/claude-orchestrator/config.json`. The main ones:

| Value | Default | What it does |
| --- | --- | --- |
| `dryRun` | `true` | Logs what it would do, without commenting, rerunning or merging. The session store works either way |
| `runnerPrefix` | `local` | The `RUNNER_PREFIX` value that means this cluster, `local` for the kind cluster, `aws` for the EKS cluster's server. `""` is `local` too |
| `repositories` | `[]` | `{repo, namespace, serviceAccount: claude-runner-sa, watch: true, merge: false, selfPaths: [], versionFiles: [VERSION, "*/VERSION"], componentsFile: .github/merge-components.json}` for each repository. `namespace` is its Claude agent runner scale set's. `selfPaths`, path prefixes of the server's own release, raise a rollout check after a merge touching one. `versionFiles`, default `["VERSION", "*/VERSION"]`, glob patterns where `*` also matches `/`, of its image version files: a pull request changing one its base has also changed since its merge base isn't merged, issue #182, `[]` turns that off. `componentsFile`, a JSON file in the repository grouping its files into components: a pull request changing a file, or a component's files, its base has also changed since its merge base isn't merged, issue #189. Without the file only the same files count, `""` turns that off |
| `repositories[].intakeNamespace`, `intakeServiceAccount` | `""`, `arc-runner-sa` | The repository's general runners' namespace and ServiceAccount, whose token may send its events, issue #192. The NetworkPolicy lets the namespace in. Empty refuses its events |
| `eventsAudience` | `claude-orchestrator-events` | The events API's token audience, the arc-runners chart's `orchestratorEvents.audience`. It must differ from `sessionAudience` |
| `acknowledge` | `false` | Post and edit the acknowledgement comment on each agent item, not while `dryRun` is true |
| `pollSeconds`, `mergePollSeconds` | `300`, `60` | How often it polls, and how often it moves merges in progress on |
| `nudgeAfterMinutes`, `lookbackHours` | `15`, `72` | How long a comment can go unanswered, and how far back it looks |
| `maxReruns`, `mergeWaitMinutes`, `mergeWatchMinutes` | `2`, `60`, `60` | As the merge job's inputs. `maxReruns` also caps the reruns of a queued run |
| `mergeGiveUpMinutes` | `360` | How long after an approval runs still going make it give up waiting, at least `mergeWaitMinutes`. Past `mergeWaitMinutes` it only posts a notice. A merge that gave up still merges once its runs pass |
| `queuedRerunMinutes` | `10` | How long the agent's run for an unanswered comment can have a job queued before it is cancelled and rerun. `0` turns it off |
| `alertLabel`, `alertRenudgeMinutes`, `alertRenudgeMax` | `alert`, `60`, `3` | Alert issues still firing this long after the agent answered are nudged, up to this many times per issue, then a notice asks a human to look. `alertRenudgeMax: 0` turns it off |
| `actions.enabled`, `actions.dryRun` | `false`, `true` | The recovery actions API, and whether it only says what it would do |
| `actions.deniedNamespaces` | the system's, Flux's, Vault's, External Secrets' and Kyverno's | Namespaces it never acts in, as well as its own and the runners'. A list of your own must still name the seven defaults |
| `actions.kinds` | the 13 kinds above | Each kind the actions may name: `{api, plural, aliases}` |
| `actions.allowed` | the table above | Each built-in verb that is on, and the kinds it is on for |
| `actions.maxPerHour` | `10` | Its rate limit per repository, actions an hour |
| `actions.maxPerObject`, `actions.perObjectWindowMinutes` | `1`, `1` | Its rate limit per object: this many actions in this many minutes, once a minute by default |
| `actions.suspendReminderHours` | `24` | How long a suspend lasts before a reminder on its issue |

The App's ID and private key come from the `claude-orchestrator-github-app` Secret, in its `github_app_id` and
`github_app_private_key` keys. It needs no installation IDs, as it looks each repository's installation up with the
App's JWT. Without the Secret, only the session store runs.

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
../../bin/ci-claude-orchestrator.sh   # everything CI runs: pytest, hadolint, the chart, the session and actions clients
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
| Date of Generation | 22 December 2026, updated 23, 26, 27 and 28 December 2026 |
| Document Status | Draft v0.8 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The maintainers of pc-dae-gitops/mac-k8s and its configuration repositories |
| Personal Data | No |
| Known Limitations | Tested with recorded GitHub API responses, a local session store, and a read-only dry run against pc-dae-gitops/mac-k8s. Not yet run in the cluster or with the orchestrator GitHub App, which doesn't exist yet. The RUNNER_PREFIX checks are tested with recorded API responses, not with servers running in both clusters. The recovery actions are tested with a fake Kubernetes API, and their RBAC and admission policy against envtest's kube-apiserver with stand-in Flux CRDs, not yet in the kind or EKS cluster. The events API, issue #192, is tested with a fake TokenReview, recorded GitHub API responses and the intake job's client against a local server, not yet with a general runner's projected token in the cluster, and its scheduler only runs in dry-run mode |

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
| IDR-016 | Issue #192, "Agent scheduling step 1: an intake job and events API in the orchestrator, scheduler in dry-run", raised from #174, and `WORKER-POOL.md`, Draft v0.4, in pull request #177 | Conversation | pc-dae-gitops/mac-k8s, the Claude agent, for Paul Carlton's accepted design on #174 | 28 December 2026 | Internal | The events API, the intake job, the queue, the default rules, the dry-run scheduler and the acknowledgement comment |
| IDR-005 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | GitHub's REST API, Kubernetes TokenReviews, RBAC, ValidatingAdmissionPolicy and CEL, Flux's reconcile annotations and Python's standard library |
