//! VoWLAN HTTP control and manual pairing against the Android gateway.

use airsim_crypto::{
    base64url_encode, make_nonce, pcm_call_preface, pcm_preface, random_secret, seal_registration,
    sign_request, verify_dial, verify_direct_route, verify_health, verify_pairing_ack,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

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
    if host.parse::<std::net::Ipv4Addr>().is_err() {
        return false;
    }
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_agent_id: Option<String>,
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

// Both Standalone and AVF emit explicit null for idle. A missing snapshot
// field is a malformed response, not an instruction to end the current call.
fn required_active<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<CallRecord>, D::Error> {
    let active = Option::<CallRecord>::deserialize(d)?;
    if active
        .as_ref()
        .is_some_and(|c| c.id.trim().is_empty() || c.state.trim().is_empty())
    {
        return Err(serde::de::Error::custom("invalid active call"));
    }
    Ok(active)
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct CallStatus {
    #[serde(deserialize_with = "required_active")]
    pub active: Option<CallRecord>,
    pub history: Option<Vec<CallRecord>>,
    #[serde(default)]
    pub polling: bool,
    #[serde(default)]
    pub last_poll_error: String,
    pub revision: Option<u64>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SimSlot {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub number: String,
    #[serde(default)]
    pub default: bool,
    #[serde(default = "missing_index")]
    pub slot_index: i64,
    #[serde(default = "missing_index")]
    pub sub_id: i64,
    #[serde(default)]
    pub carrier_name: String,
    #[serde(default)]
    pub is_embedded: bool,
    #[serde(default)]
    pub is_default_voice: bool,
    #[serde(default)]
    pub is_default_sms: bool,
}

fn missing_index() -> i64 {
    -1
}

impl SimSlot {
    pub fn slot_title(&self) -> Option<String> {
        (0..8)
            .contains(&self.slot_index)
            .then(|| format!("SIM {}", self.slot_index + 1))
    }

    pub fn short_label(&self) -> String {
        if (0..8).contains(&self.slot_index) {
            format!(
                "{}{}",
                if self.is_embedded { "eSIM " } else { "SIM " },
                self.slot_index + 1
            )
        } else if !self.label.trim().is_empty() {
            self.label.trim().to_string()
        } else {
            "SIM".to_string()
        }
    }

    pub fn display_name(&self) -> String {
        let label = self.label.trim();
        let number = self.number.trim();
        if !label.is_empty() && !number.is_empty() {
            format!("{label} · {number}")
        } else if !label.is_empty() {
            label.to_string()
        } else if !number.is_empty() {
            format!("{} · {number}", self.short_label())
        } else {
            self.short_label()
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentEventStatus {
    pub revision: u64,
    #[serde(default)]
    pub sms_revision: u64,
    #[serde(default)]
    pub sms_pending: i64,
    pub call: CallStatus,
    #[serde(default)]
    pub sim_slots: Option<Vec<SimSlot>>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SmsMessage {
    #[serde(default)]
    pub sender: String,
    #[serde(default)]
    pub content: String,
    #[serde(default)]
    pub timestamp: String,
    #[serde(default)]
    pub delivery_id: Option<String>,
    #[serde(default)]
    pub direction: Option<String>,
    #[serde(default, deserialize_with = "optional_slot")]
    pub sim_slot: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sim_sub_id: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sim_number: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sim_carrier: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_agent_id: Option<String>,
}

fn optional_slot<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(match Value::deserialize(d)? {
        Value::String(s) => Some(s),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    })
}

impl SmsMessage {
    fn from_wire(mut item: Value) -> Option<Self> {
        let fields = item.as_object_mut()?;
        for (key, alias) in [("sender", "sms_address"), ("content", "message")] {
            if fields
                .get(key)
                .and_then(Value::as_str)
                .unwrap_or("")
                .is_empty()
            {
                let fallback = fields
                    .get(alias)
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                fields.insert(key.to_owned(), json!(fallback));
            }
        }
        if fields
            .get("timestamp")
            .and_then(Value::as_str)
            .unwrap_or("")
            .is_empty()
        {
            let ms = fields
                .get("received_at_ms")
                .and_then(Value::as_i64)
                .filter(|v| *v > 0)?;
            fields.insert(
                "timestamp".into(),
                json!(format!("{}.{:03}", ms / 1000, ms % 1000)),
            );
        }
        // Strip malformed optional line metadata so it cannot reject an otherwise valid SMS.
        if fields
            .get("sim_sub_id")
            .and_then(Value::as_i64)
            .filter(|v| (0..i32::MAX as i64).contains(v))
            .is_none()
        {
            fields.remove("sim_sub_id");
        }
        for key in ["sim_number", "sim_carrier"] {
            if fields
                .get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .is_none()
            {
                fields.remove(key);
            }
        }
        let mut message: Self = serde_json::from_value(item).ok()?;
        message.source_agent_id = None;
        message.direction = Some("incoming".into());
        (!message.content.is_empty()).then_some(message)
    }
    pub fn is_outgoing(&self) -> bool {
        self.direction.as_deref() == Some("outgoing")
    }

    pub fn identity(&self) -> String {
        if let Some(id) = self.delivery_id.as_deref().filter(|v| !v.is_empty()) {
            match &self.source_agent_id {
                Some(agent) => format!("delivery:{}:{agent}:{id}", agent.len()),
                None => format!("delivery:{id}"),
            }
        } else {
            format!(
                "{}\0{}\0{}\0{}\0{}",
                self.source_agent_id.as_deref().unwrap_or_default(),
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
    #[serde(default)]
    pub sim_slots: Option<Vec<SimSlot>>,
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
            (
                "Host".to_string(),
                format!("{}:{}", self.endpoint.host, self.endpoint.control_port),
            ),
            ("X-AirSIM-VoWLAN-Version".to_string(), "1".to_string()),
            (
                "X-AirSIM-VoWLAN-Timestamp".to_string(),
                timestamp.to_string(),
            ),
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
            .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(str::to_string))
            .unwrap_or_else(|| format!("HTTP {}", response.status));
        Err(ProtocolError::Http(response.status, message))
    }

    pub fn health(&self, expected_agent: &str) -> Result<HealthIdentity, ProtocolError> {
        let mut response = self.request("GET", "/v1/health", &[], Duration::from_secs(6), None)?;
        if response.status == 401 {
            response = self.request("GET", "/v1/health", &[], Duration::from_secs(6), None)?;
        }
        self.require_ok(&response)?;
        let identity: HealthIdentity = serde_json::from_slice(&response.body)?;
        if !identity.ok {
            return Err(ProtocolError::msg("健康检查失败"));
        }
        self.validate_health(identity, &response.nonce, expected_agent)
    }

    fn validate_health(
        &self,
        identity: HealthIdentity,
        nonce: &str,
        expected_agent: &str,
    ) -> Result<HealthIdentity, ProtocolError> {
        if expected_agent.is_empty() || identity.agent_id.as_deref() != Some(expected_agent) {
            return Err(ProtocolError::msg("网关与已配对安卓身份不匹配"));
        }
        let proof = identity.identity_proof.as_deref().unwrap_or("");
        if !verify_health(&self.credential.secret, proof, nonce, expected_agent) {
            return Err(ProtocolError::msg("健康检查身份签名无效"));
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

    pub fn post_json(
        &self,
        path: &str,
        body: &Value,
        timeout: Duration,
    ) -> Result<Value, ProtocolError> {
        let bytes = serde_json::to_vec(body)?;
        let response = self.request("POST", path, &bytes, timeout, None)?;
        self.require_ok(&response)?;
        Self::post_receipt(path, &response.body)
    }

    fn post_receipt(path: &str, body: &[u8]) -> Result<Value, ProtocolError> {
        let value: Value = serde_json::from_slice(body)?;
        if !value.is_object()
            || value.get("error").is_some()
            || value.get("success").is_some_and(|v| v != true)
        {
            return Err(ProtocolError::msg("安卓未确认操作"));
        }
        let field = match path {
            "/api/calls/dial" => {
                // AVF can deduplicate a dial against an existing same-number call.
                // It did not create a call for us, so we must not claim its media.
                if value.get("deduplicated").is_some_and(|v| v != false) {
                    return Err(ProtocolError::msg("安卓已有同号码通话，未接管该通话"));
                }
                "dialing"
            }
            "/api/calls/answer" => "answered",
            "/api/calls/reject" => "rejected",
            "/api/calls/hangup" => "hung_up",
            "/api/calls/dtmf" | "/api/sms/send" => "sent",
            "/api/sms/ack" => {
                if value["accepted"] == true || value["acknowledged"].as_u64().is_some() {
                    return Ok(value);
                }
                return Err(ProtocolError::msg("安卓未确认短信收件"));
            }
            _ => return Ok(value),
        };
        if value[field] != true {
            return Err(ProtocolError::msg("安卓未确认通话操作"));
        }
        Ok(value)
    }

    pub fn call_status(&self) -> Result<CallStatus, ProtocolError> {
        self.get_json("/api/calls/status", Duration::from_secs(8))
    }

    pub fn wait_events(
        &self,
        after: u64,
        timeout_ms: u64,
    ) -> Result<AgentEventStatus, ProtocolError> {
        let path = format!("/api/events?after={after}&timeout_ms={timeout_ms}");
        let bounded = Duration::from_millis(timeout_ms.saturating_add(5_000).min(35_000));
        self.get_json(&path, bounded)
    }

    pub fn messages(&self) -> Result<Vec<SmsMessage>, ProtocolError> {
        let value: Value = self.get_json("/api/sms", Duration::from_secs(8))?;
        let items = value
            .as_array()
            .or_else(|| value.get("messages")?.as_array())
            .ok_or_else(|| ProtocolError::msg("短信响应无效"))?;
        Ok(items
            .iter()
            .cloned()
            .filter_map(SmsMessage::from_wire)
            .collect())
    }

    pub fn dial(
        &self,
        number: &str,
        owned: bool,
    ) -> Result<Option<(String, String)>, ProtocolError> {
        self.dial_with_sim(number, owned, None)
    }

    pub fn dial_with_sim(
        &self,
        number: &str,
        owned: bool,
        sim_account: Option<&str>,
    ) -> Result<Option<(String, String)>, ProtocolError> {
        if owned {
            let operation_id = uuid::Uuid::new_v4().to_string().to_lowercase();
            return self
                .dial_owned_with_sim(number, &operation_id, sim_account)
                .map(Some);
        }
        let mut body = json!({ "number": number });
        if let Some(slot) = sim_account.map(str::trim).filter(|s| !s.is_empty()) {
            body["sim_account"] = json!(slot);
        }
        self.post_json("/api/calls/dial", &body, Duration::from_secs(15))?;
        Ok(None)
    }

    pub fn dial_owned(
        &self,
        number: &str,
        operation_id: &str,
    ) -> Result<(String, String), ProtocolError> {
        self.dial_owned_with_sim(number, operation_id, None)
    }

    pub fn dial_owned_with_sim(
        &self,
        number: &str,
        operation_id: &str,
        sim_account: Option<&str>,
    ) -> Result<(String, String), ProtocolError> {
        let nonce = make_nonce()?;
        let mut body = json!({
            "number": number,
            "operation_id": operation_id,
        });
        if let Some(slot) = sim_account.map(str::trim).filter(|s| !s.is_empty()) {
            body["sim_account"] = json!(slot);
        }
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
        let receipt: Receipt =
            serde_json::from_value(Self::post_receipt("/api/calls/dial", &response.body)?)?;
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
        if [&android_id, &backend_id]
            .iter()
            .any(|id| id.len() > 128 || id.trim().is_empty() || id.chars().any(char::is_control))
        {
            return Err(ProtocolError::msg("拨号回执身份无效"));
        }
        Ok((android_id, backend_id))
    }

    pub fn answer(&self, call_id: &str) -> Result<(), ProtocolError> {
        let body = json!({ "call_id": call_id });
        self.post_json("/api/calls/answer", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn reject(&self, call_id: &str) -> Result<(), ProtocolError> {
        let body = json!({ "call_id": call_id });
        self.post_json("/api/calls/reject", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn hangup(&self, target: &str) -> Result<(), ProtocolError> {
        if target.is_empty() {
            return Err(ProtocolError::msg("通话身份无效"));
        }
        let body = json!({ "call_id": target });
        self.post_json("/api/calls/hangup", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn dtmf(&self, digit: &str, call_id: &str) -> Result<(), ProtocolError> {
        let body = json!({ "digit": digit, "call_id": call_id });
        self.post_json("/api/calls/dtmf", &body, Duration::from_secs(8))?;
        Ok(())
    }

    pub fn set_muted(&self, muted: bool) -> Result<(), ProtocolError> {
        self.post_json(
            "/api/calls/audio/mute",
            &json!({ "muted": muted }),
            Duration::from_secs(8),
        )?;
        Ok(())
    }

    pub fn send_sms(&self, phone: &str, message: &str) -> Result<bool, ProtocolError> {
        self.send_sms_with_sim(phone, message, None)
    }

    pub fn send_sms_with_sim(
        &self,
        phone: &str,
        message: &str,
        sim_account: Option<&str>,
    ) -> Result<bool, ProtocolError> {
        let mut body = json!({ "phone": phone, "message": message });
        if let Some(slot) = sim_account.map(str::trim).filter(|s| !s.is_empty()) {
            body["sim_account"] = json!(slot);
        }
        let value = self.post_json("/api/sms/send", &body, Duration::from_secs(80))?;
        Ok(value.get("sent").and_then(|v| v.as_bool()) == Some(true))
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

    pub fn confirm_active(
        &self,
        backend_id: &str,
        android_id: &str,
    ) -> Result<bool, ProtocolError> {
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
        Ok(pcm_preface(
            &self.credential.secret,
            self.credential.now(),
            &nonce,
        ))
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
    let host = host.trim();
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
    if expires_secs <= info.server_time.map(|ms| ms / 1000.0).unwrap_or(now) {
        return Err(ProtocolError::msg("配对窗口已过期"));
    }
    let secret = random_secret()?;
    let send_client_id = pairing_client_id.filter(|id| id.len() == 36).filter(|_| {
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
    claim_status_error(claim_raw.status)?;
    let response: ClaimResponse = serde_json::from_slice(&claim_raw.body)?;
    if !response.configured {
        return Err(ProtocolError::msg("安卓未完成配对配置"));
    }
    let agent_id = response
        .agent_id
        .filter(|v| !v.is_empty())
        .ok_or_else(|| ProtocolError::msg("配对成功但未返回设备身份"))?;
    let ack_verified = if let Some(ack) = response.registration_proof.as_deref() {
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
        true
    } else {
        false
    };
    let route_ok = match (
        response.control_port,
        response.pcm_port,
        response.route_proof.as_deref(),
    ) {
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
    if route_ok.is_none() && !(send_client_id.is_some() && ack_verified) {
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

fn claim_status_error(status: u16) -> Result<(), ProtocolError> {
    match status {
        200 => Ok(()),
        401 => Err(ProtocolError::msg("配对码不正确")),
        403 => Err(ProtocolError::msg("需要同一私网才能配对")),
        409 => Err(ProtocolError::msg("安卓正在通话中，请在挂断后重新配对")),
        410 => Err(ProtocolError::msg("配对窗口已过期")),
        other => Err(ProtocolError::Http(other, "配对被拒绝".into())),
    }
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
    let deadline = Instant::now() + timeout;
    loop {
        let left = deadline
            .checked_duration_since(Instant::now())
            .ok_or_else(|| ProtocolError::msg("安卓响应超时"))?;
        stream.set_read_timeout(Some(left))?;
        match stream.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if buf.len() > 512 * 1024 {
                    return Err(ProtocolError::msg("安卓响应过大"));
                }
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
    let mut status_line = lines.next().unwrap_or("").split_ascii_whitespace();
    if !matches!(status_line.next(), Some("HTTP/1.0" | "HTTP/1.1")) {
        return Err(ProtocolError::msg("响应协议无效"));
    }
    let status = status_line
        .next()
        .filter(|v| v.len() == 3 && v.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|s| s.parse().ok())
        .filter(|n| (100..=599).contains(n))
        .ok_or_else(|| ProtocolError::msg("响应状态无效"))?;
    let mut content_length = None;
    for line in lines {
        let (k, v) = line
            .split_once(':')
            .ok_or_else(|| ProtocolError::msg("响应头无效"))?;
        if k.trim().eq_ignore_ascii_case("transfer-encoding") {
            return Err(ProtocolError::msg("不支持的响应传输编码"));
        }
        if k.trim().eq_ignore_ascii_case("content-length") {
            if content_length.is_some() || !v.trim().bytes().all(|b| b.is_ascii_digit()) {
                return Err(ProtocolError::msg("响应长度无效"));
            }
            content_length = Some(
                v.trim()
                    .parse::<usize>()
                    .map_err(|_| ProtocolError::msg("响应长度无效"))?,
            );
        }
    }
    let body = buf[header_end + 4..].to_vec();
    if let Some(len) = content_length {
        if body.len() != len {
            return Err(ProtocolError::msg("安卓响应不完整"));
        }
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
    fn telecom_requires_action_specific_positive_receipts() {
        for (action, field) in [
            ("dial", "dialing"),
            ("answer", "answered"),
            ("reject", "rejected"),
            ("hangup", "hung_up"),
            ("dtmf", "sent"),
        ] {
            let path = format!("/api/calls/{action}");
            let accepts = |body: &str| SignedClient::post_receipt(&path, body.as_bytes()).is_ok();
            assert!(accepts(&json!({(field): true}).to_string()));
            for invalid in ["", "{}", r#"{"success":true}"#] {
                assert!(!accepts(invalid));
            }
            for invalid in [json!(false), json!("true"), json!(1), Value::Null] {
                assert!(!accepts(&json!({(field): invalid}).to_string()));
            }
            assert!(!accepts(
                &json!({(field): true, "success":false}).to_string()
            ));
        }
        assert!(SignedClient::post_receipt(
            "/api/calls/dial",
            br#"{"dialing":true,"deduplicated":true,"android_id":"old","backend_id":"old"}"#
        )
        .is_err());
        assert!(SignedClient::post_receipt(
            "/api/calls/dial",
            br#"{"dialing":true,"deduplicated":false}"#
        )
        .is_ok());
    }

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
            source_agent_id: None,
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
    fn health_must_prove_the_paired_identity_even_for_v1() {
        let secret = [9u8; 32];
        let client = SignedClient::new(
            Endpoint::parse("10.0.0.1", 18080, 18081).unwrap(),
            Credential::new(secret, 0.0),
        );
        let mut value: HealthIdentity =
            serde_json::from_value(json!({"ok":true,"agent_id":"paired"})).unwrap();
        assert!(client
            .validate_health(value.clone(), "nonce", "paired")
            .is_err());
        value.identity_proof = Some(airsim_crypto::health_proof(&secret, "nonce", "paired"));
        assert!(client
            .validate_health(value.clone(), "nonce", "different")
            .is_err());
        assert!(client
            .validate_health(value.clone(), "new", "paired")
            .is_err());
        assert!(!client
            .validate_health(value, "nonce", "paired")
            .unwrap()
            .scoped_pcm());
    }

    #[test]
    fn sms_aliases_and_missing_content() {
        let msg = SmsMessage::from_wire(json!({"sms_address":"test","sender":"", "message":"demo", "received_at_ms":1700000000000i64,"sim_slot":1})).unwrap();
        assert_eq!(msg.sim_slot.as_deref(), Some("1"));
        assert_eq!(msg.sender, "test");
        assert!(SmsMessage::from_wire(json!({"delivery_id":"skip","timestamp":"x"})).is_none());
    }

    #[test]
    fn truncated_response_is_not_success() {
        assert!(parse_http(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{}").is_err());
        assert!(
            parse_http(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 2\r\n\r\n{}")
                .is_err()
        );
        assert!(parse_http(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{}").is_err());
        assert!(parse_http(b"INVALID 200 OK\r\n\r\n{}").is_err());
        assert_eq!(
            parse_http(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
                .unwrap()
                .status,
            200
        );
    }

    #[test]
    fn call_snapshot_requires_explicit_idle() {
        assert!(serde_json::from_value::<CallStatus>(json!({"history":[]})).is_err());
        assert!(serde_json::from_value::<CallStatus>(json!({"active":{"id":"x"}})).is_err());
        assert!(serde_json::from_value::<CallStatus>(json!({"active":null}))
            .unwrap()
            .active
            .is_none());
    }

    #[test]
    fn ack_handles_standalone_and_idempotent_avf_receipts_only() {
        let accepts = |s: &str| SignedClient::post_receipt("/api/sms/ack", s.as_bytes()).is_ok();
        assert!(accepts(r#"{"accepted":true}"#));
        assert!(accepts(r#"{"acknowledged":0}"#));
        for bad in [
            "{}",
            r#"{"accepted":1}"#,
            r#"{"acknowledged":false}"#,
            r#"{"acknowledged":-1}"#,
        ] {
            assert!(!accepts(bad));
        }
    }

    #[test]
    fn sms_identity_prefers_delivery_id() {
        let message = SmsMessage {
            sender: "10086".into(),
            content: "hi".into(),
            timestamp: "2026-01-01T00:00:00Z".into(),
            delivery_id: Some("abc".into()),
            source_agent_id: None,
            direction: Some("incoming".into()),
            sim_slot: None,
            sim_sub_id: None,
            sim_number: None,
            sim_carrier: None,
        };
        assert_eq!(message.identity(), "delivery:abc");
    }

    #[test]
    fn pairing_claim_status_reports_call_in_progress() {
        assert!(claim_status_error(200).is_ok());
        assert_eq!(
            claim_status_error(409).unwrap_err().to_string(),
            "安卓正在通话中，请在挂断后重新配对"
        );
        assert_eq!(
            claim_status_error(410).unwrap_err().to_string(),
            "配对窗口已过期"
        );
    }

    #[test]
    fn sms_wire_tolerates_malformed_line_metadata() {
        let msg = SmsMessage::from_wire(json!({
            "sender": "10086",
            "content": "hello",
            "timestamp": "2026-01-01T00:00:00Z",
            "sim_slot": "SIM 2",
            "sim_sub_id": true,
            "sim_number": 123,
            "sim_carrier": "  "
        }))
        .unwrap();
        assert_eq!(msg.sim_slot.as_deref(), Some("SIM 2"));
        assert_eq!(msg.sim_sub_id, None);
        assert_eq!(msg.sim_number, None);
        assert_eq!(msg.sim_carrier, None);

        let full = SmsMessage::from_wire(json!({
            "sender": "10086",
            "content": "hello",
            "timestamp": "2026-01-01T00:00:00Z",
            "sim_slot": "SIM 1",
            "sim_sub_id": 7,
            "sim_number": "+86 13800138000",
            "sim_carrier": "CMCC"
        }))
        .unwrap();
        assert_eq!(full.sim_sub_id, Some(7));
        assert_eq!(full.sim_number.as_deref(), Some("+86 13800138000"));
        assert_eq!(full.sim_carrier.as_deref(), Some("CMCC"));
    }
}
