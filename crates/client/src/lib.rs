//! Persistent store, VoWLAN session, mock mode and snapshot for the QML bridge.

use airsim_audio::CallAudio;
use airsim_protocol::{
    pair_manually, CallRecord, CallStatus, Credential, Endpoint, ProtocolError, SignedClient,
    SmsMessage,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const STORE_FILE: &str = "store.json";
const SMS_LIMIT: usize = 400;
const HISTORY_LIMIT: usize = 80;

#[derive(Clone, Debug, Serialize, Deserialize)]
struct StoredPairing {
    agent_id: String,
    device_name: Option<String>,
    host: String,
    control_port: u16,
    pcm_port: u16,
    secret: String,
    clock_offset: f64,
    phone_number: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
struct StoreData {
    pairing: Option<StoredPairing>,
    sms: Vec<SmsMessage>,
    recents: Vec<CallRecord>,
    deleted_sms: Vec<String>,
}

#[derive(Clone, Debug, Default)]
struct LiveState {
    online: bool,
    connecting: bool,
    device_name: String,
    phone_number: String,
    agent_id: String,
    error: String,
    status_text: String,
    dial_number: String,
    compose_number: String,
    compose_body: String,
    sms_draft_sender: String,
    selected_tab: String,
    call: Option<CallRecord>,
    call_audio_active: bool,
    call_muted: bool,
    pcm_ready: bool,
    mock: bool,
}

pub struct App {
    data_dir: PathBuf,
    store: Mutex<StoreData>,
    live: Mutex<LiveState>,
    client: Mutex<Option<SignedClient>>,
    audio: CallAudio,
    mock: bool,
    mock_revision: Mutex<u64>,
    last_event_revision: Mutex<u64>,
    stop_poll: Arc<Mutex<bool>>,
}

impl App {
    pub fn open(data_dir: PathBuf, mock: bool) -> Self {
        std::fs::create_dir_all(&data_dir).ok();
        let store = load_store(&data_dir);
        let mut live = LiveState {
            selected_tab: "dial".into(),
            mock,
            status_text: if mock {
                "演示模式".into()
            } else if store.pairing.is_some() {
                "正在连接…".into()
            } else {
                "尚未配对".into()
            },
            ..LiveState::default()
        };
        if let Some(pairing) = &store.pairing {
            live.agent_id = pairing.agent_id.clone();
            live.device_name = pairing
                .device_name
                .clone()
                .unwrap_or_else(|| "Android".into());
            live.phone_number = pairing.phone_number.clone().unwrap_or_default();
        }
        let app = Self {
            data_dir,
            store: Mutex::new(store),
            live: Mutex::new(live),
            client: Mutex::new(None),
            audio: CallAudio::new(),
            mock,
            mock_revision: Mutex::new(1),
            last_event_revision: Mutex::new(0),
            stop_poll: Arc::new(Mutex::new(false)),
        };
        if mock {
            app.seed_mock();
        } else if app.store.lock().unwrap().pairing.is_some() {
            app.reconnect();
        }
        if !mock {
            app.start_poller();
        }
        app
    }

    fn start_poller(&self) {
        // Real polling is driven from the API wait loop so HTTP handlers stay
        // responsive. This flag only lets tests/stop paths skip work.
        *self.stop_poll.lock().unwrap() = false;
    }

    pub fn pump(&self) {
        if self.mock || *self.stop_poll.lock().unwrap() {
            return;
        }
        // Short health/status refresh; long-poll lives in poll_once().
    }

    fn seed_mock(&self) {
        let mut store = self.store.lock().unwrap();
        if store.pairing.is_none() {
            store.pairing = Some(StoredPairing {
                agent_id: "mock-agent".into(),
                device_name: Some("演示安卓".into()),
                host: "192.168.1.8".into(),
                control_port: 18080,
                pcm_port: 18081,
                secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into(),
                clock_offset: 0.0,
                phone_number: Some("13800138000".into()),
            });
        }
        if store.sms.is_empty() {
            store.sms.push(SmsMessage {
                sender: "10086".into(),
                content: "您的验证码是 482916，5 分钟内有效。".into(),
                timestamp: "2026-01-02T08:12:00Z".into(),
                delivery_id: Some("mock-1".into()),
                direction: Some("incoming".into()),
                sim_slot: Some("SIM 1".into()),
            });
            store.sms.push(SmsMessage {
                sender: "10086".into(),
                content: "收到，谢谢。".into(),
                timestamp: "2026-01-02T08:13:00Z".into(),
                delivery_id: Some("mock-2".into()),
                direction: Some("outgoing".into()),
                sim_slot: Some("SIM 1".into()),
            });
        }
        if store.recents.is_empty() {
            store.recents.push(CallRecord {
                id: "mock-call-1".into(),
                index: 1,
                direction: "outgoing".into(),
                state: "ended".into(),
                number: Some("10086".into()),
                missed: false,
                android_id: Some("mock-call-1".into()),
                started_at: Some("2026-01-02T07:01:00Z".into()),
                updated_at: Some("2026-01-02T07:03:00Z".into()),
                ended_at: Some("2026-01-02T07:03:00Z".into()),
            });
        }
        let mut live = self.live.lock().unwrap();
        live.online = true;
        live.device_name = "演示安卓".into();
        live.phone_number = "13800138000".into();
        live.agent_id = "mock-agent".into();
        live.status_text = "VoWLAN 在线 · 演示".into();
        drop(live);
        drop(store);
        self.persist();
    }

    fn persist(&self) {
        let store = self.store.lock().unwrap();
        let path = self.data_dir.join(STORE_FILE);
        if let Ok(bytes) = serde_json::to_vec_pretty(&*store) {
            let _ = atomic_write(&path, &bytes);
        }
    }

    fn reconnect(&self) {
        let pairing = {
            let store = self.store.lock().unwrap();
            store.pairing.clone()
        };
        let Some(pairing) = pairing else { return };
        let mut live = self.live.lock().unwrap();
        live.connecting = true;
        live.error.clear();
        live.status_text = "正在验证直连网关…".into();
        drop(live);
        match Endpoint::parse(&pairing.host, pairing.control_port, pairing.pcm_port)
            .and_then(|endpoint| {
                Credential::from_encoded(&pairing.secret, pairing.clock_offset)
                    .map(|credential| SignedClient::new(endpoint, credential))
            })
            .and_then(|client| {
                let identity = client.health()?;
                Ok((client, identity))
            }) {
            Ok((client, identity)) => {
                {
                    let mut live = self.live.lock().unwrap();
                    live.online = true;
                    live.connecting = false;
                    live.agent_id = identity.agent_id.clone().unwrap_or(pairing.agent_id.clone());
                    live.device_name = identity
                        .device_name
                        .or(pairing.device_name)
                        .unwrap_or_else(|| "Android".into());
                    live.phone_number = identity
                        .phone_number
                        .or(pairing.phone_number)
                        .unwrap_or_default();
                    live.status_text = format!("VoWLAN 在线 · {}", live.device_name);
                    live.error.clear();
                }
                *self.client.lock().unwrap() = Some(client);
                self.refresh_from_network();
            }
            Err(error) => {
                let mut live = self.live.lock().unwrap();
                live.online = false;
                live.connecting = false;
                live.error = error.to_string();
                live.status_text = "离线".into();
            }
        }
    }

    fn refresh_from_network(&self) {
        let client = self.client.lock().unwrap().clone();
        let Some(client) = client else { return };
        if let Ok(status) = client.call_status() {
            self.apply_call_status(status);
        }
        if let Ok(messages) = client.messages() {
            self.merge_sms(messages);
        }
    }

    fn apply_call_status(&self, status: CallStatus) {
        let mut store = self.store.lock().unwrap();
        if let Some(history) = status.history.clone() {
            for record in history {
                upsert_recent(&mut store.recents, record);
            }
        }
        if let Some(active) = status.active.clone() {
            upsert_recent(&mut store.recents, active.clone());
            let mut live = self.live.lock().unwrap();
            let started = live
                .call
                .as_ref()
                .map(|c| c.id.as_str())
                != Some(active.id.as_str())
                && !active.is_terminal();
            live.call = Some(active.clone());
            drop(live);
            drop(store);
            self.persist();
            if started && active.state != "ringing" {
                self.ensure_pcm();
            }
            if active.is_terminal() {
                self.stop_pcm();
                self.live.lock().unwrap().call = None;
            }
            return;
        }
        drop(store);
        self.persist();
        if self.live.lock().unwrap().call.is_some() {
            self.stop_pcm();
            self.live.lock().unwrap().call = None;
        }
    }

    fn merge_sms(&self, messages: Vec<SmsMessage>) {
        let mut store = self.store.lock().unwrap();
        let deleted: std::collections::HashSet<_> =
            store.deleted_sms.iter().cloned().collect();
        for message in messages {
            if deleted.contains(&message.identity()) {
                continue;
            }
            if store
                .sms
                .iter()
                .any(|existing| existing.identity() == message.identity())
            {
                continue;
            }
            store.sms.push(message);
        }
        store.sms.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
        if store.sms.len() > SMS_LIMIT {
            store.sms.truncate(SMS_LIMIT);
        }
        drop(store);
        self.persist();
    }

    fn ensure_pcm(&self) {
        if self.mock {
            let mut live = self.live.lock().unwrap();
            live.pcm_ready = true;
            live.call_audio_active = true;
            return;
        }
        let client = self.client.lock().unwrap().clone();
        let Some(client) = client else { return };
        let handshake = match client.pcm_handshake_line() {
            Ok(v) => v,
            Err(error) => {
                self.live.lock().unwrap().error = error.to_string();
                return;
            }
        };
        let endpoint = client.endpoint().clone();
        match connect_pcm(&endpoint.host, endpoint.pcm_port, handshake.as_bytes()) {
            Ok(stream) => {
                if let Err(error) = self.audio.start(stream) {
                    self.live.lock().unwrap().error = error;
                    return;
                }
                let mut live = self.live.lock().unwrap();
                live.pcm_ready = true;
                live.call_audio_active = true;
            }
            Err(error) => {
                self.live.lock().unwrap().error = error;
            }
        }
    }

    fn stop_pcm(&self) {
        self.audio.stop();
        let mut live = self.live.lock().unwrap();
        live.pcm_ready = false;
        live.call_audio_active = false;
        live.call_muted = false;
    }

    pub fn snapshot(&self) -> Value {
        let store = self.store.lock().unwrap();
        let live = self.live.lock().unwrap();
        let conversations = group_sms(&store.sms);
        json!({
            "online": live.online,
            "connecting": live.connecting,
            "mock": live.mock,
            "status": live.status_text,
            "error": live.error,
            "deviceName": live.device_name,
            "phoneNumber": live.phone_number,
            "agentId": live.agent_id,
            "paired": store.pairing.is_some(),
            "host": store.pairing.as_ref().map(|p| p.host.clone()).unwrap_or_default(),
            "controlPort": store.pairing.as_ref().map(|p| p.control_port).unwrap_or(0),
            "pcmPort": store.pairing.as_ref().map(|p| p.pcm_port).unwrap_or(0),
            "dialNumber": live.dial_number,
            "composeNumber": live.compose_number,
            "composeBody": live.compose_body,
            "selectedTab": live.selected_tab,
            "call": live.call.as_ref().map(call_json),
            "callAudioActive": live.call_audio_active,
            "callMuted": live.call_muted,
            "pcmReady": live.pcm_ready,
            "captureOk": self.audio.capture_ok(),
            "playbackOk": self.audio.playback_ok(),
            "audioError": self.audio.last_error(),
            "recents": store.recents.iter().map(call_json).collect::<Vec<_>>(),
            "sms": store.sms.iter().map(sms_json).collect::<Vec<_>>(),
            "conversations": conversations,
            "smsDraftSender": live.sms_draft_sender,
        })
    }

    pub fn set_tab(&self, tab: &str) {
        self.live.lock().unwrap().selected_tab = tab.to_string();
    }

    pub fn set_dial_number(&self, number: &str) {
        self.live.lock().unwrap().dial_number = sanitize_number(number);
    }

    pub fn set_compose(&self, number: Option<&str>, body: Option<&str>) {
        let mut live = self.live.lock().unwrap();
        if let Some(number) = number {
            live.compose_number = sanitize_number(number);
        }
        if let Some(body) = body {
            live.compose_body = body.chars().take(480).collect();
        }
    }

    pub fn pair(&self, host: &str, port: u16, code: &str) -> Result<(), String> {
        if self.mock {
            self.seed_mock();
            return Ok(());
        }
        self.live.lock().unwrap().connecting = true;
        match pair_manually(host, port, code) {
            Ok(result) => {
                {
                    let mut store = self.store.lock().unwrap();
                    store.pairing = Some(StoredPairing {
                        agent_id: result.agent_id.clone(),
                        device_name: result.device_name.clone(),
                        host: result.endpoint.host.clone(),
                        control_port: result.endpoint.control_port,
                        pcm_port: result.endpoint.pcm_port,
                        secret: result.credential.encoded(),
                        clock_offset: result.credential.clock_offset,
                        phone_number: None,
                    });
                }
                self.persist();
                *self.client.lock().unwrap() =
                    Some(SignedClient::new(result.endpoint, result.credential));
                self.reconnect();
                Ok(())
            }
            Err(error) => {
                let mut live = self.live.lock().unwrap();
                live.connecting = false;
                live.error = error.to_string();
                Err(error.to_string())
            }
        }
    }

    pub fn unpair(&self) {
        self.stop_pcm();
        *self.client.lock().unwrap() = None;
        {
            let mut store = self.store.lock().unwrap();
            store.pairing = None;
        }
        self.persist();
        let mut live = self.live.lock().unwrap();
        live.online = false;
        live.connecting = false;
        live.agent_id.clear();
        live.device_name.clear();
        live.phone_number.clear();
        live.status_text = "尚未配对".into();
        live.call = None;
    }

    pub fn refresh(&self) {
        if self.mock {
            return;
        }
        if self.client.lock().unwrap().is_none() {
            self.reconnect();
        } else {
            self.refresh_from_network();
        }
    }

    pub fn poll_once(&self) {
        if self.mock {
            return;
        }
        let after = *self.last_event_revision.lock().unwrap();
        let client = self.client.lock().unwrap().clone();
        let Some(client) = client else {
            std::thread::sleep(Duration::from_millis(400));
            return;
        };
        let events = match client.wait_events(after, 8_000) {
            Ok(events) => events,
            Err(ProtocolError::Http(401, _)) => {
                self.reconnect();
                return;
            }
            Err(_) => return,
        };
        *self.last_event_revision.lock().unwrap() = events.revision;
        self.apply_call_status(events.call);
        if events.sms_pending > 0 {
            if let Ok(messages) = client.messages() {
                self.merge_sms(messages);
            }
        }
    }

    pub fn dial(&self) -> Result<(), String> {
        let number = self.live.lock().unwrap().dial_number.clone();
        if number.is_empty() {
            return Err("请输入号码".into());
        }
        if self.mock {
            let record = CallRecord {
                id: format!("mock-{}", Uuid::new_v4().simple()),
                index: 0,
                direction: "outgoing".into(),
                state: "active".into(),
                number: Some(number),
                missed: false,
                android_id: Some("mock".into()),
                started_at: Some(now_iso()),
                updated_at: Some(now_iso()),
                ended_at: None,
            };
            self.live.lock().unwrap().call = Some(record.clone());
            self.store.lock().unwrap().recents.insert(0, record);
            self.persist();
            self.ensure_pcm();
            return Ok(());
        }
        let client = self
            .client
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| "尚未连接安卓".to_string())?;
        let operation = Uuid::new_v4().to_string().to_lowercase();
        let agent = self.live.lock().unwrap().agent_id.clone();
        match client.dial_owned(&number, &operation, &agent) {
            Ok((android_id, backend_id)) => {
                let record = CallRecord {
                    id: backend_id,
                    index: 0,
                    direction: "outgoing".into(),
                    state: "dialing".into(),
                    number: Some(number),
                    missed: false,
                    android_id: Some(android_id),
                    started_at: Some(now_iso()),
                    updated_at: Some(now_iso()),
                    ended_at: None,
                };
                self.live.lock().unwrap().call = Some(record.clone());
                self.store.lock().unwrap().recents.insert(0, record);
                self.persist();
                self.ensure_pcm();
                Ok(())
            }
            Err(error) => Err(error.to_string()),
        }
    }

    pub fn answer(&self) -> Result<(), String> {
        if self.mock {
            if let Some(call) = self.live.lock().unwrap().call.as_mut() {
                call.state = "active".into();
            }
            self.ensure_pcm();
            return Ok(());
        }
        let call_id = self
            .live
            .lock()
            .unwrap()
            .call
            .as_ref()
            .map(|c| c.id.clone());
        let client = self
            .client
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| "尚未连接安卓".to_string())?;
        client
            .answer(call_id.as_deref())
            .map_err(|e| e.to_string())?;
        self.ensure_pcm();
        Ok(())
    }

    pub fn reject(&self) -> Result<(), String> {
        self.end_call(true)
    }

    pub fn hangup(&self) -> Result<(), String> {
        self.end_call(false)
    }

    fn end_call(&self, reject: bool) -> Result<(), String> {
        let call_id = self
            .live
            .lock()
            .unwrap()
            .call
            .as_ref()
            .map(|c| c.id.clone());
        if !self.mock {
            if let Some(client) = self.client.lock().unwrap().clone() {
                let result = if reject {
                    client.reject(call_id.as_deref())
                } else {
                    client.hangup(call_id.as_deref())
                };
                if let Err(error) = result {
                    return Err(error.to_string());
                }
            }
        }
        self.stop_pcm();
        if let Some(mut call) = self.live.lock().unwrap().call.take() {
            call.state = "ended".into();
            call.ended_at = Some(now_iso());
            upsert_recent(&mut self.store.lock().unwrap().recents, call);
            self.persist();
        }
        Ok(())
    }

    pub fn dtmf(&self, digit: &str) -> Result<(), String> {
        if digit.len() != 1 {
            return Err("无效按键".into());
        }
        if self.mock {
            return Ok(());
        }
        let call_id = self
            .live
            .lock()
            .unwrap()
            .call
            .as_ref()
            .map(|c| c.id.clone());
        let client = self
            .client
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| "尚未连接安卓".to_string())?;
        client.dtmf(digit, call_id.as_deref()).map_err(|e| e.to_string())
    }

    pub fn set_muted(&self, muted: bool) -> Result<(), String> {
        self.audio.set_muted(muted);
        self.live.lock().unwrap().call_muted = muted;
        if self.mock {
            return Ok(());
        }
        if let Some(client) = self.client.lock().unwrap().clone() {
            client.set_muted(muted).map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    pub fn send_sms(&self) -> Result<(), String> {
        let (number, body) = {
            let live = self.live.lock().unwrap();
            (live.compose_number.clone(), live.compose_body.clone())
        };
        if number.is_empty() || body.trim().is_empty() {
            return Err("请填写号码和短信内容".into());
        }
        if !self.mock {
            let client = self
                .client
                .lock()
                .unwrap()
                .clone()
                .ok_or_else(|| "尚未连接安卓".to_string())?;
            client.send_sms(&number, &body).map_err(|e| e.to_string())?;
        }
        let message = SmsMessage {
            sender: number.clone(),
            content: body.clone(),
            timestamp: now_iso(),
            delivery_id: Some(format!("local-{}", Uuid::new_v4().simple())),
            direction: Some("outgoing".into()),
            sim_slot: None,
        };
        self.store.lock().unwrap().sms.insert(0, message);
        self.live.lock().unwrap().compose_body.clear();
        self.persist();
        Ok(())
    }

    pub fn delete_sms(&self, identity: &str) {
        let mut store = self.store.lock().unwrap();
        store.sms.retain(|m| m.identity() != identity);
        if !store.deleted_sms.iter().any(|v| v == identity) {
            store.deleted_sms.push(identity.to_string());
        }
        drop(store);
        self.persist();
    }

    pub fn start_incoming_mock(&self, number: &str) {
        if !self.mock {
            return;
        }
        let record = CallRecord {
            id: format!("mock-in-{}", Uuid::new_v4().simple()),
            index: 0,
            direction: "incoming".into(),
            state: "ringing".into(),
            number: Some(sanitize_number(number)),
            missed: false,
            android_id: Some("mock".into()),
            started_at: Some(now_iso()),
            updated_at: Some(now_iso()),
            ended_at: None,
        };
        self.live.lock().unwrap().call = Some(record);
        *self.mock_revision.lock().unwrap() += 1;
    }
}

fn load_store(dir: &Path) -> StoreData {
    let path = dir.join(STORE_FILE);
    std::fs::read(&path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn atomic_write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(tmp, path)
}

fn sanitize_number(value: &str) -> String {
    let allowed = "+*#0123456789";
    let mut out = String::new();
    for (i, ch) in value.chars().enumerate() {
        if allowed.contains(ch) {
            if ch == '+' && i != 0 {
                continue;
            }
            out.push(ch);
            if out.len() >= 64 {
                break;
            }
        }
    }
    out
}

fn now_iso() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    format!("{secs}")
}

fn upsert_recent(recents: &mut Vec<CallRecord>, record: CallRecord) {
    recents.retain(|existing| existing.id != record.id);
    recents.insert(0, record);
    recents.truncate(HISTORY_LIMIT);
}

fn call_json(record: &CallRecord) -> Value {
    json!({
        "id": record.id,
        "index": record.index,
        "direction": record.direction,
        "state": record.state,
        "number": record.display_number(),
        "missed": record.missed,
        "androidId": record.android_id,
        "startedAt": record.started_at,
        "updatedAt": record.updated_at,
        "endedAt": record.ended_at,
        "terminal": record.is_terminal(),
    })
}

fn sms_json(message: &SmsMessage) -> Value {
    json!({
        "id": message.identity(),
        "sender": message.sender,
        "content": message.content,
        "timestamp": message.timestamp,
        "deliveryId": message.delivery_id,
        "direction": message.direction,
        "outgoing": message.is_outgoing(),
        "simSlot": message.sim_slot,
    })
}

fn group_sms(messages: &[SmsMessage]) -> Vec<Value> {
    let mut groups: Vec<(String, SmsMessage)> = Vec::new();
    for message in messages {
        if !groups.iter().any(|(sender, _)| sender == &message.sender) {
            groups.push((message.sender.clone(), message.clone()));
        }
    }
    groups
        .into_iter()
        .map(|(sender, last)| {
            json!({
                "sender": sender,
                "preview": last.content,
                "timestamp": last.timestamp,
                "outgoing": last.is_outgoing(),
            })
        })
        .collect()
}

fn connect_pcm(host: &str, port: u16, handshake: &[u8]) -> Result<TcpStream, String> {
    use std::net::ToSocketAddrs;
    let addr = (host, port)
        .to_socket_addrs()
        .ok()
        .and_then(|mut addrs| addrs.find(|a| a.is_ipv4()))
        .ok_or_else(|| "无法解析 PCM 地址".to_string())?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(8))
        .map_err(|e| format!("连接 PCM 失败：{e}"))?;
    let _ = stream.set_nodelay(true);
    stream
        .write_all(handshake)
        .map_err(|e| format!("PCM 握手发送失败：{e}"))?;
    stream.flush().ok();
    let mut ready = [0u8; 11];
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut got = 0usize;
    while got < ready.len() {
        if Instant::now() > deadline {
            return Err("等待 AIRSIMREADY 超时".into());
        }
        match stream.read(&mut ready[got..]) {
            Ok(0) => return Err("PCM 连接已关闭".into()),
            Ok(n) => got += n,
            Err(e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut =>
            {
                thread::sleep(Duration::from_millis(20));
            }
            Err(e) => return Err(format!("读取 AIRSIMREADY 失败：{e}")),
        }
    }
    if &ready != b"AIRSIMREADY" {
        return Err("PCM 握手被拒绝".into());
    }
    Ok(stream)
}

/// Optional in-process PCM echo for `--mock-server` audio checks.
pub fn spawn_mock_pcm_server() -> Option<u16> {
    let listener = TcpListener::bind("127.0.0.1:0").ok()?;
    let port = listener.local_addr().ok()?.port();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let mut stream = stream;
            let mut preface = Vec::new();
            let mut tmp = [0u8; 256];
            loop {
                match stream.read(&mut tmp) {
                    Ok(0) => break,
                    Ok(n) => {
                        preface.extend_from_slice(&tmp[..n]);
                        if preface.contains(&b'\n') {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
            if stream.write_all(b"AIRSIMREADY").is_err() {
                continue;
            }
            let mut buf = [0u8; 320];
            while stream.read_exact(&mut buf).is_ok() {
                if stream.write_all(&buf).is_err() {
                    break;
                }
            }
        }
    });
    Some(port)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_keeps_leading_plus() {
        assert_eq!(sanitize_number("+86 138-0013-8000"), "+8613800138000");
        assert_eq!(sanitize_number("10086abc"), "10086");
    }

    #[test]
    fn mock_store_round_trip() {
        let dir = std::env::temp_dir().join(format!("airsim-{}", Uuid::new_v4().simple()));
        let app = App::open(dir.clone(), true);
        let snap = app.snapshot();
        assert_eq!(snap["online"], true);
        assert!(snap["conversations"].as_array().unwrap().len() >= 1);
        app.set_dial_number("10086");
        app.dial().unwrap();
        assert_eq!(app.snapshot()["call"]["state"], "active");
        app.hangup().unwrap();
        assert!(app.snapshot()["call"].is_null());
        let _ = std::fs::remove_dir_all(dir);
    }
}
