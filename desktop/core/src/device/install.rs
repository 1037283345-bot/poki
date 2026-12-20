//! Installing the signed IPA: profiles through misagent, the app through installation_proxy.
use super::Phone;
use crate::{Error, Reporter, Result};
use idevice::{IdeviceService, installation_proxy::InstallationProxyClient, misagent::MisagentClient, utils::installation};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstalledApp {
    pub bundle_id: String,
    pub name: String,
    pub version: String,
    pub build: String,
    /// Team from installation metadata, falling back to the application identifier prefix.
    pub team: Option<String>,
    pub path: Option<String>,
}

/// Installs every profile the signer produced. A profile that is already there is replaced.
pub async fn install_profiles(phone: &Phone, profiles: &[Vec<u8>], reporter: &Reporter) -> Result<()> {
    if profiles.is_empty() {
        return Ok(());
    }
    reporter.step("profiles", "Installing the provisioning profiles");
    tracing::info!(count = profiles.len(), "installing provisioning profiles");
    let provider = phone.provider()?;
    let mut misagent = within(30, "connecting to the iPhone's profile service", MisagentClient::connect(&*provider)).await??;
    for (i, p) in profiles.iter().enumerate() {
        within(60, "installing a provisioning profile", misagent.install(p.clone()))
            .await?
            .map_err(|e| Error::device(format!("The iPhone refused a provisioning profile: {e}. On a free team the phone must be registered on the Apple ID; sign in again.")))?;
        tracing::info!(profile = i + 1, "profile installed");
        reporter.part("profiles", (i + 1) as f64 / profiles.len() as f64, None);
    }
    reporter.done("profiles", None);
    Ok(())
}

/// Installs or upgrades the IPA at `ipa`. An upgrade keeps the app's data; iOS treats an install
/// of a bundle id that is already there as an upgrade too, when the team matches.
pub async fn install_ipa(phone: &Phone, ipa: &Path, upgrade: bool, reporter: &Reporter) -> Result<()> {
    reporter.step("install", if upgrade { "Updating Poki on the iPhone" } else { "Installing Poki on the iPhone" });
    let size = std::fs::metadata(ipa).map(|m| m.len()).unwrap_or(0);
    tracing::info!(upgrade, bytes = size, ipa = %ipa.display(), "uploading and installing the app");
    let provider = phone.provider()?;
    let r = reporter.clone();
    let cb = move |(percent, _): (u64, ())| {
        let r = r.clone();
        async move {
            tracing::info!(percent, "install progress");
            r.part("install", percent as f64 / 100.0, None)
        }
    };
    // iOS reports progress while it installs; ten minutes covers a slow cable and a big app.
    let work = async {
        if upgrade {
            installation::upgrade_package_with_callback(&*provider, ipa, None, cb, ()).await
        } else {
            installation::install_package_with_callback(&*provider, ipa, None, cb, ()).await
        }
    };
    let result = within(600, "installing Poki (unlock the iPhone, check it for a prompt, then try again)", work).await?;
    tracing::info!(ok = result.is_ok(), "install finished");
    result.map_err(install_error)?;
    reporter.done("install", None);
    Ok(())
}

fn install_error(e: idevice::IdeviceError) -> Error {
    match e {
        idevice::IdeviceError::InstallationProxy(idevice::services::installation_proxy::InstallationProxyError::OperationFailed(ref text)) if text.contains("ApplicationVerificationFailed") => Error::device(
            "The iPhone did not accept the app's signature. Make sure this iPhone is registered on the Apple ID's team and Developer Mode is on, then try again.",
        ),
        idevice::IdeviceError::InstallationProxy(idevice::services::installation_proxy::InstallationProxyError::OperationFailed(ref text)) if text.contains("MismatchedApplicationIdentifierEntitlement") => Error::device(
            "The installed Poki has a different application signing identity. Keep Poki installed to preserve its data, and update it using the original signing identity on the original computer.",
        ),
        other => Error::device(format!("Install failed: {other}")),
    }
}

/// Runs `fut`, or fails with a readable error after `secs` seconds.
async fn within<T>(secs: u64, what: &str, fut: impl std::future::Future<Output = T>) -> Result<T> {
    match tokio::time::timeout(std::time::Duration::from_secs(secs), fut).await {
        Ok(v) => Ok(v),
        Err(_) => {
            tracing::warn!(secs, what, "timed out");
            Err(Error::device(format!("The iPhone stopped answering while {what}. Unplug it, plug it in again and unlock it, then try again.")))
        }
    }
}

pub async fn uninstall(phone: &Phone, bundle_id: &str) -> Result<()> {
    let provider = phone.provider()?;
    let mut ip = InstallationProxyClient::connect(&*provider).await?;
    ip.uninstall(bundle_id, None).await?;
    Ok(())
}

/// The user apps on the phone whose bundle id starts with `prefix` (Poki under any team).
pub async fn find_apps(phone: &Phone, prefix: &str) -> Result<Vec<InstalledApp>> {
    let apps = user_apps(phone, None).await?;
    let mut out = Vec::new();
    for (id, v) in apps {
        if id.starts_with(prefix) {
            out.push(installed_app(id, &v));
        }
    }
    out.sort_by(|a, b| a.bundle_id.cmp(&b.bundle_id));
    Ok(out)
}

pub(super) async fn user_apps(phone: &Phone, ids: Option<Vec<String>>) -> Result<std::collections::HashMap<String, plist::Value>> {
    let provider = phone.provider()?;
    let mut ip = within(30, "listing apps", InstallationProxyClient::connect(&*provider)).await??;
    Ok(within(60, "listing apps", ip.get_apps(Some("User"), ids)).await??)
}

pub(super) fn installed_app(id: String, v: &plist::Value) -> InstalledApp {
    let s = |k: &str| v.as_dictionary()?.get(k)?.as_string().map(str::to_owned);
    let entitlements = v.as_dictionary().and_then(|info| info.get("Entitlements")).and_then(plist::Value::as_dictionary);
    let signed = |key: &str| entitlements?.get(key)?.as_string();
    let signed_team = signed("com.apple.developer.team-identifier").filter(|team| !team.is_empty());
    let reported_team = s("TeamIdentifier").filter(|team| !team.is_empty());
    let team = match (signed_team, reported_team.as_deref()) {
        (Some(signed), Some(reported)) if signed != reported => None,
        (Some(team), _) | (_, Some(team)) => Some(team.to_owned()),
        (None, None) => (|| {
            let (prefix, bundle) = signed("application-identifier")?.split_once('.')?;
            (bundle == id && !prefix.is_empty() && prefix.bytes().all(|b| b.is_ascii_alphanumeric())).then(|| prefix.to_owned())
        })(),
    };
    InstalledApp {
        bundle_id: id,
        name: s("CFBundleDisplayName").or_else(|| s("CFBundleName")).unwrap_or_default(),
        version: s("CFBundleShortVersionString").unwrap_or_default(),
        build: s("CFBundleVersion").unwrap_or_default(),
        team,
        path: s("Path"),
    }
}

const RENEWAL_UNVERIFIED: &str = "The iPhone did not report enough signing information to renew Poki safely. Keep the app installed and use the original signing setup.";

fn renewal_path(record: &crate::keeper::Record, value: &plist::Value) -> Result<String> {
    let mismatch = || Error::UpdateCheck(crate::setup::RENEWAL_MISMATCH);
    let unverified = || Error::UpdateCheck(RENEWAL_UNVERIFIED);
    let info = value.as_dictionary().ok_or_else(mismatch)?;
    let app = installed_app(record.bundle_id.clone(), value);
    let team = record.team_id.as_str();
    let other_team = |v: &plist::Value| v.as_string().is_none_or(|reported| !reported.is_empty() && reported != team);
    if team.is_empty() || !team.bytes().all(|b| b.is_ascii_alphanumeric())
        || record.bundle_id != crate::sign::team_bundle_id(crate::POKI_BUNDLE_ID, team)
        || record.app_group != crate::sign::team_app_group(team)
        || info.get("TeamIdentifier").is_some_and(other_team)
        || app.version.is_empty() || app.version != record.version
        || app.build.is_empty() || app.build != record.build
        || info.get("CFBundleIdentifier").and_then(plist::Value::as_string) != Some(record.bundle_id.as_str())
        || info.get("PokiProduct").is_some_and(|v| v.as_string() != Some(crate::POKI_BUNDLE_ID))
        || info.get("PokiEdition").is_some_and(|v| v.as_string() != Some("production"))
    {
        return Err(mismatch());
    }
    let entitlements = info.get("Entitlements").and_then(plist::Value::as_dictionary).ok_or_else(unverified)?;
    if entitlements.get("com.apple.developer.team-identifier").is_some_and(|v| v.as_string() != Some(team)) {
        return Err(mismatch());
    }
    let application_id = entitlements.get("application-identifier").and_then(plist::Value::as_string)
        .filter(|id| !id.is_empty()).ok_or_else(unverified)?;
    if application_id != format!("{team}.{}", record.bundle_id) {
        return Err(mismatch());
    }
    let groups = entitlements.get("com.apple.security.application-groups").and_then(plist::Value::as_array).ok_or_else(unverified)?;
    if !groups.iter().any(|v| v.as_string() == Some(record.app_group.as_str())) {
        return Err(mismatch());
    }
    app.path.filter(|path| path.starts_with('/') && path.ends_with(".app")).ok_or_else(mismatch)
}

pub(crate) async fn renewal_target(phone: &Phone, record: &crate::keeper::Record) -> Result<String> {
    let apps = user_apps(phone, Some(vec![record.bundle_id.clone()])).await?;
    let app = apps.get(&record.bundle_id).ok_or(Error::UpdateCheck(crate::setup::RENEWAL_MISMATCH))?;
    renewal_path(record, app)
}

#[cfg(test)]
mod tests {
    fn renewal_fixture() -> (crate::keeper::Record, plist::Value) {
        let record: crate::keeper::Record = serde_json::from_value(serde_json::json!({
            "udid": "fixture", "phone_name": "Fixture", "ios": "27.0", "apple_id": "",
            "team_id": "TEAM", "team_name": "Fixture", "team_is_free": true,
            "bundle_id": "nz.zheha.poki.TEAM", "app_group": "group.nz.zheha.poki.TEAM",
            "version": "1.0.0", "build": "10", "release_tag": "fixture", "signed_at": 0,
            "profile_expires_at": 0, "pairing_handed_off": false
        })).unwrap();
        let value: plist::Value = plist::from_bytes(br#"<plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>nz.zheha.poki.TEAM</string>
            <key>TeamIdentifier</key><string>TEAM</string>
            <key>ApplicationDSID</key><string>TEAM</string>
            <key>CFBundleShortVersionString</key><string>1.0.0</string>
            <key>CFBundleVersion</key><string>10</string>
            <key>Path</key><string>/app/Poki.app</string>
            <key>Entitlements</key><dict>
                <key>application-identifier</key><string>TEAM.nz.zheha.poki.TEAM</string>
                <key>com.apple.security.application-groups</key><array><string>group.nz.zheha.poki.TEAM</string></array>
            </dict>
        </dict></plist>"#).unwrap();
        (record, value)
    }

    #[test]
    fn renewal_requires_the_original_app_team_group_and_build() {
        let (record, value) = renewal_fixture();
        assert_eq!(super::renewal_path(&record, &value).unwrap(), "/app/Poki.app");
        for (signed_team, accepted) in [("TEAM", true), ("OTHER", false)] {
            let mut changed = value.clone();
            let entitlements = changed.as_dictionary_mut().unwrap().get_mut("Entitlements").unwrap().as_dictionary_mut().unwrap();
            entitlements.insert("com.apple.developer.team-identifier".into(), signed_team.into());
            assert_eq!(super::renewal_path(&record, &changed).is_ok(), accepted, "{signed_team}");
        }
        for key in ["CFBundleIdentifier", "CFBundleVersion", "Entitlements", "Path"] {
            let mut changed = value.clone();
            changed.as_dictionary_mut().unwrap().remove(key);
            assert!(super::renewal_path(&record, &changed).is_err(), "{key}");
        }
        for (key, new) in [("PokiEdition", "lab"), ("TeamIdentifier", "OTHER"), ("CFBundleVersion", "11"), ("CFBundleIdentifier", "nz.zheha.poki.TEAM.lab")] {
            let mut changed = value.clone();
            changed.as_dictionary_mut().unwrap().insert(key.into(), new.into());
            assert!(super::renewal_path(&record, &changed).is_err(), "{key}");
        }
        for key in ["application-identifier", "com.apple.security.application-groups"] {
            let mut changed = value.clone();
            changed.as_dictionary_mut().unwrap().get_mut("Entitlements").unwrap().as_dictionary_mut().unwrap().remove(key);
            assert!(super::renewal_path(&record, &changed).is_err(), "{key}");
        }
    }

    #[test]
    fn missing_reported_team_uses_matching_signed_identity() {
        let (record, mut value) = renewal_fixture();
        value.as_dictionary_mut().unwrap().remove("TeamIdentifier");
        let check = |value: &plist::Value| {
            assert_eq!(super::installed_app(record.bundle_id.clone(), value).team.as_deref(), Some("TEAM"));
            assert_eq!(super::renewal_path(&record, value).unwrap(), "/app/Poki.app");
        };
        check(&value);
        value.as_dictionary_mut().unwrap().insert("TeamIdentifier".into(), "".into());
        check(&value);
        let entitlements = value.as_dictionary_mut().unwrap().get_mut("Entitlements").unwrap().as_dictionary_mut().unwrap();
        entitlements.insert("com.apple.developer.team-identifier".into(), "TEAM".into());
        check(&value);
        value.as_dictionary_mut().unwrap().insert("TeamIdentifier".into(), "OTHER".into());
        assert!(super::installed_app(record.bundle_id.clone(), &value).team.is_none());
        assert!(matches!(super::renewal_path(&record, &value), Err(crate::Error::UpdateCheck(crate::setup::RENEWAL_MISMATCH))));
        let info = value.as_dictionary_mut().unwrap();
        info.remove("TeamIdentifier");
        info.get_mut("Entitlements").unwrap().as_dictionary_mut().unwrap()
            .insert("com.apple.developer.team-identifier".into(), "OTHER".into());
        assert_eq!(super::installed_app(record.bundle_id.clone(), &value).team.as_deref(), Some("OTHER"));
        assert!(matches!(super::renewal_path(&record, &value), Err(crate::Error::UpdateCheck(crate::setup::RENEWAL_MISMATCH))));
    }

    #[test]
    fn missing_reported_team_does_not_allow_another_or_unverified_signer() {
        let (record, mut value) = renewal_fixture();
        let info = value.as_dictionary_mut().unwrap();
        info.remove("TeamIdentifier");
        info.insert("SignerIdentity".into(), "Apple Development".into());
        let signed = |value: &mut plist::Value, id: &str| {
            value.as_dictionary_mut().unwrap().get_mut("Entitlements").unwrap().as_dictionary_mut().unwrap()
                .insert("application-identifier".into(), id.into());
        };
        signed(&mut value, "OTHER.nz.zheha.poki.TEAM");
        assert_eq!(super::installed_app(record.bundle_id.clone(), &value).team.as_deref(), Some("OTHER"));
        assert!(matches!(super::renewal_path(&record, &value), Err(crate::Error::UpdateCheck(crate::setup::RENEWAL_MISMATCH))));
        signed(&mut value, "TEAM.other.bundle");
        assert!(super::installed_app(record.bundle_id.clone(), &value).team.is_none());
        assert!(super::renewal_path(&record, &value).is_err());
        value.as_dictionary_mut().unwrap().remove("Entitlements");
        assert!(super::installed_app(record.bundle_id.clone(), &value).team.is_none());
        assert!(matches!(super::renewal_path(&record, &value), Err(crate::Error::UpdateCheck(super::RENEWAL_UNVERIFIED))));
    }

    #[test]
    fn identity_mismatch_keeps_the_existing_app_and_its_data() {
        let failure = idevice::IdeviceError::InstallationProxy(
            idevice::services::installation_proxy::InstallationProxyError::OperationFailed(
                "MismatchedApplicationIdentifierEntitlement".into(),
            ),
        );
        let message = super::install_error(failure).to_string();
        assert!(message.contains("Keep Poki installed"), "{message}");
        assert!(message.contains("original signing identity"), "{message}");
        assert!(!message.contains("Delete it"), "{message}");
    }
}
