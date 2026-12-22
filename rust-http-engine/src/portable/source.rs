use super::*;

// Fragments are not sent by HTTP and can hold browser-only credentials.
pub(super) fn http_source(source: &str) -> Option<(&str, reqwest::Url)> {
    let raw = source.split('#').next()?;
    if raw.len() > 32 * 1024 || raw.contains('\\') || raw.chars().any(char::is_control) {
        return None;
    }
    let url = reqwest::Url::parse(raw).ok()?;
    (matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then_some((raw, url))
}

enum Policy {
    Public,
    Confirm,
    Private,
}

fn classify(url: &reqwest::Url) -> Policy {
    let mut mode = Policy::Public;
    for (key, value) in url.query_pairs() {
        let key = key.to_ascii_lowercase().replace(['-', '_'], "");
        match key.as_str() {
            "password" | "passwd" | "pwd" | "apikey" | "secret" | "clientsecret"
            | "accesstoken" | "refreshtoken" | "idtoken" | "authorization" | "cookie"
            | "session" | "sessionid" | "jsessionid" | "phpsessid" => return Policy::Private,
            // Common file selectors, including APK distribution and model revisions.
            "revision" | "filepath" | "download" | "filename" | "id" | "fileid" | "name"
            | "version" | "versioncode" | "versionname" | "v" | "ver" | "platform" | "arch"
            | "os" | "lang" | "channel" | "package" | "packagename" | "appid" | "type"
            | "format" | "mirror" | "size" | "file" | "model" | "attachment"
                if !value.contains(['?', '&', '=']) => {}
            // A signature or an unfamiliar field may grant temporary access.
            _ => mode = Policy::Confirm,
        }
    }
    mode
}

pub(super) fn export(source: &str, include: bool) -> Option<&str> {
    let (raw, url) = http_source(source)?;
    match classify(&url) {
        Policy::Public => Some(raw),
        Policy::Confirm if include => Some(raw),
        _ => None,
    }
}

pub(crate) fn policy(t: &Task) -> Result<Value, String> {
    if !eligible(t) {
        return Err("仅支持已暂停或失败、有分段进度的普通 HTTP 下载".into());
    }
    let url = http_source(&t.source).map(|(_, url)| url);
    let mode = match url.as_ref().map(classify) {
        Some(Policy::Public) => "public",
        Some(Policy::Confirm) => "confirm",
        _ => "private",
    };
    Ok(
        json!({"mode": mode, "generation": t.generation, "host": url.as_ref().and_then(|u| u.host_str())}),
    )
}

// Older files may have had the complete URL removed. Never guess from a
// filename alone or change the on-disk manifest before adopt() rechecks it.
pub(crate) fn find(path: &Path, tasks: &HashMap<String, Shared>) -> Result<Value, String> {
    let m = inspect(path)?;
    if !m["source"].is_null() {
        return Ok(Value::Null);
    }
    let hashes: integrity::Checksums = match m.get("checksums") {
        Some(v) => serde_json::from_value(v.clone()).map_err(|_| BAD)?,
        None => Default::default(),
    };
    let mut found: Option<String> = None;
    for item in tasks.values() {
        let t = item.lock().map_err(|e| e.to_string())?;
        if !resume::direct(&t)
            || t.source_conflict
            || m["total"] != t.total
            || m["name"] != t.filename
        {
            continue;
        }
        let same = match (m["sha256"].as_str(), t.expected_sha256.as_deref()) {
            (Some(a), Some(b)) => a.eq_ignore_ascii_case(b),
            _ => !hashes.is_empty() && m["completed"] == t.completed && t.checksums == hashes,
        };
        if !same {
            continue;
        }
        let Some(url) = export(&t.source, true) else {
            continue;
        };
        if found.as_deref().is_some_and(|old| old != url) {
            return Ok(Value::Null);
        }
        found = Some(url.to_owned());
    }
    Ok(json!(found))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserve_original_encoding_and_drop_non_http_fragment() {
        let raw = "https://example.test/file?FilePath=a%2Fb&Revision=main&id=12&id=35";
        let source = format!("{raw}#access_token=secret");
        assert_eq!(export(&source, false), Some(raw));
        for query in [
            "Signature=a+b%3D&Expires=12",
            "custom=abc",
            "file=foo%3Ftoken%3Dbar",
        ] {
            let signed = format!("{raw}&{query}");
            assert!(export(&signed, false).is_none());
            assert_eq!(export(&signed, true), Some(signed.as_str()));
        }
    }

    #[test]
    fn consent_never_exports_account_credentials() {
        for source in [
            "https://user:password@example.test/app.apk",
            "https://example.test/?Signature=temp&%41ccess_token=private",
            "https://example.test/?API-Key=private",
            "https://example.test/?cookie=private",
            "https://example.test/?session_id=private",
            "file:///local/private",
        ] {
            assert!(export(source, true).is_none());
        }
    }
}
