use anyhow::{Context, Result};

use ipatool_core::account_store::AccountStore;
use ipatool_core::api;
use ipatool_core::client::AppleClient;
use ipatool_core::model::{Account, AccountId, Platform};

use super::{
    RegionOrAccountHintError, accept_terms_with_confirmation, is_empty_song_list_error,
    maybe_emit_cross_region_hint, reauth_or_fail, resolve_app_id_or_purchased,
    version_not_found_error,
};
use crate::output::{self, OutputFormat};

const MAX_VERSION_ATTEMPTS: u32 = 3;

#[allow(clippy::too_many_arguments)]
pub async fn list(
    client: &AppleClient,
    store: &AccountStore,
    account_id: &AccountId,
    app_id: Option<i64>,
    bundle_identifier: Option<&str>,
    platform: Platform,
    account: &Account,
    accept_terms: bool,
    non_interactive: bool,
    explicit_account: bool,
    format: OutputFormat,
) -> Result<()> {
    list_inner(
        client,
        store,
        account_id,
        app_id,
        bundle_identifier,
        platform,
        account,
        accept_terms,
        non_interactive,
        format,
    )
    .await
    .inspect_err(|err| maybe_emit_cross_region_hint(err, store, account_id, explicit_account))
}

#[allow(clippy::too_many_arguments)]
async fn list_inner(
    client: &AppleClient,
    store: &AccountStore,
    account_id: &AccountId,
    app_id: Option<i64>,
    bundle_identifier: Option<&str>,
    platform: Platform,
    account: &Account,
    accept_terms: bool,
    non_interactive: bool,
    format: OutputFormat,
) -> Result<()> {
    let mut account = account.clone();
    let resolved_app_id = resolve_app_id_or_purchased(
        client,
        store,
        account_id,
        app_id,
        bundle_identifier,
        platform,
        &mut account,
        "either --app-id or --bundle-identifier is required",
        false,
    )
    .await?;
    let mut reauth_attempts = 0u32;
    let mut terms_reauthed = false;
    let mut terms_accepted = false;

    let result = loop {
        match api::versions::list_versions_for_platform(client, resolved_app_id, &account, platform)
            .await
        {
            Ok(versions) => break versions,
            Err(e) if e.is_terms_acceptance_required() => {
                accept_terms_with_confirmation(
                    client,
                    store,
                    account_id,
                    &mut account,
                    accept_terms,
                    non_interactive,
                    &mut terms_reauthed,
                    &mut terms_accepted,
                )
                .await?;
            }
            Err(e) if e.is_license_not_found() => {
                return Err(license_not_found_error(bundle_identifier, platform));
            }
            Err(e) if e.is_token_expired() && reauth_attempts + 1 < MAX_VERSION_ATTEMPTS => {
                reauth_attempts += 1;
                eprintln!("Token expired, re-authenticating (attempt {reauth_attempts})...");
                account = reauth_or_fail(client, store, account_id, &account).await?;
            }
            Err(e) if e.is_token_expired() => {
                return Err(e).context("failed to list versions after retries");
            }
            Err(e) => return Err(e).context("failed to list versions"),
        }
    };

    match format {
        OutputFormat::Text => {
            eprintln!(
                "Versions for app {} ({}):",
                result.app_id,
                platform.display_name()
            );
            for v in &result.versions {
                let latest = result.latest_external_version_id.as_deref()
                    == Some(v.external_version_id.as_str());
                match (v.version_string.as_deref(), latest) {
                    (Some(ver), true) => {
                        println!("  {} (version: {}, latest)", v.external_version_id, ver)
                    }
                    (Some(ver), false) => {
                        println!("  {} (version: {})", v.external_version_id, ver)
                    }
                    (None, true) => println!("  {} (latest)", v.external_version_id),
                    (None, false) => println!("  {}", v.external_version_id),
                }
            }
            if result.versions.is_empty() {
                eprintln!("  (no versions found)");
            }
        }
        OutputFormat::Json => output::print_json(&result),
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub async fn meta(
    client: &AppleClient,
    store: &AccountStore,
    account_id: &AccountId,
    app_id: Option<i64>,
    bundle_identifier: Option<&str>,
    version_id: &str,
    platform: Platform,
    account: &Account,
    accept_terms: bool,
    non_interactive: bool,
    explicit_account: bool,
    format: OutputFormat,
) -> Result<()> {
    meta_inner(
        client,
        store,
        account_id,
        app_id,
        bundle_identifier,
        version_id,
        platform,
        account,
        accept_terms,
        non_interactive,
        format,
    )
    .await
    .inspect_err(|err| maybe_emit_cross_region_hint(err, store, account_id, explicit_account))
}

#[allow(clippy::too_many_arguments)]
async fn meta_inner(
    client: &AppleClient,
    store: &AccountStore,
    account_id: &AccountId,
    app_id: Option<i64>,
    bundle_identifier: Option<&str>,
    version_id: &str,
    platform: Platform,
    account: &Account,
    accept_terms: bool,
    non_interactive: bool,
    format: OutputFormat,
) -> Result<()> {
    let mut account = account.clone();
    let resolved_app_id = resolve_app_id_or_purchased(
        client,
        store,
        account_id,
        app_id,
        bundle_identifier,
        platform,
        &mut account,
        "either --app-id or --bundle-identifier is required",
        false,
    )
    .await?;

    let mut reauth_attempts = 0u32;
    let mut terms_reauthed = false;
    let mut terms_accepted = false;

    let result = loop {
        match api::versions::get_version_metadata_for_platform(
            client,
            resolved_app_id,
            &account,
            version_id,
            platform,
        )
        .await
        {
            Ok(metadata) => break metadata,
            Err(e) if e.is_terms_acceptance_required() => {
                accept_terms_with_confirmation(
                    client,
                    store,
                    account_id,
                    &mut account,
                    accept_terms,
                    non_interactive,
                    &mut terms_reauthed,
                    &mut terms_accepted,
                )
                .await?;
            }
            Err(e) if e.is_license_not_found() => {
                return Err(license_not_found_error(bundle_identifier, platform));
            }
            Err(e) if is_empty_song_list_error(&e) => {
                return Err(version_not_found_error(
                    version_id,
                    resolved_app_id,
                    bundle_identifier,
                ));
            }
            Err(e) if e.is_token_expired() && reauth_attempts + 1 < MAX_VERSION_ATTEMPTS => {
                reauth_attempts += 1;
                eprintln!("Token expired, re-authenticating (attempt {reauth_attempts})...");
                account = reauth_or_fail(client, store, account_id, &account).await?;
            }
            Err(e) if e.is_token_expired() => {
                return Err(e).context("failed to get version metadata after retries");
            }
            Err(e) => return Err(e).context("failed to get version metadata"),
        }
    };

    match format {
        OutputFormat::Text => {
            if let Some(ref v) = result.bundle_short_version {
                println!("Version:       {v}");
            }
            if let Some(ref v) = result.bundle_version {
                println!("Build:         {v}");
            }
            if let Some(ref v) = result.release_date {
                println!("Release Date:  {v}");
            }
        }
        OutputFormat::Json => output::print_json(&result),
    }

    Ok(())
}

fn license_not_found_error(bundle_identifier: Option<&str>, platform: Platform) -> anyhow::Error {
    let plat_flag = if platform == Platform::IPhone {
        String::new()
    } else {
        format!(" --platform {platform}")
    };
    let msg = match bundle_identifier {
        Some(bid) => format!(
            "license not found for {bid}; run `ipatool purchase -b {bid}{plat_flag}` first, then retry"
        ),
        None => format!(
            "license not found; run `ipatool purchase -b <bundle-id>{plat_flag}` first, then retry"
        ),
    };
    RegionOrAccountHintError(msg).into()
}
