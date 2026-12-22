//! Optional bench transport for a standard system BlueZ and a ready AA receiver.
//! No vendor Bluetooth calls. BlueZ removes the profile on bus disconnect.
use std::{collections::HashMap, os::fd::OwnedFd, path::Path, time::Duration};
use tokio::{
    net::UnixStream,
    task::JoinHandle,
    time::{sleep, timeout},
};
use zbus::{
    Connection, ObjectPath, OwnedObjectPath, OwnedVariant, Variant,
    fdo::{self, DBusProxy},
    message::Header,
    names::BusName,
};

const PROFILE: &str = "/org/addiocable/AndroidAuto";
const UUID: &str = "4de17a00-52cb-11e6-bdf4-0800200c9a66";
const SOCKET: &str = "/run/iap2bt/aa_spp.sock";
const READY: &str = "/run/iap2bt/aa.ready";

struct Profile {
    owner: String,
    active: Option<(OwnedObjectPath, JoinHandle<()>)>,
    released: bool,
}

impl Profile {
    fn authorize(&self, sender: Option<&str>) -> fdo::Result<()> {
        if self.released || sender != Some(self.owner.as_str()) {
            return Err(fdo::Error::AccessDenied(
                "inactive or foreign profile".into(),
            ));
        }
        Ok(())
    }
    fn close(&mut self) {
        if let Some((_, task)) = self.active.take() {
            task.abort();
        }
    }
}

impl Drop for Profile {
    fn drop(&mut self) {
        self.close();
    }
}

async fn relay(fd: OwnedFd, path: &Path) -> std::io::Result<JoinHandle<()>> {
    let stream = std::os::unix::net::UnixStream::from(fd);
    stream.set_nonblocking(true)?;
    let mut phone = UnixStream::from_std(stream)?;
    let mut receiver = timeout(Duration::from_secs(2), UnixStream::connect(path)).await??;
    Ok(tokio::spawn(async move {
        // Close both ends on either EOF, including an abandoned handshake.
        let (mut pr, mut pw) = phone.split();
        let (mut rr, mut rw) = receiver.split();
        tokio::select! {
            _ = tokio::io::copy(&mut pr, &mut rw) => (),
            _ = tokio::io::copy(&mut rr, &mut pw) => (),
            _ = sleep(Duration::from_secs(45)) => (),
        }
    }))
}

#[zbus::interface(name = "org.bluez.Profile1")]
impl Profile {
    async fn new_connection(
        &mut self,
        #[zbus(header)] header: Header<'_>,
        device: OwnedObjectPath,
        fd: zbus::OwnedFd,
        _properties: HashMap<String, OwnedVariant>,
    ) -> fdo::Result<()> {
        self.authorize(header.sender().map(|s| s.as_str()))?;
        if self
            .active
            .as_ref()
            .is_some_and(|(_, task)| !task.is_finished())
        {
            return Err(fdo::Error::Failed("profile busy".into()));
        }
        if !Path::new(READY).is_file() {
            return Err(fdo::Error::Failed("receiver unavailable".into()));
        }
        let task = relay(fd.into(), Path::new(SOCKET))
            .await
            .map_err(|_| fdo::Error::Failed("receiver connect failed".into()))?;
        self.active = Some((device, task));
        Ok(())
    }

    fn request_disconnection(
        &mut self,
        #[zbus(header)] header: Header<'_>,
        device: OwnedObjectPath,
    ) -> fdo::Result<()> {
        self.authorize(header.sender().map(|s| s.as_str()))?;
        if self
            .active
            .as_ref()
            .is_some_and(|(path, _)| path == &device)
        {
            self.close();
        }
        Ok(())
    }

    fn release(&mut self, #[zbus(header)] header: Header<'_>) -> fdo::Result<()> {
        self.authorize(header.sender().map(|s| s.as_str()))?;
        self.released = true;
        self.close();
        Ok(())
    }
}

type Error = Box<dyn std::error::Error>;

async fn register(conn: &Connection) -> Result<String, Error> {
    let bus = DBusProxy::new(conn).await?;
    let owner = bus
        .get_name_owner(BusName::try_from("org.bluez")?)
        .await?
        .to_string();
    let profile = Profile {
        owner: owner.clone(),
        active: None,
        released: false,
    };
    conn.object_server().at(PROFILE, profile).await?;
    let options = HashMap::from([
        ("Role", Variant::from("server")),
        ("Name", Variant::from("Android Auto")),
        ("RequireAuthentication", Variant::from(true)),
        ("RequireAuthorization", Variant::from(true)),
    ]);
    conn.call_method(
        Some(owner.as_str()),
        "/org/bluez",
        Some("org.bluez.ProfileManager1"),
        "RegisterProfile",
        &(ObjectPath::try_from(PROFILE)?, UUID, options),
    )
    .await?;
    Ok(owner)
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Error> {
    if !Path::new(READY).is_file() || !Path::new(SOCKET).exists() {
        return Err("AA receiver unavailable".into());
    }
    let conn = timeout(Duration::from_secs(5), Connection::system()).await??;
    let owner = timeout(Duration::from_secs(5), register(&conn)).await??;
    let bus = DBusProxy::new(&conn).await?;
    let profile = conn
        .object_server()
        .interface::<_, Profile>(PROFILE)
        .await?;
    println!("BlueZ AA profile registered");
    loop {
        sleep(Duration::from_secs(1)).await;
        if profile.get().await.released
            || !Path::new(READY).is_file()
            || !Path::new(SOCKET).exists()
            || timeout(
                Duration::from_secs(3),
                bus.get_name_owner(BusName::try_from("org.bluez")?),
            )
            .await??
            .as_str()
                != owner
        {
            return Err("profile or receiver lost".into());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::UnixListener,
    };
    #[test]
    fn only_current_owner_can_call() {
        let mut p = Profile {
            owner: ":1.5".into(),
            active: None,
            released: false,
        };
        assert!(p.authorize(None).is_err());
        assert!(p.authorize(Some(":1.6")).is_err());
        assert!(p.authorize(Some(":1.5")).is_ok());
        p.released = true;
        assert!(p.authorize(Some(":1.5")).is_err());
    }
    #[tokio::test]
    async fn two_way_and_disconnect() {
        let path = std::env::temp_dir().join(format!("aa-{}.sock", std::process::id()));
        let server = UnixListener::bind(&path).unwrap();
        let (mut phone, socket) = UnixStream::pair().unwrap();
        let task = relay(socket.into_std().unwrap().into(), &path)
            .await
            .unwrap();
        std::fs::remove_file(path).unwrap();
        timeout(Duration::from_secs(2), async {
            let (mut receiver, _) = server.accept().await.unwrap();
            let mut buf = [0; 4];
            phone.write_all(b"ping").await.unwrap();
            receiver.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"ping");
            receiver.write_all(b"pong").await.unwrap();
            phone.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"pong");
            drop(phone);
            task.await.unwrap();
            assert_eq!(receiver.read(&mut buf).await.unwrap(), 0);
        })
        .await
        .unwrap();
    }

    // This test must have a private bus and isolated /run. The VM creates both.
    struct Manager;

    #[zbus::interface(name = "org.bluez.ProfileManager1")]
    impl Manager {
        fn register_profile(
            &self,
            path: OwnedObjectPath,
            uuid: String,
            options: HashMap<String, OwnedVariant>,
        ) -> fdo::Result<()> {
            assert_eq!(path.as_str(), PROFILE);
            assert_eq!(uuid, UUID);
            for name in ["RequireAuthentication", "RequireAuthorization"] {
                assert!(bool::try_from(options.get(name).unwrap().clone()).unwrap());
            }
            Ok(())
        }
    }

    #[tokio::test]
    #[ignore = "needs an isolated VM with a private test bus and empty /run/iap2bt"]
    async fn private_bus_handoff() {
        let address = "unix:path=/run/addio-test-bus";
        let manager = zbus::connection::Builder::address(address)
            .serve_at("/org/bluez", Manager)
            .name("org.bluez")
            .build()
            .await
            .unwrap();
        let client = zbus::connection::Builder::address(address)
            .build()
            .await
            .unwrap();
        let dest = client.unique_name().unwrap().as_str();
        let iface = Some("org.bluez.Profile1");
        std::fs::create_dir("/run/iap2bt").unwrap();
        let listener = UnixListener::bind(SOCKET).unwrap();
        std::fs::write(READY, "ready").unwrap();
        timeout(Duration::from_secs(5), async {
            assert_eq!(
                register(&client).await.unwrap(),
                manager.unique_name().unwrap().as_str()
            );
            let (mut phone, socket) = UnixStream::pair().unwrap();
            let device = ObjectPath::try_from("/org/bluez/hci0/dev_test").unwrap();
            let fd = zbus::OwnedFd::from(OwnedFd::from(socket.into_std().unwrap()));
            let body = (device.clone(), fd, HashMap::<String, OwnedVariant>::new());
            assert!(
                client
                    .call_method(Some(dest), PROFILE, iface, "NewConnection", &body)
                    .await
                    .is_err()
            );
            manager
                .call_method(Some(dest), PROFILE, iface, "NewConnection", &body)
                .await
                .unwrap();
            let (mut receiver, _) = listener.accept().await.unwrap();
            assert!(
                manager
                    .call_method(Some(dest), PROFILE, iface, "NewConnection", &body)
                    .await
                    .is_err()
            );
            phone.write_all(b"hello").await.unwrap();
            let mut buf = [0; 5];
            receiver.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"hello");
            receiver.write_all(b"world").await.unwrap();
            phone.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"world");
            manager
                .call_method(
                    Some(dest),
                    PROFILE,
                    iface,
                    "RequestDisconnection",
                    &(device,),
                )
                .await
                .unwrap();
            assert_eq!(receiver.read(&mut buf).await.unwrap(), 0);
            manager
                .call_method(Some(dest), PROFILE, iface, "Release", &())
                .await
                .unwrap();
            assert!(
                manager
                    .call_method(Some(dest), PROFILE, iface, "NewConnection", &body)
                    .await
                    .is_err()
            );
        })
        .await
        .unwrap();
        std::fs::remove_file(READY).unwrap();
        std::fs::remove_file(SOCKET).unwrap();
        std::fs::remove_dir("/run/iap2bt").unwrap();
    }
}
