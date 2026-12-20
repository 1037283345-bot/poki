use super::{Phone, ddi, devmode, install, pairing};
use crate::{Error, POKI_BUNDLE_ID, Reporter, Result};
use serde::Serialize;
use std::collections::HashMap;
use std::time::Duration;

#[derive(Debug, Serialize)]
pub struct Candidate {
    pub bundle_id: String,
    pub version: String,
    pub build: String,
    pub team: Option<String>,
    pub edition: &'static str,
    pub evidence: &'static str,
}

fn candidates(apps: HashMap<String, plist::Value>, selected: Option<&str>) -> Vec<Candidate> {
    let mut rows = Vec::new();
    for (id, value) in apps {
        if selected.is_some_and(|chosen| chosen != id) {
            continue;
        }
        let Some(info) = value.as_dictionary() else { continue };
        let field = |k: &str| info.get(k).and_then(plist::Value::as_string);
        if field("CFBundleIdentifier").is_some_and(|bundle| bundle != id)
            || field("CFBundlePackageType").is_some_and(|kind| kind != "APPL")
            || info.contains_key("NSExtension")
        {
            continue;
        }
        let marked = field("PokiProduct") == Some(POKI_BUNDLE_ID);
        let known = id == POKI_BUNDLE_ID || id.strip_prefix(POKI_BUNDLE_ID).is_some_and(|suffix| suffix.starts_with('.'));
        let lab = known && id.split('.').any(|part| part == "lab");
        let scheme = info.get("CFBundleURLTypes").and_then(plist::Value::as_array)
            .into_iter().flatten().any(|entry| {
                entry.as_dictionary().and_then(|d| d.get("CFBundleURLSchemes"))
                    .and_then(plist::Value::as_array)
                    .is_some_and(|schemes| schemes.iter().any(|v| v.as_string() == Some("poki")))
            });
        let app = install::installed_app(id, &value);
        let evidence = if marked {
            "marker"
        } else if known || scheme || field("CFBundleExecutable") == Some("Poki")
            || matches!(app.name.as_str(), "Poki" | "Poki Lab") {
            "hint"
        } else if selected.is_some() {
            "manual"
        } else {
            continue;
        };
        let edition = match (lab, marked, field("PokiEdition")) {
            (true, _, _) | (_, true, Some("lab")) => "lab",
            (false, true, Some("production")) => "production",
            _ => "unknown",
        };
        rows.push(Candidate { bundle_id: app.bundle_id, version: app.version, build: app.build, team: app.team, edition, evidence });
    }
    rows.sort_by(|a, b| a.bundle_id.cmp(&b.bundle_id));
    rows
}

fn select_usb(phones: Vec<Phone>, udid: Option<&str>) -> Result<Phone> {
    let mut matches = phones.into_iter().filter(|p| p.is_usb() && udid.is_none_or(|id| p.udid == id));
    match (matches.next(), matches.next()) {
        (Some(phone), None) => Ok(phone),
        (None, _) => Err(Error::NeedsPerson("Connect and unlock your iPhone using USB.".into())),
        _ => Err(Error::NeedsPerson("Choose one connected iPhone with --udid.".into())),
    }
}

pub async fn trusted_usb(udid: Option<&str>, reporter: &Reporter) -> Result<Phone> {
    let phone = select_usb(Phone::list().await?, udid)?;
    pairing::pair(&phone, reporter, Duration::from_secs(120)).await?;
    Ok(phone)
}

pub async fn discover(phone: &Phone, selected: Option<&str>) -> Result<Vec<Candidate>> {
    let ids = selected.map(|id| vec![id.to_owned()]);
    Ok(candidates(install::user_apps(phone, ids).await?, selected))
}

pub async fn prepare_device(phone: &Phone, bundle_id: &str, reporter: &Reporter) -> Result<Candidate> {
    if !phone.is_usb() || !pairing::verify(phone).await? {
        return Err(Error::NeedsPerson("Connect by USB and tap Trust on your iPhone.".into()));
    }
    prepare_steps(discover(phone, Some(bundle_id)), devmode::status(phone),
        ddi::mount(phone, reporter), ddi::mounted(phone)).await
}

async fn prepare_steps(
    inventory: impl Future<Output = Result<Vec<Candidate>>>,
    mode: impl Future<Output = Result<bool>>,
    mount: impl Future<Output = Result<()>>,
    verify: impl Future<Output = Result<bool>>,
) -> Result<Candidate> {
    let app = inventory.await?.pop()
        .ok_or_else(|| Error::NeedsPerson("The selected app was not found. Check the bundle ID and try again.".into()))?;
    if !mode.await? {
        return Err(Error::NeedsPerson("Turn on Developer Mode in Privacy & Security. Restart your iPhone and confirm before retrying.".into()));
    }
    mount.await?;
    if !verify.await? {
        return Err(Error::device("Could not verify the developer image. Reconnect and try again."));
    }
    Ok(app)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preparation_requires_an_existing_target_mode_and_verified_mount() {
        for (present, mode, mounted) in [(false, true, true), (true, false, true), (true, true, false), (true, true, true)] {
            let mut attempted = false;
            let result = prepare_steps(
                async {
                    let mut inventory = HashMap::new();
                    if present {
                        inventory.insert("renamed.app".into(), plist::Value::Dictionary(plist::Dictionary::new()));
                    }
                    Ok(candidates(inventory, Some("renamed.app")))
                },
                async { Ok(mode) },
                async { attempted = true; Ok(()) },
                async { Ok(mounted) },
            ).await;
            assert_eq!(attempted, present && mode);
            assert_eq!(result.is_ok(), present && mode && mounted);
        }
    }

    #[test]
    fn discovery_keeps_each_copy_and_never_substitutes_a_purchase_id_for_a_team() {
        let apps = plist::from_bytes(br#"<plist version="1.0"><dict>
            <key>custom.id</key><dict><key>PokiProduct</key><string>nz.zheha.poki</string><key>PokiEdition</key><string>production</string><key>ApplicationDSID</key><string>NOTATEAM</string></dict>
            <key>nz.zheha.poki.lab.T</key><dict><key>CFBundleName</key><string>Poki</string></dict>
            <key>nz.zheha.poki.T.lab</key><dict><key>PokiProduct</key><string>nz.zheha.poki</string><key>PokiEdition</key><string>production</string></dict>
            <key>other.id</key><dict><key>CFBundleDisplayName</key><string>Poki</string></dict>
            <key>renamed</key><dict><key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array><string>poki</string></array></dict></array></dict>
            <key>nz.zheha.poki.widgets</key><dict><key>CFBundlePackageType</key><string>XPC!</string></dict>
            <key>private.app</key><dict><key>Path</key><string>private-path</string></dict>
        </dict></plist>"#).unwrap();
        let rows = candidates(apps, None);
        assert_eq!(rows.iter().map(|r| (r.edition, r.evidence)).collect::<Vec<_>>(), [
            ("production", "marker"), ("lab", "marker"), ("lab", "hint"), ("unknown", "hint"), ("unknown", "hint")
        ]);
        assert_eq!(rows[0].team, None);
        assert!(!serde_json::to_string(&rows).unwrap().contains("private"));
    }

    #[test]
    fn manual_selection_requires_an_exact_installed_id() {
        let apps = HashMap::from([("renamed.app".into(), plist::Value::Dictionary(plist::Dictionary::new()))]);
        assert!(candidates(apps.clone(), Some("renamed")).is_empty());
        assert_eq!(candidates(apps, Some("renamed.app"))[0].evidence, "manual");
    }

    #[test]
    fn usb_selection_never_falls_back_to_a_network_or_another_phone() {
        let usb = |id: &str| Phone { udid: id.into(), link: super::super::Link::Usb, mux_id: Some(1) };
        let wifi = Phone::over_wifi("B", "127.0.0.1".parse().unwrap());
        assert!(select_usb(vec![usb("A"), wifi], Some("B")).is_err());
        assert!(select_usb(vec![usb("A"), usb("B")], None).is_err());
        assert_eq!(select_usb(vec![usb("A"), usb("B")], Some("B")).unwrap().udid, "B");
    }
}
