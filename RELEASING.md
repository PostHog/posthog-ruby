# Releasing

This repository uses [Changesets](https://github.com/changesets/changesets) for version management and changelog generation, with GitHub Actions publishing `posthog-ruby` and `posthog-rails` to RubyGems.

The gems have independent version numbers, but releases follow their dependency direction:

- A releasable change to `posthog-ruby` needs a changeset for `posthog-ruby`. Changesets automatically includes a Rails patch release to update its core SDK dependency. A Rails patch is appropriate when only its core SDK dependency changes and the update is backwards compatible, so Rails users receive the updated SDK.
- A Rails-only change needs a changeset for `posthog-rails`; it does not require a `posthog-ruby` changeset or release.
- If both packages have code changes, select both and choose each package's release type based on its changes.

Changesets reads the `workspace:*` dependency in `posthog-rails/package.json` as an exact dependency on `posthog-ruby` and adds Rails to the release plan automatically.

## How to release

### 1. Add a changeset

When making changes that should be released, add a changeset:

```bash
pnpm changeset
```

This will prompt you to:
- select `posthog-ruby` for a core Ruby change, `posthog-rails` for a Rails-only change, or both when both packages have code changes
- select the release type (`patch`, `minor`, or `major`) for each package
- write a summary of the change

The changeset file will be created in the `.changeset/` directory.

### 2. Create a pull request

Create a PR with your code changes and the changeset file.

### 3. Merge the PR

No release label is required. When the PR is merged to `main`, the release workflow will automatically:

1. Check for pending changesets
2. Without any release credentials, apply changesets, update the changed package changelogs (`posthog-ruby/CHANGELOG.md` or `posthog-rails/CHANGELOG.md`), sync package versions to the Ruby version files and update the lockfiles. The result is uploaded as a `release-patch-<attempt>` artifact, and the `Prepare release` job summary shows the version and changelog changes
3. Notify the Client Libraries team in Slack for approval
4. Wait for approval of the `Release and publish` job via the GitHub `Release` environment
5. Once approved, in that one job:
   - Apply the approved patch and commit the version bump to `main`
   - Publish only the packages whose versions changed
   - Create package-specific git tags and GitHub releases, for example `posthog-ruby-v3.13.1` or `posthog-rails-v3.14.0`

Review the `Prepare release` job summary before approving. Each release needs one approval.

If the release fails after approval, re-run the failed jobs. If `main` already contains the version bump, the rerun skips the commit and publishes only the gems that are not on RubyGems yet, from that commit. If the patch no longer applies to `main`, the rerun fails; use the latest release run for `main` instead.

RubyGems trusted publishing for both gems should require the `Release` environment, so only the approved job can publish.

When both packages are released, the workflow publishes `posthog-ruby` first, then `posthog-rails`, since `posthog-rails` depends on `posthog-ruby`. The Rails gemspec pins its `posthog-ruby` dependency to the exact core SDK version present in the release commit. The automatically included Rails release updates that pin in the published Rails gem; a Rails-only release uses the core SDK version already recorded on `main`.

## Manual trigger

You can also manually trigger the release workflow from the Actions tab, as long as there are pending changesets.

## Troubleshooting

### Unfinished releases

The version bump is committed to `main` before the packages are published. If a later step fails, `main` holds a version that never fully shipped. Until every package version on `main` has a tag, every new `Release` run fails at `Check for an unfinished release`, even with no pending changesets, so the next release can't bump past it.

1. Open the `Release` run that failed and use **Re-run failed jobs**, not **Re-run all jobs**. After approval, it publishes from the version bump commit that is already on `main`, and skips whatever is already done.
2. Re-run the blocked `Release` run, if there is one.

If the run can't be re-run, for example because it is more than 30 days old, check RubyGems. If the version is there, create the missing tag, for example `posthog-ruby-vX.Y.Z`, on the version bump commit by hand, then its GitHub Release. `node scripts/release-state.cjs notes --package <name> --version <version>` prints the notes.

As a last resort, abandon a version that was never published. Merge a changeset for each package named in the error, then run `Release` from the Actions tab with `allow_untagged` selected. The run fails before approval if an abandoned version would stay on `main`. The next GitHub Release includes the abandoned version's changelog entry.

### Failed or cancelled release

The independent [release failure notification workflow](.github/workflows/release-failure-notification.yml) checks every completed `main` release attempt and alerts if a job failed, timed out, or was cancelled. This includes runner startup failures and cancellations with job records. It also alerts when the run did not succeed, no job failed, and the `Release and publish` job was never created, for example when GitHub Actions stops a run before that job starts. Once the `Release and publish` job has published each gem or skipped it for lack of a version bump, alerts describe follow-up problems rather than claiming the release failed, and the workflow alerts if the released Slack notification was skipped. It only acts on runs that a push or a manual dispatch started in this repository.

Cancelled runs with no jobs are ignored, including superseded queued runs and manual cancellations before any job is created. A `Release and publish` failure before any steps ran is also ignored when the rejection-reply step confirms an explicit rejection in the same attempt and no other job failed.

Job inspection retries transient GitHub API failures up to three times. If inspection still fails, it logs the HTTP status or error type and message, then posts a fallback alert with the overall run status and logs link so the release can be checked manually. Error diagnostics stay in the run log, not in the Slack message.

Alerts reply to the approval thread in the release approvals Slack channel. The release workflow preserves the thread timestamp in a run artifact for 30 days, independently of release approval. Failed-job reruns reuse the latest available thread from the same or an earlier attempt. If the timestamp is missing, invalid, or unavailable, the alert falls back to a new channel message, so it does not depend on the approval notification succeeding. The failure message surfaces Slack API errors rather than silently ignoring them. The notification workflow must be present on the default branch to run.
