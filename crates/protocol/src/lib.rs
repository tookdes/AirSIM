//! VoWLAN HTTP control and manual pairing against the Android gateway.

use airsim_crypto::{
    base64url_encode, make_nonce, pcm_call_preface, pcm_preface, random_secret, seal_registration,
    sign_request, verify_dial, verify_direct_route, verify_health, verify_pairing_ack,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream, ToSocketAddrs};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Debug, thiserror::Error)]
pub enum ProtocolError {
    #[error("{0}")]
    Message(String),
    #[error("http {0}: {1}")]
    Http(u16, String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Crypto(#[from] airsim_crypto::CryptoError),
}

impl ProtocolError {
    fn msg(text: impl Into<String>) -> Self {
        Self::Message(text.into())
    }
}

#[derive(Clone, Debug)]
pub struct Endpoint {
    pub host: String,
    pub control_port: u16,
    pub pcm_port: u16,
}

impl Endpoint {
    pub fn parse(host: &str, control_port: u16, pcm_port: u16) -> Result<Self, ProtocolError> {
        if !permits_direct_ipv4(host) {
            return Err(ProtocolError::msg("请填写私网 IPv4 或 Tailscale 地址"));
        }
        if control_port < 1024 || pcm_port < 1024 {
            return Err(ProtocolError::msg("控制与音频端口须不小于 1024"));
        }
        Ok(Self {
            host: host.trim().to_string(),
            control_port,
            pcm_port,
        })
    }
}

pub fn permits_direct_ipv4(host: &str) -> bool {
    let host = host.trim();
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() != 4 {
        return false;
    }
    let mut octets = [0u8; 4];
    for (i, part) in parts.iter().enumerate() {
        if part.is_empty() || (part.len() > 1 && part.starts_with('0')) {
            return false;
        }
        match part.parse::<u8>() {
            Ok(v) => octets[i] = v,
            Err(_) => return false,
        }
    }
    let first = octets[0];
    let second = octets[1];
    first == 10
        || (first == 172 && (16..=31).contains(&second))
        || (first == 192 && second == 168)
        || (first == 169 && second == 254)
        || (first == 100 && (64..=127).contains(&second))
}

#[derive(Clone, Debug)]
pub struct Credential {
    pub secret: [u8; 32],
    pub clock_offset: f64,
}

impl Credential {
    pub fn new(secret: [u8; 32], clock_offset: f64) -> Self {
        Self {
            secret,
            clock_offset: if clock_offset.is_finite() {
                clock_offset
            } else {
                0.0
            },
        }
    }

    pub fn from_encoded(encoded: &str, clock_offset: f64) -> Result<Self, ProtocolError> {
        let bytes = airsim_crypto::base64url_decode(encoded)
            .map_err(|_| ProtocolError::msg("VoWLAN 配对密钥无效"))?;
        if bytes.len() != 32 {
            return Err(ProtocolError::msg("VoWLAN 配对密钥无效"));
        }
        let mut secret = [0u8; 32];
        secret.copy_from_slice(&bytes);
        Ok(Self::new(secret, clock_offset))
    }

    pub fn encoded(&self) -> String {
        base64url_encode(&self.secret)
    }

    pub fn now(&self) -> i64 {
        let unix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64();
        (unix + self.clock_offset).floor() as i64
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CallRecord {
    pub id: String,
    #[serde(default)]
    pub index: i64,
    #[serde(default)]
    pub direction: String,
    #[serde(default)]
    pub state: String,
    pub number: Option<String>,
    #[serde(default)]
    pub missed: bool,
    #[serde(default)]
    pub android_id: Option<String>,
    #[serde(default)]
    pub started_at: Option<String>,
    #[serde(default)]
    pub updated_at: Option<String>,
    #[serde(default)]
    pub ended_at: Option<String>,
}

impl CallRecord {
    pub fn is_terminal(&self) -> bool {
        self.ended_at.is_some() || self.state == "ended" || self.state == "failed"
    }

    /// Android VoWLAN maps Telecom RINGING to wire state `incoming`, not `ringing`.
    pub fn is_ringing(&self) -> bool {
        self.direction == "incoming" && (self.state == "incoming" || self.state == "ringing")
    }

    pub fn display_number(&self) -> String {
        self.number
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .unwrap_or("未知号码")
            .to_string()
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct CallStatus {
    pub active: Option<CallRecord>,
    pub history: Option<Vec<CallRecord>>,
    #[serde(default)]
    pub polling: bool,
    #[serde(default)]
    pub last_poll_error: String,
    pub revision: Option<u64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentEventStatus {
    pub revision: u64,
    #[serde(default)]
    pub sms_revision: u64,
    #[serde(default)]
    pub sms_pending: i64,
    pub call: CallStatus,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SmsMessage {
    #[serde(alias = "sms_address")]
    pub sender: String,
    #[serde(alias = "message")]
    pub content: String,
    pub timestamp: String,
    #[serde(default)]
    pub delivery_id: Option<String>,
    #[serde(default)]
    pub direction: Option<String>,
    #[serde(default)]
    pub sim_slot: Option<String>,
}

impl SmsMessage {
    pub fn is_outgoing(&self) -> bool {
        self.direction.as_deref() == Some("outgoing")
    }

    pub fn identity(&self) -> String {
        if let Some(id) = self.delivery_id.as_deref().filter(|v| !v.is_empty()) {
            format!("delivery:{id}")
        } else {
            format!(
                "{}\0{}\0{}\0{}",
                self.sender,
                self.timestamp,
                self.content,
                self.direction.as_deref().unwrap_or("incoming")
            )
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HealthIdentity {
    pub ok: bool,
    pub agent_id: Option<String>,
    pub device_name: Option<String>,
    pub manufacturer: Option<String>,
    pub model: Option<String>,
    pub phone_number: Option<String>,
    pub agent_kind: Option<String>,
    pub identity_proof: Option<String>,
    #[serde(default)]
    pub canonical_call_ids: Option<bool>,
    #[serde(default)]
    pub call_scoped_pcm_version: Option<i64>,
}

impl HealthIdentity {
    pub fn scoped_pcm(&self) -> bool {
        self.call_scoped_pcm_version == Some(2)
    }

    pub fn owned_dial(&self) -> bool {
        self.canonical_call_ids == Some(true)
    }
}

#[derive(Clone, Debug)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
    pub nonce: String,
}

#[derive(Clone, Debug)]
pub struct SignedClient {
    endpoint: Endpoint,
    credential: Credential,
}

impl SignedClient {
    pub fn new(endpoint: Endpoint, credential: Credential) -> Self {
        Self {
            endpoint,
            credential,
        }
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    pub fn credential(&self) -> &Credential {
        &self.credential
    }

    fn request(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
        timeout: Duration,
        nonce: Option<String>,
    ) -> Result<HttpResponse, ProtocolError> {
        let nonce = match nonce {
            Some(v) => v,
            None => make_nonce()?,
        };
        let timestamp = self.credential.now();
        let signature = sign_request(
            &self.credential.secret,
            method,
            path,
            body,
            timestamp,
            &nonce,
        );
        let mut headers = vec![
            ("Host".to_string(), format!("{}:{}", self.endpoint.host, self.endpoint.control_port)),
            ("X-AirSIM-VoWLAN-Version".to_string(), "1".to_string()),
            ("X-AirSIM-VoWLAN-Timestamp".to_string(), timestamp.to_string()),
            ("X-AirSIM-VoWLAN-Nonce".to_string(), nonce.clone()),
            ("X-AirSIM-VoWLAN-Signature".to_string(), signature),
            ("Connection".to_string(), "close".to_string()),
        ];
        if !body.is_empty() {
            headers.push(("Content-Type".to_string(), "application/json".to_string()));
        }
        let raw = http_exchange(
            &self.endpoint.host,
            self.endpoint.control_port,
            method,
            path,
            body,
            &headers,
            timeout,
        )?;
        Ok(HttpResponse {
            status: raw.status,
            body: raw.body,
            nonce,
        })
    }

    fn require_ok(&self, response: &HttpResponse) -> Result<(), ProtocolError> {
        if (200..300).contains(&response.status) {
            return Ok(());
        }
        let message = serde_json::from_slice::<Value>(&response.body)
            .ok()
            .and_then(|v| {
                v.get("error")
                    .and_then(|e| e.as_str())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| format!("HTTP {}", response.status));
        Err(ProtocolError::Http(response.status, message))
    }

    pub fn health(&self) -> Result<HealthIdentity, ProtocolError> {
        let mut response = self.request("GET", "/v1/health", &[], Duration::from_secs(6), None)?;
        if response.status == 401 {
            response = self.request("GET", "/v1/health", &[], Duration::from_secs(6), None)?;
        }
        self.require_ok(&response)?;
        let identity: HealthIdentity = serde_json::from_slice(&response.body)?;
        if !identity.ok {
            return Err(ProtocolError::msg("健康检查失败"));
        }
        let modern = identity.scoped_pcm() || identity.owned_dial();
        let agent_id = identity.agent_id.as_deref().filter(|v| !v.is_empty());
        if let Some(proof) = identity.identity_proof.as_deref().filter(|v| !v.is_empty()) {
            let agent_id = agent_id.ok_or_else(|| ProtocolError::msg("健康检查缺少 agent_id"))?;
            if !verify_health(&self.credential.secret, proof, &response.nonce, agent_id) {
                return Err(ProtocolError::msg("健康检查身份签名无效"));
            }
        } else if modern {
            return Err(ProtocolError::msg("健康检查缺少身份签名"));
        }
        if modern && agent_id.is_none() {
            return Err(ProtocolError::msg("健康检查缺少 agent_id"));
        }
        Ok(identity)
    }

    pub fn get_json<T: for<'de> Deserialize<'de>>(
        &self,
        path: &str,
        timeout: Duration,
    ) -> Result<T, ProtocolError> {
        let mut response = self.request("GET", path, &[], timeout, None)?;
        if response.status == 401 {
            response = self.request("GET", path, &[], timeout, None)?;
        }
        self.require_ok(&response)?;
        Ok(serde_json::from_slice(&response.body)?)
    }

    pub fn post_json(&self, path: &str, body: &Value, timeout: Duration) -> Result<Value, ProtocolError> {
        let bytes = serde_json::to_vec(body)?;
        let response = self.request("POST", path, &bytes, timeout, None)?;
        self.require_ok(&response)?;
        if response.body.is_empty() {
            return Ok(json!({}));
        }
        Ok(serde_json::from_slice(&response.body).unwrap_or_else(|_| json!({})))
    }

    pub fn call_status(&self) -> Result<CallStatus, ProtocolError> {
        self.get_json("/api/calls/status", Duration::from_secs(8))
    }

    pub fn wait_events(&self, after: u64, timeout_ms: u64) -> Result<AgentEventStatus, ProtocolError> {
        let path = format!("/api/events?after={after}&timeout_ms={timeout_ms}");
        let bounded = Duration::from_millis(timeout_ms.saturating_add(5_000).min(35_000));
        self.get_json(&path, bounded)
    }

    pub fn messages(&self) -> Result<Vec<SmsMessage>, ProtocolError> {
        match self.get_json::<Vec<SmsMessage>>("/api/sms", Duration::from_secs(8)) {
            Ok(v) => Ok(v),
            Err(_) => {
                let value: Value = self.get_json("/api/sms", Duration::from_secs(8))?;
                if let Some(arr) = value.as_array() {
                    Ok(arr
                        .iter()
                        .filter_map(|item| serde_json::from_value(item.clone()).ok())
                        .collect())
                } else if let Some(arr) = value.get("messages").and_then(|v| v.as_array()) {
                    Ok(arr
                        .iter()
                        .filter_map(|item| serde_json::from_value(item.clone()).ok())
                        .collect())
                } else {
                    Ok(Vec::new())
                }
            }
        }
    }

    pub fn dial(
        &self,
        number: &str,
        owned: bool,
        expected_agent: &str,
    ) -> Result<Option<(String, String)>, ProtocolError> {
        if owned {
            let operation_id = uuid::Uuid::new_v4().to_string().to_lowercase();
            return self
                .dial_owned(number, &operation_id, expected_agent)
                .map(Some);
        }
        self.post_json(
            "/api/calls/dial",
            &json!({ "number": number }),
            Duration::from_secs(15),
        )?;
        Ok(None)
    }

    pub fn dial_owned(
        &self,
        number: &str,
        operation_id: &str,
        expected_agent: &str,
    ) -> Result<(String, String), ProtocolError> {
        let nonce = make_nonce()?;
        let body = json!({
            "number": number,
            "operation_id": operation_id,
        });
        let bytes = serde_json::to_vec(&body)?;
        let response = self.request(
            "POST",
            "/api/calls/dial",
            &bytes,
            Duration::from_secs(15),
            Some(nonce.clone()),
        )?;
        self.require_ok(&response)?;
        #[derive(Deserialize)]
        struct Receipt {
            operation_id: Option<String>,
            android_id: Option<String>,
            backend_id: Option<String>,
            operation_proof: Option<String>,
        }
        let receipt: Receipt = serde_json::from_slice(&response.body)?;
        let android_id = receipt
            .android_id
            .filter(|v| !v.is_empty())
            .ok_or_else(|| ProtocolError::msg("拨号回执缺少通话身份"))?;
        let backend_id = receipt
            .backend_id
            .filter(|v| !v.is_empty())
            .ok_or_else(|| ProtocolError::msg("拨号回执缺少后端身份"))?;
        if receipt.operation_id.as_deref() != Some(operation_id) {
            return Err(ProtocolError::msg("拨号回执与本次操作不匹配"));
        }
        let proof = receipt
            .operation_proof
            .as_deref()
            .ok_or_else(|| ProtocolError::msg("拨号回执缺少签名"))?;
        if !verify_dial(
            &self.credential.secret,
            proof,
            &nonce,
            operation_id,
            &android_id,
            &backend_id,
        ) {
            return Err(ProtocolError::msg("拨号回执签名无效"));
        }
        let _ = expected_agent;
        Ok((android_id, backend_id))
    }

    pub fn answer(&self, call_id: Option<&str>) -> Result<(), ProtocolError> {
        let body = json!({ "call_id": call_id });
        self.post_json("/api/calls/answer", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn reject(&self, call_id: Option<&str>) -> Result<(), ProtocolError> {
        let body = json!({ "call_id": call_id });
        self.post_json("/api/calls/reject", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn hangup(&self, call_id: Option<&str>) -> Result<(), ProtocolError> {
        let target = match call_id {
            Some(id) if !id.is_empty() => id.to_string(),
            _ => {
                let status = self.call_status()?;
                match status.active {
                    Some(active) if !active.is_terminal() => active.id,
                    _ => return Ok(()),
                }
            }
        };
        let body = json!({ "call_id": target });
        self.post_json("/api/calls/hangup", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn dtmf(&self, digit: &str, call_id: Option<&str>) -> Result<(), ProtocolError> {
        let mut body = json!({ "digit": digit });
        if let Some(id) = call_id {
            body["call_id"] = json!(id);
        }
        self.post_json("/api/calls/dtmf", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn set_muted(&self, muted: bool) -> Result<(), ProtocolError> {
        self.post_json("/api/calls/audio/mute", &json!({ "muted": muted }), Duration::from_secs(8))?;
        Ok(())
    }

    pub fn send_sms(&self, phone: &str, message: &str) -> Result<bool, ProtocolError> {
        let value = self.post_json(
            "/api/sms/send",
            &json!({ "phone": phone, "message": message }),
            Duration::from_secs(80),
        )?;
        Ok(value.get("sent").and_then(|v| v.as_bool()).unwrap_or(true))
    }

    pub fn ack_sms(&self, ids: &[String]) -> Result<(), ProtocolError> {
        if ids.is_empty() {
            return Ok(());
        }
        self.post_json(
            "/api/sms/ack",
            &json!({ "ids": ids }),
            Duration::from_secs(5),
        )?;
        Ok(())
    }

    pub fn confirm_active(&self, backend_id: &str, android_id: &str) -> Result<bool, ProtocolError> {
        let status = self.call_status()?;
        Ok(match status.active {
            Some(call) => {
                call.id == backend_id
                    && call.android_id.as_deref() == Some(android_id)
                    && call.state == "active"
                    && !call.is_terminal()
            }
            None => false,
        })
    }

    pub fn pcm_handshake_line(&self) -> Result<String, ProtocolError> {
        let nonce = make_nonce()?;
        Ok(pcm_preface(&self.credential.secret, self.credential.now(), &nonce))
    }

    pub fn pcm_call_handshake_line(
        &self,
        agent_id: &str,
        backend_id: &str,
        android_id: &str,
    ) -> Result<String, ProtocolError> {
        let nonce = make_nonce()?;
        Ok(pcm_call_preface(
            &self.credential.secret,
            self.credential.now(),
            &nonce,
            agent_id,
            backend_id,
            android_id,
        )?)
    }
}

#[derive(Clone, Debug)]
pub struct PairingResult {
    pub agent_id: String,
    pub device_name: Option<String>,
    pub endpoint: Option<Endpoint>,
    pub credential: Credential,
}

#[derive(Deserialize)]
struct SessionInfo {
    product: String,
    version: i64,
    session_id: String,
    server_public_key: String,
    expires_at: f64,
    server_time: Option<f64>,
    #[serde(default)]
    capabilities: Option<Value>,
}

#[derive(Deserialize)]
struct ClaimResponse {
    configured: bool,
    agent_id: Option<String>,
    control_port: Option<u16>,
    pcm_port: Option<u16>,
    route_proof: Option<String>,
    #[serde(default)]
    registration_proof: Option<String>,
    #[serde(default)]
    android_device_name: Option<String>,
    #[serde(default)]
    device_name: Option<String>,
}

pub fn pair_manually(
    host: &str,
    pairing_port: u16,
    code: &str,
    pairing_client_id: Option<&str>,
) -> Result<PairingResult, ProtocolError> {
    if !permits_direct_ipv4(host) {
        return Err(ProtocolError::msg("请填写私网 IPv4 或 Tailscale 地址"));
    }
    if pairing_port == 0 {
        return Err(ProtocolError::msg("配对端口无效"));
    }
    if code.len() != 6 || !code.chars().all(|c| c.is_ascii_digit()) {
        return Err(ProtocolError::msg("请输入六位配对码"));
    }
    let info_raw = http_exchange(
        host,
        pairing_port,
        "GET",
        "/pair/v1/info",
        &[],
        &[
            ("Host".into(), format!("{host}:{pairing_port}")),
            ("Connection".into(), "close".into()),
        ],
        Duration::from_secs(8),
    )?;
    if info_raw.status != 200 {
        return Err(ProtocolError::msg("安卓未开放手动配对窗口"));
    }
    let info: SessionInfo = serde_json::from_slice(&info_raw.body)
        .map_err(|_| ProtocolError::msg("安卓配对窗口协议不受支持"))?;
    if info.product != "airsim-pair" || info.version != 1 || info.session_id.is_empty() {
        return Err(ProtocolError::msg("安卓配对窗口协议不受支持"));
    }
    let public = airsim_crypto::base64url_decode(&info.server_public_key)
        .map_err(|_| ProtocolError::msg("安卓配对公钥无效"))?;
    if public.len() != 32 {
        return Err(ProtocolError::msg("安卓配对公钥无效"));
    }
    let expires_secs = info.expires_at / 1000.0;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64();
    if expires_secs <= now {
        return Err(ProtocolError::msg("配对窗口已过期"));
    }
    let secret = random_secret()?;
    let send_client_id = pairing_client_id
        .filter(|id| id.len() == 36)
        .filter(|_| {
            info.capabilities
                .as_ref()
                .and_then(|v| v.get("pairing_client_id"))
                .and_then(|v| v.as_i64())
                == Some(1)
        });
    let encoded_secret = base64url_encode(&secret);
    let mut registration = json!({
        "cloud_enabled": false,
        "local_mode": true,
        "vowlan_secret": encoded_secret,
    });
    if let Some(id) = send_client_id {
        registration["pairing_client_id"] = json!(id);
    }
    let registration_bytes = serde_json::to_vec(&registration)?;
    let (client_public, sealed) =
        seal_registration(&registration_bytes, &public, &info.session_id, code)?;
    let client_key = base64url_encode(&client_public);
    let claim = json!({
        "version": 1,
        "session_id": info.session_id,
        "client_public_key": client_key,
        "sealed_registration": base64url_encode(&sealed),
        "want_direct_route": true,
    });
    let claim_bytes = serde_json::to_vec(&claim)?;
    let claim_raw = http_exchange(
        host,
        pairing_port,
        "POST",
        "/pair/v1/claim",
        &claim_bytes,
        &[
            ("Host".into(), format!("{host}:{pairing_port}")),
            ("Content-Type".into(), "application/json".into()),
            ("Connection".into(), "close".into()),
        ],
        Duration::from_secs(25),
    )?;
    match claim_raw.status {
        200 => {}
        401 => return Err(ProtocolError::msg("配对码不正确")),
        403 => return Err(ProtocolError::msg("需要同一私网才能配对")),
        410 => return Err(ProtocolError::msg("配对窗口已过期")),
        other => return Err(ProtocolError::Http(other, "配对被拒绝".into())),
    }
    let response: ClaimResponse = serde_json::from_slice(&claim_raw.body)?;
    if !response.configured {
        return Err(ProtocolError::msg("安卓未完成配对配置"));
    }
    let agent_id = response
        .agent_id
        .filter(|v| !v.is_empty())
        .ok_or_else(|| ProtocolError::msg("配对成功但未返回设备身份"))?;
    if let Some(ack) = response.registration_proof.as_deref().filter(|v| !v.is_empty()) {
        if !verify_pairing_ack(
            &secret,
            ack,
            &info.session_id,
            &client_key,
            &agent_id,
            &registration_bytes,
        ) {
            return Err(ProtocolError::msg("配对回执签名无效"));
        }
    }
    let route_ok = match (response.control_port, response.pcm_port, response.route_proof.as_deref()) {
        (Some(control_port), Some(pcm_port), Some(proof))
            if control_port >= 1024 && pcm_port >= 1024 =>
        {
            verify_direct_route(
                &secret,
                proof,
                &info.session_id,
                &client_key,
                &agent_id,
                control_port,
                pcm_port,
            )
            .then_some((control_port, pcm_port))
        }
        _ => None,
    };
    if route_ok.is_none() && !(send_client_id.is_some() && response.registration_proof.is_some()) {
        return Err(ProtocolError::msg("直连网关签名无效"));
    }
    let clock_offset = info.server_time.map(|ms| ms / 1000.0 - now).unwrap_or(0.0);
    Ok(PairingResult {
        agent_id,
        device_name: response.device_name.or(response.android_device_name),
        endpoint: match route_ok {
            Some((control_port, pcm_port)) => Some(Endpoint::parse(host, control_port, pcm_port)?),
            None => None,
        },
        credential: Credential::new(secret, clock_offset),
    })
}

struct RawHttp {
    status: u16,
    body: Vec<u8>,
}

fn http_exchange(
    host: &str,
    port: u16,
    method: &str,
    path: &str,
    body: &[u8],
    headers: &[(String, String)],
    timeout: Duration,
) -> Result<RawHttp, ProtocolError> {
    let addr = resolve_ipv4(host, port)?;
    let mut stream = TcpStream::connect_timeout(&addr, timeout)?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    let _ = stream.set_nodelay(true);
    let mut request = format!(
        "{method} {path} HTTP/1.1\r\nContent-Length: {}\r\n",
        body.len()
    );
    for (name, value) in headers {
        request.push_str(name);
        request.push_str(": ");
        request.push_str(value);
        request.push_str("\r\n");
    }
    request.push_str("\r\n");
    stream.write_all(request.as_bytes())?;
    if !body.is_empty() {
        stream.write_all(body)?;
    }
    stream.flush()?;
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    loop {
        match stream.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if buf.len() > 512 * 1024 {
                    break;
                }
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                break;
            }
            Err(error) => return Err(error.into()),
        }
    }
    let _ = stream.shutdown(Shutdown::Both);
    parse_http(&buf)
}

fn parse_http(buf: &[u8]) -> Result<RawHttp, ProtocolError> {
    let header_end = buf
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| ProtocolError::msg("安卓响应不完整"))?;
    let head = String::from_utf8_lossy(&buf[..header_end]);
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut content_length = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse().ok();
            }
        }
    }
    let mut body = buf[header_end + 4..].to_vec();
    if let Some(len) = content_length {
        body.truncate(len);
    }
    Ok(RawHttp { status, body })
}

fn resolve_ipv4(host: &str, port: u16) -> Result<SocketAddr, ProtocolError> {
    (host, port)
        .to_socket_addrs()?
        .find(|addr| addr.is_ipv4())
        .ok_or_else(|| ProtocolError::msg("无法解析 IPv4 地址"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_hosts_accepted() {
        assert!(permits_direct_ipv4("192.168.1.29"));
        assert!(permits_direct_ipv4("10.0.0.2"));
        assert!(permits_direct_ipv4("100.64.1.2"));
        assert!(!permits_direct_ipv4("8.8.8.8"));
        assert!(!permits_direct_ipv4("127.0.0.1"));
        assert!(!permits_direct_ipv4("example.com"));
    }

    #[test]
    fn incoming_wire_state_is_ringing() {
        let call = CallRecord {
            id: "c1".into(),
            index: 1,
            direction: "incoming".into(),
            state: "incoming".into(),
            number: Some("10086".into()),
            missed: false,
            android_id: Some("and".into()),
            started_at: None,
            updated_at: None,
            ended_at: None,
        };
        assert!(call.is_ringing());
        assert!(!call.is_terminal());
    }

    #[test]
    fn sms_identity_prefers_delivery_id() {
        let message = SmsMessage {
            sender: "10086".into(),
            content: "hi".into(),
            timestamp: "2026-01-01T00:00:00Z".into(),
            delivery_id: Some("abc".into()),
            direction: Some("incoming".into()),
            sim_slot: None,
        };
        assert_eq!(message.identity(), "delivery:abc");
    }
}
