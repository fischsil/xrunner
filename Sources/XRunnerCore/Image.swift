import CryptoKit
import Foundation
import Synchronization

private let imagePrefix = "image-"
let bakePrefix = "bake-"
private let maxArchive = 1 << 30
private let shareName = "share"
private let archiveSuffix = ".tar.gz"
private let partialSuffix = ".partial"

// `tart exec` loses its connection when one command gets too much input (32 MB work, 87 MB fail).
private let maxInput = 8 << 20
private let appendArchive = #"cat >> "$HOME/runner.tar.gz""#

private let installRunner = #"""
    set -e
    cd "$HOME"
    echo "$1  runner.tar.gz" | shasum -a 256 -c -
    rm -rf "$HOME/actions-runner"
    mkdir -m 700 "$HOME/actions-runner"
    tar -xzf runner.tar.gz -C "$HOME/actions-runner"
    rm runner.tar.gz
    test -x "$HOME/actions-runner/run.sh"
    """#

private let runScript = #"""
    set -e
    f=$(mktemp)
    cat > "$f"
    /bin/bash "$f" < /dev/null
    rm -f "$f"
    """#

// Tart breaks some symbolic links in a shared folder, so Xcode goes into the
// VM as one archive.
private let xcodeArchive = "xcode.aar"
private let installXcode = #"""
    set -e
    app=/Applications/Xcode.app
    sudo -n rm -rf "$app"
    sudo -n mkdir "$app"
    sudo -n aa extract -d "$app" -i "/Volumes/My Shared Files/$1/$2"
    codesign --verify "$app"
    sudo -n xcode-select -s "$app"
    sudo -n xcodebuild -license accept
    sudo -n xcodebuild -runFirstLaunch
    xcodebuild -version
    """#

private let shutDown = "sync; exec sudo -n /sbin/shutdown -h now"

private let setUpLinux = ImageSpec.Script(
    name: "Linux setup",
    content: #"""
        set -e
        export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
        root() { sudo -n --preserve-env=DEBIAN_FRONTEND,NEEDRESTART_SUSPEND "$@"; }
        root systemctl mask --now apt-daily.timer apt-daily-upgrade.timer \
          apt-daily.service apt-daily-upgrade.service unattended-upgrades.service
        root dpkg --configure -a
        echo 'DPkg::Lock::Timeout "300";' | root tee /etc/apt/apt.conf.d/90xrunner
        if ! dpkg --print-foreign-architectures | grep -qx amd64; then
          root dpkg --add-architecture amd64
          if grep -rqs 'ports\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d; then
            root find /etc/apt/sources.list /etc/apt/sources.list.d -type f -exec sed -i -E \
              -e '/^URIs:.*ports\.ubuntu\.com/a Architectures: arm64' \
              -e 's/^(deb(-src)?) +(http[^ ]*ports\.ubuntu\.com)/\1 [arch=arm64] \3/' {} +
            . /etc/os-release
            root tee /etc/apt/sources.list.d/xrunner-amd64.sources <<EOF
        Types: deb
        URIs: http://archive.ubuntu.com/ubuntu
        Suites: $VERSION_CODENAME $VERSION_CODENAME-updates $VERSION_CODENAME-security
        Components: main restricted universe multiverse
        Architectures: amd64
        Targets: Packages
        Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
        EOF
          fi
        fi
        root "$HOME/actions-runner/bin/installdependencies.sh"
        root apt-get install -y docker.io docker-buildx docker-compose-v2 \
          qemu-user-static binfmt-support unzip libc6:amd64
        root apt-get clean
        root usermod -aG docker "$(id -un)"
        id -nG "$(id -un)" | grep -qw docker
        systemctl is-enabled docker
        /lib64/ld-linux-x86-64.so.2 --version
        """#)

// The file in /etc/binfmt.d replaces the QEMU file with the same name.
private let setUpRosetta = ImageSpec.Script(
    name: "Rosetta setup",
    content: #"""
        set -e
        folder=/media/rosetta
        options=ro,nofail,x-systemd.before=systemd-binfmt.service
        sudo -n mkdir -p "$folder"
        echo "\#(rosettaTag) $folder virtiofs $options 0 0" | sudo -n tee -a /etc/fstab
        magic='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00'
        mask='\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'
        printf '%s\n' ":qemu-x86_64:M::$magic:$mask:$folder/rosetta:OCF" \
          | sudo -n tee /etc/binfmt.d/qemu-x86_64.conf
        sudo -n systemctl daemon-reload
        sudo -n mount "$folder"
        sudo -n systemctl restart systemd-binfmt
        grep -qx "interpreter $folder/rosetta" /proc/sys/fs/binfmt_misc/qemu-x86_64
        /lib64/ld-linux-x86-64.so.2 --version
        """#)

// Clones with the same machine ID can get the same address from DHCP.
private let resetMachineID = ImageSpec.Script(
    name: "machine ID reset", content: "sudo -n truncate -s 0 /etc/machine-id")

struct ImageSpec: Encodable, Sendable {
    struct Script: Encodable, Sendable {
        let name: String
        let content: String
    }

    struct Xcode: Encodable, Sendable {
        let path: String
        let build: String
        let script = installXcode

        enum CodingKeys: CodingKey {
            case build, script
        }

        init(_ path: String) throws {
            self.path = path
            let info = NSDictionary(contentsOfFile: "\(path)/Contents/version.plist")
            build = try (info?["ProductBuildVersion"] as? String)
                .orThrow("vm.xcode: \(path) is not Xcode")
        }
    }

    let base: String
    let runnerVersion: String
    var runnerSHA256: String
    var scripts: [Script]
    let xcode: Xcode?
    let cpus: Int
    let memoryMB: Int
    let diskGB: Int?
    let guest: Guest
    let rosetta: Bool
    let bootTimeout: Duration

    enum CodingKeys: CodingKey {
        case base, runnerVersion, runnerSHA256, scripts, xcode, cpus, memoryMB, diskGB
    }

    init(_ config: Config, _ pool: Pool) throws {
        base = pool.baseImage
        runnerVersion = config.runner.version
        runnerSHA256 = pool.runnerSHA256
        let own = try pool.bakeScripts.map(loadScripts) ?? []
        let setUp = pool.rosetta ? [setUpLinux, setUpRosetta] : [setUpLinux]
        scripts = pool.guest == .linux ? setUp + own + [resetMachineID] : own
        xcode = try pool.xcode.map(Xcode.init)
        cpus = pool.cpus
        memoryMB = pool.memoryMB
        diskGB = pool.diskGB
        guest = pool.guest
        rosetta = pool.rosetta
        bootTimeout = config.vm.bootTimeout
    }

    func id() throws -> String {
        struct Input: Encodable {
            let commands = [appendArchive, installRunner, runScript]
            let spec: ImageSpec
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(hex(SHA256.hash(data: try encoder.encode(Input(spec: self)))).prefix(16))
    }

    var runnerURL: String {
        "https://github.com/actions/runner/releases/download/v\(runnerVersion)/"
            + "actions-runner-\(guest == .linux ? "linux" : "osx")-arm64-\(runnerVersion).tar.gz"
    }
}

private func loadScripts(_ directory: String) throws -> [ImageSpec.Script] {
    try SecureFile.checkDirectory(directory, .ownerWrites)
    return try FileManager.default.contentsOfDirectory(atPath: directory)
        .filter { $0.hasSuffix(".sh") }.sorted()
        .map { name in
            let path = "\(directory)/\(name)"
            return ImageSpec.Script(
                name: name, content: try SecureFile.read(path, .ownerWrites, limit: 1 << 20))
        }
}

func ensureImages(_ vms: some VMs, _ specs: [ImageSpec], cache: String, http: HTTP = HTTP())
    async throws -> [String]
{
    let existing = try await vms.list()
    var names: [String] = []
    for spec in specs {
        let id = try spec.id()
        let name = imagePrefix + id
        if !existing.contains(name) {
            try await build(vms, spec, id, to: name, cache: cache, http: http)
        }
        names.append(name)
    }
    let old = existing.filter { $0.hasPrefix(imagePrefix) && !names.contains($0) }
    await removeUnused(vms, old, specs, cache: cache)
    return names
}

private func build(
    _ vms: some VMs, _ spec: ImageSpec, _ id: String, to name: String, cache: String, http: HTTP
) async throws {
    Log.info(
        "baking image, a new base image takes a long download image=\(name) base=\(spec.base)")
    let archive = try await fetchRunner(
        spec.runnerURL, sha256: spec.runnerSHA256, cache: cache, http: http)
    let draft = bakePrefix + id
    let share = "\(cache)/\(shareName)"
    try? FileManager.default.removeItem(atPath: share)
    defer { try? FileManager.default.removeItem(atPath: share) }
    do {
        try await context("bake image") { try await bake(vms, spec, draft, archive, share) }
    } catch {
        if !Task.isCancelled {
            do { try await vms.destroy(draft) } catch { Log.warn("\(error)") }
        }
        throw error
    }
    // The final name appears only after a complete bake, so a crash cannot
    // leave a partial image that looks valid.
    try await vms.rename(draft, to: name)
}

private func removeUnused(
    _ vms: some VMs, _ images: [String], _ specs: [ImageSpec], cache: String
) async {
    for image in images {
        Log.info("removing old image image=\(image)")
        do { try await vms.destroy(image) } catch { Log.warn("\(error)") }
    }
    do { try await vms.removeDownloads(except: specs.map(\.base)) } catch { Log.warn("\(error)") }
    let files = (try? FileManager.default.contentsOfDirectory(atPath: cache)) ?? []
    let suffixes = [archiveSuffix, archiveSuffix + partialSuffix]
    let current = specs.map { $0.runnerSHA256 + archiveSuffix }
    for file in files where !current.contains(file) {
        if file == shareName || suffixes.contains(where: file.hasSuffix) {
            try? FileManager.default.removeItem(atPath: "\(cache)/\(file)")
        }
    }
}

private func pack(_ xcode: ImageSpec.Xcode, into share: String) async throws {
    Log.info("packing Xcode build=\(xcode.build) path=\(xcode.path)")
    try SecureFile.privateDirectory(share)
    let arguments = ["archive", "-d", xcode.path, "-o", "\(share)/\(xcodeArchive)", "-a", "lzfse"]
    let child = try Child("/usr/bin/aa", arguments, environment: hostEnvironment())
    _ = try await context("pack Xcode") { try await collect(child) }
}

private func bake(
    _ vms: some VMs, _ spec: ImageSpec, _ vm: String, _ archive: String, _ share: String
) async throws {
    try await withThrowingTaskGroup { group in
        group.addTask {
            try await vms.clone(spec.base, to: vm)
            try await vms.resize(
                vm, cpus: spec.cpus, memoryMB: spec.memoryMB, diskGB: spec.diskGB)
        }
        if let xcode = spec.xcode { group.addTask { try await pack(xcode, into: share) } }
        try await group.waitForAll()
    }
    let exited = try vms.start(
        vm, sharing: spec.xcode == nil ? nil : share, rosetta: spec.rosetta)
    try await unless(exited, "the VM exited during the bake") {
        try await withLimit(spec.bootTimeout, "boot timeout") { try await vms.waitReady(vm) }
        Log.info("installing runner version=\(spec.runnerVersion)")
        _ = try await context("install runner") {
            try await copy(archive, to: vm, vms)
            return try await vms.execute(vm, installRunner, [spec.runnerSHA256], .none)
        }
        if let xcode = spec.xcode {
            Log.info("installing Xcode build=\(xcode.build), this takes some minutes")
            _ = try await context("install Xcode") {
                try await vms.execute(vm, installXcode, [sharedName, xcodeArchive], .none)
            }
        }
        for script in spec.scripts {
            Log.info("running bake script script=\(script.name)")
            _ = try await context("bake script \(script.name)") {
                try await vms.execute(vm, runScript, [], .text(script.content))
            }
        }
    }
    let problem = "the VM did not shut down, does the guest user have passwordless sudo?"
    try await withLimit(.seconds(180), problem) {
        _ = try? await vms.execute(vm, shutDown, [], .none)
        try await exited.wait()
    }
}

private func copy(_ archive: String, to vm: String, _ vms: some VMs) async throws {
    let file = open(archive, O_RDONLY | O_CLOEXEC)
    guard file >= 0 else { throw systemError("open \(archive)") }
    defer { close(file) }
    while case let part = readSome(file, maxInput), !part.isEmpty {
        _ = try await vms.execute(vm, appendArchive, [], .data(part))
    }
}

func fetchRunner(_ url: String, sha256: String, cache: String, http: HTTP) async throws -> String {
    let path = "\(cache)/\(sha256)\(archiveSuffix)"
    if !FileManager.default.fileExists(atPath: path) {
        try await context("download \(url)") {
            try await download(url, sha256: sha256, to: path, http: http)
        }
    }
    let found = await onThread { () -> String? in
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var hash = SHA256()
        while case let chunk = readSome(file, 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hex(hash.finalize())
    }
    try require(
        found == sha256, "\(path): content does not match its pinned sha256, delete the file")
    return path
}

private func download(_ url: String, sha256: String, to path: String, http: HTTP) async throws {
    struct Progress {
        var hash = SHA256()
        var size = 0
    }
    let partial = path + partialSuffix
    let file = try SecureFile.createPrivate(partial)
    defer { close(file) }
    let progress = Shared(Mutex(Progress()))
    let request = URLRequest(url: try URL(string: url).orThrow("invalid URL"))
    let reply = try await http.stream(request, timeout: .seconds(1800), redirects: true) { chunk in
        try progress.value.withLock {
            $0.size += chunk.count
            try require($0.size <= maxArchive, "the archive is too large")
            $0.hash.update(data: chunk)
            try require(writeAll(file, Array(chunk)), "cannot write \(partial)")
        }
    }
    let got = progress.value.withLock { hex($0.hash.finalize()) }
    guard reply.status == 200, got == sha256 else {
        unlink(partial)
        throw Failure(
            reply.status == 200
                ? "sha256 is \(got), the config pins \(sha256)" : "HTTP status \(reply.status)")
    }
    guard rename(partial, path) == 0 else { throw systemError("rename \(partial)") }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}
