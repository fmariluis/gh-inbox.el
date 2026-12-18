;;; gh-inbox.el --- Browse GitHub issues and pull requests  -*- lexical-binding: t -*-

;; Copyright (C) 2026 Franco Mariluis
;; Author: Franco Mariluis <360428+fmariluis@users.noreply.github.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (magit-section "4.0"))
;; Keywords: tools, vc
;; URL: https://github.com/fmariluis/gh-inbox.el
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Search with the GitHub CLI and visit issues and PRs in Forge or a browser.
;; Set `gh-inbox-organization' to limit searches to one organization.
;; Run `gh-inbox' to open the first saved search, or use a prefix
;; argument to choose from `gh-inbox-searches'.
;; Run `gh-inbox-closed' to review issues you recently closed.
;; Run `gh-inbox-reviews' for pending reviews or `gh-inbox-prs' to pick a view.

;;; Code:

(require 'browse-url)
(require 'cl-lib)
(require 'magit-section)
(require 'map)
(require 'seq)
(require 'subr-x)

(declare-function forge-visit-topic-from-url "ext:forge-commands" (url))

(defgroup gh-inbox nil
  "Browse GitHub issues and pull requests across repositories."
  :group 'tools)

(defcustom gh-inbox-organization nil
  "Limit searches to this GitHub organization.
With nil, search across all accessible repositories.  With `prompt',
ask for an organization when opening an inbox with `gh-inbox'."
  :type '(choice (const :tag "All repositories" nil)
                 (const :tag "Prompt for an organization" prompt)
                 (string :tag "Organization")))

(defcustom gh-inbox-sort-order 'repository
  "Order for issues and PRs, except review requests, which are oldest first."
  :type '(choice (const :tag "Repository, then latest update" repository)
                 (const :tag "Most recent across repositories" updated)))

(defcustom gh-inbox-assignee-width 20
  "Maximum width of the issue assignees or PR author, or zero to hide it."
  :type 'natnum)

(defcustom gh-inbox-include-archived nil
  "Whether to include archived repositories in searches.
Refresh the inbox after changing this option."
  :type 'boolean)

(defcustom gh-inbox-searches
  '(("Assigned to me" . "assignee:@me"))
  "Named GitHub queries, with the default search first.
The package adds the open state, issue type and any configured organization."
  :type '(alist :key-type string :value-type string))

(defconst gh-inbox--limit 1000)

(defconst gh-inbox--periods
  '(("Today" . today) ("Yesterday" . yesterday) ("Last 7 days" . week))
  "Calendar periods available for recent activity.")

(defvar-local gh-inbox--period nil
  "Selected activity period, or nil for a current view.")

(defconst gh-inbox--pr-views
  '(("Review requested" reviews "review-requested:@me sort:created-asc")
    ("My open PRs" mine "author:@me")
    ("Waiting for review" waiting "author:@me draft:false (review:none OR review:required)")
    ("Changes requested" changes "author:@me review:changes_requested")
    ("Approved" approved "author:@me review:approved")
    ("My drafts" drafts "author:@me draft:true"))
  "Display name, key and search qualifiers for open pull requests.")

(defconst gh-inbox--pr-activities
  '(("Opened by me" opened "author:@me created:")
    ("Merged by me" merged "is:merged merged:")
    ("My PRs merged" authored-merged "author:@me is:merged merged:")
    ("My PRs closed unmerged" unmerged "author:@me is:closed is:unmerged closed:"))
  "Display name, key and date query prefix for pull request activity.")

(defvar-local gh-inbox--pr-view nil
  "Active PR view or activity key, or nil when browsing issues.")

(defun gh-inbox--pr-spec (view)
  "Return the display name, key and qualifiers for PR VIEW."
  (or (seq-find (lambda (entry) (eq view (cadr entry)))
                (append gh-inbox--pr-views gh-inbox--pr-activities))
      (user-error "Unknown pull request view %s" view)))

(defun gh-inbox--date-range (period &optional now)
  "Return the inclusive GitHub date range for PERIOD relative to local NOW."
  (pcase-let* ((`(,_ ,_ ,_ ,day ,month ,year . ,_) (decode-time now))
               (`(,start ,end) (pcase-exhaustive period
                                 ('today '(0 1))
                                 ('yesterday '(-1 0))
                                 ('week '(-6 1))))
               (stamp "%Y-%m-%dT%H:%M:%SZ")
               (from (encode-time 0 0 0 (+ day start) month year))
               (until (encode-time 0 0 0 (+ day end) month year)))
    ;; Encode both midnights separately so daylight saving changes are respected.
    (concat (format-time-string stamp from t)
            ".."
            (format-time-string stamp (time-subtract until 1) t))))

(defconst gh-inbox--repo-faces
  [font-lock-keyword-face
   font-lock-function-name-face
   font-lock-variable-name-face
   font-lock-constant-face
   warning
   font-lock-builtin-face]
  "Theme faces used to distinguish repositories across searches.")

(defun gh-inbox--repo-face (repo)
  "Choose a consistent color for REPO regardless of result order."
  (let ((index (mod (sxhash-equal repo) (length gh-inbox--repo-faces))))
    (list 'bold (aref gh-inbox--repo-faces index))))

(defun gh-inbox--styled (text face)
  "Style TEXT with FACE before and after Magit section fontification."
  (propertize text 'face face 'font-lock-face face))

(defvar-local gh-inbox--owner nil)
(defvar-local gh-inbox--query nil)
(defvar-local gh-inbox--process nil)

(defun gh-inbox--view-name ()
  "Describe the active search and any local date range."
  (concat (cond
           (gh-inbox--pr-view
            (concat "PRs · " (car (gh-inbox--pr-spec gh-inbox--pr-view))
                    (when (eq gh-inbox--pr-view 'reviews) " · oldest first")))
           (gh-inbox--period "Closed by me")
           ((string-empty-p gh-inbox--query) "All open issues")
           (t (string-replace "%" "%%" gh-inbox--query)))
          (when gh-inbox--period
            (concat " · " (car (rassq gh-inbox--period gh-inbox--periods))))))

(defun gh-inbox--header (status)
  "Show the current search and STATUS above the list."
  (setq header-line-format
        (list " " (propertize (or gh-inbox--owner "All repositories") 'face 'bold)
              "   " (propertize (gh-inbox--view-name) 'face 'font-lock-constant-face)
              "   " status)))

(defun gh-inbox--repo-name (issue)
  "Return the repository name for ISSUE, including its owner in global lists."
  (let ((repo (alist-get 'repository issue)))
    (or (and (not gh-inbox--owner) (alist-get 'nameWithOwner repo))
        (alist-get 'name repo))))

(defun gh-inbox--date-field ()
  "Return the timestamp to sort and display in this view."
  (pcase gh-inbox--pr-view
    ((or 'reviews 'opened) 'createdAt)
    ((or 'merged 'authored-merged) 'mergedAt)
    (_ (if gh-inbox--period 'closedAt 'updatedAt))))

(defun gh-inbox--before-p (a b)
  "Order A and B by PR age for reviews, or by `gh-inbox-sort-order'."
  (if (eq gh-inbox--pr-view 'reviews)
      (string< (alist-get 'createdAt a) (alist-get 'createdAt b))
    (let ((repo-a (downcase (gh-inbox--repo-name a)))
          (repo-b (downcase (gh-inbox--repo-name b))))
      (if (or (eq gh-inbox-sort-order 'updated) (equal repo-a repo-b))
          (let ((field (gh-inbox--date-field)))
            (string> (alist-get field a) (alist-get field b)))
        (string< repo-a repo-b)))))

(defun gh-inbox--pr-status (pr)
  "Format the current state and review decision of PR."
  (pcase-let* (((map state isDraft reviewDecision) pr)
               (`(,label ,face)
                (cond ((equal state "MERGED") '("Merged" font-lock-constant-face))
                      ((equal state "CLOSED") '("Closed" shadow))
                      (isDraft '("Draft" shadow))
                      ((equal reviewDecision "APPROVED") '("Approved" success))
                      ((equal reviewDecision "CHANGES_REQUESTED") '("Changes" warning))
                      ((equal reviewDecision "REVIEW_REQUIRED") '("Review" font-lock-keyword-face))
                      (t '("Open" success)))))
    (gh-inbox--styled (string-pad label 8) face)))

(defun gh-inbox--assignees (issue)
  "Show ISSUE assignees or the PR author, with full logins on hover."
  (if-let* ((users (if gh-inbox--pr-view
                       (when-let* ((author (alist-get 'author issue))) (list author))
                     (alist-get 'assignees issue))))
      (let ((names (mapconcat (lambda (user) (concat "@" (alist-get 'login user)))
                              users ", ")))
        (propertize (gh-inbox--styled
                     (truncate-string-to-width names gh-inbox-assignee-width nil nil "…")
                     'font-lock-string-face)
                    'help-echo names))
    (gh-inbox--styled "—" 'shadow)))

(defun gh-inbox--render (issues &optional notice)
  "Display ISSUES as Magit sections, or NOTICE if the list is empty."
  (let* ((inhibit-read-only t)
         (selected (magit-section-value-if 'gh-inbox-issue))
         (sorted (sort issues :lessp #'gh-inbox--before-p))
         (assignees (when (> gh-inbox-assignee-width 0)
                      (mapcar #'gh-inbox--assignees sorted)))
         (assignee-width (cl-loop for names in assignees maximize (string-width names)))
         (repo-width (cl-loop for issue in issues
                              maximize (length (gh-inbox--repo-name issue))))
         position)
    (erase-buffer)
    (magit-insert-section (gh-inbox)
      (unless issues
        (insert (or notice (cond (gh-inbox--pr-view "No matching pull requests.")
                                 (gh-inbox--period "No issues closed by you in this period.")
                                 (t "No matching open issues."))) "\n"))
      (dolist (issue sorted)
        (pcase-let* (((map number url title) issue)
                     (repo (gh-inbox--repo-name issue))
                     (stamp (alist-get (gh-inbox--date-field) issue))
                     (date (if (or gh-inbox--period gh-inbox--pr-view)
                               (format-time-string "%F" (date-to-time stamp))
                             (substring stamp 0 10))))
          (when (equal url selected)
            (setq position (point)))
          (magit-insert-section (gh-inbox-issue url)
            (insert (gh-inbox--styled (string-pad repo repo-width)
                                      (gh-inbox--repo-face repo))
                    (gh-inbox--styled (format "  #%-6d " number)
                                      (if gh-inbox--period 'font-lock-constant-face 'success))
                    (gh-inbox--styled date 'shadow)
                    "  ")
            (when gh-inbox--pr-view
              (insert (gh-inbox--pr-status issue) "  "))
            (when assignees
              (insert (truncate-string-to-width (pop assignees) assignee-width 0 ?\s)
                      "  "))
            (insert (replace-regexp-in-string "[\n\r\t]+" " " title) "\n")))))
    (goto-char (or position (point-min)))
    (set-buffer-modified-p nil)))

(defun gh-inbox--cancel ()
  "Cancel any outstanding search in this buffer."
  (when-let* ((process gh-inbox--process))
    (setq gh-inbox--process nil)
    (delete-process process)))

(defun gh-inbox--results (process errors)
  "Parse the output of PROCESS or report its diagnostic from ERRORS."
  (unless (zerop (process-exit-status process))
    (let ((reason (with-current-buffer errors (string-trim (buffer-string)))))
      (error "gh failed: %s" (if (string-empty-p reason)
                                 (process-exit-status process)
                               reason))))
  (with-current-buffer (process-buffer process)
    (goto-char (point-min))
    (json-parse-buffer :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

(defun gh-inbox--display (issues &optional partial)
  "Render ISSUES and flag a PARTIAL result set in the header."
  (gh-inbox--render issues)
  (let* ((count (length issues))
         (label (cond (gh-inbox--pr-view (if (= count 1) "PR" "PRs"))
                      (gh-inbox--period "closed")
                      (t "open"))))
    (gh-inbox--header
     (format "%d %s%s" count label (if partial " (partial results)" "")))))

(defun gh-inbox--finish (process errors callback)
  "Pass results from PROCESS to CALLBACK, reporting failures from ERRORS."
  (setq gh-inbox--process nil)
  (condition-case err
      (funcall callback (gh-inbox--results process errors))
    (error
     (gh-inbox--header "Search failed")
     (gh-inbox--render nil (format "%s\n\nPress g to retry."
                                   (error-message-string err))))))

(defun gh-inbox--open ()
  "Switch to the global inbox or the configured organization's inbox."
  (let ((owner (if (eq gh-inbox-organization 'prompt)
                   (string-trim (read-string "GitHub organization (blank for all): "))
                 gh-inbox-organization)))
    (when (and owner (string-blank-p owner))
      (setq owner nil))
    (pop-to-buffer-same-window (if owner (format "*GH Inbox: %s*" owner)
                                 "*GH Inbox*"))
    (unless (derived-mode-p 'gh-inbox-mode)
      (gh-inbox-mode))
    (setq gh-inbox--owner owner)))

(defun gh-inbox--gh ()
  "Locate the GitHub CLI."
  (or (executable-find "gh")
      (user-error "Install the GitHub CLI (gh) and check exec-path")))

(defun gh-inbox--command (query)
  "Build a GitHub CLI argument list for QUERY in the current inbox."
  (append (list (gh-inbox--gh)
                "search" "issues"
                "--state" "open" "--sort" "updated" "--order" "desc"
                "--limit" (number-to-string gh-inbox--limit)
                "--json" "repository,number,title,url,updatedAt,assignees")
          (when gh-inbox--owner (list "--owner" gh-inbox--owner))
          (unless gh-inbox-include-archived '("--archived=false"))
          (cons "--" (split-string-shell-command query))))

(defun gh-inbox--run (command callback)
  "Run COMMAND asynchronously and pass its JSON to CALLBACK in this inbox."
  (let ((target (current-buffer))
        (output (generate-new-buffer " *gh-inbox-output*"))
        (errors (generate-new-buffer " *gh-inbox-errors*")))
    (setq gh-inbox--process
          (make-process
           :name "gh-inbox" :noquery t :connection-type 'pipe
           :buffer output :stderr errors :coding 'utf-8-unix
           :command command
           :sentinel
           (lambda (process _event)
             (when (memq (process-status process) '(exit signal))
               (unwind-protect
                   (when (buffer-live-p target)
                     (with-current-buffer target
                       (when (eq process gh-inbox--process)
                         (gh-inbox--finish process errors callback))))
                 (kill-buffer output)
                 (kill-buffer errors))))))
    ;; Keep Emacs's stderr completion message out of the GitHub error text.
    (when-let* ((stderr (get-buffer-process errors)))
      (set-process-sentinel stderr #'ignore))))

(defun gh-inbox--begin (query period &optional pr-view)
  "Prepare the inbox for QUERY, activity PERIOD or PR-VIEW."
  (gh-inbox--cancel)
  (if (and (equal query gh-inbox--query) (eq period gh-inbox--period)
           (eq pr-view gh-inbox--pr-view))
      (gh-inbox--header "Updating…")
    (setq gh-inbox--query query gh-inbox--period period gh-inbox--pr-view pr-view)
    (gh-inbox--render nil "Searching…")
    (gh-inbox--header "Searching…")))

(defun gh-inbox--search (query)
  "Search open issues using QUERY, opening the list if necessary."
  (unless (derived-mode-p 'gh-inbox-mode)
    (gh-inbox--open))
  (let ((command (gh-inbox--command query)))
    (gh-inbox--begin query nil)
    (gh-inbox--run command (lambda (issues)
                             (gh-inbox--display issues (= (length issues) gh-inbox--limit))))))

(defconst gh-inbox--closures-query
  "query($q: String!, $endCursor: String) {
     viewer { login }
     search(type: ISSUE_ADVANCED, query: $q, first: 50, after: $endCursor) {
       issueCount
       pageInfo { hasNextPage endCursor }
       nodes { ... on Issue {
         number title url closedAt
         repository { name nameWithOwner }
         assignees(first: 10) { nodes { login } }
         timelineItems(last: 1, itemTypes: [CLOSED_EVENT]) {
           nodes { ... on ClosedEvent { actor { login } } }
         }
       } }
     }
   }"
  "Fetch the latest close event alongside each closed issue.")

(defconst gh-inbox--prs-query
  "query($q: String!, $endCursor: String) {
     viewer { login }
     search(type: ISSUE_ADVANCED, query: $q, first: 50, after: $endCursor) {
       issueCount
       pageInfo { hasNextPage endCursor }
       nodes { ... on PullRequest {
         number title url createdAt updatedAt mergedAt closedAt
         state isDraft reviewDecision
         repository { name nameWithOwner }
         author { login }
         mergedBy { login }
       } }
     }
   }"
  "Fetch PRs with their review state and actual merge actor.")

(defconst gh-inbox--scope-query
  "query($endCursor: String) {
     viewer {
       login
       organizations(first: 100) { totalCount nodes { login } }
       repositories(affiliations: [COLLABORATOR], first: 100, after: $endCursor) {
         pageInfo { hasNextPage endCursor }
         nodes { nameWithOwner owner { login } }
       }
     }
   }"
  "Find scopes where the viewer can close issues or merge PRs.")

(defun gh-inbox--graphql (query callback &optional search)
  "Run paginated GraphQL QUERY with optional SEARCH and pass pages to CALLBACK."
  (gh-inbox--run
   (append (list (gh-inbox--gh) "api" "graphql" "--paginate" "--slurp"
                 "-f" (concat "query=" query))
           (when search (list "-f" (concat "q=" search))))
   callback))

(defun gh-inbox--activity-scopes (pages)
  "Build global search scopes from viewer PAGES.
Closing or merging alone need not qualify for GitHub's involves filter."
  (let* ((viewer (map-nested-elt (car pages) '(data viewer)))
         (orgs (mapcar (lambda (org) (alist-get 'login org))
                       (map-nested-elt viewer '(organizations nodes))))
         (scopes (list "involves:@me" (concat "user:" (alist-get 'login viewer)))))
    (dolist (org orgs)
      (push (concat "org:" org) scopes))
    (dolist (page pages)
      (dolist (repo (map-nested-elt page '(data viewer repositories nodes)))
        (unless (member (map-nested-elt repo '(owner login)) orgs)
          (push (concat "repo:" (alist-get 'nameWithOwner repo)) scopes))))
    (nreverse scopes)))

(defun gh-inbox--scoped-searches (base scopes)
  "Group SCOPES into short GitHub searches with BASE qualifiers."
  (let (searches)
    ;; Keep each query within GitHub's Boolean operator and length limits.
    (while scopes
      (let ((group (pop scopes)) (count 1))
        (while (and scopes (< count 5)
                    (<= (length (concat base " (" group " OR " (car scopes) ")")) 256))
          (setq group (concat group " OR " (pop scopes)))
          (cl-incf count))
        (push (concat base " (" group ")") searches)))
    (nreverse searches)))

(defun gh-inbox--my-closures (page)
  "Extract issues last closed by the authenticated viewer from PAGE."
  (let ((login (map-nested-elt page '(data viewer login))))
    (cl-loop for issue in (map-nested-elt page '(data search nodes))
             for event = (car (map-nested-elt issue '(timelineItems nodes)))
             when (and login (alist-get 'closedAt issue)
                       (equal login (map-nested-elt event '(actor login))))
             collect (cons (cons 'assignees (map-nested-elt issue '(assignees nodes)))
                           issue))))

(defun gh-inbox--prs (page)
  "Extract PRs from PAGE, checking who performed each merge when needed."
  (let ((login (map-nested-elt page '(data viewer login))))
    (cl-loop for pr in (map-nested-elt page '(data search nodes))
             when (and (alist-get 'url pr)
                       (alist-get (gh-inbox--date-field) pr)
                       (or (not (eq gh-inbox--pr-view 'merged))
                           (and login (equal login (map-nested-elt pr '(mergedBy login))))))
             collect pr)))

(defun gh-inbox--fetch-pages (query extract searches &optional issues partial)
  "Run QUERY for SEARCHES, accumulating ISSUES using EXTRACT.
Flag PARTIAL results when GitHub returns fewer nodes than expected."
  (if (null searches)
      (gh-inbox--display (cl-delete-duplicates issues :key (lambda (issue)
                                                             (alist-get 'url issue))
                                               :test #'equal)
                         partial)
    (gh-inbox--graphql
     query
     (lambda (pages)
       (let ((count (map-nested-elt (car pages) '(data search issueCount)))
             (received (cl-loop for page in pages
                                sum (length (map-nested-elt page '(data search nodes))))))
         (gh-inbox--fetch-pages
          query extract (cdr searches) (nconc (mapcan extract pages) issues)
          (or partial (> count received)))))
     (car searches))))

(defun gh-inbox--search-pages (query extract qualifiers &optional discover)
  "Run QUERY with QUALIFIERS and EXTRACT results in the current scope.
When DISCOVER is non-nil, find global scopes for actions without a
reliable GitHub search qualifier for the actor."
  (let ((base (concat qualifiers (unless gh-inbox-include-archived " archived:false"))))
    (cond
     (gh-inbox--owner
      (gh-inbox--fetch-pages query extract (list (concat base " user:" gh-inbox--owner))))
     (discover
      (gh-inbox--graphql
       gh-inbox--scope-query
       (lambda (pages)
         (gh-inbox--fetch-pages
          query extract (gh-inbox--scoped-searches base (gh-inbox--activity-scopes pages))
          nil (> (map-nested-elt (car pages) '(data viewer organizations totalCount))
                 100)))))
     (t (gh-inbox--fetch-pages query extract (list base))))))

(defun gh-inbox--read-period (prompt)
  "Read a local calendar period with PROMPT."
  (cdr (assoc (completing-read prompt gh-inbox--periods nil t nil nil "Today")
              gh-inbox--periods)))

;;;###autoload
(defun gh-inbox-closed (period)
  "Show issues you closed during PERIOD in the current inbox.
PERIOD is `today', `yesterday' or `week' (today and six previous local dates)."
  (interactive (list (gh-inbox--read-period "Closed by me: ")))
  (unless (derived-mode-p 'gh-inbox-mode)
    (gh-inbox--open))
  (gh-inbox--begin nil period)
  (gh-inbox--search-pages gh-inbox--closures-query #'gh-inbox--my-closures
                          (concat "is:issue is:closed closed:" (gh-inbox--date-range period))
                          t))

(defun gh-inbox--show-prs (view &optional period)
  "Show PR VIEW, optionally restricted to activity during PERIOD."
  (unless (derived-mode-p 'gh-inbox-mode)
    (gh-inbox--open))
  (let ((qualifiers (nth 2 (gh-inbox--pr-spec view))))
    (gh-inbox--begin nil period view)
    (gh-inbox--search-pages
     gh-inbox--prs-query #'gh-inbox--prs
     (if period
         (concat "is:pr " qualifiers (gh-inbox--date-range period))
       (concat "is:pr is:open " qualifiers))
     (eq view 'merged))))

;;;###autoload
(defun gh-inbox-reviews ()
  "List open PRs requesting your review, oldest PR first across repositories."
  (interactive)
  (gh-inbox--show-prs 'reviews))

(defun gh-inbox--read-pr-view (prompt choices)
  "Use PROMPT to read a PR view from CHOICES and its period if applicable."
  (let ((name (completing-read prompt choices nil t nil nil (caar choices))))
    (list (cadr (assoc name choices))
          (when (assoc name gh-inbox--pr-activities)
            (gh-inbox--read-period (concat name ": "))))))

;;;###autoload
(defun gh-inbox-pr-activity (activity period)
  "Show ACTIVITY during PERIOD (`today', `yesterday' or `week').
ACTIVITY is `opened', `merged', `authored-merged' or `unmerged'."
  (interactive (gh-inbox--read-pr-view "PR activity: " gh-inbox--pr-activities))
  (gh-inbox--show-prs activity period))

;;;###autoload
(defun gh-inbox-prs ()
  "Choose a pull request view or recent activity."
  (interactive)
  (apply #'gh-inbox--show-prs
         (gh-inbox--read-pr-view "Pull requests: "
                                 (append gh-inbox--pr-views gh-inbox--pr-activities))))

(defun gh-inbox-activity ()
  "Choose recent PR activity in PR views or recent closures in issue views."
  (interactive nil gh-inbox-mode)
  (call-interactively (if gh-inbox--pr-view #'gh-inbox-pr-activity #'gh-inbox-closed)))

(defun gh-inbox-issues ()
  "Return to the default open issue search in this inbox."
  (interactive nil gh-inbox-mode)
  (gh-inbox--search (or (cdar gh-inbox-searches) "")))

(defun gh-inbox-refresh ()
  "Repeat the current search, keeping the selected row when possible."
  (interactive nil gh-inbox-mode)
  (cond (gh-inbox--pr-view (gh-inbox--show-prs gh-inbox--pr-view gh-inbox--period))
        (gh-inbox--period (gh-inbox-closed gh-inbox--period))
        (gh-inbox--query (gh-inbox--search gh-inbox--query))
        (t (user-error "No active search"))))

(defun gh-inbox--read-search ()
  "Read a saved search and return its query."
  (unless gh-inbox-searches (user-error "No saved searches"))
  (let ((name (completing-read "Search: " gh-inbox-searches nil t nil nil
                               (caar gh-inbox-searches))))
    (cdr (assoc name gh-inbox-searches))))

;;;###autoload
(defun gh-inbox-saved-search ()
  "Switch to a saved issue search."
  (interactive)
  (gh-inbox--search (gh-inbox--read-search)))

;;;###autoload
(defun gh-inbox-by-label (label)
  "Show open issues with LABEL."
  (interactive "sLabel: ")
  (when (string-blank-p label)
    (user-error "Enter a label"))
  (gh-inbox--search (format "label:%S" label)))

;;;###autoload
(defun gh-inbox-assigned ()
  "Show open issues assigned to the authenticated GitHub user."
  (interactive)
  (gh-inbox--search "assignee:@me"))

;;;###autoload
(defun gh-inbox-search (query)
  "Edit the current GitHub search QUERY."
  (interactive (list (read-string "Search open issues: " gh-inbox--query)))
  (gh-inbox--search query))

(defun gh-inbox--url ()
  "Return the URL of the issue or PR at point."
  (or (magit-section-value-if 'gh-inbox-issue)
      (user-error "No issue or pull request at point")))

(defun gh-inbox-visit ()
  "Open the issue or PR at point in Forge if available, otherwise in a browser."
  (interactive)
  (if (fboundp 'forge-visit-topic-from-url)
      (forge-visit-topic-from-url (gh-inbox--url))
    (gh-inbox-browse)))

(defun gh-inbox-browse ()
  "Open the issue or PR at point in an external browser."
  (interactive)
  (browse-url-with-browser-kind 'external (gh-inbox--url)))

(defvar-keymap gh-inbox-mode-map
  :parent magit-section-mode-map
  "RET" #'gh-inbox-visit
  "<return>" #'gh-inbox-visit
  "o" #'gh-inbox-browse
  "g" #'gh-inbox-refresh
  "s" #'gh-inbox-saved-search
  "l" #'gh-inbox-by-label
  "a" #'gh-inbox-assigned
  "r" #'gh-inbox-reviews
  "P" #'gh-inbox-prs
  "i" #'gh-inbox-issues
  "c" #'gh-inbox-activity
  "/" #'gh-inbox-search
  "q" #'quit-window)

(define-derived-mode gh-inbox-mode magit-section-mode "GH Inbox"
  "Browse GitHub issues and pull requests across repositories.
\\{gh-inbox-mode-map}"
  (setq default-directory (expand-file-name "~/"))
  (add-hook 'kill-buffer-hook #'gh-inbox--cancel nil t))

;;;###autoload
(defun gh-inbox (&optional choose)
  "List open GitHub issues, optionally scoped by `gh-inbox-organization'.
With prefix argument CHOOSE, prompt for a saved search."
  (interactive "P")
  (let ((query (if choose (gh-inbox--read-search)
                 (or (cdar gh-inbox-searches) ""))))
    (gh-inbox--open)
    (gh-inbox--search query)))

(provide 'gh-inbox)
;;; gh-inbox.el ends here
