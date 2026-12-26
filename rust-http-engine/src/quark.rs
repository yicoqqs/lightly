use reqwest::blocking::{Client, RequestBuilder};
use reqwest::header::{HeaderMap, COOKIE, REFERER, SET_COOKIE, USER_AGENT};
use reqwest::{StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::time::Duration;
#[cfg(windows)]
use base64::{engine::general_purpose::STANDARD, Engine};

const USER_AGENT_VALUE: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch";
const DOWNLOAD_API: &str =
    "https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2";

#[derive(Clone, Deserialize, Serialize)]
pub struct File {
    pub id: String,
    #[serde(default, rename = "parentId", skip_serializing_if = "String::is_empty")]
    pub parent_id: String,
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub session: String,
    #[serde(default)]
    pub personal: bool,
    pub name: String,
    pub size: u64,
}

pub fn share_id(source: &str) -> Option<String> {
    let url = Url::parse(source).ok()?;
    if url.scheme() != "https"
        || url.host_str() != Some("pan.quark.cn")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let id = url.path().strip_prefix("/s/")?.trim_end_matches('/');
    (!id.is_empty() && id.bytes().all(|c| c.is_ascii_alphanumeric())).then(|| id.to_owned())
}

pub struct Download {
    url: Url,
    pub cookie: Option<String>,
    user_agent: &'static str,
    referer: String,
}

// A signed CDN link is private transport state. Never put it in the public
// share address, the file picker, diagnostics or portable resume metadata.
#[derive(Clone, Deserialize, Serialize)]
pub(super) struct DirectLink {
    #[cfg(windows)]
    sealed: String,
    #[cfg(not(windows))]
    #[serde(skip)]
    temporary: String,
}

impl DirectLink {
    fn parse(value: &str) -> Result<Url, String> {
        let invalid = "请使用完整的夸克 HTTPS 下载直链";
        if value.len() > 32768 || value.contains('\\')
            || value.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return Err(invalid.into());
        }
        let url = Url::parse(value).map_err(|_| invalid)?;
        let host = url.host_str().ok_or(invalid)?;
        let node = host.strip_suffix(".drive.quark.cn").ok_or(invalid)?;
        let authority = value.split_once("://").and_then(|(_, rest)| rest.split_once('/'))
            .map(|(authority, _)| authority).ok_or(invalid)?;
        if url.scheme() != "https" || !authority.eq_ignore_ascii_case(host)
            || !(node == "dl" || (node.starts_with("dl-") && node.len() > 3))
            || !node.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            || url.fragment().is_some() || url.path().len() < 2 || url.path().starts_with("//")
        {
            return Err(invalid.into());
        }
        Ok(url)
    }

    pub(super) fn new(value: &str) -> Result<Self, String> {
        Self::parse(value)?;
        Ok(Self {
            #[cfg(windows)]
            sealed: STANDARD.encode(super::quark_account::dpapi(value.as_bytes(), true)
                .map_err(|_| "无法安全保存夸克直链，已保留原任务")?),
            #[cfg(not(windows))]
            temporary: value.to_owned(),
        })
    }

    pub(super) fn download(&self) -> Result<Download, String> {
        let expired = "无法恢复夸克下载直链，请更新下载链接";
        #[cfg(windows)]
        let raw = {
            let bytes = STANDARD.decode(&self.sealed).map_err(|_| expired)?;
            String::from_utf8(super::quark_account::dpapi(&bytes, false)
                .map_err(|_| expired)?).map_err(|_| expired)?
        };
        #[cfg(not(windows))]
        let raw = &self.temporary;
        let url = Self::parse(&raw).map_err(|_| expired)?;
        // A pasted URL must not receive the user's Quark account cookies.
        Ok(Download::with_headers(url, None, USER_AGENT_VALUE, "https://pan.quark.cn/".into()))
    }
}

impl Download {
    pub(crate) fn with_headers(
        url: Url,
        cookie: Option<String>,
        user_agent: &'static str,
        referer: String,
    ) -> Self {
        Self { url, cookie, user_agent, referer }
    }

    pub fn url(&self) -> &str {
        self.url.as_str()
    }

    pub fn request(&self, http: &Client) -> RequestBuilder {
        let request = http
            .get(self.url.clone())
            .header(USER_AGENT, self.user_agent)
            .header(REFERER, self.referer.as_str());
        match &self.cookie {
            Some(cookie) => request.header(COOKIE, cookie.as_str()),
            None => request,
        }
    }
}

pub fn resolve(
    http: &Client,
    share_id: Option<&str>,
    file: &File,
    cookie: Option<&str>,
) -> Result<Download, String> {
    if share_id.is_none() && cookie.is_none() {
        return Err("请在「我的网盘」连接夸克账号后重试任务".into());
    }
    let body = match share_id {
        Some(id) => json!({
            "fids": [&file.id],
            "fids_token": [&file.token],
            "pwd_id": id,
            "stoken": &file.session,
            "speedup_session": "",
            "token": ""
        }),
        None => json!({"fids": [&file.id]}),
    };
    let mut request = http
        .post(DOWNLOAD_API)
        .header(USER_AGENT, USER_AGENT_VALUE)
        .timeout(Duration::from_secs(20))
        .json(&body);
    if let Some(cookie) = cookie {
        request = request.header(COOKIE, cookie);
    }
    let response = request
        .send()
        .map_err(|e| format!("夸克取链失败：{}", e.without_url()))?;
    let headers = response.headers().clone();
    let status = response.status();
    let body: Value = response
        .json()
        .map_err(|_| format!("夸克返回了无法识别的取链响应（HTTP {status}）"))?;
    parse_download(status, &headers, body, cookie)
}

fn parse_download(
    status: StatusCode,
    headers: &HeaderMap,
    body: Value,
    account_cookie: Option<&str>,
) -> Result<Download, String> {
    if !status.is_success()
        || (body["status"].as_i64() != Some(200) && body["code"].as_i64() != Some(0))
    {
        let code = body["code"].as_i64();
        if account_cookie.is_some()
            && (code == Some(31001)
                || matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN))
        {
            return Err("夸克会话不可用，请在「我的网盘」重新连接后重试任务".into());
        }
        return Err(match code {
            Some(23018) => "文件超出夸克游客下载上限，需要登录".into(),
            Some(31001) => "该夸克分享需要登录后下载".into(),
            _ => body["message"]
                .as_str()
                .filter(|s| !s.is_empty())
                .unwrap_or("夸克获取下载链接失败")
                .to_owned(),
        });
    }
    let url = body["data"][0]["download_url"]
        .as_str()
        .and_then(|value| Url::parse(value).ok())
        .filter(|url| {
            url.scheme() == "https"
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
        })
        .ok_or("夸克未返回有效的 HTTPS 下载链接")?;
    let pairs = headers.get_all(SET_COOKIE).iter().filter_map(|value| {
        value
            .to_str()
            .ok()?
            .split(';')
            .next()?
            .trim()
            .split_once('=')
    });
    let cookie = match account_cookie {
        Some(original) => {
            if !url
                .host_str()
                .is_some_and(|host| host == "quark.cn" || host.ends_with(".quark.cn"))
            {
                return Err("夸克返回了未受信任的下载域名，无法使用账号会话".into());
            }
            let mut fields = original
                .split(';')
                .map(str::trim)
                .filter_map(|part| part.split_once('='))
                .collect::<Vec<_>>();
            for (name, value) in pairs.filter(|(name, _)| matches!(*name, "__puus" | "__pus")) {
                fields.retain(|(key, _)| *key != name);
                if !value.is_empty() {
                    fields.push((name, value));
                }
            }
            Some(
                fields
                    .iter()
                    .map(|(name, value)| format!("{name}={value}"))
                    .collect::<Vec<_>>()
                    .join("; "),
            )
        }
        None => pairs
            .filter(|(name, value)| *name == "__pugs" && !value.is_empty())
            .map(|(name, value)| format!("{name}={value}"))
            .next(),
    };
    Ok(Download::with_headers(url, cookie, USER_AGENT_VALUE, "https://pan.quark.cn/".into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signed_download_uses_only_the_guest_cookie_and_required_headers() {
        let mut headers = HeaderMap::new();
        headers.append(SET_COOKIE, "other=ignore; Path=/".parse().unwrap());
        headers.append(SET_COOKIE, "__pugs=guest; Path=/; Secure".parse().unwrap());
        let download = parse_download(
            StatusCode::OK,
            &headers,
            json!({
                "status": 200, "data": [{"download_url": "https://cdn.example/file?sign=test"}]
            }),
            None,
        )
        .unwrap();
        assert_eq!(download.url(), "https://cdn.example/file?sign=test");
        let request = download.request(&Client::new()).build().unwrap();
        assert_eq!(request.headers()[COOKIE], "__pugs=guest");
        assert_eq!(request.headers()[REFERER], "https://pan.quark.cn/");
        assert_eq!(request.url().query(), Some("sign=test"));
    }

    #[test]
    fn surfaces_login_requirement_and_rejects_insecure_download_links() {
        let headers = HeaderMap::new();
        assert!(parse_download(
            StatusCode::OK,
            &headers,
            json!({
                "status": 400, "code": 23018
            }),
            None
        )
        .err()
        .unwrap()
        .contains("需要登录"));
        assert!(parse_download(
            StatusCode::OK,
            &headers,
            json!({
                "status": 200, "data": [{"download_url": "http://cdn.example/file"}]
            }),
            None
        )
        .is_err());
    }

    #[test]
    fn authenticated_link_merges_only_session_cookies_and_checks_domain() {
        let mut headers = HeaderMap::new();
        headers.append(SET_COOKIE, "__pugs=guest; Path=/".parse().unwrap());
        headers.append(SET_COOKIE, "__puus=new; Path=/".parse().unwrap());
        let result = |url| {
            parse_download(
                StatusCode::OK,
                &headers,
                json!({
                    "status": 200, "data": [{"download_url": url}]
                }),
                Some("__puus=old; __pus=session"),
            )
        };
        let download = result("https://cdn.quark.cn/file").unwrap();
        assert_eq!(
            download.cookie.as_deref(),
            Some("__pus=session; __puus=new")
        );
        assert!(result("https://quark.cn.example/file").is_err());
        assert!(parse_download(
            StatusCode::UNAUTHORIZED,
            &headers,
            json!({}),
            Some("__pus=session")
        )
        .err()
        .unwrap()
        .contains("重新连接"));
    }
}
