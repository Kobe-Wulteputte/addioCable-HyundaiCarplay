//! Standalone diagnostic. Query existing bus owners only, never activate BlueZ.
//! Do not log addresses, object paths, aliases or phone attributes.
#[allow(dead_code)]
#[path = "../src/vbtd.rs"]
mod vbtd;

use std::time::Duration;
use zbus::{Connection, OwnedVariant, fdo::DBusProxy, names::BusName};

fn profile_api(xml: &str) -> bool {
    vbtd::parse(xml).0.iter().any(|(iface, methods)| {
        iface == "org.bluez.ProfileManager1"
            && ["RegisterProfile", "UnregisterProfile"]
                .iter()
                .all(|name| methods.iter().any(|m| m == name))
    })
}

fn adapter_child(name: &str) -> bool {
    name.strip_prefix("hci")
        .is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
}

async fn property(
    conn: &Connection,
    owner: &str,
    path: &str,
    iface: &str,
    key: &str,
) -> Option<OwnedVariant> {
    let reply = conn
        .call_method(
            Some(owner),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &(iface, key),
        )
        .await
        .ok()?;
    reply.body().deserialize::<OwnedVariant>().ok()
}

async fn check(conn: &Connection, pid: u32) -> Result<String, &'static str> {
    let bus = DBusProxy::new(conn).await.map_err(|_| "bus_query_failed")?;
    let name = BusName::try_from("org.bluez").unwrap();
    if !bus
        .name_has_owner(name.clone())
        .await
        .map_err(|_| "owner_query_failed")?
    {
        return Ok("no_running_bluez".into());
    }
    let owner = bus
        .get_name_owner(name.clone())
        .await
        .map_err(|_| "owner_changed")?;
    let same = bus
        .get_connection_unix_process_id(BusName::from(owner.inner().clone()))
        .await
        .map(|p| if p == pid { "yes" } else { "no" })
        .unwrap_or("unknown");
    let xml = vbtd::introspect(conn, owner.as_str(), "/org/bluez")
        .await
        .ok_or("introspection_unavailable")?;
    let mut adapters = 0;
    let mut active = 0;
    let mut unknown = 0;
    let mut aa_advertised = 0;
    let mut uuid_unknown = 0;
    for child in vbtd::parse(&xml).1.iter().filter(|s| adapter_child(s)) {
        let path = format!("/org/bluez/{child}");
        let Some(info) = vbtd::introspect(conn, owner.as_str(), &path).await else {
            unknown += 1;
            continue;
        };
        if !vbtd::parse(&info)
            .0
            .iter()
            .any(|(i, _)| i == "org.bluez.Adapter1")
        {
            continue;
        }
        adapters += 1;
        match property(conn, owner.as_str(), &path, "org.bluez.Adapter1", "UUIDs")
            .await
            .and_then(|v| Vec::<String>::try_from(v).ok())
        {
            Some(ids) => {
                if ids
                    .iter()
                    .any(|id| id.eq_ignore_ascii_case("4de17a00-52cb-11e6-bdf4-0800200c9a66"))
                {
                    aa_advertised += 1;
                }
            }
            None => uuid_unknown += 1,
        }
        match property(conn, owner.as_str(), &path, "org.bluez.Adapter1", "Powered")
            .await
            .and_then(|v| bool::try_from(v).ok())
        {
            Some(true) => active += 1,
            Some(false) => (),
            None => unknown += 1,
        }
    }
    if bus.get_name_owner(name).await.ok().as_ref() != Some(&owner) {
        return Err("owner_changed");
    }
    Ok(format!(
        "ProfileManager1={} adapters={adapters} powered={active} unknown={unknown} owner_is_vbtd={same} aa_local_uuid={aa_advertised} uuid_unknown={uuid_unknown}",
        profile_api(&xml)
    ))
}

async fn report(label: &str, pid: u32) {
    let query = async {
        let conn = if label == "system" {
            Connection::system().await
        } else {
            let addr = vbtd::session_address("/tmp/session_appmgr.env")
                .ok_or("missing_session_address")?;
            if !addr.starts_with("unix:") || addr.contains(';') {
                return Err("nonlocal_session");
            }
            vbtd::connect(&addr).await
        }
        .map_err(|_| "bus_unavailable")?;
        check(&conn, pid).await
    };
    match tokio::time::timeout(Duration::from_secs(8), query).await {
        Ok(Ok(result)) => println!("{label}={result}"),
        Ok(Err(reason)) => println!("{label}=unknown reason={reason}"),
        Err(_) => println!("{label}=unknown reason=timeout"),
    }
}

async fn vendor(pid: u32) {
    let query = async {
        let addr = vbtd::session_address("/tmp/session_appmgr.env")?;
        if !addr.starts_with("unix:") || addr.contains(';') {
            return None;
        }
        let conn = vbtd::connect(&addr).await.ok()?;
        let objs = vbtd::discover(&conn, pid).await;
        if objs.is_empty() {
            return None;
        }
        let has = |method| objs.iter().any(|obj| obj.has(method));
        Some(format!(
            "ListenSPP={} ConnectSPP={} SendData={} RegisterProfile={}",
            has("ListenSPP"),
            has("ConnectSPP"),
            has("SendData"),
            has("RegisterProfile")
        ))
    };
    match tokio::time::timeout(Duration::from_secs(8), query).await {
        Ok(Some(result)) => println!("vendor={result}"),
        _ => println!("vendor=unknown"),
    }
}

fn listener(table: &str) -> bool {
    table.lines().any(|line| {
        let mut fields = line.split_whitespace();
        fields.nth(1).is_some_and(|s| s.ends_with(":14A8")) && fields.nth(1) == Some("0A")
    })
}

fn receiver() {
    for proto in ["tcp", "tcp6"] {
        let result = std::fs::read_to_string(format!("/proc/net/{proto}"))
            .map(|table| listener(&table).to_string())
            .unwrap_or_else(|_| "unknown".into());
        println!("{proto}_5288_listening={result}");
    }
    let result = std::fs::read_to_string("/proc/net/unix")
        .map(|table| {
            table
                .lines()
                .any(|line| {
                    let fields: Vec<_> = line.split_whitespace().collect();
                    fields.get(3) == Some(&"00010000")
                        && fields.get(4) == Some(&"0001")
                        && fields.get(7) == Some(&"/run/iap2bt/aa_spp.sock")
                })
                .to_string()
        })
        .unwrap_or_else(|_| "unknown".into());
    println!("aa_spp_listening={result}");
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let Some(pid) = std::env::args().nth(1).and_then(|s| s.parse().ok()) else {
        std::process::exit(2);
    };
    receiver();
    tokio::join!(report("system", pid), report("session", pid), vendor(pid));
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_local_listeners() {
        assert!(listener("0: 00000000:14A8 00000000:0000 0A"));
        assert!(!listener("0: 00000000:14A8 00000000:0000 01"));
        assert!(!listener("0: 00000000:0000 00000000:14A8 0A"));
    }
    #[test]
    fn require_both_methods_on_standard_interface() {
        let xml = "<interface name='org.bluez.ProfileManager1'><method name='RegisterProfile'/><method name='UnregisterProfile'/></interface>";
        assert!(profile_api(xml));
        assert!(!profile_api(&xml.replace("UnregisterProfile", "ListenSPP")));
        assert!(!profile_api(
            &xml.replace("ProfileManager1", "Adapter.Adapter.v2_0")
        ));
        assert!(!profile_api(
            "<interface name='org.bluez.Adapter.Adapter.v2_0'><method name='ListenSPP'/></interface>"
        ));
    }
    #[test]
    fn only_query_controller_nodes() {
        assert!(adapter_child("hci0") && adapter_child("hci12"));
        for node in ["hci", "hci0/dev_00", "dev_ABC", "../hci0", "hci1extra"] {
            assert!(!adapter_child(node));
        }
    }
}
