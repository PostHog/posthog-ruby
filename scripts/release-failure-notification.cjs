const { readdirSync, readFileSync } = require('node:fs');
const { join } = require('node:path');

const unsuccessful = new Set(['failure', 'cancelled', 'timed_out', 'action_required', 'startup_failure', 'stale']);
const publishJob = 'Release and publish';
const gems = ['posthog-ruby', 'posthog-rails'];

function readThreadTimestamp(directory, attempt) {
    if (!directory) return undefined;
    try {
        const entries = readdirSync(directory);
        // A single matching artifact is extracted straight into the directory.
        // Failed-job reruns reuse the approval thread from the latest earlier attempt.
        const files = entries.includes('thread-ts.txt')
            ? [join(directory, 'thread-ts.txt')]
            : entries
                .map(name => /^release-slack-thread-(\d+)$/.exec(name)?.[1])
                .filter(value => value && Number(value) <= attempt)
                .sort((a, b) => Number(b) - Number(a))
                .map(value => join(directory, `release-slack-thread-${value}`, 'thread-ts.txt'));
        if (files.length === 0) return undefined;
        const timestamp = readFileSync(files[0], 'utf8').trim();
        return /^\d+\.\d+$/.test(timestamp) ? timestamp : undefined;
    } catch (error) {
        if (error.code !== 'ENOENT') console.error('Could not read Slack thread:', error.message);
        return undefined;
    }
}

module.exports = async function releaseFailureNotification({ github, context, channel, threadDirectory }) {
    const run = context.payload.workflow_run;
    const threadTs = readThreadTimestamp(threadDirectory, run.run_attempt);
    const destination = { channel, ...(threadTs ? { thread_ts: threadTs } : {}) };
    let jobs;
    try {
        jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRunAttempt, {
            ...context.repo,
            run_id: run.id,
            attempt_number: run.run_attempt,
            per_page: 100,
        });
    } catch (error) {
        console.error('Failed to inspect release jobs:', error.status ?? error.name, error.message);
        return {
            ...destination,
            text: [
                `⚠️ Could not inspect release jobs for \`${context.repo.owner}/${context.repo.repo}\` (attempt ${run.run_attempt}).`,
                'Please check this release manually; individual job results are unavailable.',
                `<${run.html_url}|View release logs> (run: ${run.conclusion})`,
            ].join('\n'),
            unfurl_links: false,
            unfurl_media: false,
        };
    }

    if (jobs.length === 0 && run.conclusion === 'cancelled') {
        return null;
    }

    const failedJobs = jobs.filter(job => unsuccessful.has(job.conclusion));
    const releaseJob = jobs.find(job => job.name === publishJob);
    if (run.conclusion === 'failure' && failedJobs.length === 1
        && releaseJob?.conclusion === 'failure' && releaseJob.steps?.length === 0
        && jobs.some(job => job.name === 'Notify Slack - Rejected'
            && job.steps?.some(step => step.name === 'Notify Slack - Rejected' && step.conclusion === 'success'))) {
        return null;
    }

    const publishOutcome = gem => releaseJob?.steps?.find(step => step.name === `Publish ${gem}`)?.conclusion;
    const didPublish = gem => publishOutcome(gem) === 'success';
    // A gem without a version bump skips its publish step; that is not a failure.
    const publishSettled = gem => ['success', 'skipped'].includes(publishOutcome(gem));
    const gemsPublished = gems.some(didPublish) && gems.every(publishSettled);
    const releasedNotification = jobs.find(job => job.name === 'Notify Slack - Released');
    const problems = failedJobs.map(job => `• <${job.html_url}|${job.name}>: ${job.conclusion}`);

    const publishedGems = gems.filter(didPublish);
    const unpublishedGems = gems.filter(gem => !publishSettled(gem));
    if (!gemsPublished && publishedGems.length > 0) {
        problems.push(`• Published: ${publishedGems.join(', ')}`);
        problems.push(`• Not published: ${unpublishedGems.join(', ')}`);
    }

    if (run.conclusion !== 'success' && failedJobs.length === 0 && !releaseJob) {
        problems.push(`• ${publishJob}: never ran`);
    }

    if (gemsPublished && (!releasedNotification || releasedNotification.conclusion === 'skipped')) {
        problems.push('• The released Slack notification did not run.');
    }

    if (problems.length === 0 && run.conclusion === 'success') {
        return null;
    }

    return {
        ...destination,
        text: [
            gemsPublished
                ? `⚠️ Gems published; follow-up problems for \`${context.repo.owner}/${context.repo.repo}\` (attempt ${run.run_attempt}).`
                : `❌ Release process failed or was cancelled for \`${context.repo.owner}/${context.repo.repo}\` (attempt ${run.run_attempt}).`,
            ...problems,
            `<${run.html_url}|View release logs> (run: ${run.conclusion})`,
        ].join('\n'),
        unfurl_links: false,
        unfurl_media: false,
    };
};
