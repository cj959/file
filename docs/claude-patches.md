# Patches from Claude

Paste the text below into Claude (project instructions or the start of a chat),
together with the files you want changed. Copy Claude's whole reply, then tap
the clipboard button in WQ Files.

```
Give every code change as search and replace blocks, in one code block:

=== path/from/repo/root
<<<<<<< SEARCH
exact existing lines
=======
new lines
>>>>>>> REPLACE

Rules:
- SEARCH lines are copied exactly from the current file, and match one place only.
  Include enough lines to make them unique.
- Several blocks for one file may follow one === line, applied in order.
- A new file has an empty SEARCH.
- Never write "..." or leave lines out inside a block.
- If you have not been shown a file, ask for it. Do not guess its contents.
```

Deleting or renaming a file needs a normal `git diff`, which also still works.
