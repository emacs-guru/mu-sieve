;;; mu-sieve.el --- Review mu-sieve plans in mu4e -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; This file is not part of GNU Emacs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'mu4e-headers)

(defvar mu4e--started nil)

(defgroup mu-sieve nil
  "Review plans produced by mu-sieve."
  :group 'mail)

(defcustom mu-sieve-plan-directory
  (let ((state-home (getenv "XDG_STATE_HOME")))
    (expand-file-name "mu-sieve/plans"
                      (if (string-empty-p (or state-home ""))
                          "~/.local/state"
                        state-home)))
  "Directory containing pending, completed, and dismissed plans."
  :type 'directory
  :group 'mu-sieve)

(defcustom mu-sieve-label-prefix "mu-sieve"
  "Prefix used for mu-sieve labels."
  :type 'string
  :group 'mu-sieve)

(defcustom mu-sieve-review-column-width 4
  "Width of the recommendation column in review buffers."
  :type 'integer
  :group 'mu-sieve)

(defcustom mu-sieve-mu-program "mu"
  "The mu executable."
  :type 'string
  :group 'mu-sieve)

(defface mu-sieve-trash-face
  '((t :inherit mu4e-warning-face))
  "Face for trash recommendations."
  :group 'mu-sieve)

(defface mu-sieve-keep-face
  '((t :inherit mu4e-ok-face))
  "Face for keep recommendations."
  :group 'mu-sieve)

(defface mu-sieve-error-face
  '((t :inherit error))
  "Face for classification errors."
  :group 'mu-sieve)

(defvar-local mu-sieve--plan-file nil)
(defvar-local mu-sieve--run-id nil)
(defvar-local mu-sieve--by-path nil)
(defvar-local mu-sieve--by-message-id nil)
(defvar-local mu-sieve--docids nil)
(defvar-local mu-sieve--reconciled nil)
(defvar mu-sieve--review-buffer nil
  "Headers buffer awaiting mu-sieve reconciliation.")
(defvar mu-sieve--window-state nil
  "Window state saved before opening a mu-sieve review.")
(defvar mu-sieve--saved-headers-buffer-name-func nil)
(defvar mu-sieve--headers-buffer-name-func-active nil)

(defconst mu-sieve--headers-buffer-name "*mu-sieve-headers*")
(defconst mu-sieve--view-buffer-name "*mu-sieve-view*")

(defconst mu-sieve--run-id-regexp
  "\\`[0-9]\\{8\\}T[0-9]\\{6\\}Z-[0-9a-f]+\\'")

(defconst mu-sieve--required-fields
  '(:schema_version :run_id :message_id :path :subject :action :reason :source))

(defun mu-sieve--valid-row-p (row)
  "Return non-nil when ROW is a complete schema-v1 plan row."
  (and (listp row)
       (cl-every (lambda (field) (plist-member row field)) mu-sieve--required-fields)
       (= (plist-get row :schema_version) 1)
       (let ((run-id (plist-get row :run_id))
             (message-id (plist-get row :message_id))
             (path (plist-get row :path))
             (subject (plist-get row :subject))
             (reason (plist-get row :reason)))
         (and (stringp run-id)
              (string-match-p mu-sieve--run-id-regexp run-id)
              (stringp message-id)
              (stringp path)
              (file-name-absolute-p path)
              (stringp subject)
              (stringp reason)))
       (member (plist-get row :action) '("keep" "trash"))
       (member (plist-get row :source) '("rule" "llm" "cache" "error"))))

(defun mu-sieve--read-plan (file)
  "Read FILE as one validated schema-v1 JSONL plan.

Return a plist containing its rows, run ID, and path and Message-ID indexes."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((lines (split-string (buffer-string) "\n" nil))
          (rows nil)
          (by-path (make-hash-table :test #'equal))
          (by-message-id (make-hash-table :test #'equal))
          run-id)
      (when (equal (car (last lines)) "")
        (setq lines (butlast lines)))
      (dolist (line lines)
        (when (string-empty-p line)
          (user-error "mu-sieve plan contains an empty row"))
        (let ((row (condition-case nil
                       (json-parse-string line :object-type 'plist :array-type 'list)
                     (json-parse-error
                      (user-error "mu-sieve plan contains invalid JSON")))))
          (unless (mu-sieve--valid-row-p row)
            (user-error "mu-sieve plan contains an invalid row"))
          (let ((row-run-id (plist-get row :run_id))
                (path (plist-get row :path))
                (message-id (plist-get row :message_id)))
            (when (and run-id (not (equal run-id row-run-id)))
              (user-error "mu-sieve plan contains mixed run IDs"))
            (when (gethash path by-path)
              (user-error "mu-sieve plan contains duplicate paths"))
            (setq run-id row-run-id)
            (puthash path row by-path)
            ;; Message IDs are not unique across Maildir copies; path is primary.
            (when (and (not (string-empty-p message-id))
                       (not (gethash message-id by-message-id)))
              (puthash message-id row by-message-id))
            (push row rows))))
      (unless rows
        (user-error "mu-sieve plan is empty"))
      (list :run-id run-id :rows (nreverse rows)
            :by-path by-path :by-message-id by-message-id))))

(defun mu-sieve--lookup (message)
  "Find MESSAGE's plan row, preferring its path over Message-ID."
  (or (and (hash-table-p mu-sieve--by-path)
           (gethash (plist-get message :path) mu-sieve--by-path))
      (and (hash-table-p mu-sieve--by-message-id)
           (gethash (plist-get message :message-id) mu-sieve--by-message-id))))

(defun mu-sieve--header-value (message)
  "Return the compact mu-sieve display value for MESSAGE."
  (when-let* ((row (mu-sieve--lookup message))
              (action (plist-get row :action))
              (source (plist-get row :source)))
    (propertize
     (format "%s:%s" (if (equal action "trash") "T" "K")
             (pcase source ("llm" "L") ("rule" "R") ("cache" "C") ("error" "E")))
     'face (cond ((equal source "error") 'mu-sieve-error-face)
                 ((equal action "trash") 'mu-sieve-trash-face)
                 (t 'mu-sieve-keep-face))
     'help-echo (plist-get row :reason))))

(unless (assoc :mu-sieve mu4e-header-info-custom)
  (add-to-list 'mu4e-header-info-custom
               '(:mu-sieve . (:name "Sieve" :shortname "Sieve"
                              :help "mu-sieve recommendation"
                              :function mu-sieve--header-value))))

(defvar mu-sieve-review-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-r") #'mu-sieve-show-reason)
    (define-key map (kbd "g") #'mu-sieve-review-refresh)
    (define-key map (kbd "q") #'mu-sieve-quit)
    map)
  "Keymap used in mu-sieve review buffers.")

(defvar-local mu-sieve--review-mode-override-map nil)
(defvar-local mu-sieve--previous-review-mode-override nil)

(define-minor-mode mu-sieve-review-mode
  "Minor mode for mu-sieve review headers buffers."
  :lighter " Sieve"
  :keymap mu-sieve-review-mode-map
  (if mu-sieve-review-mode
      (let ((map (or mu-sieve--review-mode-override-map
                     (copy-keymap mu-sieve-review-mode-map))))
        (unless mu-sieve--review-mode-override-map
          (setq-local mu-sieve--previous-review-mode-override
                      (assq 'mu-sieve-review-mode minor-mode-overriding-map-alist)))
        (define-key map (kbd "q") #'mu-sieve-quit)
        (setq-local mu-sieve--review-mode-override-map map
                    minor-mode-overriding-map-alist
                    (cons (cons 'mu-sieve-review-mode map)
                          (cl-remove-if
                           (lambda (entry) (eq (car entry) 'mu-sieve-review-mode))
                           minor-mode-overriding-map-alist))))
    (when mu-sieve--review-mode-override-map
      (setq-local minor-mode-overriding-map-alist
                  (append (when mu-sieve--previous-review-mode-override
                            (list mu-sieve--previous-review-mode-override))
                          (cl-remove-if
                           (lambda (entry) (eq (car entry) 'mu-sieve-review-mode))
                           minor-mode-overriding-map-alist))
                  mu-sieve--review-mode-override-map nil
                  mu-sieve--previous-review-mode-override nil))))

(defun mu-sieve--activate-headers-buffer-name ()
  "Route the pending asynchronous mu4e search to the review buffer."
  (unless mu-sieve--headers-buffer-name-func-active
    (setq mu-sieve--saved-headers-buffer-name-func
          mu4e-headers-buffer-name-func
          mu-sieve--headers-buffer-name-func-active t))
  (setq mu4e-headers-buffer-name-func
        (lambda () mu-sieve--headers-buffer-name)))

(defun mu-sieve--restore-headers-buffer-name ()
  "Restore the headers-buffer naming function saved for this review."
  (when mu-sieve--headers-buffer-name-func-active
    (setq mu4e-headers-buffer-name-func
          mu-sieve--saved-headers-buffer-name-func
          mu-sieve--saved-headers-buffer-name-func nil
          mu-sieve--headers-buffer-name-func-active nil)))

(defun mu-sieve--unregister-headers-found (buffer)
  "Remove found-hook registrations associated with BUFFER."
  (remove-hook 'mu4e-headers-found-hook #'mu-sieve--dispatch-headers-found)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (remove-hook 'mu4e-headers-found-hook #'mu-sieve--headers-found t)))
  (when (and buffer (eq mu-sieve--review-buffer buffer))
    (setq mu-sieve--review-buffer nil)
    (mu-sieve--restore-headers-buffer-name)))

(defun mu-sieve--review-buffer-killed ()
  "Release global review routing when its headers buffer is killed."
  (mu-sieve--unregister-headers-found (current-buffer)))

(defun mu-sieve--dispatch-headers-found ()
  "Run the pending mu-sieve callback in its headers buffer."
  (let ((headers (mu4e-get-headers-buffer)))
    (cond ((not (buffer-live-p mu-sieve--review-buffer))
           (mu-sieve--unregister-headers-found mu-sieve--review-buffer))
          ((not (eq headers mu-sieve--review-buffer)))
          ((with-current-buffer headers
             (and mu-sieve-review-mode
                  (memq #'mu-sieve--headers-found mu4e-headers-found-hook)))
           (with-current-buffer headers
             (mu-sieve--headers-found)))
          (t
           (mu-sieve--unregister-headers-found headers)))))

(defun mu-sieve--headers-found ()
  "Reconcile the completed search with the plan and pre-mark trash rows."
  (let ((seen (make-hash-table :test #'equal))
        (invalid nil)
        (count 0))
    (mu4e-headers-for-each
     (lambda (message)
       (let ((path (plist-get message :path)))
         (setq count (1+ count))
         (when (or (gethash path seen)
                   (not (gethash path mu-sieve--by-path)))
           (setq invalid t))
         (puthash path t seen))))
    ;; `mu4e-headers-found-hook' runs only after all results are received.
    (when (and (not invalid)
               (= count (hash-table-count mu-sieve--by-path)))
      (mu-sieve--unregister-headers-found (current-buffer))
      (setq mu-sieve--reconciled t)
      (setq mu-sieve--docids (make-hash-table :test #'equal))
      (mu4e-headers-for-each
       (lambda (message)
         (let* ((path (plist-get message :path))
                (row (gethash path mu-sieve--by-path)))
           (puthash path (plist-get message :docid) mu-sieve--docids)
           (when (and (equal (plist-get row :action) "trash")
                      (not (equal (plist-get row :source) "error")))
             (mu4e-mark-at-point 'trash (mu4e-get-trash-folder message)))))))))

(defun mu-sieve--save-window-state ()
  "Save the current layout before the first active review."
  (unless mu-sieve--window-state
    (setq mu-sieve--window-state (window-state-get))))

(defun mu-sieve-quit ()
  "Restore the layout saved before review and close only review buffers."
  (interactive)
  (when mu-sieve--window-state
    (window-state-put mu-sieve--window-state)
    (setq mu-sieve--window-state nil))
  (mu-sieve--unregister-headers-found mu-sieve--review-buffer)
  (dolist (name (list mu-sieve--headers-buffer-name mu-sieve--view-buffer-name))
    (when-let ((buffer (get-buffer name)))
      (kill-buffer buffer))))

(defun mu-sieve--setup-review-buffer (headers file plan)
  "Install PLAN's review state in HEADERS after mu4e resets the mode."
  (unless (buffer-live-p headers)
    (user-error "mu-sieve could not create its review headers buffer"))
  (with-current-buffer headers
    (setq-local mu-sieve--plan-file file
                mu-sieve--run-id (plist-get plan :run-id)
                mu-sieve--by-path (plist-get plan :by-path)
                mu-sieve--by-message-id (plist-get plan :by-message-id)
                mu-sieve--docids nil
                mu-sieve--reconciled nil
                mu4e-headers-fields
                (cons (cons :mu-sieve mu-sieve-review-column-width)
                      (cl-remove :mu-sieve mu4e-headers-fields :key #'car))
                mu4e-view-buffer-name-func
                (lambda (_headers) mu-sieve--view-buffer-name)
                mu4e-split-view 'single-window)
    (add-hook 'mu4e-headers-found-hook #'mu-sieve--headers-found nil t)
    (add-hook 'kill-buffer-hook #'mu-sieve--review-buffer-killed nil t)
    (mu-sieve-review-mode 1))
  (setq mu-sieve--review-buffer headers)
  (add-hook 'mu4e-headers-found-hook #'mu-sieve--dispatch-headers-found))

(defun mu-sieve-review (file)
  "Open FILE in a mu4e headers buffer for review."
  (interactive (list (read-file-name "mu-sieve plan: "
                                     (expand-file-name "pending" mu-sieve-plan-directory))))
  (let ((plan (mu-sieve--read-plan file)))
    (mu-sieve--save-window-state)
    (mu-sieve--unregister-headers-found mu-sieve--review-buffer)
    (mu-sieve--activate-headers-buffer-name)
    (delete-other-windows)
    (let* ((configured nil)
           (headers nil)
           (setup (lambda (_query)
                    (unless configured
                      (setq configured t)
                      (setq headers
                            (mu4e-get-headers-buffer
                             mu-sieve--headers-buffer-name t))
                      (mu-sieve--setup-review-buffer
                       headers file plan)))))
      (condition-case error
          (progn
            (let ((mu4e-search-hook (cons setup mu4e-search-hook))
                  (mu4e-headers-leave-behavior 'ignore))
              (mu4e-search (format "label:%s-run-%s" mu-sieve-label-prefix
                                 (plist-get plan :run-id)))
              ;; Compatibility fallback for test doubles and older mu4e.
              (funcall setup nil))
            (with-current-buffer headers
              (setq-local mu4e-headers-leave-behavior 'ignore)))
        (error
         (mu-sieve--unregister-headers-found mu-sieve--review-buffer)
         (mu-sieve--restore-headers-buffer-name)
         (signal (car error) (cdr error)))))))

(defun mu-sieve-review-refresh ()
  "Reopen the current review without executing its pending marks."
  (interactive)
  (unless (stringp mu-sieve--plan-file)
    (user-error "No current mu-sieve review"))
  (mu-sieve-review mu-sieve--plan-file))

(defun mu-sieve-review-latest ()
  "Open the newest pending mu-sieve plan."
  (interactive)
  (let ((pending (expand-file-name "pending" mu-sieve-plan-directory)))
    (unless (file-directory-p pending)
      (user-error "No pending mu-sieve plans"))
    (let ((plans (directory-files pending t "\\.jsonl\\'")))
      (unless plans
        (user-error "No pending mu-sieve plans"))
      (mu-sieve-review (car (sort plans #'string>))))))

(defun mu-sieve-show-reason ()
  "Show the full recommendation for the message at point."
  (interactive)
  (let ((row (mu-sieve--lookup (mu4e-message-at-point 'noerror))))
    (unless row
      (user-error "No mu-sieve recommendation for this message"))
    (message "%s/%s: %s" (plist-get row :action) (plist-get row :source)
             (plist-get row :reason))))

(defun mu-sieve--mu4e-server-live-p ()
  "Return non-nil when a live mu4e server owns the database."
  (and (bound-and-true-p mu4e--started)
       (boundp 'mu4e--server-process)
       (process-live-p mu4e--server-process)))

(defun mu-sieve--cleanup-labels-via-server (labels)
  "Remove LABELS through the running mu4e server and wait for completion."
  (unless (and mu-sieve--reconciled
               (hash-table-p mu-sieve--docids)
               (= (hash-table-count mu-sieve--docids)
                  (hash-table-count mu-sieve--by-path)))
    (user-error "mu-sieve review has not reconciled its results"))
  (let ((pending (make-hash-table :test #'eql))
        (delta (mapconcat (lambda (label) (concat "-" label)) labels " "))
        (old-update mu4e-update-func)
        (old-error mu4e-error-func)
        failure)
    (maphash (lambda (_path docid) (puthash docid t pending)) mu-sieve--docids)
    (unwind-protect
        (progn
          (setq mu4e-update-func
                (lambda (message is-move maybe-view)
                  (unwind-protect
                      (when old-update
                        (funcall old-update message is-move maybe-view))
                    (unless is-move
                      (when (and (plist-member message :labels)
                                 (not (cl-intersection
                                       labels (plist-get message :labels)
                                       :test #'equal)))
                        (remhash (plist-get message :docid) pending))))))
          (setq mu4e-error-func
                (lambda (code message)
                  (setq failure (format "%s: %s" code message))))
          (maphash (lambda (docid _)
                     (mu4e--labels-update-server docid delta))
                   pending)
          (let ((deadline (+ (float-time) 30)))
            (while (and (not failure)
                        (> (hash-table-count pending) 0)
                        (< (float-time) deadline))
              (accept-process-output mu4e--server-process 0.05)))
          (when (or failure (> (hash-table-count pending) 0))
            (user-error "mu-sieve label cleanup failed: %s"
                        (or failure "timed out waiting for mu4e"))))
      (setq mu4e-update-func old-update
            mu4e-error-func old-error))))

(defun mu-sieve--cleanup-labels (run labels)
  "Remove LABELS owned by RUN, using the active mu4e server when present."
  (if (mu-sieve--mu4e-server-live-p)
      (mu-sieve--cleanup-labels-via-server labels)
    (let ((output (generate-new-buffer " *mu-sieve labels*"))
          status diagnostics)
      (unwind-protect
          (progn
            (setq status
                  (process-file mu-sieve-mu-program nil output nil
                                "labels" "update" (concat "label:" run)
                                (concat "--labels="
                                        (mapconcat (lambda (label) (concat "-" label))
                                                   labels ","))))
            (setq diagnostics (string-trim (with-current-buffer output
                                              (buffer-string))))
            (unless (and (integerp status) (zerop status)
                         (let ((case-fold-search t))
                           (not (string-match-p "import failed:" diagnostics))))
              (user-error "mu-sieve label cleanup failed: %s"
                          (or (and (not (string-empty-p diagnostics)) diagnostics)
                              status))))
        (kill-buffer output)))))

(defun mu-sieve--lifecycle (destination)
  "Remove current run labels and move its pending plan to DESTINATION."
  (let ((pending (expand-file-name "pending" mu-sieve-plan-directory)))
    (unless (and (stringp mu-sieve--plan-file)
                 (stringp mu-sieve--run-id)
                 (file-exists-p mu-sieve--plan-file)
                 (file-in-directory-p mu-sieve--plan-file pending))
      (user-error "No current pending mu-sieve plan"))
    (let* ((target (expand-file-name (file-name-nondirectory mu-sieve--plan-file)
                                     (expand-file-name destination mu-sieve-plan-directory)))
           (run (format "%s-run-%s" mu-sieve-label-prefix mu-sieve--run-id))
           (labels (list run (concat run "-trash") (concat run "-keep")
                         (concat run "-error"))))
      (when (file-exists-p target)
        (user-error "mu-sieve lifecycle destination already exists"))
      (unless (yes-or-no-p
               (if (equal destination "completed")
                   "Complete this review? Run normal `x` first to execute pending marks: "
                 "Dismiss this review without executing pending marks? "))
        (user-error "mu-sieve lifecycle cancelled"))
      (mu-sieve--cleanup-labels run labels)
      (rename-file mu-sieve--plan-file target)
      (message "mu-sieve review %s" destination))))

(defun mu-sieve-complete ()
  "Complete the current review without executing pending mu4e marks."
  (interactive)
  (mu-sieve--lifecycle "completed"))

(defun mu-sieve-dismiss ()
  "Dismiss the current review without executing pending mu4e marks."
  (interactive)
  (mu-sieve--lifecycle "dismissed"))

(defalias 'mu-sieve-review-show-reason #'mu-sieve-show-reason)
(defalias 'mu-sieve-review-complete #'mu-sieve-complete)
(defalias 'mu-sieve-review-dismiss #'mu-sieve-dismiss)

(provide 'mu-sieve)
;;; mu-sieve.el ends here
