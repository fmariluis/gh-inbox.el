;;; gh-inbox.el --- Browse GitHub issues across repositories  -*- lexical-binding: t -*-

;; Copyright (C) 2026 Franco Mariluis
;; Author: Franco Mariluis <360428+fmariluis@users.noreply.github.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (magit-section "4.0") (forge "0.5"))
;; Keywords: tools, vc
;; URL: https://github.com/fmariluis/gh-inbox.el
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Use the GitHub CLI for live searches and Forge for individual issues.
;; Set `gh-inbox-organization' or enter an organization when prompted.
;; Run `gh-inbox' to open the first saved search, or use a prefix
;; argument to choose from `gh-inbox-searches'.

;;; Code:

(require 'cl-lib)
(require 'magit-section)
(require 'subr-x)

(autoload 'forge-visit-topic-from-url "forge-commands")

(defgroup gh-inbox nil
  "Browse open GitHub issues across an organization."
  :group 'tools)

(defcustom gh-inbox-organization nil
  "GitHub organization to search, or nil to prompt when opening the list."
  :type '(choice (const :tag "Prompt" nil) string))

(defcustom gh-inbox-searches
  '(("Security" . "label:security")
    ("Assigned to me" . "assignee:@me")
    ("My security issues" . "label:security assignee:@me")
    ("Security or assigned to me" . "label:security OR assignee:@me"))
  "Named GitHub queries, with the default search first.
The organization, open state and issue type are supplied automatically."
  :type '(alist :key-type string :value-type string))

(defconst gh-inbox--limit 1000)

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
        (list " " (propertize gh-inbox--owner 'face 'bold)
              "   " (propertize (if (string-empty-p gh-inbox--query)
                                    "All open issues"
                                  (string-replace "%" "%%" gh-inbox--query))
                                'face 'font-lock-constant-face)
              "   " status)))

(defun gh-inbox--before-p (a b)
  "Return non-nil if issue A precedes B by repository, then latest update."
  (let ((repo-a (downcase (alist-get 'name (alist-get 'repository a))))
        (repo-b (downcase (alist-get 'name (alist-get 'repository b)))))
    (if (equal repo-a repo-b)
        (string> (alist-get 'updatedAt a) (alist-get 'updatedAt b))
      (string< repo-a repo-b))))

(defun gh-inbox--assignees (issue)
  "Format the assignees of ISSUE, keeping full logins available on hover."
  (if-let* ((users (alist-get 'assignees issue)))
      (let ((names (mapconcat (lambda (user) (concat "@" (alist-get 'login user)))
                              users ", ")))
        (propertize (gh-inbox--styled (truncate-string-to-width names 20 nil nil "…")
                                      'font-lock-string-face)
                    'help-echo names))
    (gh-inbox--styled "—" 'shadow)))

(defun gh-inbox--render (issues &optional notice)
  "Display ISSUES as Magit sections, or NOTICE if the list is empty."
  (let* ((inhibit-read-only t)
         (selected (magit-section-value-if 'gh-inbox-issue))
         (sorted (sort issues :lessp #'gh-inbox--before-p))
         (assignees (mapcar #'gh-inbox--assignees sorted))
         (assignee-width (cl-loop for names in assignees maximize (string-width names)))
         (repo-width (cl-loop for issue in issues
                              for repo = (alist-get 'repository issue)
                              maximize (length (alist-get 'name repo))))
         position)
    (erase-buffer)
    (magit-insert-section (gh-inbox)
      (unless issues
        (insert (or notice "No matching open issues.") "\n"))
      (dolist (issue sorted)
        (pcase-let* (((map repository number url title ('updatedAt updated)) issue)
                     (repo (alist-get 'name repository)))
          (when (equal url selected)
            (setq position (point)))
          (magit-insert-section (gh-inbox-issue url)
            (insert (gh-inbox--styled (string-pad repo repo-width)
                                      (gh-inbox--repo-face repo))
                    (gh-inbox--styled (format "  #%-6d " number) 'success)
                    (gh-inbox--styled (substring updated 0 10) 'shadow)
                    "  " (truncate-string-to-width (pop assignees) assignee-width 0 ?\s)
                    "  " (replace-regexp-in-string "[\n\r\t]+" " " title) "\n")))))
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

(defun gh-inbox--finish (process errors)
  "Display results from PROCESS, reporting failures from ERRORS."
  (setq gh-inbox--process nil)
  (condition-case err
      (let ((issues (gh-inbox--results process errors)))
        (gh-inbox--render issues)
        (gh-inbox--header
         (if (= (length issues) gh-inbox--limit)
             (format "First %d results" gh-inbox--limit)
           (format "%d open" (length issues)))))
    (error
     (gh-inbox--header "Search failed")
     (gh-inbox--render nil (format "%s\n\nPress g to retry."
                                   (error-message-string err))))))

(defun gh-inbox--open ()
  "Switch to the issue list for the configured organization."
  (let ((owner (or gh-inbox-organization (read-string "GitHub organization: "))))
    (when (string-blank-p owner)
      (user-error "Specify a GitHub organization"))
    (pop-to-buffer-same-window (format "*GH Inbox: %s*" owner))
    (unless (derived-mode-p 'gh-inbox-mode)
      (gh-inbox-mode))
    (setq gh-inbox--owner owner)))

(defun gh-inbox--command (query)
  "Build a GitHub CLI argument list for QUERY in the current organization."
  (append (list (or (executable-find "gh")
                    (user-error "Install the GitHub CLI (gh) and check exec-path"))
                "search" "issues" "--owner" gh-inbox--owner
                "--state" "open" "--sort" "updated" "--order" "desc"
                "--limit" (number-to-string gh-inbox--limit)
                "--json" "repository,number,title,url,updatedAt,assignees" "--")
          (split-string-shell-command query)))

(defun gh-inbox--search (query)
  "Search open issues using QUERY, opening the list if necessary."
  (unless (and (derived-mode-p 'gh-inbox-mode) gh-inbox--owner)
    (gh-inbox--open))
  (let* ((command (gh-inbox--command query))
         (target (current-buffer))
         (output (generate-new-buffer " *gh-inbox-output*"))
         (errors (generate-new-buffer " *gh-inbox-errors*")))
    (gh-inbox--cancel)
    (unless (equal query gh-inbox--query)
      (gh-inbox--render nil "Searching…"))
    (setq gh-inbox--query query)
    (gh-inbox--header "Searching…")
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
                         (gh-inbox--finish process errors))))
                 (kill-buffer output)
                 (kill-buffer errors))))))
    ;; Keep Emacs's stderr completion message out of the GitHub error text.
    (when-let* ((stderr (get-buffer-process errors)))
      (set-process-sentinel stderr #'ignore))))

(defun gh-inbox-refresh ()
  "Repeat the current search, keeping the selected issue when possible."
  (interactive nil gh-inbox-mode)
  (unless gh-inbox--query (user-error "No active search"))
  (gh-inbox--search gh-inbox--query))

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
  (interactive (list (read-string "Label: " nil nil "security")))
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
  "Open the issue at point in Forge."
  (interactive)
  (forge-visit-topic-from-url (gh-inbox--url)))

(defun gh-inbox-browse ()
  "Open the issue at point in a browser."
  (interactive)
  (browse-url (gh-inbox--url)))

(defvar-keymap gh-inbox-mode-map
  :parent magit-section-mode-map
  "RET" #'gh-inbox-visit
  "<return>" #'gh-inbox-visit
  "o" #'gh-inbox-browse
  "g" #'gh-inbox-refresh
  "s" #'gh-inbox-saved-search
  "l" #'gh-inbox-by-label
  "a" #'gh-inbox-assigned
  "/" #'gh-inbox-search
  "q" #'quit-window)

(define-derived-mode gh-inbox-mode magit-section-mode "GH Inbox"
  "Browse GitHub issues across repositories.
\\{gh-inbox-mode-map}"
  (setq default-directory (expand-file-name "~/"))
  (add-hook 'kill-buffer-hook #'gh-inbox--cancel nil t))

;;;###autoload
(defun gh-inbox (&optional choose)
  "List open issues across the configured GitHub organization.
With prefix argument CHOOSE, prompt for a saved search."
  (interactive "P")
  (let ((query (if choose (gh-inbox--read-search)
                 (or (cdar gh-inbox-searches) ""))))
    (gh-inbox--open)
    (gh-inbox--search query)))

(provide 'gh-inbox)
;;; gh-inbox.el ends here
