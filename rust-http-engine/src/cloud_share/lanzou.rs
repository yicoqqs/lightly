use super::{api_client, download_url, Entry, File, Preview, TIMEOUT};
use crate::quark::Download;
use flate2::read::GzDecoder;
use regex::Regex;
use reqwest::blocking::{Client, RequestBuilder, Response};
use reqwest::header::{
    CONTENT_DISPOSITION, CONTENT_ENCODING, CONTENT_TYPE, COOKIE, LOCATION, ORIGIN, REFERER,
    SET_COOKIE, USER_AGENT,
};
use reqwest::Url;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{BufRead, BufReader, Read};
use std::sync::LazyLock;
use std::time::Duration;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const CHECK: &str = "蓝奏云要求在官方分享页完成验证，请打开原分享链接";

pub(super) fn is_share_host(host: &str) -> bool {
    static HOST: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^(?:[a-z0-9-]+\.)*(?:lanzou[a-z0-9-]*|lan[zs]o[ux])\.(?:com|net|org|cn)$")
            .unwrap()
    });
    HOST.is_match(host)
}

pub(super) fn valid_id(value: &str) -> bool {
    !value.is_empty() && value.len() <= 128 && value.bytes().all(|c| c.is_ascii_alphanumeric())
}

fn capture<'a>(text: &'a str, pattern: &str) -> Option<&'a str> {
    Regex::new(pattern)
        .ok()?
        .captures(text)?
        .get(1)
        .map(|m| m.as_str())
}

fn variable<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    capture(text, &format!(r#"\b{name}\s*=\s*['"]([^'"]*)['"]"#))
        .or_else(|| capture(text, &format!(r"\b{name}\s*=\s*([0-9]+)\s*[,;\n]")))
}

fn assigned<'a>(text: &'a str, field: &str) -> Option<&'a str> {
    capture(
        text,
        &format!(r#"['"]?{field}['"]?\s*:\s*['"]([^'"]+)['"]"#),
    )
    .or_else(|| {
        capture(
            text,
            &format!(r#"['"]?{field}['"]?\s*:\s*([0-9]+)\s*[,}}]"#),
        )
    })
    .or_else(|| {
        let name = capture(
            text,
            &format!(r#"['"]?{field}['"]?\s*:\s*([A-Za-z_$][\w$]*)\s*[,}}]"#),
        )?;
        variable(text, &regex::escape(name))
    })
    .or_else(|| variable(text, field))
}

fn decode(text: &str) -> String {
    static ENTITY: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"&(?:amp|quot|apos|lt|gt|nbsp|#[0-9]+|#x[0-9a-fA-F]+);").unwrap()
    });
    ENTITY
        .replace_all(text, |m: &regex::Captures<'_>| {
            let entity = m.get(0).unwrap().as_str();
            match entity {
                "&amp;" => "&".into(),
                "&quot;" => "\"".into(),
                "&apos;" => "'".into(),
                "&lt;" => "<".into(),
                "&gt;" => ">".into(),
                "&nbsp;" => " ".into(),
                _ => {
                    let number = &entity[2..entity.len() - 1];
                    number
                        .strip_prefix('x')
                        .map_or_else(
                            || number.parse().ok(),
                            |hex| u32::from_str_radix(hex, 16).ok(),
                        )
                        .and_then(char::from_u32)
                        .map_or_else(|| entity.to_owned(), |ch| ch.to_string())
                }
            }
        })
        .into_owned()
}

fn title(html: &str) -> String {
    let title = capture(html, r#"(?i)<title[^>]*>([^<]+)</title>"#)
        .map(|v| v.trim().trim_end_matches(" - 蓝奏云").trim())
        .filter(|v| !v.is_empty() && *v != "蓝奏云" && !v.contains("密码"))
        .or_else(|| capture(html, r#"class=['"](?:n|b)[^'"]*['"][^>]*>\s*([^<]+)<"#))
        .or_else(|| variable(html, "filename"))
        .unwrap_or("");
    decode(title.trim())
}

fn size(text: &str) -> u64 {
    let number = capture(text, r"([0-9]+(?:\.[0-9]+)?)")
        .and_then(|v| v.parse::<f64>().ok())
        .unwrap_or(0.0);
    let unit = capture(text, r"(?i)[0-9]\s*([kmgt])")
        .unwrap_or("")
        .to_ascii_uppercase();
    let exponent = match unit.as_str() {
        "K" => 1,
        "M" => 2,
        "G" => 3,
        "T" => 4,
        _ => 0,
    };
    (number * 1024_f64.powi(exponent)) as u64
}

struct Browser {
    http: Client,
    cookies: HashMap<String, BTreeMap<String, String>>,
}

impl Browser {
    fn new() -> Result<Self, String> {
        Ok(Self {
            http: api_client()?,
            cookies: HashMap::new(),
        })
    }

    fn cookie(&self, url: &Url) -> Option<String> {
        let values = self.cookies.get(url.host_str()?)?;
        if values.is_empty() {
            return None;
        }
        Some(
            values
                .iter()
                .map(|(key, value)| format!("{key}={value}"))
                .collect::<Vec<_>>()
                .join("; "),
        )
    }

    fn send(&mut self, url: &Url, request: RequestBuilder) -> Result<Response, String> {
        let mut request = request.header(USER_AGENT, UA).timeout(TIMEOUT);
        if let Some(cookie) = self.cookie(url) {
            request = request.header(COOKIE, cookie);
        }
        let response = request
            .send()
            .map_err(|e| format!("无法连接蓝奏云：{}", e.without_url()))?;
        if let Some(host) = url.host_str() {
            let values = self.cookies.entry(host.into()).or_default();
            for (name, value) in response
                .headers()
                .get_all(SET_COOKIE)
                .iter()
                .filter_map(|value| {
                    value
                        .to_str()
                        .ok()?
                        .split(';')
                        .next()?
                        .trim()
                        .split_once('=')
                })
                .filter(|(name, _)| {
                    matches!(
                        *name,
                        "acw_tc" | "cdn_sec_tc" | "acw_sc__v2" | "down_ip" | "codelen"
                    )
                })
            {
                if value.is_empty() {
                    values.remove(name);
                } else {
                    values.insert(name.into(), value.into());
                }
            }
        }
        Ok(response)
    }

    // The ordinary browser page sets this short-lived cookie via JavaScript.
    // Only reproduce that fixed script, never execute arbitrary share-page code.
    fn accept_browser_cookie(&mut self, url: &Url, html: &str) -> bool {
        const POSITION: [usize; 40] = [
            15, 35, 29, 24, 33, 16, 1, 38, 10, 9, 19, 31, 40, 27, 22, 23, 25, 13, 6, 11, 39, 18,
            20, 8, 14, 21, 32, 26, 2, 30, 7, 4, 17, 5, 3, 28, 34, 37, 12, 36,
        ];
        const MASK: &[u8] = b"3000176000856006061501533003690027800375";
        let Some(host) = url.host_str().filter(|host| is_lanzou_service(host)) else {
            return false;
        };
        let Some(value) = capture(html, r#"\barg1\s*=\s*['"]([0-9a-fA-F]{40})['"]"#) else {
            return false;
        };
        if !html.contains("acw_sc__v2") {
            return false;
        }
        let source = value.as_bytes();
        let proof: String = POSITION
            .iter()
            .zip(MASK)
            .map(|(&position, &mask)| {
                let value = (source[position - 1] as char).to_digit(16).unwrap_or(0);
                let mask = (mask as char).to_digit(16).unwrap_or(0);
                char::from_digit(value ^ mask, 16).unwrap_or('0')
            })
            .collect();
        let cookies = self.cookies.entry(host.into()).or_default();
        if cookies.get("acw_sc__v2") == Some(&proof) {
            return false;
        }
        cookies.insert("acw_sc__v2".into(), proof);
        true
    }
}

fn is_lanzou_service(host: &str) -> bool {
    is_share_host(host)
        || ["woozooo.com", "lanrar.com"].into_iter().any(|suffix| {
            host == suffix || host.strip_suffix(suffix).is_some_and(|p| p.ends_with('.'))
        })
}

fn only_https(base: &Url, value: &str) -> Option<Url> {
    let value = decode(value);
    let mut url = base.join(&value).ok()?;
    // Older share pages include HTTP links on HTTPS pages.
    if url.scheme() == "http" {
        url.set_scheme("https").ok()?;
    }
    download_url(url.as_str())
}

fn read_web_response(reply: Response) -> Result<String, String> {
    const MAX_PAGE_BYTES: u64 = 2 * 1024 * 1024;
    let gzip_encoded = reply
        .headers()
        .get(CONTENT_ENCODING)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.eq_ignore_ascii_case("gzip"));
    let mut input = BufReader::new(reply);
    let mut body = Vec::new();
    // Some download nodes gzip their HTML even without Accept-Encoding.
    let gzip = gzip_encoded
        || input
            .fill_buf()
            .map_err(|_| "无法读取蓝奏云响应")?
            .starts_with(&[0x1f, 0x8b]);
    if gzip {
        GzDecoder::new(input)
            .take(MAX_PAGE_BYTES + 1)
            .read_to_end(&mut body)
    } else {
        input.take(MAX_PAGE_BYTES + 1).read_to_end(&mut body)
    }
    .map_err(|_| "无法读取蓝奏云响应")?;
    if body.len() as u64 > MAX_PAGE_BYTES {
        return Err("蓝奏云响应超出可解析大小".into());
    }
    Ok(String::from_utf8_lossy(&body).into_owned())
}

fn page(browser: &mut Browser, mut url: Url, referer: &Url) -> Result<(Url, String), String> {
    for _ in 0..5 {
        let reply = browser.send(
            &url,
            browser
                .http
                .get(url.clone())
                .header(REFERER, referer.as_str()),
        )?;
        if reply.status().is_redirection() {
            url = reply
                .headers()
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|v| only_https(&url, v))
                .filter(|v| v.host_str().is_some_and(is_share_host))
                .ok_or("蓝奏云分享跳转地址无效")?;
            continue;
        }
        if !reply.status().is_success() {
            return Err(format!(
                "蓝奏云分享不可用（HTTP {}）",
                reply.status().as_u16()
            ));
        }
        let html = read_web_response(reply)?;
        if browser.accept_browser_cookie(&url, &html) {
            continue;
        }
        if html.contains("acw_sc__v2") || html.contains("安全验证") && !html.contains("ajax") {
            return Err(CHECK.into());
        }
        if ["文件不存在", "该分享已失效", "文件已取消分享", "来晚啦"]
            .iter()
            .any(|message| html.contains(message))
        {
            return Err("蓝奏云文件不存在或分享已取消".into());
        }
        return Ok((url, html));
    }
    Err("蓝奏云分享跳转次数过多".into())
}

fn form(
    browser: &mut Browser,
    url: Url,
    from: &Url,
    fields: &[(&str, &str)],
) -> Result<Value, String> {
    for _ in 0..2 {
        let reply = browser.send(
            &url,
            browser
                .http
                .post(url.clone())
                .header(REFERER, from.as_str())
                .header(ORIGIN, from.origin().ascii_serialization())
                .form(fields),
        )?;
        let status = reply.status();
        let raw = read_web_response(reply)?;
        if browser.accept_browser_cookie(&url, &raw) {
            continue;
        }
        if raw.contains("acw_sc__v2") {
            return Err(CHECK.into());
        }
        if !status.is_success() {
            return Err(format!("蓝奏云请求失败（HTTP {}）", status.as_u16()));
        }
        return serde_json::from_str(&raw).map_err(|_| "蓝奏云返回了无法识别的响应".into());
    }
    Err(CHECK.into())
}

fn number(value: &Value) -> i64 {
    value
        .as_i64()
        .or_else(|| value.as_str()?.parse().ok())
        .unwrap_or(0)
}

fn string(value: &Value) -> String {
    value
        .as_str()
        .map(str::to_owned)
        .or_else(|| value.as_u64().map(|v| v.to_string()))
        .unwrap_or_default()
}

fn code_error(passcode: &str) -> String {
    if passcode.is_empty() {
        "需要提取码".into()
    } else {
        "提取码错误，请核对后重试".into()
    }
}

fn file_page(html: &str) -> bool {
    html.contains("ajaxm.php")
        || html.contains("ajaxfile.php")
        || Regex::new(r"(?i)<iframe[^>]+src\s*=")
            .unwrap()
            .is_match(html)
}

fn needs_code(html: &str) -> bool {
    html.contains("请输入密码")
        || html.contains("请输入提取码")
        || html.contains("input_password")
        || html.contains("id=\"pwbox\"")
}

fn folder_entries(
    browser: &mut Browser,
    url: &Url,
    html: &str,
    passcode: &str,
) -> Result<Vec<Entry>, String> {
    let lx = assigned(html, "lx").ok_or("蓝奏云分享页缺少目录参数")?;
    let fid = assigned(html, "fid").ok_or("蓝奏云分享页缺少目录编号")?;
    let t = assigned(html, "t").ok_or("蓝奏云分享页缺少目录签名")?;
    let k = assigned(html, "k").ok_or("蓝奏云分享页缺少目录密钥")?;
    let path = capture(html, r#"['"](/filemoreajax\.php\?file=[0-9]+)['"]"#)
        .unwrap_or("/filemoreajax.php");
    let endpoint = url.join(path).map_err(|_| "蓝奏云目录地址无效")?;
    let extra = ["uid", "puid", "rep", "up", "ls"]
        .into_iter()
        .filter_map(|key| assigned(html, key).map(|value| (key, value)))
        .collect::<Vec<_>>();
    let mut entries = Vec::new();
    let mut seen = HashSet::new();
    for pg in 1..=200 {
        let page_number = pg.to_string();
        let mut fields = vec![
            ("lx", lx),
            ("fid", fid),
            ("t", t),
            ("k", k),
            ("pwd", passcode),
            ("pg", page_number.as_str()),
        ];
        fields.extend_from_slice(&extra);
        let body = form(browser, endpoint.clone(), url, &fields)?;
        match number(&body["zt"]) {
            1 => {}
            2 => return Ok(entries),
            3 => return Err(code_error(passcode)),
            4 => return Err("蓝奏云请求过于频繁，请稍后重试".into()),
            _ => return Err("无法读取蓝奏云分享目录，请核对分享链接和提取码".into()),
        }
        let items = body["text"].as_array().ok_or("蓝奏云响应缺少文件列表")?;
        if items.is_empty() {
            return Ok(entries);
        }
        let previous = entries.len();
        for item in items {
            let id = string(&item["id"]);
            let name = string(&item["name_all"]);
            let name = if name.is_empty() {
                string(&item["name"])
            } else {
                name
            };
            if !valid_id(&id) || name.is_empty() || !seen.insert(id.clone()) {
                continue;
            }
            let directory = item["isdir"].as_bool().unwrap_or(false)
                || number(&item["isdir"]) == 1
                || matches!(item["type"].as_str(), Some("folder" | "directory"));
            entries.push(Entry {
                id,
                name: decode(&name),
                size: size(&string(&item["size"])),
                directory,
                downloadable: true,
                token: String::new(),
            });
        }
        if entries.len() == previous || items.len() < 50 {
            return Ok(entries);
        }
    }
    Err("蓝奏云目录超出可读取的分页上限".into())
}

pub(super) fn preview(source: &Url, passcode: &str, directory: &str) -> Result<Preview, String> {
    let mut browser = Browser::new()?;
    let url = if directory == "0" {
        source.clone()
    } else if valid_id(directory) {
        source
            .join(&format!("/{directory}"))
            .map_err(|_| "蓝奏云目录地址无效")?
    } else {
        return Err("蓝奏云目录地址无效".into());
    };
    let (url, html) = page(&mut browser, url, source)?;
    if needs_code(&html) && passcode.is_empty() {
        return Err(code_error(passcode));
    }
    let title = title(&html);
    let entries = if html.contains("filemoreajax") {
        folder_entries(&mut browser, &url, &html, passcode)?
    } else if file_page(&html) {
        if needs_code(&html) {
            jump_url(&mut browser, &url, &html, passcode)?;
        }
        let display_size = capture(
            &html,
            r"(?i)(?:文件大小|大小)\s*[:：]\s*([0-9.]+\s*[kmgt]?(?:i?b)?)",
        )
        .map(size)
        .unwrap_or(0);
        vec![Entry {
            id: source.path().trim_matches('/').into(),
            name: if title.is_empty() {
                source.path().trim_matches('/').into()
            } else {
                title.clone()
            },
            size: display_size,
            directory: false,
            downloadable: true,
            token: String::new(),
        }]
    } else {
        return Err("无法识别蓝奏云分享页面".into());
    };
    Ok(Preview { title, entries })
}

fn jump_url(browser: &mut Browser, url: &Url, html: &str, passcode: &str) -> Result<Url, String> {
    let protected = needs_code(html);
    if protected && passcode.is_empty() {
        return Err(code_error(passcode));
    }
    let (from, script) = if !protected {
        if let Some(frame) = capture(html, r#"(?i)<iframe\b[^>]*\bsrc\s*=\s*['"]([^'"]+)['"]"#) {
            let frame = only_https(url, frame)
                .filter(|v| v.origin() == url.origin())
                .ok_or("蓝奏云下载页面地址无效")?;
            page(browser, frame, url)?
        } else {
            (url.clone(), html.into())
        }
    } else {
        (url.clone(), html.into())
    };
    let file_id = capture(&script, r"ajax(?:m|file)\.php\?file=([0-9]+)")
        .or_else(|| capture(html, r"ajax(?:m|file)\.php\?file=([0-9]+)"));
    let endpoint_path = if protected {
        "/ajaxfile.php"
    } else {
        "/ajaxm.php"
    };
    let endpoint = ["domain1", "domain2"]
        .iter()
        .filter_map(|name| variable(&script, name))
        .filter_map(|v| only_https(&from, v))
        .find(|v| {
            v.path().starts_with("/ajax")
                && (v.origin() == url.origin() || v.host_str() == Some("apifile.woozooo.com"))
        })
        .or_else(|| {
            let file_id = file_id?;
            from.join(&format!("{endpoint_path}?file={file_id}")).ok()
        })
        .ok_or("蓝奏云分享页缺少下载入口")?;
    let sign = variable(&script, "wp_sign")
        .or_else(|| assigned(&script, "sign"))
        .filter(|v| !v.is_empty())
        .ok_or("蓝奏云分享页缺少下载签名")?;
    let mut fields = vec![("action", "downprocess"), ("sign", sign)];
    if protected {
        fields.extend([("p", passcode), ("kd", "1")]);
    } else {
        let key = variable(&script, "ajaxdata")
            .or_else(|| variable(&script, "websignkey"))
            .unwrap_or("");
        fields.extend([
            ("signs", variable(&script, "signs").unwrap_or(key)),
            ("websignkey", key),
            ("websign", variable(&script, "websign").unwrap_or("")),
            ("kd", variable(&script, "kdns").unwrap_or("1")),
            ("ves", "1"),
        ]);
    }
    let result = form(browser, endpoint, &from, &fields)?;
    if number(&result["zt"]) != 1 {
        let msg = result["inf"].as_str().unwrap_or("");
        return Err(
            if msg.contains("密码") || msg.contains("提取码") || protected && msg.is_empty() {
                code_error(passcode)
            } else if !msg.is_empty() {
                msg.into()
            } else {
                "蓝奏云未返回可下载的文件".into()
            },
        );
    }
    let relative = result["url"]
        .as_str()
        .filter(|v| !v.is_empty() && !v.starts_with('/') && !v.contains("://"))
        .ok_or("蓝奏云未返回有效的下载路径")?;
    let base = result["dom"]
        .as_str()
        .filter(|v| !v.is_empty())
        .and_then(|v| only_https(url, v))
        .ok_or("蓝奏云下载节点无效")?;
    base.join(&format!("/file/{relative}"))
        .map_err(|_| "蓝奏云下载节点无效".into())
}

pub(super) fn resolve(source: &Url, file: &File) -> Result<Download, String> {
    let mut browser = Browser::new()?;
    let url = if file.directory == "0" && source.path().trim_matches('/') == file.id {
        source.clone()
    } else {
        source
            .join(&format!("/{}", file.id))
            .map_err(|_| "蓝奏云文件地址无效")?
    };
    let (url, html) = page(&mut browser, url, source)?;
    let mut direct = jump_url(&mut browser, &url, &html, &file.passcode)?;
    let referer = format!("{}/", url.origin().ascii_serialization());
    let mut confirmed = false;
    for _ in 0..8 {
        let reply = browser.send(
            &direct,
            browser
                .http
                .get(direct.clone())
                .header(REFERER, referer.as_str())
                .header("Range", "bytes=0-0"),
        )?;
        if reply.status().is_redirection() {
            direct = reply
                .headers()
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|v| only_https(&direct, v))
                .ok_or("蓝奏云下载跳转地址无效")?;
            continue;
        }
        if !reply.status().is_success() {
            return Err(format!(
                "蓝奏云下载地址不可用（HTTP {}）",
                reply.status().as_u16()
            ));
        }
        if !reply.headers().contains_key(CONTENT_DISPOSITION)
            && reply
                .headers()
                .get(CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .is_some_and(|v| v.contains("text/html"))
        {
            let html = read_web_response(reply)?;
            if browser.accept_browser_cookie(&direct, &html) {
                continue;
            }
            if !confirmed
                && html.contains("ajax.php")
                && assigned(&html, "file").is_some()
                && assigned(&html, "sign").is_some()
                && direct.host_str().is_some_and(is_lanzou_service)
            {
                direct = confirm_download(&mut browser, &direct, &html)?;
                confirmed = true;
                continue;
            }
            return Err(if confirmed {
                "蓝奏云 CDN 在确认后仍返回验证页面，请打开原分享链接".into()
            } else {
                CHECK.into()
            });
        }
        let cookie = browser.cookie(&direct);
        return Ok(Download::with_headers(direct, cookie, UA, referer));
    }
    Err("蓝奏云下载跳转次数过多".into())
}

fn confirm_download(browser: &mut Browser, url: &Url, html: &str) -> Result<Url, String> {
    let file = assigned(html, "file").ok_or("蓝奏云下载确认页缺少文件参数")?;
    let sign = assigned(html, "sign").ok_or("蓝奏云下载确认页缺少签名参数")?;
    let endpoint = url.join("ajax.php").map_err(|_| CHECK)?;
    std::thread::sleep(Duration::from_secs(2));
    let result = form(
        browser,
        endpoint,
        url,
        &[("file", file), ("sign", sign), ("el", "2")],
    )?;
    if number(&result["zt"]) != 1 {
        return Err(result["url"]
            .as_str()
            .filter(|message| {
                !message.is_empty() && !message.contains("://") && message.len() <= 160
            })
            .unwrap_or(CHECK)
            .to_owned());
    }
    result["url"]
        .as_str()
        .filter(|v| !v.is_empty() && *v != "?SignError")
        .and_then(|v| only_https(url, v))
        .ok_or_else(|| "蓝奏云未返回有效的确认下载地址".into())
}
