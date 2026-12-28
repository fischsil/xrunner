use std::net::Ipv4Addr;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;

use crate::network::host_addresses;
use crate::tart::{Input, Vms};

pub const VERIFY_PREFIX: &str = "verify-";

const ADDRESSES: &str = r#"set -e
echo "$(route -n get default | awk '/gateway:/ {print $2}') $(ipconfig getifaddr en0)""#;
const INTERNET: &str = "curl -sS -o /dev/null --max-time 20 https://github.com";
const CONNECT: &str = r#"command -v nc > /dev/null || { echo missing; exit; }
if nc -z -G 3 -w 3 "$1" "$2" 2> /dev/null; then echo open; else echo blocked; fi"#;

pub async fn verify(vms: &impl Vms, image: &str, boot: Duration, internet: bool) -> Result<()> {
    let vm = format!("{VERIFY_PREFIX}{}", std::process::id());
    let result = async {
        vms.clone_vm(image, &vm).await?;
        let exited = vms.start(&vm)?;
        tokio::select! {
            result = run_checks(vms, &vm, boot, internet) => result,
            () = exited.cancelled() => Err(anyhow!("the VM exited")),
        }
    }
    .await;
    vms.destroy(&vm).await?;
    result
}

async fn run_checks(vms: &impl Vms, vm: &str, boot: Duration, internet: bool) -> Result<()> {
    timeout(boot, vms.wait_ready(vm)).await.context("boot timeout")??;
    let output = vms.exec(vm, ADDRESSES, &[], Input::None).await?;
    let last_two: Vec<Ipv4Addr> =
        output.split_whitespace().rev().take(2).filter_map(|w| w.parse().ok()).collect();
    let [guest, gateway] = last_two[..] else {
        return Err(anyhow!("cannot read the guest addresses"));
    };

    if internet {
        vms.exec(vm, INTERNET, &[], Input::None).await.context("the guest cannot reach GitHub")?;
        println!("ok    guest resolves DNS and reaches https://github.com");
    }

    let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)).await?;
    let port = listener.local_addr()?.port();
    let mut targets = host_addresses()?;
    targets.push(gateway);
    targets.sort_unstable();
    targets.dedup();
    let (mut tested, mut failures) = (0, 0);
    for ip in targets {
        if !connects(ip, port).await {
            println!("skip  {ip}: the host cannot reach its own test port there");
            continue;
        }
        let args = [ip.to_string(), port.to_string()];
        let answer = vms.exec(vm, CONNECT, &args, Input::None).await?;
        let blocked = answer.ends_with("blocked");
        println!("{} guest to host {ip}", if blocked { "ok   " } else { "FAIL " });
        tested += 1;
        failures += usize::from(!blocked);
    }
    ensure!(tested > 0, "no host address could be tested");

    let blocked = !connects(guest, 22).await;
    println!("{} host to guest {guest} port 22", if blocked { "ok   " } else { "FAIL " });
    failures += usize::from(!blocked);
    ensure!(failures == 0, "{failures} isolation checks failed");
    Ok(())
}

async fn connects(ip: Ipv4Addr, port: u16) -> bool {
    matches!(timeout(Duration::from_secs(3), TcpStream::connect((ip, port))).await, Ok(Ok(_)))
}
