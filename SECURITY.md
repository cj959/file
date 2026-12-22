# Security policy

## Supported versions

Fixes are made for the latest release only.

## Reporting a vulnerability

Please do not open a public issue for a suspected vulnerability.

Report it privately to: **[MAINTAINER TO SET: GitHub private vulnerability reporting or a contact address]**

Include the app version, iOS version, the steps to reproduce and the impact.
Do not include real tokens, keys or other people's data.

## Disclosure

Please give the maintainer a chance to release a fix before publishing details.

## GitHub token permissions

Use a fine-grained token limited to the repositories you need.

- Browsing and reading: Contents, read-only.
- Committing from the app or through remote control: Contents, read and write.
  Changing files under `.github/workflows` also needs Workflows, read and write.
- Grant more (releases use Contents; forks, issues or other features may need
  their own permission) only if you use that feature.

Removing the token in the app does not revoke it. Revoke it on GitHub.

## Remote control

Each request waits for Accept on the phone. The phone key must stay private;
give an assistant only the ask key.
