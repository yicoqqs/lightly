mod lanzou;

use crate::{quark, quark_account};
use reqwest::blocking::{Client, RequestBuilder, Response};
use reqwest::header::{COOKIE, ORIGIN, REFERER, SET_COOKIE, USER_AGENT};
use reqwest::{StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

const UC_ORIGIN: &str = "https://drive.uc.cn";
const UC_REFERER: &str = "https://drive.uc.cn/";
const UC_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4 Safari/537.36";
const TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Provider {
    Uc,
    Lanzou,
}

impl Provider {
    pub fn key(self) -> &'static str {
        match self {
            Self::Uc => "uc",
            Self::Lanzou => "lanzou",
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
pub struct File {
    pub id: String,
    pub name: String,
    pub size: u64,
    pub directory: String,
    pub passcode: String,
}

#[derive(Serialize)]
pub struct Entry {
    id: String,
    name: String,
    size: u64,
    #[serde(rename = "dir")]
    directory: bool,
    downloadable: bool,
    #[serde(skip)]
    token: String,
}

#[derive(Serialize)]
pub struct Preview {
    title: String,
    entries: Vec<Entry>,
}

pub fn uc_account_dir(state_dir: &Path) -> std::path::PathBuf {
    state_dir.join("uc")
}

fn download_url(url: &str) -> Option<Url> {
    Url::parse(url).ok().filter(|url| {
        url.scheme() == "https"
            && url.host_str().is_some()
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
    })
}

fn share_url(source: &str) -> Option<(Provider, Url)> {
    let mut url = Url::parse(source).ok()?;
    if url.scheme() == "http" {
        url.set_scheme("https").ok()?;
    }
    let mut url = download_url(url.as_str())?;
    let provider = match url.host_str()? {
        "drive.uc.cn" => {
            let id = url.path().strip_prefix("/s/")?.trim_end_matches('/');
            if id.is_empty() || !id.bytes().all(|c| c.is_ascii_alphanumeric()) {
                return None;
            }
            Provider::Uc
        }
        host if lanzou::is_share_host(host) => {
            if !lanzou::valid_id(url.path().trim_matches('/')) {
                return None;
            }
            Provider::Lanzou
        }
        _ => return None,
    };
    url.set_query(None);
    url.set_fragment(None);
    Some((provider, url))
}

pub fn provider(source: &str) -> Option<Provider> {
    share_url(source).map(|(provider, _)| provider)
}

pub fn file_valid(provider: Provider, file: &File) -> bool {
    let valid_key = |id: &str| {
        !id.is_empty()
            && id.len() <= 128
            && id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
    };
    !file.name.trim().is_empty()
        && file.name.len() <= 1024
        && file.passcode.len() <= 64
        && match provider {
            Provider::Uc => valid_key(&file.id) && valid_key(&file.directory),
            Provider::Lanzou => {
                lanzou::valid_id(&file.id)
                    && (file.directory == "0" || lanzou::valid_id(&file.directory))
            }
        }
}

pub fn preview(params: &[Value], state_dir: &Path) -> Result<Value, String> {
    let (provider, url) = params
        .first()
        .and_then(Value::as_str)
        .and_then(share_url)
        .ok_or("无效的网盘分享链接")?;
    let passcode = params
        .get(1)
        .and_then(Value::as_str)
        .filter(|s| s.len() <= 64)
        .ok_or("提取码格式无效")?;
    let directory = params.get(2).and_then(Value::as_str).unwrap_or("0");
    let preview = match provider {
        Provider::Uc => {
            let http = api_client()?;
            let account = quark_account::load(&uc_account_dir(state_dir))?;
            let uc = UcShare::open(&http, &url, passcode, account.as_ref())?;
            let entries = uc.list(directory, None)?;
            Preview {
                title: uc.title,
                entries,
            }
        }
        Provider::Lanzou => lanzou::preview(&url, passcode, directory)?,
    };
    serde_json::to_value(preview).map_err(|e| e.to_string())
}

pub fn resolve(source: &str, file: &File, state_dir: &Path) -> Result<quark::Download, String> {
    let (provider, url) = share_url(source).ok_or("无效的网盘分享链接")?;
    if !file_valid(provider, file) {
        return Err("分享文件信息不完整".into());
    }
    match provider {
        Provider::Uc => {
            let http = api_client()?;
            let account = quark_account::load(&uc_account_dir(state_dir))?;
            let uc = UcShare::open(&http, &url, &file.passcode, account.as_ref())?;
            uc.download(file)
        }
        Provider::Lanzou => lanzou::resolve(&url, file),
    }
}

fn api_client() -> Result<Client, String> {
    Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(TIMEOUT)
        .build()
        .map_err(|e| e.without_url().to_string())
}

fn uc_response(response: Response) -> Result<Value, String> {
    let status = response.status();
    let body: Value = response
        .json()
        .map_err(|_| format!("UC 网盘返回了无法识别的响应（HTTP {status}）"))?;
    if status.is_success()
        && (body["status"].as_i64() == Some(200) || body["code"].as_i64() == Some(0))
    {
        return Ok(body);
    }
    if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN)
        || matches!(body["code"].as_i64(), Some(31001 | 23018))
    {
        return Err("请在「网盘登录会话」登录或重新连接 UC 网盘后重试".into());
    }
    Err(body["message"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap_or("无法读取 UC 网盘分享，请核对链接和提取码")
        .to_owned())
}

pub fn uc_nickname(cookie: &str) -> Result<String, String> {
    let response = api_client()?
        .get(format!("{UC_ORIGIN}/account/info"))
        .header(COOKIE, cookie)
        .header(USER_AGENT, UC_UA)
        .send()
        .map_err(|e| format!("无法验证 UC 网盘会话：{}", e.without_url()))?;
    if !response.status().is_success() {
        return Err("UC 网盘未确认登录，请重新连接".into());
    }
    let body: Value = response.json().map_err(|_| "UC 网盘未确认登录")?;
    if body["success"].as_bool() != Some(true) {
        return Err("UC 网盘未确认登录，请重新连接".into());
    }
    body["data"]["nickname"]
        .as_str()
        .filter(|name| !name.trim().is_empty())
        .map(str::to_owned)
        .ok_or_else(|| "UC 网盘未确认登录，请重新连接".into())
}

struct UcShare<'a> {
    http: &'a Client,
    account: Option<&'a quark_account::Account>,
    id: String,
    token: String,
    title: String,
}

impl<'a> UcShare<'a> {
    fn open(
        http: &'a Client,
        url: &Url,
        passcode: &str,
        account: Option<&'a quark_account::Account>,
    ) -> Result<Self, String> {
        let mut share = Self {
            http,
            account,
            id: url
                .path()
                .trim_end_matches('/')
                .rsplit('/')
                .next()
                .unwrap_or("")
                .into(),
            token: String::new(),
            title: String::new(),
        };
        let body = uc_response(
            share
                .request("POST", "share/sharepage/token")
                .json(&json!({"pwd_id":share.id,"passcode":passcode,"share_for_transfer":true}))
                .send()
                .map_err(|e| format!("无法连接 UC 网盘：{}", e.without_url()))?,
        )?;
        let data = &body["data"];
        share.token = data["stoken"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or("UC 网盘未返回分享凭证")?
            .to_owned();
        share.title = data["title"].as_str().unwrap_or("").to_owned();
        Ok(share)
    }

    fn request(&self, method: &str, path: &str) -> RequestBuilder {
        let url = format!("https://pc-api.uc.cn/1/clouddrive/{path}");
        let request = if method == "POST" {
            self.http.post(url)
        } else {
            self.http.get(url)
        }
        .query(&[("entry", "ft"), ("fr", "pc"), ("pr", "UCBrowser")])
        .header(USER_AGENT, UC_UA)
        .header(ORIGIN, UC_ORIGIN)
        .header(REFERER, UC_REFERER);
        match self.account {
            Some(account) => request.header(COOKIE, account.cookie.as_str()),
            None => request,
        }
    }

    fn list(&self, directory: &str, only: Option<&str>) -> Result<Vec<Entry>, String> {
        if directory.is_empty()
            || directory.len() > 128
            || !directory
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
        {
            return Err("UC 网盘目录无效".into());
        }
        let mut entries = Vec::new();
        let mut seen = HashSet::new();
        for page in 1..=200 {
            let response = self
                .request("GET", "transfer_share/detail")
                .query(&[
                    ("pwd_id", self.id.as_str()),
                    ("stoken", self.token.as_str()),
                    ("pdir_fid", directory),
                    ("fetch_file_list", "1"),
                    ("_page", &page.to_string()),
                    ("_size", "50"),
                    ("_fetch_total", "1"),
                ])
                .send()
                .map_err(|e| format!("无法读取 UC 网盘目录：{}", e.without_url()))?;
            let body = uc_response(response)?;
            let data = &body["data"];
            let list = data["list"]
                .as_array()
                .or_else(|| data["detail_info"]["list"].as_array())
                .ok_or("UC 网盘响应缺少文件列表")?;
            if list.is_empty() {
                return Ok(entries);
            }
            let previous = entries.len();
            for file in list {
                let Some(id) = file["fid"].as_str().filter(|id| !id.is_empty()) else {
                    continue;
                };
                let Some(name) = file["file_name"].as_str().filter(|name| !name.is_empty()) else {
                    continue;
                };
                if !seen.insert(id.to_owned()) {
                    continue;
                }
                let token = file["share_fid_token"].as_str().unwrap_or("");
                let entry = Entry {
                    id: id.into(),
                    name: name.into(),
                    size: file["size"].as_u64().unwrap_or(0),
                    directory: file["dir"].as_bool().unwrap_or(false),
                    downloadable: !token.is_empty(),
                    token: token.into(),
                };
                if only == Some(id) {
                    return Ok(vec![entry]);
                }
                entries.push(entry);
            }
            if entries.len() == previous || list.len() < 50 {
                return Ok(entries);
            }
        }
        Err("UC 网盘目录超出可读取的分页上限".into())
    }

    fn download(&self, file: &File) -> Result<quark::Download, String> {
        let entries = self.list(&file.directory, Some(&file.id))?;
        let entry = entries
            .iter()
            .find(|entry| entry.id == file.id && !entry.directory)
            .filter(|entry| !entry.token.is_empty())
            .ok_or("UC 网盘分享中的文件已失效或不可下载")?;
        if file.size != 0 && entry.size != 0 && file.size != entry.size {
            return Err("UC 网盘分享中的文件已变化，请重新勾选".into());
        }
        let response = self.request("POST", "file/download")
            .json(&json!({"pwd_id": self.id,"stoken": self.token,"fids":[file.id],"fids_token":[entry.token]}))
            .send().map_err(|e| format!("UC 网盘取链失败：{}", e.without_url()))?;
        let guest = response
            .headers()
            .get_all(SET_COOKIE)
            .iter()
            .filter_map(|header| header.to_str().ok()?.split(';').next())
            .find(|cookie| cookie.starts_with("__pugs="))
            .map(str::to_owned);
        let body = uc_response(response)?;
        let url = body["data"][0]["download_url"]
            .as_str()
            .and_then(download_url)
            .ok_or("UC 网盘未返回有效的下载链接")?;
        let cookie = if let Some(account) = self.account {
            // Keep account credentials on UC domains. A signed CDN URL may
            // carry a separate guest credential issued by the download API.
            if url
                .host_str()
                .is_some_and(|host| host == "uc.cn" || host.ends_with(".uc.cn"))
            {
                Some(account.cookie.clone())
            } else {
                guest
            }
        } else {
            guest
        };
        Ok(quark::Download::with_headers(
            url,
            cookie,
            UC_UA,
            UC_REFERER.into(),
        ))
    }
}
