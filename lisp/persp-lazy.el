;;; persp-lazy.el --- Restore perspective buffers on first visit  -*- lexical-binding: t; -*-

;; Author: Huy Pham
;; Keywords: convenience, frames

;;; Commentary:

;; `persp-mode' restores every file buffer of every saved perspective when
;; Emacs starts (or when the first emacsclient frame is created), calling
;; `find-file-noselect' for each one.  For remote files over TRAMP or rdev
;; that means connecting to every host before the user asks for anything.
;;
;; This module keeps `persp-mode''s restore pass but swaps each file-backed
;; saved buffer for a lightweight placeholder buffer: same name, no file, no
;; connection.  The original `def-buffer' form is stored in the placeholder,
;; so it can be restored unchanged when saving.  When a perspective is
;; activated, `my/persp-lazy-realize' replaces its placeholders with real
;; buffers just before `persp-mode' restores the saved window configuration.
;;
;; Non-file buffers (`*scratch*' and the like) are restored by the normal
;; loader; dired buffers are deferred like file buffers.

;;; Code:

(require 'cl-lib)
(require 'persp-mode)

(defvar consult-buffer-list-function) ; defined by consult, possibly not loaded

(defvar-local my/persp-lazy--savelist nil
  "Original `def-buffer' form for a deferred placeholder buffer.")

(defvar my/persp-lazy--saved-wconfs nil
  "Readable window configurations of perspectives that are still deferred,
as an alist of perspective name to configuration.  The stock loader converts
window configurations while placeholders are still in place, which captures
dead buffers; keeping the readable form lets us rebuild the layout once the
real buffers exist.")

(defun my/persp-lazy--placeholder-p (buffer)
  "Non-nil when BUFFER is a deferred placeholder."
  (and (buffer-live-p buffer)
       (buffer-local-value 'my/persp-lazy--savelist buffer)))

(defun my/persp-lazy--file-backed-p (savelist)
  "Non-nil when SAVELIST describes a buffer visiting a file."
  (and (eq 'def-buffer (car savelist))
       (nth 2 savelist)))

(defun my/persp-lazy--placeholder (savelist)
  "Create a placeholder buffer for SAVELIST.
The placeholder carries the saved buffer name so window configurations can
resolve it, but it does not visit a file and triggers no remote connection."
  (let ((buffer (get-buffer-create (nth 1 savelist))))
    (with-current-buffer buffer
      (setq-local my/persp-lazy--savelist savelist)
      (setq-local buffer-file-name nil)
      (setq-local buffer-read-only t)
      (setq major-mode 'not-loaded-yet)
      (setq mode-name "deferred"))
    buffer))

(defun my/persp-lazy-load-buffer (savelist)
  "Return a placeholder for SAVELIST, or nil to use the next load function."
  (when (my/persp-lazy--file-backed-p savelist)
    (let* ((name (nth 1 savelist))
           (file (nth 2 savelist))
           (existing (get-buffer name)))
      (cond
       ((null existing)
        (my/persp-lazy--placeholder savelist))
       ((and (my/persp-lazy--placeholder-p existing)
             (equal file
                    (nth 2 (buffer-local-value 'my/persp-lazy--savelist
                                               existing))))
        ;; The same file is saved in more than one perspective: share the
        ;; placeholder so realizing either perspective resolves both.
        existing)
       (t nil)))))

(defun my/persp-lazy-save-buffer (buffer)
  "Return the saved definition of placeholder BUFFER, or nil to continue."
  (buffer-local-value 'my/persp-lazy--savelist buffer))

(defun my/persp-lazy--indirect-buffer-p (buffer)
  "Non-nil when placeholder BUFFER stands for an indirect buffer."
  (and (buffer-live-p buffer)
       (alist-get 'indirect
                  (nth 4 (buffer-local-value 'my/persp-lazy--savelist buffer)))))

(defun my/persp-lazy--recreate-placeholder (name persps savelist)
  "Keep NAME usable in PERSP after a failed restore of SAVELIST."
  (let* ((current (get-buffer name))
         (again (if (and current
                         (not (my/persp-lazy--placeholder-p current)))
                    current
                  (my/persp-lazy--placeholder savelist))))
    (dolist (p persps)
      (when (persp-p p)
        (unless (persp-contain-buffer-p again p)
          (persp-add-buffer again p nil nil))))
    nil))

(defun my/persp-lazy--realize-one (placeholder)
  "Replace PLACEHOLDER with the real buffer it stands for.
Return the real buffer on success, nil on failure (the placeholder is then
kept or recreated so a later switch can retry)."
  (when (buffer-live-p placeholder)
    (let* ((savelist (buffer-local-value 'my/persp-lazy--savelist placeholder))
           (name (nth 1 savelist))
           (base-name (alist-get 'indirect (nth 4 savelist)))
           (persps (persp--buffer-in-persps placeholder))
           base real)
      ;; An indirect buffer needs its base buffer first.
      (when (and (stringp base-name) (not (string= base-name name)))
        (setq base (get-buffer base-name))
        (when (and base (my/persp-lazy--placeholder-p base))
          (my/persp-lazy--realize-one base)
          (setq base (get-buffer base-name))))
      (if (and (stringp base-name)
               (buffer-live-p base)
               (not (my/persp-lazy--placeholder-p base)))
          ;; `persp-buffer-from-savelist' replaces an existing buffer named
          ;; NAME, so leave the placeholder in place for it to consume.
          (let ((indirect-savelist (copy-tree savelist)))
            (setf (nth 4 indirect-savelist)
                  (cons (cons 'indirect base)
                        (assq-delete-all 'indirect (nth 4 indirect-savelist))))
            (setq real
                  (condition-case err
                      (persp-buffer-from-savelist indirect-savelist)
                    (error
                     (message "[persp-lazy] Cannot restore %S: %s"
                              name (error-message-string err))
                     nil)))
            (if (buffer-live-p real)
                real
              (my/persp-lazy--recreate-placeholder name persps savelist)))
        ;; Ordinary buffer: free the name before creating the real one.
        (dolist (p persps)
          (when (persp-p p)
            (setf (persp-buffers p) (delq placeholder (persp-buffers p)))))
        (let ((*persp-pretend-switched-off* t))
          (kill-buffer placeholder))
        (setq real
              (condition-case err
                  (persp-buffer-from-savelist savelist)
                (error
                 (message "[persp-lazy] Cannot restore %S: %s"
                          name (error-message-string err))
                 nil)))
        (if (buffer-live-p real)
            (progn
              (dolist (p persps)
                (when (persp-p p)
                  (unless (persp-contain-buffer-p real p)
                    (persp-add-buffer real p nil nil))))
              real)
          (my/persp-lazy--recreate-placeholder name persps savelist))))))

(defun my/persp-lazy-realize (name)
  "Open the deferred buffers of perspective NAME."
  (let ((persp (persp-get-by-name name)))
    ;; `persp-get-by-name' returns the non-nil `persp-not-persp' sentinel
    ;; for unknown names, so check for a real perspective explicitly.
    (when (and (perspective-p persp) (not (persp-nil-p persp)))
      (my/persp-lazy--repair-buffer-list persp)
      (let ((placeholders
             (cl-remove-if-not #'my/persp-lazy--placeholder-p
                               (copy-sequence (persp-buffers persp)))))
        ;; Bases before indirect buffers.
        (dolist (placeholder
                 (sort placeholders
                       (lambda (a b)
                         (< (if (my/persp-lazy--indirect-buffer-p a) 1 0)
                            (if (my/persp-lazy--indirect-buffer-p b) 1 0)))))
          (when (and (buffer-live-p placeholder)
                     (persp-contain-buffer-p* placeholder persp))
            (my/persp-lazy--realize-one placeholder)))))
    (my/persp-lazy--rebuild-wconfs)))

(defun my/persp-lazy--repair-buffer-list (persp)
  "Replace (NAME . BUFFER) entries in PERSP's buffer list with BUFFER.
An older version of the Consult integration let Consult rewrite the list in
place; such pairs break realization and buffer listing."
  (when (and (perspective-p persp) (not (persp-nil-p persp)))
    (let ((buffers (persp--buffers persp)))
      (when (cl-some (lambda (item) (not (bufferp item))) buffers)
        (setf (persp-buffers persp)
              (cl-loop for item in buffers
                       for buffer = (if (bufferp item) item (cdr-safe item))
                       when (bufferp buffer) collect buffer))))))

(defun my/persp-lazy--repair-all-buffer-lists ()
  "Repair every perspective's buffer list in the current session."
  (when (and (bound-and-true-p persp-mode)
             (hash-table-p *persp-hash*))
    (maphash (lambda (_name persp)
               (my/persp-lazy--repair-buffer-list persp))
             *persp-hash*)))

(defun my/persp-lazy-switchable-buffers ()
  "Buffers to offer when switching buffers.
Restricted to the current perspective, and placeholder buffers are never
offered: they are internal stand-ins, not real buffers.  Return a fresh
list: `consult--buffer-query' mutates the list it is given in place."
  (if (bound-and-true-p persp-mode)
      (let ((persp (persp-get-current)))
        (if (or (null persp) (persp-nil-p persp))
            (cl-loop for buffer in (buffer-list)
                     unless (my/persp-lazy--placeholder-p buffer)
                     collect buffer)
          (my/persp-lazy--repair-buffer-list persp)
          (cl-loop for item in (persp-buffers persp)
                   for buffer = (if (bufferp item) item (cdr-safe item))
                   when (and (bufferp buffer)
                             (not (my/persp-lazy--placeholder-p buffer)))
                   collect buffer)))
    (buffer-list)))

(defun my/persp-lazy--stash-wconfs (names)
  "Remember the readable window configurations of deferred perspectives NAMES."
  (setq my/persp-lazy--saved-wconfs nil)
  (dolist (name names)
    (let ((persp (persp-get-by-name name)))
      (when (and (perspective-p persp)
                 (not (persp-nil-p persp))
                 (cl-some #'my/persp-lazy--placeholder-p
                          (persp-buffers persp)))
        (let ((wc (persp-window-conf persp)))
          (when wc
            (push (cons name wc) my/persp-lazy--saved-wconfs)))))))

(defun my/persp-lazy--rebuild-wconfs ()
  "Rebuild saved window configurations whose placeholders are gone.
The stock loader converts window configurations before buffers are
realized, capturing placeholder buffers.  Rebuild them now so the layout
references the real buffers."
  (dolist (entry (copy-sequence my/persp-lazy--saved-wconfs))
    (let* ((name (car entry))
           (persp (persp-get-by-name name)))
      (when (and (perspective-p persp)
                 (not (persp-nil-p persp))
                 (not (cl-some #'my/persp-lazy--placeholder-p
                               (persp-buffers persp))))
        (setq my/persp-lazy--saved-wconfs
              (cl-delete name my/persp-lazy--saved-wconfs
                         :key #'car :test #'equal))
        (setf (persp-window-conf persp) (cdr entry))
        (unless persp-use-workgroups
          (condition-case err
              (persp-convert-window-confs (list name) 'from-readable)
            (error
             (message "[persp-lazy] Cannot convert window config for %S: %s"
                      name (error-message-string err)))))))))

(defun my/persp-lazy--realize-active (frames)
  "Realize deferred buffers for the perspective shown on each of FRAMES."
  (dolist (frame frames)
    (let ((persp (persp-of-frame frame)))
      (when (and (perspective-p persp) (not (persp-nil-p persp)))
        (my/persp-lazy-realize (persp-name persp))))))

(defun my/persp-lazy--first-real-buffer (persp)
  "Return the first non-placeholder buffer of PERSP."
  (cl-find-if (lambda (buffer)
                (and (buffer-live-p buffer)
                     (not (my/persp-lazy--placeholder-p buffer))))
              (persp-buffers persp)))

(defun my/persp-lazy--restore-frame (frame)
  "Reapply FRAME's perspective layout, showing a real buffer as a fallback."
  (when (frame-live-p frame)
    (let ((persp (persp-of-frame frame)))
      (when (and (perspective-p persp) (not (persp-nil-p persp)))
        (condition-case err
            (persp-restore-window-conf frame persp)
          (error
           (message "[persp-lazy] Cannot restore windows for %S: %s"
                    (persp-name persp) (error-message-string err))))
        ;; If the saved layout could not be applied (for example a frame
        ;; smaller than the layout, or a corrupted layout), make sure a real
        ;; buffer is visible.
        (let ((win (frame-selected-window frame)))
          (when (and (window-live-p win)
                     (not (persp-contain-buffer-p (window-buffer win) persp)))
            (let ((first (my/persp-lazy--first-real-buffer persp)))
              (when first
                (set-window-buffer win first)))))))))

(defun my/persp-lazy--after-activate (_type frame-or-window persp)
  "Make sure a real perspective buffer is visible after activation.
A saved window configuration may be missing, too small, or corrupted (for
example it can select *scratch* after an earlier failed restore)."
  (when (and (perspective-p persp) (not (persp-nil-p persp)))
    (let* ((window (if (windowp frame-or-window)
                       frame-or-window
                     (frame-selected-window frame-or-window)))
           (buffer (and (window-live-p window) (window-buffer window))))
      (when (and buffer (not (persp-contain-buffer-p buffer persp)))
        (let ((first (my/persp-lazy--first-real-buffer persp)))
          (when first
            (set-window-buffer window first)))))))

(defun my/persp-lazy--frame-save-around (orig &rest args)
  "Do not persist a layout that shows none of the perspective's buffers.
This prevents a placeholder-only or failed restore from overwriting a good
saved layout with *scratch*."
  (let* ((frame (or (car args) (selected-frame)))
         (persp (persp-of-frame frame)))
    (if (and (perspective-p persp)
             (not (persp-nil-p persp))
             (or (cl-some #'my/persp-lazy--placeholder-p
                          (persp-buffers persp))
                 (let ((win (frame-selected-window frame)))
                   (or (not (window-live-p win))
                       (not (persp-contain-buffer-p
                             (window-buffer win) persp))))))
        nil
      (apply orig args))))

(defun my/persp-lazy--activate-frames (frames)
  "Realize active perspectives on FRAMES and reapply their window layouts."
  (my/persp-lazy--realize-active frames)
  (dolist (frame frames)
    (my/persp-lazy--restore-frame frame)))

(defun my/persp-lazy--after-load (_file phash persp-names)
  "Remember deferred layouts and realize perspectives already displayed.
The user can switch to a perspective before the saved state is restored; its
placeholders are then added to an already-active perspective, which would
otherwise never trigger `persp-before-switch-functions'."
  (when (eq phash *persp-hash*)
    (my/persp-lazy--stash-wconfs persp-names)
    (my/persp-lazy--realize-active (persp-frame-list-without-daemon))))

(defun my/persp-lazy--load-state-around (orig &rest args)
  "Reapply frame layouts after a state load, even if the load signals.
The stock after-load hook converts and applies window configurations; it can
abort (for example on a frame smaller than the saved layout), so the layout
reapplication must not depend on it completing."
  (unwind-protect
      (apply orig args)
    (dolist (frame (persp-frame-list-without-daemon))
      (my/persp-lazy--restore-frame frame))
    ;; The caller switches to `persp-special-last-buffer' after the load, even
    ;; when the load signaled.  If that buffer is not part of the current
    ;; perspective (for example the internal server buffer), it would undo the
    ;; layout we just restored.
    (let ((persp (persp-of-frame (selected-frame))))
      (when (and (buffer-live-p persp-special-last-buffer)
                 (perspective-p persp)
                 (not (persp-contain-buffer-p persp-special-last-buffer persp)))
        (setq persp-special-last-buffer nil)))))

(defun my/persp-lazy--before-switch (name &rest _)
  "Realize deferred buffers for NAME before the perspective is activated."
  (my/persp-lazy-realize name))

(defun my/persp-lazy-setup ()
  "Install lazy-restore hooks and load/save functions."
  (add-hook 'persp-before-switch-functions #'my/persp-lazy--before-switch)
  (add-hook 'persp-activated-functions #'my/persp-lazy--after-activate)
  ;; Never persist a layout that shows no buffer of the perspective.
  (unless (advice-member-p 'my/persp-lazy--frame-save-around
                           'persp-frame-save-state)
    (advice-add 'persp-frame-save-state :around
                #'my/persp-lazy--frame-save-around))
  ;; Run before the stock loader so a failing window restore cannot abort
  ;; realization; the layout is reapplied from the load advice afterwards.
  (add-hook 'persp-after-load-state-functions #'my/persp-lazy--after-load -90)
  (unless (advice-member-p 'my/persp-lazy--load-state-around
                           'persp-load-state-from-file)
    (advice-add 'persp-load-state-from-file :around
                #'my/persp-lazy--load-state-around))
  (add-to-list 'persp-load-buffer-functions #'my/persp-lazy-load-buffer)
  (add-to-list 'persp-save-buffer-functions #'my/persp-lazy-save-buffer)
  ;; Make `consult-buffer' (C-x b) offer only the current perspective's real
  ;; buffers instead of every buffer in Emacs.
  (if (boundp 'consult-buffer-list-function)
      (setq consult-buffer-list-function #'my/persp-lazy-switchable-buffers)
    (with-eval-after-load 'consult
      (setq consult-buffer-list-function #'my/persp-lazy-switchable-buffers)))
  ;; Heal buffer lists corrupted before this version was loaded.
  (my/persp-lazy--repair-all-buffer-lists))

(my/persp-lazy-setup)

(provide 'persp-lazy)
;;; persp-lazy.el ends here
