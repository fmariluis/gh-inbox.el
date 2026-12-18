# gh-inbox.el

`gh-inbox` gives you a persistent Emacs buffer for GitHub issues and pull requests.
Run `M-x gh-inbox` from anywhere, even outside a Git checkout, to see
open issues assigned to you across repositories. Press `c` to review
issues you closed today, yesterday, or in the last seven days.
Run `M-x gh-inbox-reviews` for your review queue, oldest PR first.

```text
All repositories    assignee:@me    3 open

acme/api   #184    2026-04-08  @sam        Rotate staging credentials
acme/api   #162    2026-04-02  @sam        Review dependency updates
tools/api  #27     2026-04-07  @sam, @jo   Document the reporting process
```

The assignee column shows GitHub logins or `—` for unassigned issues.
Hover over a shortened list to see all assignees.

## Why gh-inbox?

[Forge](https://magit.vc/manual/forge/) lists issues across repositories it
tracks. [consult-gh](https://github.com/armindarvish/consult-gh) lets you
search GitHub and select a result in the minibuffer. `gh-inbox` is for
working through a list over time. It queries GitHub directly with `gh` and
keeps a global inbox and separate buffers for individual organizations.

For example, press `/` and enter `label:bug assignee:@me` to triage your
bugs, including those in repositories you haven't cloned or added to Forge.
Move through the list with `n` and `p`, press `RET` to read a discussion in
Forge or your browser, then return to the inbox and pick up where you left
off. Press `g` to rerun the search. Your selection stays on the same issue
if it still matches.

Open issue searches run asynchronously and return up to 1,000 of the most recently
updated issues. By default, repositories appear alphabetically, with the
newest updates first in each one.

## Install

Use Emacs 30.1 or later with `magit-section` and the
[GitHub CLI](https://cli.github.com/). Run `gh auth login` and make sure Emacs
can find `gh` on `exec-path`. The `magit-section` library is available
separately and also comes with [Magit](https://magit.vc/).

[Forge](https://magit.vc/manual/forge/) is optional. When its issue viewer
is available, `RET` opens issues in Emacs using Forge's own credentials.
Otherwise, `RET` opens your external browser. Press `o` to use the browser
even when Forge is installed.

Add this to your init file.

```elisp
(use-package gh-inbox
  :ensure nil
  :vc (:url "https://github.com/fmariluis/gh-inbox.el" :rev :newest)
  :bind ("C-c h I" . gh-inbox))
```

For a local checkout, add the repository root to `load-path` and run
`(require 'gh-inbox)` instead.

## Use

Run `M-x gh-inbox` for the first saved search, initially `assignee:@me`.
Use `C-u M-x gh-inbox` to choose from your saved searches. You can also run
`M-x gh-inbox-assigned`, `M-x gh-inbox-by-label`, or `M-x gh-inbox-search`
directly.

| Key | Action |
| --- | --- |
| `n` / `p` | Move to the next or previous row |
| `RET` | Open the issue or PR in Forge if available, otherwise in an external browser |
| `o` | Open the issue or PR in an external browser |
| `g` | Refresh the results |
| `r` | Show PRs requesting your review, oldest first |
| `P` | Choose a PR view or recent activity |
| `i` | Return to the default issue search |
| `s` | Choose a saved issue search |
| `a` | Show issues assigned to you |
| `c` | Choose a period for issues you closed or for PR activity |
| `l` | Search issues by label |
| `/` | Edit the query or clear it to see all open issues |
| `q` | Quit the list |

## Pull requests

Press `r` or run `M-x gh-inbox-reviews` to see open PRs requesting your review.
The queue uses GitHub's [review-requested filter](https://docs.github.com/en/search-github/searching-on-github/searching-issues-and-pull-requests#search-by-pull-request-review-status-and-reviewer),
which also includes requests to your teams. It always sorts by PR creation
time, oldest first across repositories. New commits leave a PR in place.

Press `P` or run `M-x gh-inbox-prs` to choose the review queue, your open PRs,
drafts, PRs waiting for review, changes requested, approvals, or recent activity.
“Waiting for review” shows your open, non-draft PRs with no review yet or
a required review outstanding. Other open views use the last update date.
Rows show the current PR state or review decision and the author.

In a PR view, press `c` or run `M-x gh-inbox-pr-activity`. Choose an activity
and then Today, Yesterday, or Last 7 days (including today) in local time.

| Activity | What counts |
| --- | --- |
| Opened by me | PRs you created during the period, including ones since closed or merged |
| Merged by me | PRs you merged during the period, whoever wrote them |
| My PRs merged | PRs you authored that were merged during the period by anyone |
| My PRs closed unmerged | Your PRs closed during the period that remain closed without a merge |

The date column follows the selected activity. Press `g` to refresh the same
view and recalculate the dates. “Merged by me” checks GitHub's merge actor
and uses the same global search scopes as closed issues below.

## Closed by me

Press `c` in an issue view or run `M-x gh-inbox-closed` to choose a period.
The view keeps the inbox's repository scope and archive setting. It replaces
the open search, so a label or assignee filter won't hide other issues you closed.

The periods follow your local calendar. Last 7 days includes today and the
previous six dates. The date column and sort order use the closure time.
Press `g` to recalculate the period, `s` to return to a saved search, or
`a` to see your open assignments.

The GitHub CLI queries GitHub's GraphQL API for the latest close event on
each currently closed issue. The event must name your authenticated account
as the actor. Reopened issues and issues subsequently closed by someone
else are excluded.

The global view searches your repositories, your organizations, repositories
where you collaborate, and issues involving you. Its coverage depends on
the memberships visible to your GitHub token. The header flags partial
results when the search count exceeds the results GitHub returns, or when
the global lookup finds more than 100 organizations. For busy organizations,
try a shorter period or restrict the search to one organization.

## Search scope and display

By default, `gh-inbox-organization` is `nil`. The global inbox shows
`owner/repo` so repositories with the same name are easy to distinguish.
Global queries can match public repositories as well as private ones.

To limit searches to one organization, set `gh-inbox-organization` to its
name, for example `(setq gh-inbox-organization "example")`. To choose each
time, use `(setq gh-inbox-organization 'prompt)`. Leave the prompt blank for
the global inbox. Run `M-x gh-inbox` to open the selected scope. Refreshes
and searches inside an inbox keep that buffer's scope.

Customize these options and press `g` to refresh.

| Option | Default | Alternative |
| --- | --- | --- |
| `gh-inbox-include-archived` | `nil` | Set to `t` to include archived repositories |
| `gh-inbox-sort-order` | `'repository` | Use `'updated` for newest updates or closures first across repositories |
| `gh-inbox-assignee-width` | `20` | Limit the issue assignee or PR author column, or use `0` to hide it |

## Saved searches

Set `gh-inbox-searches` to a list of names and GitHub queries. The first
entry is the default. The package limits results to open issues in the
current scope. Quote labels that contain spaces.

```elisp
(setq gh-inbox-searches
      '(("My issues" . "assignee:@me")
        ("My bugs" . "label:bug assignee:@me")
        ("Good first issues" . "label:\"good first issue\"")
        ("Bugs or assigned to me" . "label:bug OR assignee:@me")))
```

## Tests

From the project root, run the ERT tests with the dependencies installed.
They use synthetic issues and pull requests and make no network requests.

```sh
emacs -Q --batch -L . --eval '(package-initialize)' \
  -l test/gh-inbox-test.el -f ert-run-tests-batch-and-exit
```

## License

[MIT](LICENSE)
