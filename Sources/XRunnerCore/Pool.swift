public enum Guest: String, Codable, Sendable {
    case macOS, linux
}

/// The VMs of one guest system. They share an image, a label and a limit.
struct Pool: Equatable, Sendable {
    let guest: Guest
    let label: String
    let baseImage: String
    let runnerSHA256: String
    let bakeScripts: String?
    let xcode: String?
    let cpus: Int
    let memoryMB: Int
    let diskGB: Int?
    let rosetta: Bool
    let max: Int
    let warm: Int
}

extension Config {
    var pools: [Pool] {
        let mac = Pool(
            guest: .macOS, label: runner.name, baseImage: vm.baseImage,
            runnerSHA256: runner.sha256, bakeScripts: vm.bakeScripts, xcode: vm.xcode,
            cpus: vm.cpus, memoryMB: vm.memoryMB, diskGB: nil, rosetta: false,
            max: vm.max, warm: vm.warm)
        let linux = linux.map {
            Pool(
                guest: .linux, label: $0.name, baseImage: $0.baseImage,
                runnerSHA256: $0.runnerSHA256, bakeScripts: $0.bakeScripts, xcode: nil,
                cpus: $0.cpus, memoryMB: $0.memoryMB, diskGB: $0.diskGB, rosetta: $0.rosetta,
                max: $0.max, warm: $0.warm)
        }
        return [vm.enabled ? mac : nil, linux].compactMap(\.self)
    }

    public var labels: [String] { pools.map(\.label) }

    func title(_ target: Target, _ pool: Pool) -> String {
        pools.count == 1 ? target.name : "\(target.name) (\(pool.label))"
    }

    public var repositories: [Snapshot.Repository] {
        let targets = (try? github.targets()) ?? []
        return pools.flatMap { pool in
            targets.map { Snapshot.Repository(title($0, pool), $0, .disconnected) }
        }
    }
}
