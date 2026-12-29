# Contributing

Thank you for your help. For a large change, open an issue first, so that we can agree on the design
before you do the work. Small fixes can go directly into a pull request.

## Set up

You need an Apple silicon Mac with macOS 26 or later and a current Xcode. The tests do not need Tart, Softnet or a GitHub
token, because they use fakes.

```bash
git clone https://github.com/fischsil/xrunner.git
cd xrunner
swift test
scripts/build-app.sh debug   # makes build/XRunner.app
```

To run real jobs, follow [Install](README.md#install) and use a private test repository.

## Structure

| Folder | Contents |
|:---|:---|
| `Sources/XRunnerCore` | All the logic. New logic and its tests go here. |
| `Sources/xrunner` | The command line tool, which is also the engine of the app |
| `Sources/XRunnerApp` | The SwiftUI app. It starts the engine and shows its status. |
| `Tests/XRunnerCoreTests` | The tests, with fakes for Tart and GitHub |

A debug build of the app reads two environment variables: `XRUNNER_CONFIG` is the path of the config, and
`XRUNNER_ENGINE` is the path of the engine.

## Pull requests

1. Create a branch from `main`, and make one change for each pull request.
2. Add a test for new behavior.
3. Run the same checks as CI:

   ```bash
   swift format lint --strict --recursive Sources Tests Package.swift
   swift test
   ```

4. Open the pull request and fill in the template. A maintainer must approve the CI run of a new contributor.

Some rules keep xrunner small and safe:

- Do not add third-party packages.
- Do not weaken the [security design](README.md#security-design). Treat all data from a VM as hostile.
- Keep secrets out of arguments, logs and error messages.
- Pin GitHub Actions to a commit SHA.
- Write a comment only if the code cannot explain itself.

## Security problems

Do not open a public issue. See [SECURITY.md](SECURITY.md).

By contributing, you agree that your work has the [MIT license](LICENSE). Please follow the
[code of conduct](CODE_OF_CONDUCT.md).

## Releases (maintainers)

1. Change `version` in `Sources/XRunnerCore/GitHub.swift` and merge it.
2. Push a tag with the same version, for example `v0.1.1`. The `release` workflow signs and notarizes the app
   and publishes the DMG. It runs on `mac-vm`, so xrunner must run.
