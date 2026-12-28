use std::net::Ipv4Addr;

use anyhow::Result;

use crate::config::Network;

/// Builds the Softnet policy. Softnet lets a guest reach the host by default, so
/// the host is blocked explicitly and only its DNS resolver stays open.
/// Rules with a port win over rules without one, then the longest prefix wins.
pub fn softnet_args(network: &Network, host: &[Ipv4Addr]) -> [String; 3] {
    let mut allow =
        vec!["out proto udp @host port 53".to_owned(), "out proto tcp @host port 53".to_owned()];
    allow.extend(network.allow.iter().map(|net| format!("out {net}")));

    let mut block: Vec<String> =
        ["in 0.0.0.0/0", "out @host", "out 224.0.0.0/4"].map(str::to_owned).into();
    if network.block_internet {
        block.push("out 0.0.0.0/0".to_owned());
    }
    block.extend(host.iter().map(|ip| format!("out {ip}/32")));

    [
        "--net-softnet".to_owned(),
        format!("--net-softnet-allow={}", allow.join(",")),
        format!("--net-softnet-block={}", block.join(",")),
    ]
}

pub fn host_addresses() -> Result<Vec<Ipv4Addr>> {
    let mut out: Vec<Ipv4Addr> = nix::ifaddrs::getifaddrs()?
        .filter_map(|i| Some(i.address?.as_sockaddr_in()?.ip()))
        .filter(|ip| !ip.is_loopback())
        .collect();
    out.sort_unstable();
    out.dedup();
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_the_host_and_inbound_traffic() {
        let network =
            Network { allow: vec!["10.1.0.0/16".parse().unwrap()], block_internet: false };
        let [flag, allow, block] = softnet_args(&network, &[Ipv4Addr::new(192, 168, 1, 5)]);
        assert_eq!(flag, "--net-softnet");
        assert_eq!(
            allow,
            "--net-softnet-allow=out proto udp @host port 53,out proto tcp @host port 53,out 10.1.0.0/16"
        );
        assert_eq!(
            block,
            "--net-softnet-block=in 0.0.0.0/0,out @host,out 224.0.0.0/4,out 192.168.1.5/32"
        );
    }

    #[test]
    fn can_block_the_internet() {
        let network = Network { allow: vec![], block_internet: true };
        assert!(softnet_args(&network, &[])[2].contains("out 0.0.0.0/0"));
    }
}
