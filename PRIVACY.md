# Privacy policy: PrefabLens Chrome extension

Last updated: 2026-12-28

PrefabLens displays semantic diffs for UnityYAML files on GitHub pull request, commit, and same-repository comparison pages.
It runs in your browser, has no developer-operated server, and makes network requests only to GitHub.

## Data the extension handles

- **GitHub access token.** GitHub issues the token through Device Flow with the `repo` scope.  
  The extension uses it to read repository contents and metadata about pull requests, commits, and comparisons through the GitHub API.
- **Pending sign-in state.** While sign-in is in progress, the extension stores the temporary GitHub user code and its expiry time.
- **Settings and repository index.** The extension stores your view preference and an index that maps Unity GUIDs to asset paths. It also stores Git object IDs to reuse the index when files have not changed.
- **Diff cache.** The extension caches semantic diff data for pull requests, commits, and comparisons. Each cache key includes the two commit IDs and the file path.

## Collection and use

The extension reads supported GitHub diff pages to identify Unity assets. It fetches file contents and revision metadata from GitHub and computes diffs in your browser.

Once you sign in, opening any pull request tab, including **Conversation**, can start this work in the background even if you use **Raw** view.
The extension can prefetch diffs for up to 100 changed files with supported extensions per pull request.
To resolve asset references, it can also read `.meta` files across the repository and fetch referenced prefabs.

It does not collect browsing history or page content from other websites.  
It has no analytics, tracking, or telemetry.

## Storage

The extension stores the token, pending sign-in state, settings, and repository index in `chrome.storage.local` on your device.  
The extension keeps recently fetched file contents and diffs in memory. It also saves smaller diffs in `chrome.storage.session`, which Chrome clears when the browser closes.
The extension does not sync this data to other devices.

## Sharing

The extension sends the access token over HTTPS to `api.github.com` for authenticated API requests.  
Device Flow requests go to `github.com`; they do not include the access token.  
The extension uses no external service other than GitHub.

## Data removal

Remove the extension to delete its locally stored data.  
You can also revoke its token in your GitHub account settings under [Applications](https://github.com/settings/applications).

## Changes to this policy

Changes appear in this file; the revision history is in the Git log.

## Contact

Open an issue at <https://github.com/hashiiiii/PrefabLens/issues>.
