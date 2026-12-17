;;; gh-inbox.el --- Browse GitHub issues across repositories  -*- lexical-binding: t -*-

;; Copyright (C) 2026 Franco Mariluis
;; Author: Franco Mariluis <360428+fmariluis@users.noreply.github.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (magit-section "4.0"))
;; Keywords: tools, vc
;; URL: https://github.com/fmariluis/gh-inbox.el
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Search with the GitHub CLI and visit issues in Forge or a browser.
;; Set `gh-inbox-organization' to limit searches to one organization.
;; Run `gh-inbox' to open the first saved search, or use a prefix
;; argument to choose from `gh-inbox-searches'.
;; Run `gh-inbox-closed' to review issues you recently closed.

;;; Code:

(require 'browse-url)
(require 'cl-lib)
(require 'magit-section)
(require 'map)
(require 'seq)
(require 'subr-x)

(declare-function forge-visit-topic-from-url "ext:forge-commands" (url))

(defgroup gh-inbox nil
  "Browse GitHub issues across repositories."
  :group 'tools)

(defcustom gh-inbox-organization nil
  "Limit searches to this GitHub organization.
With nil, search across all accessible repositories.  With `prompt',
ask for an organization when opening an inbox with `gh-inbox'."
  :type '(choice (const :tag "All repositories" nil)
                 (const :tag "Prompt for an organization" prompt)
                 (string :tag "Organization")))

(defcustom gh-inbox-sort-order 'repository
  "Order in which to display issues."
  :type '(choice (const :tag "Repository, then latest update" repository)
                 (const :tag "Most recent across repositories" updated)))

(defcustom gh-inbox-assignee-width 20
  "Maximum width of the assignee column, or zero to hide it."
  :type 'natnum)

(defcustom gh-inbox-include-archived nil
  "Whether to include issues from archived repositories in searches.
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
  "Selected activity period, or nil for an open issue search.")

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

(defun gh-inbox--header (status)
  "Show the current search and STATUS above the issue list."
  (setq header-line-format
        (list " " (propertize (or gh-inbox--owner "All repositories") 'face 'bold)
              "   " (propertize (cond
                                 (gh-inbox--period
                                  (concat "Closed by me · "
                                          (car (rassq gh-inbox--period gh-inbox--periods))))
                                 ((string-empty-p gh-inbox--query) "All open issues")
                                 (t (string-replace "%" "%%" gh-inbox--query)))
                                'face 'font-lock-constant-face)
              "   " status)))

(defun gh-inbox--repo-name (issue)
  "Return the repository name for ISSUE, including its owner in global lists."
  (let ((repo (alist-get 'repository issue)))
    (or (and (not gh-inbox--owner) (alist-get 'nameWithOwner repo))
        (alist-get 'name repo))))

(defun gh-inbox--before-p (a b)
  "Return non-nil if issue A precedes B in `gh-inbox-sort-order'."
  (let ((repo-a (downcase (gh-inbox--repo-name a)))
        (repo-b (downcase (gh-inbox--repo-name b))))
    (if (or (eq gh-inbox-sort-order 'updated) (equal repo-a repo-b))
        (let ((field (if gh-inbox--period 'closedAt 'updatedAt)))
          (string> (alist-get field a) (alist-get field b)))
      (string< repo-a repo-b))))

(defun gh-inbox--assignees (issue)
  "Format the assignees of ISSUE, keeping full logins available on hover."
  (if-let* ((users (alist-get 'assignees issue)))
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
        (insert (or notice (if gh-inbox--period
                               "No issues closed by you in this period."
                             "No matching open issues.")) "\n"))
      (dolist (issue sorted)
        (pcase-let* (((map number url title updatedAt closedAt) issue)
                     (repo (gh-inbox--repo-name issue))
                     (date (if gh-inbox--period
                               (format-time-string "%F" (date-to-time closedAt))
                             (substring updatedAt 0 10))))
          (when (equal url selected)
            (setq position (point)))
          (magit-insert-section (gh-inbox-issue url)
            (insert (gh-inbox--styled (string-pad repo repo-width)
                                      (gh-inbox--repo-face repo))
                    (gh-inbox--styled (format "  #%-6d " number)
                                      (if gh-inbox--period 'font-lock-constant-face 'success))
                    (gh-inbox--styled date 'shadow)
                    "  ")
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
    (json-parse-buffer :object-type 'alist :array-type 'list)))

(defun gh-inbox--display (issues &optional partial)
  "Render ISSUES and flag a PARTIAL result set in the header."
  (gh-inbox--render issues)
  (gh-inbox--header
   (format "%d %s%s" (length issues) (if gh-inbox--period "closed" "open")
           (if partial " (partial results)" ""))))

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

(defun gh-inbox--begin (query period)
  "Prepare the inbox for an open QUERY or a closed issue PERIOD."
  (gh-inbox--cancel)
  (if (and (equal query gh-inbox--query) (eq period gh-inbox--period))
      (gh-inbox--header "Updating…")
    (setq gh-inbox--query query gh-inbox--period period)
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
  "Find scopes where the viewer can close issues without other involvement.")

(defun gh-inbox--graphql (query callback &optional search)
  "Run paginated GraphQL QUERY with optional SEARCH and pass pages to CALLBACK."
  (gh-inbox--run
   (append (list (gh-inbox--gh) "api" "graphql" "--paginate" "--slurp"
                 "-f" (concat "query=" query))
           (when search (list "-f" (concat "q=" search))))
   callback))

(defun gh-inbox--closure-scopes (pages)
  "Build global search scopes from viewer PAGES.
Closing an issue alone does not qualify for GitHub's involves filter."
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

(defun gh-inbox--closure-searches (range scopes)
  "Group SCOPES into short GitHub searches over the UTC date RANGE."
  (let ((base (concat "is:issue is:closed closed:" range
                      (unless gh-inbox-include-archived " archived:false")))
        searches)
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

(defun gh-inbox--fetch-closures (searches &optional issues partial)
  "Run SEARCHES in order and accumulate ISSUES, tracking PARTIAL results."
  (if (null searches)
      (gh-inbox--display (cl-delete-duplicates issues :key (lambda (issue)
                                                             (alist-get 'url issue))
                                               :test #'equal)
                         partial)
    (gh-inbox--graphql
     gh-inbox--closures-query
     (lambda (pages)
       (let ((count (map-nested-elt (car pages) '(data search issueCount)))
             (received (cl-loop for page in pages
                                sum (length (map-nested-elt page '(data search nodes))))))
         (gh-inbox--fetch-closures
          (cdr searches) (nconc (mapcan #'gh-inbox--my-closures pages) issues)
          (or partial (> count received)))))
     (car searches))))

;;;###autoload
(defun gh-inbox-closed (period)
  "Show issues you closed during PERIOD in the current inbox.
PERIOD is `today', `yesterday' or `week' (today and six previous local dates)."
  (interactive
   (list (cdr (assoc (completing-read "Closed by me: " gh-inbox--periods
                                      nil t nil nil "Today")
                     gh-inbox--periods))))
  (unless (derived-mode-p 'gh-inbox-mode)
    (gh-inbox--open))
  (let ((range (gh-inbox--date-range period)))
    (gh-inbox--begin nil period)
    (if gh-inbox--owner
        (gh-inbox--fetch-closures
         (gh-inbox--closure-searches range (list (concat "user:" gh-inbox--owner))))
      (gh-inbox--graphql
       gh-inbox--scope-query
       (lambda (pages)
         (gh-inbox--fetch-closures
          (gh-inbox--closure-searches range (gh-inbox--closure-scopes pages))
          nil (> (map-nested-elt (car pages) '(data viewer organizations totalCount))
                 100)))))))

(defun gh-inbox-refresh ()
  "Repeat the current search, keeping the selected issue when possible."
  (interactive nil gh-inbox-mode)
  (cond (gh-inbox--period (gh-inbox-closed gh-inbox--period))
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
  "Return the URL of the issue at point."
  (or (magit-section-value-if 'gh-inbox-issue)
      (user-error "No issue at point")))

(defun gh-inbox-visit ()
  "Open the issue at point in Forge if available, otherwise in a browser."
  (interactive)
  (if (fboundp 'forge-visit-topic-from-url)
      (forge-visit-topic-from-url (gh-inbox--url))
    (gh-inbox-browse)))

(defun gh-inbox-browse ()
  "Open the issue at point in an external browser."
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
  "c" #'gh-inbox-closed
  "/" #'gh-inbox-search
  "q" #'quit-window)

(define-derived-mode gh-inbox-mode magit-section-mode "GH Inbox"
  "Browse GitHub issues across repositories.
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
