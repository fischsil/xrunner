# xrunner

[![Test](https://github.com/fischsil/xrunner/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/fischsil/xrunner/actions/workflows/test.yml)
[![Release](https://img.shields.io/github/v/release/fischsil/xrunner)](https://github.com/fischsil/xrunner/releases/latest)
[![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)](#install)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**Self-hosted GitHub Actions runners for macOS and Linux. Each job gets a new, isolated VM.**

xrunner is a native Mac app and a command line tool for Apple silicon. It waits for the jobs of your
repositories, starts a macOS or Linux VM for each job, and destroys the VM when the job ends.

[<img src="assets/download.svg" alt="Download for macOS" height="44">](https://github.com/fischsil/xrunner/releases/latest)

Get the `.dmg` file from the latest release. You need macOS 26 or later, and [Tart and Softnet](#install).

<img src="assets/overview.png" alt="The xrunner app with macOS and Linux jobs, a live log and the job history" width="720">

## Features

- **Clean:** one VM for one job. Nothing stays for the next job.
- **Isolated:** a job cannot reach your Mac or your private network. See [Security design](#security-design).
- **macOS and Linux:** run both on one Mac, or only one of them. The Linux VMs have Docker. See [Linux](#linux).
- **x86-64:** the Linux VMs are arm64, and they also run x86-64 programs and `linux/amd64` containers.
  See [x86-64](#x86-64).
- **Xcode:** copy the Xcode of your Mac into the macOS VMs with one switch.
- **Your own images:** use a public or private [Tart](https://tart.run) image. See [Custom image](#custom-image).
- **Several repositories:** use one organization, or list the repositories of a personal account.
- **Safe secrets:** the app keeps your tokens in the login keychain. See [Keychain](#keychain).
- **Visible:** see live job logs and the history of all jobs in the app.
- **Small:** written in Swift, with no third-party packages.

## Quick start

1. [Install](#install) Tart, Softnet and the app.
2. Open the app, and enter your repository and a GitHub token in **Settings**. See [Configure](#configure).
3. Select the systems in **Settings › macOS** and **Settings › Linux**. Only macOS is on at first.
4. Select **Start**. The first start downloads the images: about 25 GB for macOS and 3 GB for Linux.
5. Use the labels in a workflow:

```yaml
jobs:
  build:
    runs-on: mac-vm
    steps:
      - uses: actions/checkout@v7
      - run: swift test
  container:
    runs-on: linux-vm
    steps:
      - uses: actions/checkout@v7
      - run: docker build .
```

## Security design

| Risk | Control |
|:---|:---|
| A job attacks the host or the LAN | [Softnet](https://github.com/openai/softnet) blocks the host, private networks and all inbound traffic. Only DNS on the host stays open. xrunner does not start without Softnet. |
| A job reads host files | No shared directories, clipboard, audio or USB, with two exceptions. The image build can read the packed Xcode, if you use `vm.xcode`. Linux VMs can read the Rosetta program of macOS, unless you turn off `linux.rosetta`. |
| A job leaves data for the next job | One VM for one job. The host destroys the VM and confirms that it is gone before it uses the slot again. |
| The runner credential leaks | It goes to the guest through standard input. It is never in arguments, files or logs on the host. |
| The GitHub key leaks | A GitHub App or a fine-grained token. Classic tokens are refused. The app keeps the key or token in your login keychain. A file must have mode 0600. |
| The token of a private registry leaks | Only the image download gets it, never a VM. It is in the login keychain, or in a file with mode 0600. |
| An image or a download changes | The base images and the runner archives are pinned by SHA-256. The packages for Linux, for example Docker, are not pinned. They come signed from Ubuntu. |
| The wrong repository uses the Mac | An organization needs an explicit runner group. `allowed_repositories` adds a second check. |
| A guest floods the host log | Output is cleaned and limited, also the job logs. |
| A job hangs | Boot, idle and job timeouts. |
| The app crashes | The engine is a separate process. It destroys its VMs and stops when the app is gone. |

### Limits

- A job can reach the internet, thus it can send out any secret that the workflow gives it.
  `network.block_internet` with a short `network.allow` list reduces this risk. It does not remove it:
  DNS tunnelling and the permitted networks stay open.
- A job can use the DNS resolver of the host, thus it can resolve internal names.
- `allowed_repositories` is a second check only. A refused job can run for a short time before
  xrunner destroys its VM. The runner group is the primary control.
- Do not give public repositories access to the runner group. Everybody can open a pull request there that
  runs their code on your Mac, in a VM. If you must do it, require approval for the workflows of all
  external contributors in the GitHub Actions settings.
- Softnet drops a TCP connection that is idle for 5 minutes. It also blocks IPv6.
- The VM boundary is Apple's Virtualization framework. Install macOS updates.

## Install

You need an Apple silicon Mac with macOS 26 or later, Tart 2.43 or later and Softnet 0.26 or later.

```bash
brew install openai/tools/tart openai/tools/softnet
softnet=$(realpath /opt/homebrew/bin/softnet)
sudo chown root:wheel "$softnet" && sudo chmod 4755 "$softnet"
```

Do the `sudo` step again after each Softnet update.

For Linux jobs, also install Rosetta, or turn it off in the settings. See [x86-64](#x86-64).

```bash
softwareupdate --install-rosetta
```

Then download the `.dmg` file from the [latest release](https://github.com/fischsil/xrunner/releases/latest),
open it and move XRunner to Applications. You can also build the app, for this Mac only. This needs Xcode 26.6 or later:

```bash
scripts/build-app.sh                   # makes build/XRunner.app
cp -R build/XRunner.app /Applications/
```

The command line tool is in the app: `/Applications/XRunner.app/Contents/Helpers/xrunner`.

## Configure

The names in `code`, for example `vm.max`, are the settings in the config file. You can change almost all of them in the app.

1. Create a GitHub credential:
   - **GitHub App** (best for an organization or a server): create it, install it and download its key.
   - **Fine-grained personal access token** (simpler): create it at
     <https://github.com/settings/personal-access-tokens/new> for only the necessary repositories.
     Give it an expiry date. You can replace the token while xrunner runs.

   For an organization URL, give it only the organization permission *Self-hosted runners: read and
   write*. A repository URL needs the repository permission *Administration: read and write*, which is
   much stronger.
2. For an organization, create a runner group and select its private repositories. For a repository URL,
   remove `runner_group` from the config.

   A personal account has no runners for all its repositories. List the repositories in `github.urls`,
   or add them in **Settings** in the app. Repositories that share a token must have the same owner.
3. Open the app, fill in **Settings** and save. The app stores each token or key in your
   login keychain. **Create…** opens the token form on GitHub with the owner and the permission filled in.

You can also write the config by hand. It is JSON, and it can contain comments. A save in the app
removes the comments.

```bash
dir="$HOME/Library/Application Support/xrunner"
mkdir -p -m 700 "$dir"
cp config.example.json "$dir/config.json"

# GitHub App
install -m 600 ~/Downloads/your-app.private-key.pem "$dir/app.pem"

# or token: paste it, then press Return
(umask 077 && read -rs token && printf '%s\n' "$token" > "$dir/token")
```

Replace all placeholders in `config.json`. Keep the settings of one credential only.

Use `vm.bake_scripts` and `linux.bake_scripts` to install tools. xrunner runs each `*.sh` file of that directory in
name order, as the guest user, when it builds the image.

### Keychain

The app stores the GitHub token or key and the registry tokens in your login keychain. The config then has
`"token_file": "keychain"`.

- If an older version of the app saved a token in a file, select **Move to Keychain** in **Settings**. xrunner deletes
  the file when no engine uses it.
- If you build the app yourself without a certificate, macOS asks for permission after each new build. Select
  **Always Allow**. The app from the release does not ask.
- The keychain needs a logged-in user. For SSH or a server, write the config by hand and use files with mode 0600.

### Custom image

You can use your own [Tart](https://tart.run) VM image. Enter its name in **Settings › macOS** or **Settings › Linux**,
for example `ghcr.io/you/image:latest`. The app finds the current digest and saves it, so the image cannot change
later. To update it, enter the name again. In the config file, set `base_image` to the name with its digest.

- A Docker image does not work.
- For a private image, turn on **Private image** and enter your user name and a token. For `ghcr.io`, this is a classic
  token with only the permission `read:packages`. Only the download gets it, never a VM.
- It needs the Tart guest agent and a user with `sudo` rights without a password. A Linux image must be
  Ubuntu or Debian for arm64.

### Xcode

The base image has no Xcode. Turn on **Copy Xcode from this Mac into the VMs** (`vm.xcode`) to put your Xcode
into the image. xrunner also accepts the Xcode license in the VM. It builds the image again after each Xcode update.

- The build needs about 3 GB of temporary disk space, and the image grows by about 4 GB.
- The macOS of the VM must be new enough for your Xcode.
- iOS simulators are not included. To add one, use a bake script with `xcodebuild -downloadPlatform iOS`.
- The VM cannot use your keychain. Import the signing certificate from GitHub secrets.

### Linux

Turn on **Run Linux jobs** in **Settings › Linux** to run Linux jobs too. In the config file, add a `linux`
section. An empty section is enough: `"linux": {}`. Then use the label `linux-vm` in `runs-on`.

To run only Linux jobs, turn off **Run macOS jobs** in **Settings › macOS** (`"enabled": false` in `vm`). The next
start then deletes the macOS image, which is large to download again.

| Setting | Default | |
|:---|:---|:---|
| `name` | `linux-vm` | The label for `runs-on`. It must differ from `runner.name`. |
| `max`, `warm` | 2, 0 | Separate from `vm.max`. The Apple limit of 2 VMs is only for macOS. |
| `cpus`, `memory_mb`, `disk_gb` | 4, 4096, 50 | For each VM. The disk uses only the space that has data. |
| `rosetta` | `true` | Runs x86-64 programs with Rosetta. See [x86-64](#x86-64). |
| `bake_scripts` | none | Same as `vm.bake_scripts`, for the Linux image. |
| `base_image`, `runner_sha256` | Ubuntu 24.04 | If you change `runner.version`, also change `runner_sha256`. |

- The VMs are arm64. The image has Docker with Buildx and Compose, so service containers and job containers work.
- The VMs have no desktop. Run browser tests headless, or install tools with a bake script.
- The image also has `unzip` and the x86-64 glibc, so x86-64 programs can run outside a container.
- `vm.show_window`, the timeouts of `vm` and the `network` rules also apply to Linux.
- The image build installs packages from Ubuntu. With `network.block_internet`, `network.allow` must include
  the IP addresses of `ports.ubuntu.com` and `archive.ubuntu.com`.
- Before you turn Linux or macOS off, run `xrunner unregister`. It deletes the scale sets on GitHub.

#### x86-64

An Apple silicon Mac cannot start an x86-64 VM. The arm64 VM runs x86-64 programs and `linux/amd64` containers with
Rosetta instead. To use QEMU, which is much slower, turn off **Use Rosetta for x86-64 programs** in
**Settings › Linux** (`"rosetta": false`).

```yaml
jobs:
  build:
    runs-on: linux-vm
    container:
      image: ubuntu:24.04
      options: --platform linux/amd64
```

- The Mac must have Rosetta: `softwareupdate --install-rosetta`. Without it, xrunner does not start until you turn
  the setting off.
- The runner and the kernel stay arm64, so actions such as `setup-node` install arm64 tools.
- An x86-64 program that needs more libraries than glibc can get them from Ubuntu, for example
  `sudo apt-get install libstdc++6:amd64`.
- Some programs do not work with Rosetta or QEMU, for example because they need a special CPU instruction.

### Several repositories

- One token can serve all repositories of one owner (`github.token_file`). A repository can also have its own
  token: select **Own token** in the app, or add it to `github.token_files`. Then the owners can differ.
- They share the VM images and the limits (`vm.max`, `linux.max`). The next free slot goes to the repository with the
  fewest VMs.
- Each VM belongs to one repository. A VM without a job gives up its slot when another repository waits.
  `vm.warm` and `linux.warm` must be 0.
- At the start, all repositories must connect. After that, a repository that has a problem does not stop
  the others. The status names it.
- Before you remove a repository from the list, run `xrunner unregister`. It deletes the scale sets of all
  listed repositories, and the next start creates those that are still necessary.

## Use

In the app, select **Check** and then **Start**. The first start builds the VM images, and the download is
large. You can close the window. The app stays in the menu bar and continues to run jobs. If you quit
the app, it destroys the VMs first.

The menu bar shows the current state, for example "Building", "Waiting" or the name of the running job. Select the job in the menu to open its log.

**Overview** shows the connection to each repository and the job history: the VM, the result, the start
time and the duration. The history keeps the newest 1000 jobs in
`~/Library/Application Support/xrunner/jobs.json`. "No result" means that GitHub did not report the end of the
job, for example because xrunner stopped.

Select a job in **Overview** to see its output while it runs. The text comes in blocks, so a quiet step can appear
only when it ends. GitHub secrets are masked, but the logs can contain other private data. The newest 20
stay in `~/Library/Application Support/xrunner/logs` with mode 0600.

To see the screen of a VM, turn on **Show the VM window** in **Settings › Advanced** (`vm.show_window`). It needs a
logged-in desktop session. You can click and type in the VM. If you close the window, the job fails.

On the command line:

```bash
xrunner check    # config, host tools and GitHub login
xrunner bake     # build the VM images, the first download is large
xrunner verify   # test in a real VM that the host is not reachable
xrunner run
xrunner unregister   # delete the scale sets from GitHub
```

SIGINT and SIGTERM stop all jobs and destroy all VMs. If xrunner crashes, the next start removes the
VMs that remain. All state is in `~/Library/Application Support/xrunner`, separate from `~/.tart`.

For each guest system, xrunner keeps one VM image, its base image and one runner archive. It removes the old ones after each
build. The files share their data on disk (APFS clones), so Finder and `du` show much more than the real use.

GitHub refuses old runners after some time. Update `runner.version`, `runner.sha256` and `linux.runner_sha256` regularly.

## Develop

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first. Report a security problem in private, see
[SECURITY.md](SECURITY.md).

```bash
swift format lint --strict --recursive Sources Tests Package.swift
swift test
XRUNNER_DOWNLOAD=1 swift test --filter downloadsThePinnedRunners   # downloads the real runners
```

`XRunnerCore` has all the logic. `xrunner` is the command line tool and also the engine of the app.
`XRunnerApp` starts `xrunner run --events`, and reads its status as JSON lines from stdout.
It saves the settings with `xrunner save`, because only the engine uses the keychain.

## Credits

- The idea comes from [Graftery](https://github.com/diranged/graftery). The code is new.
- The scale set client follows the protocol of [actions/scaleset](https://github.com/actions/scaleset).
- [Tart](https://github.com/openai/tart) runs the VMs, and [Softnet](https://github.com/openai/softnet) isolates their network.

## License

[MIT](LICENSE)
