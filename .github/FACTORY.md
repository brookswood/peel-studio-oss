# Peel Studio Factory Intake Queue

This repository uses a GitHub-Issues-only intake workflow (`.github/workflows/factory-intake.yml`) paired with the request issue form (`.github/ISSUE_TEMPLATE/request.yml`).

## Queue Lifecycle Labels

- `factory`: Manual trigger label applied by the repository owner to request factory intake.
- `factory:queued`: Added automatically by the intake workflow when `factory` is applied by the repository owner on an eligible open issue.
- `factory:running`: Indicates active factory execution. Issues with `factory:running` are never re-queued.
- `factory:review`: Indicates work is awaiting review.
- `factory:blocked`: Indicates work is blocked and needs attention.

## Queueing & Re-queueing Rules

- **Owner Gate**: Only the repository owner (`GITHUB_REPOSITORY_OWNER`, falling back to the owner segment of `GITHUB_REPOSITORY`, case-insensitive) can trigger queueing by applying the `factory` label.
- **Assignees Allowed**: Issues with assignees are eligible for factory queueing.
- **Re-queueing**: If an open issue has `factory:blocked` or `factory:review` (and not `factory:running` or `factory:queued`), the repository owner can remove and re-apply `factory` to queue it again. The workflow adds `factory:queued` and clears `factory:blocked` / `factory:review`.
- **De-queueing**: `factory:queued` is automatically removed on:
  - Any issue edit (`edited`) — requires the owner to remove and re-apply `factory` to re-queue.
  - Removal of the `factory` label (`unlabeled`).
  - Issue closure (`closed`).
  - Issue reopen (`reopened`) — never auto-queues on reopen.

## Setup & Activation

1. Create the lifecycle labels in GitHub (`factory`, `factory:queued`, `factory:running`, `factory:review`, `factory:blocked`). The workflow also creates `factory:queued` automatically if missing.
2. Merge `.github/workflows/factory-intake.yml` and `.github/ISSUE_TEMPLATE/request.yml` into `main` to activate the workflow on GitHub.
3. The local Mac dispatcher is managed separately and polls for `factory:queued` issues.
