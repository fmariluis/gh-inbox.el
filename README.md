# gh-inbox.el

`gh-inbox` gives you a persistent Emacs buffer for open issues across a
GitHub organization. Run `M-x gh-inbox` from any buffer, even outside a Git
checkout, to see your first saved search.

```text
example    label:security    3 open

api  #184    2026-04-08  @sam        Rotate staging credentials
api  #162    2026-04-02  —           Review dependency updates
web  #27     2026-04-07  @lee, @jo   Document the reporting process
```

The assignee column shows GitHub logins or `—` for unassigned issues.
Hover over a shortened list to see all assignees.

## Why gh-inbox?

[Forge](https://magit.vc/manual/forge/) lists issues across repositories it
tracks. [consult-gh](https://github.com/armindarvish/consult-gh) lets you
search GitHub and select a result in the minibuffer. `gh-inbox` is for
working through a list over time. It queries GitHub directly with `gh` and
keeps the results in a dedicated buffer for each organization.

For example, you can triage open `security` issues across the organization,
including those in repositories you haven't cloned or added to Forge.
Move through the list with `n` and `p`, press `RET` to read a discussion in
Forge, then return to the inbox and pick up where you left off. Press `g`
to rerun the search. Your selection stays on the same issue if it still
matches.

Searches run asynchronously and return up to 1,000 of the most recently
updated issues. Repositories appear alphabetically, with the newest updates
first in each one. Each repository keeps its color across searches.

## Install

Use Emacs 30.1 or later with [Magit](https://magit.vc/),
[Forge](https://magit.vc/manual/forge/) and the
[GitHub CLI](https://cli.github.com/). Run `gh auth login` and make sure Emacs
can find `gh` on `exec-path`. Forge uses its own GitHub credentials when
opening issues.

With Magit and Forge installed, add this to your init file. Replace
`example` with your organization, or omit the `:custom` section to be prompted.

```elisp
(use-package gh-inbox
  :ensure nil
  :vc (:url "https://github.com/fmariluis/gh-inbox.el" :rev :newest)
  :bind ("C-c h I" . gh-inbox)
  :custom
  (gh-inbox-organization "example"))
```

For a local checkout, add the repository root to `load-path` and run
`(require 'gh-inbox)` instead.

## Use

Run `M-x gh-inbox` for the first saved search, initially `label:security`.
Use `C-u M-x gh-inbox` to pick another search. You can also run
`M-x gh-inbox-assigned`, `M-x gh-inbox-by-label`, or `M-x gh-inbox-search`
directly.

| Key | Action |
| --- | --- |
| `n` / `p` | Move to the next or previous issue |
| `RET` | Open the issue in Forge |
| `o` | Open the issue in a browser |
| `g` | Refresh the results |
| `s` | Choose a saved search |
| `a` | Show issues assigned to you |
| `l` | Search by label |
| `/` | Edit the query or clear it to see all open issues |
| `q` | Quit the list |

## Saved searches

Set `gh-inbox-searches` to a list of names and GitHub queries. The first
entry is the default. The package supplies the organization and limits
results to open issues. Quote labels that contain spaces.

```elisp
(setq gh-inbox-searches
      '(("My issues" . "assignee:@me")
        ("My bugs" . "label:bug assignee:@me")
        ("Good first issues" . "label:\"good first issue\"")
        ("Security or assigned to me" . "label:security OR assignee:@me")))
```

## Tests

From the project root, run the ERT tests with the dependencies installed.
They use synthetic issues and make no network requests.

```sh
emacs -Q --batch -L . --eval '(package-initialize)' \
  -l test/gh-inbox-test.el -f ert-run-tests-batch-and-exit
```

## License

[MIT](LICENSE)
