// Evaluates every job's runs-on in .github/workflows with GitHub's own expression evaluator, @actions/expressions, for
// each way of choosing the runner scale set, see the README's Where the runners run, and checks the scale set it names:
// - RUNNER_PREFIX unset, empty or local: the kind cluster's scale set, one of .github/actionlint.yaml's labels
// - RUNNER_PREFIX set, e.g. aws: aws-<the kind cluster's scale set>
// - the workflow's runner input, when it has one, or the input the job's runs-on starts with, e.g. alert-issues.yaml's
//   recovery-runner: that scale set, whatever RUNNER_PREFIX is
// - CLAUDE_AGENT_RUNNER, for the Claude agent's jobs: that scale set, whatever RUNNER_PREFIX is
// Usage: node test.mjs <repository root>
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { Lexer, Parser, Evaluator, data } from "@actions/expressions";
import { parse } from "yaml";

const root = process.argv[2];
const workflows = join(root, ".github/workflows");
const labels = parse(readFileSync(join(root, ".github/actionlint.yaml"), "utf8"))["self-hosted-runner"].labels;

function dict(object) {
  return new data.Dictionary(
    ...Object.entries(object).map(([key, value]) => ({
      key,
      value: typeof value === "object" ? dict(value) : new data.StringData(value),
    })),
  );
}

// The scale set runs-on names with these variables and inputs, in this repository's events
function runsOn(value, vars, inputs) {
  const match = /^\$\{\{(.*)\}\}$/s.exec(String(value).trim());
  if (!match) return String(value);
  const contexts = ["github", "vars", "inputs"];
  const tokens = new Lexer(match[1]).lex().tokens;
  const expr = new Parser(tokens, contexts, []).parse();
  const context = dict({
    github: { repository: "pc-dae-gitops/mac-k8s", repository_owner: "pc-dae-gitops", event: { repository: { name: "mac-k8s" } } },
    vars,
    inputs: { runner: "", "recovery-runner": "", ...inputs },
  });
  return new Evaluator(expr, context).evaluate().coerceString();
}

let failures = 0;
let jobs = 0;
function expect(where, what, got, want) {
  if (got !== want) {
    console.error(`FAIL: ${where}: ${what}: runs-on is ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
    failures++;
  }
}

for (const file of readdirSync(workflows).filter((f) => /\.ya?ml$/.test(f)).sort()) {
  const workflow = parse(readFileSync(join(workflows, file), "utf8"));
  const callInputs = workflow.on?.workflow_call?.inputs ?? {};
  for (const [name, job] of Object.entries(workflow.jobs ?? {})) {
    if (job["runs-on"] === undefined) continue; // a reusable workflow call
    jobs++;
    const where = `${file} ${name}`;
    const value = job["runs-on"];
    const kind = runsOn(value, {}, {});
    if (!labels.includes(kind)) {
      console.error(`FAIL: ${where}: runs-on is ${JSON.stringify(kind)} with RUNNER_PREFIX unset, not one of .github/actionlint.yaml's labels`);
      failures++;
    }
    expect(where, "RUNNER_PREFIX empty", runsOn(value, { RUNNER_PREFIX: "" }, {}), kind);
    expect(where, "RUNNER_PREFIX=local", runsOn(value, { RUNNER_PREFIX: "local" }, {}), kind);
    expect(where, "RUNNER_PREFIX=aws", runsOn(value, { RUNNER_PREFIX: "aws" }, {}), `aws-${kind}`);
    // The input the job's runs-on is chosen by, the first it names, runner by default
    const input = /^\$\{\{\s*inputs\.([A-Za-z0-9_-]+) != ''/.exec(String(value).trim())?.[1] ?? "runner";
    if (callInputs[input] !== undefined) {
      expect(where, `${input} input with RUNNER_PREFIX=aws`, runsOn(value, { RUNNER_PREFIX: "aws" }, { [input]: "my-runners" }), "my-runners");
    }
    if (String(value).includes("CLAUDE_AGENT_RUNNER")) {
      expect(where, "CLAUDE_AGENT_RUNNER with RUNNER_PREFIX=aws", runsOn(value, { RUNNER_PREFIX: "aws", CLAUDE_AGENT_RUNNER: "exact-runners" }, {}), "exact-runners");
    }
  }
}

if (jobs === 0) {
  console.error("FAIL: no jobs with runs-on found");
  failures++;
}
console.log(`checked runs-on of ${jobs} jobs`);
process.exit(failures === 0 ? 0 : 1);
