# Roadmap

Check an item only after its acceptance criteria are implemented, tested and verified.

- [ ] **1. Copy build failure details for Claude.** One button copies build errors, commit and changed files. Real data only, missing fields labelled, secrets redacted, size bounded, copy success or failure shown.
  - Done: code, host tests for the text.
  - Verified: macOS test suite and iOS build passed on `e99f08e`. Clipboard failure has a host test.
  - Added: the Actions tab and Build Result offer the notification's options on long-press (copy errors, see errors, export logs); job logs have Copy for Claude and Full Log buttons. Not yet compiled or tested.
  - Remaining: macOS test suite and iOS build for the added menus, then check on a device against a failed build.
- [ ] **2. Copy patch rejection details for Claude.** Same rules; the real reason plus current file path and line context.
  - Done: code, host tests for the text.
  - Fixed: redaction no longer blanks calls such as `token = WQGHToken()` in patch context. `WQReportTests` pass on Linux (GNUstep).
  - Verified: macOS test suite and iOS build passed on `e99f08e`. Clipboard failure has a host test.
  - Remaining: check on a device with a refused patch.
- [ ] **3. Red/green diff preview.** Additions and removals before applying, file navigation, enough context.
  - Done: tapping a file in Review shows a line diff of what Apply would commit, with 5 lines of context, +/− counts, next change and previous/next file.
  - Verified: `WQDiffTests`, `WQReportTests` and `WQPatchTests` pass on Linux (GNUstep, without ARC).
  - Limits: a rename shows as one deleted and one new file; non-text and files over 5 MB are not shown line by line; at most 5000 diff rows.
  - Remaining: macOS test suite and iOS build (the screen itself has not been compiled), then check on a device.
- [ ] **4. Apply, build, and offer merge.** New branch, build and tests, merge offered only after success. Never auto-merge a failed or unverified build.
  - Done: applying on a new branch starts `build.yml`; Review offers merge only when it passed for that exact commit. Merge is a fast-forward to it, refused if the base moved.
  - Verified: merge rule tests in `WQReportTests` on Linux (GNUstep).
  - Limits: the offer is lost if Review is closed; the build workflow is build.yml unless another is chosen (Actions → Build Workflow); repositories with no workflows are not offered a merge. A new-branch patch can also be merged later from Patch History.
  - Remaining: macOS test suite and iOS build (the screen has not been compiled), then check on a device.
- [ ] **5. Apply from an agent's branch.** Source and target, changed files, diff, safe conflict handling. No patch file needed.
  - Done: Branches → a branch → Review and Merge into the current one. Shows ahead/behind, changed files and diffs. Merge is a fast-forward to the reviewed commit, only after `build.yml` passed for it. A branch that is behind is first updated from the target (GitHub changes nothing on a conflict); conflict details can be copied for Claude.
  - Verified: compare and conflict text tests in `WQReportTests` on Linux (GNUstep).
  - Limits: the chosen build workflow must pass; very large repositories are refused; renames show as delete and add.
  - Remaining: macOS test suite and iOS build (the screen has not been compiled), then check on a device.
- [ ] **6. One-tap undo.** Explains what is reverted, protects later changes, refuses ambiguous reversals.
  - Done: repository menu → Undo Last Patch, and Undo This Patch after applying. Lists each file with a diff, then commits once. Refused if any file changed again, the patch left the branch, or the commit is not single-parent.
  - Verified: undo plan and record tests in `WQReportTests` on Linux (GNUstep).
  - Limits: older or other-device patches must first be found with Patch History → Find Earlier Patches (last 100 commits, commits named "Apply ..."); a squash or rebase elsewhere removes the recorded commit.
  - Remaining: macOS test suite and iOS build (the screen has not been compiled), then check on a device.
- [ ] **7. Patch history.** Patches, timestamps, files, revisions, build and test results.
  - Done: repository menu → Patch History. Each patch shows time, branch, commits, files, build result (refreshed when opened and kept) and undo state.
  - Verified: record and build summary tests in `WQReportTests` on Linux (GNUstep).
  - Limits: Find Earlier Patches reads the last 100 commits of one branch; the newest 200 across all repositories; the undo commit id is not recorded.
  - Remaining: macOS test suite and iOS build (the screen has not been compiled), then check on a device.
