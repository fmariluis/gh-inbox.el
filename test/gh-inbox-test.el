;;; gh-inbox-test.el --- Tests for gh-inbox  -*- lexical-binding: t -*-

;;; Commentary:

;; Run from the repository root using the command in README.md.

;;; Code:

(require 'ert)
(require 'gh-inbox)

(defun gh-inbox-test--issue (repo number time)
  "Build a sample issue for REPO with NUMBER updated at TIME."
  `((repository . ((name . ,repo)))
    (number . ,number)
    (url . ,(format "https://github.com/example/%s/issues/%d" repo number))
    (title . "Issue\nwith a newline")
    (updatedAt . ,(concat "2026-01-01T" time "Z"))))

(ert-deftest gh-inbox-test-render-and-refresh ()
  (with-temp-buffer
    (gh-inbox-mode)
    (let ((issues (list (gh-inbox-test--issue "Web" 1 "14:00:00")
                        (gh-inbox-test--issue "api" 1 "09:00:00")
                        (gh-inbox-test--issue "api" 2 "10:00:00"))))
      (gh-inbox--render issues)
      (should (= 3 (count-lines (point-min) (point-max))))
      (should (equal (gh-inbox--url) "https://github.com/example/api/issues/2"))
      (should (get-text-property (point) 'font-lock-face))
      (call-interactively (key-binding (kbd "n")))
      (should (equal (gh-inbox--url) "https://github.com/example/api/issues/1"))
      (gh-inbox--render (cons (gh-inbox-test--issue "api" 3 "15:00:00") issues))
      (should (= 3 (line-number-at-pos)))
      (should (equal (gh-inbox--url) "https://github.com/example/api/issues/1"))
      (forward-line 1)
      (should (equal (gh-inbox--url) "https://github.com/example/Web/issues/1")))))

(ert-deftest gh-inbox-test-assignees ()
  (with-temp-buffer
    (gh-inbox-mode)
    (let ((one (gh-inbox-test--issue "api" 1 "12:00:00"))
          (many (gh-inbox-test--issue "web" 2 "11:00:00"))
          (none (gh-inbox-test--issue "app" 3 "10:00:00")))
      (setf (alist-get 'assignees one) '(((login . "sam")))
            (alist-get 'assignees many) '(((login . "lee")) ((login . "jo"))))
      (gh-inbox--render (list many one none))
      (let (title-column)
        (dolist (names '("@sam" "—" "@lee, @jo"))
          (should (search-forward names (line-end-position) t))
          (should (search-forward "Issue" (line-end-position) t))
          (unless title-column (setq title-column (current-column)))
          (should (= title-column (current-column)))
          (forward-line 1))))))

(ert-deftest gh-inbox-test-long-assignee-list ()
  (let* ((issue '((assignees . (((login . "long-username")) ((login . "another"))))))
         (column (gh-inbox--assignees issue)))
    (should (<= (string-width column) 20))
    (should (string-suffix-p "…" column))
    (should (equal (get-text-property 0 'help-echo column)
                   "@long-username, @another"))))

(ert-deftest gh-inbox-test-visit ()
  (with-temp-buffer
    (gh-inbox-mode)
    (gh-inbox--render (list (gh-inbox-test--issue "api" 1 "12:00:00")))
    (cl-letf (((symbol-function 'forge-visit-topic-from-url) #'identity)
              ((symbol-function 'browse-url) #'identity))
      (dolist (key '("RET" "o"))
        (should (equal (call-interactively (key-binding (kbd key)))
                       "https://github.com/example/api/issues/1"))))
    (gh-inbox--render nil)
    (should-error (gh-inbox-visit) :type 'user-error)))

(ert-deftest gh-inbox-test-command ()
  (let ((gh-inbox--owner "example"))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/gh")))
      (let ((args (gh-inbox--command "label:\"good first issue\" OR assignee:@me")))
        (should (equal (cadr (member "--owner" args)) "example"))
        (should (equal (cadr (member "--state" args)) "open"))
        (should (member "assignees" (split-string (cadr (member "--json" args)) ",")))
        (should (equal (member "--" args)
                       '("--" "label:good first issue" "OR" "assignee:@me")))))
    (cl-letf (((symbol-function 'executable-find) #'ignore))
      (should-error (gh-inbox--command "") :type 'user-error))))

(ert-deftest gh-inbox-test-saved-searches ()
  (let ((gh-inbox-searches '(("Mine" . "assignee:@me") ("Bugs" . "label:bug"))))
    (cl-letf (((symbol-function 'gh-inbox--open) #'ignore)
              ((symbol-function 'gh-inbox--search) #'identity)
              ((symbol-function 'completing-read) (lambda (&rest _) "Bugs")))
      (should (equal (gh-inbox) "assignee:@me"))
      (should (equal (gh-inbox t) "label:bug"))
      (should (equal (gh-inbox-assigned) "assignee:@me"))
      (should (equal (gh-inbox-by-label "good first issue")
                     "label:\"good first issue\"")))))

(ert-deftest gh-inbox-test-search-error ()
  (with-temp-buffer
    (gh-inbox-mode)
    (setq gh-inbox--owner "example" gh-inbox--query "label:bug")
    (cl-letf (((symbol-function 'gh-inbox--results)
               (lambda (&rest _) (error "Authentication failed"))))
      (gh-inbox--finish nil nil))
    (should (string-match-p "Authentication failed" (buffer-string)))
    (should-error (gh-inbox--url) :type 'user-error)
    (cl-letf (((symbol-function 'gh-inbox--search) #'identity))
      (should (equal (gh-inbox-refresh) "label:bug")))))

(provide 'gh-inbox-test)
;;; gh-inbox-test.el ends here
