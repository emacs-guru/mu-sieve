;;; mu-sieve.el --- Review mu-sieve plans in mu4e -*- lexical-binding: t -*-

;; Copyright (C) 2026

;; This file is not part of GNU Emacs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'mu4e-headers)

(defgroup mu-sieve nil
  "Review plans produced by mu-sieve."
  :group 'mail)

(defcustom mu-sieve-plan-directory
  (expand-file-name "mu-sieve/plans" (or (getenv "XDG_STATE_HOME")
                                          "~/.local/state"))
  "Directory containing pending, completed, and dismissed plans."
  :type 'directory
  :group 'mu-sieve)

(defcustom mu-sieve-label-prefix "mu-sieve"
  "Prefix used for mu-sieve labels."
  :type 'string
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
(defvar-local mu-sieve--reconciled nil)
(defvar mu-sieve--review-buffer nil
  "Headers buffer awaiting mu-sieve reconciliation.")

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
    map)
  "Keymap used in mu-sieve review buffers.")

(define-minor-mode mu-sieve-review-mode
  "Minor mode for mu-sieve review headers buffers."
  :lighter " Sieve"
  :keymap mu-sieve-review-mode-map)

(defun mu-sieve--unregister-headers-found (buffer)
  "Remove found-hook registrations associated with BUFFER."
  (remove-hook 'mu4e-headers-found-hook #'mu-sieve--dispatch-headers-found)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (remove-hook 'mu4e-headers-found-hook #'mu-sieve--headers-found t)))
  (when (eq mu-sieve--review-buffer buffer)
    (setq mu-sieve--review-buffer nil)))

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
    (unless (and (not invalid)
                 (= count (hash-table-count mu-sieve--by-path)))
      (mu-sieve--unregister-headers-found (current-buffer))
      (user-error "mu-sieve search results do not exactly match the plan"))
    (mu-sieve--unregister-headers-found (current-buffer))
    (setq mu-sieve--reconciled t)
    (mu4e-headers-for-each
     (lambda (message)
       (let ((row (gethash (plist-get message :path) mu-sieve--by-path)))
         (when (and (equal (plist-get row :action) "trash")
                    (not (equal (plist-get row :source) "error")))
           (mu4e-mark-at-point 'trash (mu4e-get-trash-folder message))))))))

(defun mu-sieve-review (file)
  "Open FILE in a mu4e headers buffer for review."
  (interactive (list (read-file-name "mu-sieve plan: "
                                     (expand-file-name "pending" mu-sieve-plan-directory))))
  (let ((plan (mu-sieve--read-plan file)))
    (mu4e-search (format "label:%s-run-%s" mu-sieve-label-prefix
                         (plist-get plan :run-id)))
    (let ((headers (mu4e-get-headers-buffer)))
      (mu-sieve--unregister-headers-found mu-sieve--review-buffer)
      (with-current-buffer headers
        (setq-local mu-sieve--plan-file file
                    mu-sieve--run-id (plist-get plan :run-id)
                    mu-sieve--by-path (plist-get plan :by-path)
                    mu-sieve--by-message-id (plist-get plan :by-message-id)
                    mu-sieve--reconciled nil
                    mu4e-headers-fields
                    (cons '(:mu-sieve . 4)
                          (cl-remove :mu-sieve mu4e-headers-fields :key #'car)))
        (add-hook 'mu4e-headers-found-hook #'mu-sieve--headers-found nil t)
        (mu-sieve-review-mode 1))
      (setq mu-sieve--review-buffer headers)
      (add-hook 'mu4e-headers-found-hook #'mu-sieve--dispatch-headers-found))))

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
                                status)))
              (rename-file mu-sieve--plan-file target)
              (mu4e-search-rerun)
              (message "mu-sieve review %s" destination))
          (kill-buffer output))))))

(defun mu-sieve-complete ()
  "Complete the current review without executing pending mu4e marks."
  (interactive)
  (mu-sieve--lifecycle "completed"))

(defun mu-sieve-dismiss ()
  "Dismiss the current review without executing pending mu4e marks."
  (interactive)
  (mu-sieve--lifecycle "dismissed"))

(provide 'mu-sieve)
;;; mu-sieve.el ends here
