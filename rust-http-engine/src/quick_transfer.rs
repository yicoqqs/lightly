use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use if_addrs::{get_if_addrs, IfAddr};
use qrcode::{Color, QrCode};
use ring::{
    rand::{SecureRandom, SystemRandom},
    signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_ASN1_SIGNING},
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::net::UdpSocket;

pub fn dispatch(args: &[String]) -> Result<bool> {
    let value = match args.get(1).map(String::as_str) {
        Some("--quick-transfer-network") if args.len() == 2 => network()?,
        Some("--quick-transfer-identity") if args.len() == 2 => identity()?,
        Some("--quick-transfer-qr") if args.len() == 3 => {
            let qr = QrCode::new(args[2].as_bytes())?;
            let pixels: String = qr
                .to_colors()
                .into_iter()
                .map(|color| if color == Color::Dark { '1' } else { '0' })
                .collect();
            json!({"width": qr.width(), "pixels": pixels})
        }
        _ => return Ok(false),
    };
    println!("{value}");
    Ok(true)
}

fn network() -> Result<Value> {
    let preferred = UdpSocket::bind("0.0.0.0:0").ok().and_then(|socket| {
        // Connecting UDP chooses a default-route interface without sending a packet.
        socket.connect("192.0.2.1:9").ok()?;
        Some(socket.local_addr().ok()?.ip().to_string())
    });
    let mut links = Vec::new();
    for interface in get_if_addrs()? {
        let IfAddr::V4(address) = interface.addr else {
            continue;
        };
        if address.ip.is_loopback() || address.ip.is_unspecified() || address.ip.is_multicast() {
            continue;
        }
        let broadcast = address
            .broadcast
            .unwrap_or_else(|| (u32::from(address.ip) | !u32::from(address.netmask)).into());
        links.push(json!({
            "ip": address.ip.to_string(),
            "mask": address.netmask.to_string(),
            "broadcast": broadcast.to_string(),
        }));
    }
    if let Some(preferred) = preferred {
        links.sort_by_key(|link| link["ip"].as_str() != Some(preferred.as_str()));
    }
    Ok(json!(links))
}

fn identity() -> Result<Value> {
    let rng = SystemRandom::new();
    let algorithm = &ECDSA_P256_SHA256_ASN1_SIGNING;
    let key = EcdsaKeyPair::generate_pkcs8(algorithm, &rng)
        .map_err(|_| anyhow!("Could not generate transfer certificate key"))?;
    let pair = EcdsaKeyPair::from_pkcs8(algorithm, key.as_ref(), &rng)
        .map_err(|_| anyhow!("Could not import transfer certificate key"))?;
    let mut serial = [0; 16];
    rng.fill(&mut serial[1..])
        .map_err(|_| anyhow!("Could not generate transfer certificate serial"))?;
    serial[1] |= 1;
    let serial = if serial[1] & 0x80 == 0 {
        &serial[1..]
    } else {
        &serial[..]
    };

    // The same minimal ephemeral P-256 certificate used by Android.
    let signature_algorithm = [
        0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 4, 3, 2,
    ];
    let name = der(
        0x30,
        &der(
            0x31,
            &der(
                0x30,
                &[
                    &[0x06, 0x03, 0x55, 0x04, 0x03][..],
                    &der(0x0c, b"Lightly File Transfer"),
                ]
                .concat(),
            ),
        ),
    );
    let validity = der(
        0x30,
        &[der(0x18, b"20200101000000Z"), der(0x18, b"20600101000000Z")].concat(),
    );
    let public_key_algorithm = [
        0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86,
        0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
    ];
    let public_key = der(
        0x30,
        &[
            &public_key_algorithm[..],
            &der(0x03, &[&[0][..], pair.public_key().as_ref()].concat()),
        ]
        .concat(),
    );
    let tbs = der(
        0x30,
        &[
            &der(0x02, serial)[..],
            &signature_algorithm,
            &name,
            &validity,
            &name,
            &public_key,
        ]
        .concat(),
    );
    let signature = pair
        .sign(&rng, &tbs)
        .map_err(|_| anyhow!("Could not sign transfer certificate"))?;
    let certificate = der(
        0x30,
        &[
            &tbs[..],
            &signature_algorithm[..],
            &der(0x03, &[&[0][..], signature.as_ref()].concat()),
        ]
        .concat(),
    );
    let fingerprint: String = Sha256::digest(&certificate)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    Ok(json!({
        "certificate": pem("CERTIFICATE", &certificate),
        "key": pem("PRIVATE KEY", key.as_ref()),
        "fingerprint": fingerprint,
    }))
}

fn der(tag: u8, bytes: &[u8]) -> Vec<u8> {
    let mut result = vec![tag];
    let len = bytes.len();
    if len < 128 {
        result.push(len as u8);
    } else if len < 256 {
        result.extend([0x81, len as u8]);
    } else {
        result.extend([0x82, (len >> 8) as u8, len as u8]);
    }
    result.extend(bytes);
    result
}

fn pem(label: &str, data: &[u8]) -> String {
    let encoded = STANDARD.encode(data);
    let mut result = format!("-----BEGIN {label}-----\n");
    for line in encoded.as_bytes().chunks(64) {
        result.push_str(std::str::from_utf8(line).expect("Base64 is ASCII"));
        result.push('\n');
    }
    result.push_str(&format!("-----END {label}-----\n"));
    result
}
