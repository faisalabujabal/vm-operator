---
name: nimbus-e2e
description: Run vm-operator E2E tests against a Nimbus testbed that is authorized in the local E2E registry. Covers registering a testbed, taking the session lock, auto-renewing leases, deploying a new vm-operator image and CRDs to the testbed, running E2E, and releasing the lock. Use when asked to run e2e/smoke/core tests on a Nimbus testbed, deploy vm-operator to a testbed, check or renew testbed leases, or manage the E2E testbed registry.
---

# Nimbus E2E

Runs E2E against Nimbus testbeds that a human has explicitly authorized. Debug
testbeds are never registered and are never touched by this skill.

## Pieces

| Piece | Path | Purpose |
|-------|------|---------|
| nimbus-ctl wrapper | `hack/e2e/nimbus/nimbus-ctl.sh` | Runs `nimbus-ctl` from the worker image (docker). |
| Registry, lock, renewal | `hack/e2e/nimbus/testbed-registry.sh` | Authorized testbeds, session locks, lease renewal, recorded versions. |
| Testbed env setup | `hack/e2e/setup-testbed-env.sh` | Turns a `testbedInfo.json` into env vars and a kubeconfig. |
| Deploy vm-operator + CRDs | `hack/deploy-wcp.sh` (via `make kustomize-wcp`) | Loads the operator image onto Supervisor and refreshes CRDs. |
| Tests | `hack/e2e/nimbus/test/registry_test.sh` | Offline tests for the registry (fake nimbus-ctl). |

Registry state lives outside the repo: `~/.config/vmop-nimbus/` (override with
`VMOP_NIMBUS_HOME`). Each registry entry caches the testbed's lease expiry,
capabilities, and the versions last deployed to it.

## Rules

- Only operate on testbeds that are in the registry. If the user names a
  testbed that is not registered, ask before registering it.
- Always take the lock before deploying or running tests, and release it when
  done, including after failures.
- Never run `kill`, `destroy`, `unregister`, or `unlock --force` without the
  user's explicit confirmation for that testbed.
- `nimbus-ctl` needs a valid Okta session. If a command fails with an auth
  error, tell the user to run `! <command>` in the prompt to sign in, and
  retry after.

## Workflow

Let `R=hack/e2e/nimbus/testbed-registry.sh` from the repo root.

1. **Check the registry.** `$R list` shows expiry, lock holder, and
   capabilities. `$R info <name>` shows the full entry, including versions.
2. **Register (once per testbed, with approval).**
   `$R register <name> --testbed-info <path-or-url> --capability vds --capability vmservice`
   The pod, location, and testbed ID come from testbedInfo.json. Pass `--pod`
   to override. Registration fails if Nimbus does not know the testbed in that
   pod.
   Every nimbus-ctl call is scoped with `--nimbus <pod>`. Never run an
   unscoped `list`: it scans every pod and is much slower.
3. **Renew if due.** `$R renew-due` extends any lease within the 7-day window
   to 14 days from now. Run `$R renew-due --dry-run` to preview. Testbeds
   outside the window are left alone.
4. **Lock.** `$R lock <name> --owner <service-or-task> --ttl-hours 4`. The
   lock records the owner label, worktree, branch, host, and timestamps. If it
   is refused, report the holder shown in the message and stop. Do not force
   it. `$R lock-info <name>` shows the holder at any time. Holding the lock
   for a long run: re-run `lock` from the same session to extend it.
   A lock whose TTL has passed is reclaimed automatically. For an abandoned
   lock that has not expired, the user can reset it with
   `$R unlock <name> --force`, which prints the displaced holder first. Ask
   the user before running that.
5. **Set up the environment.**
   `eval "$(hack/e2e/setup-testbed-env.sh <testbedInfo.json> --e2e)"`
   Use the `testbed_info` path from `$R info <name>`. This exports `KUBECONFIG`,
   `VC_URL`, `WCP_IP`, and the proxy settings the tests need.
6. **Deploy a new vm-operator version (optional).**
   - Build the image tar and CRD artifacts from the repo:
     `make kustomize-wcp` (writes `artifacts/local-deployment.yaml`).
   - Deploy: `hack/deploy-wcp.sh -T <testbedInfo.json> -C '*.vmoperator.vmware.com' <image.tar>`
   - Record it: `$R set-version <name> vm_operator_image=<tag> crds=<git-sha>`
   - Check the image-tar build step with the user if unclear. It is not yet
     automated in this skill.
7. **Run E2E.** Use `make e2e-smoke` for a quick pass or `make test-e2e` with
   `TEST_FOCUS` / `TEST_TAGS` for a narrower run. See `test/e2e/README.md`.
   Record the results in the summary.
8. **Unlock.** `$R unlock <name>`. Do this even if the run failed.

## Recommendations for auto-renewal

`renew-due` is safe to run on a schedule. Run it at least daily, for example
from a launchd agent on the developer machine (`StartCalendarInterval`) that
calls `hack/e2e/nimbus/testbed-registry.sh renew-due`. A session-scoped cron
job is not enough, because it stops when the session ends. Unattended runs
depend on the Okta session staying valid. Check the log to make sure renewal
is still working.

## Open items

- Verify the expiry field names in `nimbus-ctl --testbed list -F json` against
  a live pod. `_extract_expiry` in `testbed-registry.sh` currently guesses.
- Confirm the lease-extension limits (`--lease 14 --fromNow`) on a live
  testbed.
- Confirm how the operator image tar for `deploy-wcp.sh` is produced.
