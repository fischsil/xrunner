# Security policy

## Report a problem

Report it in private: open [a security advisory](https://github.com/fischsil/xrunner/security/advisories/new).
Do not open a public issue or pull request.

Include the version, the steps to see the problem and its effect. Remove real tokens and keys.

## Supported versions

Only the latest release gets security fixes.

## Scope

The [security design](README.md#security-design) lists the controls and their known limits. These are examples of
security problems:

- A job reaches the host, a private network or another VM.
- Data of one job is available to the next job.
- A GitHub credential appears in arguments, logs or files that others can read.
- A repository that is not allowed can run a job to its end.

Report problems in Tart, Softnet, the GitHub runner or macOS to their projects.
