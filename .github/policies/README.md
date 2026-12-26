# PR metadata policies

GitHub blocks `pull_request_target` by default on public repositories. The [Actions event policy](https://docs.github.com/en/actions/reference/security/securely-using-pull_request_target) is evaluated **before** any job starts. A normal `pull_request` run on a fork cannot write labels.

Each JSON file describes one repository policy. Only allow a specific default-branch workflow that reads PR metadata, never checks out or runs PR code and uses locked actions. Do not use a wildcard here. Review the workflow again before changing its file name, permissions or dependencies.

From the repository root, a maintainer can inspect the policies, then create a missing one or update the matching ID. Committing the JSON alone does not apply it.

```sh
endpoint='repos/{owner}/{repo}/actions/policies'
policy=.github/policies/labeler.json
gh actions-lock --verify
gh api "$endpoint"
# Only when missing:
gh api -X POST "$endpoint" --input "$policy"
# To update an existing policy instead, set id to its numeric ID first:
gh api -X PUT "$endpoint/$id" --input "$policy"
```

After applying the policy, check an actual PR event. An edit to a workflow on a PR branch takes effect for `pull_request_target` only after it lands on the default branch.
