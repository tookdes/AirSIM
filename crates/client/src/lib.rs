//! VoWLAN session, persistent inbox and QML snapshot.
//! `state` protects short transitions only. Never wait for a network response
//! with it held. Commands carry the UI's call identity; poll and PCM results
//! are discarded when their session/command epoch has been superseded.

mod calls;
mod store;

use airsim_audio::CallAudio;
use airsim_protocol::{
    pair_manually, CallRecord, Credential, Endpoint, SignedClient, SimSlot, SmsMessage,
};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use store::{StoreData, StoredPairing};
use uuid::Uuid;

#[derive(Default)]
struct State {
    store: StoreData,
    client: Option<Arc<SignedClient>>,
    sim_slots: Vec<SimSlot>,
    epoch: u64,
    revision: u64,
    scoped: bool,
    owned: bool,
    connecting: bool,
    status: String,
    error: String,
    dial_number: String,
    compose_number: String,
    compose_body: String,
    selected_tab: String,
    call: Option<CallRecord>,
    blocked_id: String,
    awaiting: Option<Instant>,
    answered: bool,
    muted: bool,
    pcm_ready: bool,
    pcm_attempts: u8,
    pcm_deadline: Option<Instant>,
    pcm_retry: Option<Instant>,
}

pub struct App {
    dir: PathBuf,
    state: Mutex<State>,
    // A single Telecom command or pairing change may be in flight. Status
    // snapshots stay readable and the poller never holds this over a long poll.
    command: Mutex<()>,
    sms_send: Mutex<()>,
    sms_fetch: Mutex<()>,
    audio: CallAudio,
    mock: bool,
}

impl App {
    pub fn open(dir: PathBuf, mock: bool) -> Self {
        let mut state = State {
            selected_tab: "dial".into(),
            ..State::default()
        };
        if mock {
            // Smoke tests must never read, dump or overwrite the user's inbox.
            state.store = StoreData::demo();
            state.status = "VoWLAN 在线 · 演示".into();
        } else {
            match StoreData::load(&dir) {
                Ok(data) => state.store = data,
                Err(_) => {
                    state.store.read_only = true;
                    state.error = "无法读取本地记录，已停止覆盖原文件".into();
                }
            }
            state.status = if state.store.pairing.is_some() {
                "正在连接…"
            } else {
                "尚未配对"
            }
            .into();
        }
        Self {
            dir,
            state: Mutex::new(state),
            command: Mutex::new(()),
            sms_send: Mutex::new(()),
            sms_fetch: Mutex::new(()),
            audio: CallAudio::new(),
            mock,
        }
    }

    fn save(&self, store: &StoreData) -> Result<(), String> {
        if self.mock {
            return Ok(());
        }
        store
            .save(&self.dir)
            .map_err(|_| "本地记录写入失败，请检查存储空间".to_string())
    }

    fn replace_pairing(&self, pairing: Option<StoredPairing>) -> Result<(), String> {
        let mut s = self.state.lock().unwrap();
        let mut data = s.store.clone();
        data.pairing = pairing;
        self.save(&data)?;
        self.reset_call(&mut s);
        let status = if data.pairing.is_some() {
            "正在连接…"
        } else {
            "尚未配对"
        };
        *s = State {
            store: data,
            epoch: s.epoch + 1,
            selected_tab: "dial".into(),
            status: status.into(),
            ..State::default()
        };
        Ok(())
    }

    pub fn pair(&self, host: &str, port: u16, code: &str) -> Result<(), String> {
        if self.mock {
            return Ok(());
        }
        let _guard = self.command.try_lock().map_err(|_| "正在执行其他操作")?;
        let _sms = self.sms_send.try_lock().map_err(|_| "正在发送短信")?;
        let id = {
            let mut s = self.state.lock().unwrap();
            if s.call.is_some() {
                return Err("请在通话结束后配对".into());
            }
            let id = s
                .store
                .pairing_client_id
                .as_deref()
                .and_then(|v| Uuid::parse_str(v).ok())
                .filter(|v| v.get_version_num() == 4 && v.get_variant() == uuid::Variant::RFC4122)
                .unwrap_or_else(Uuid::new_v4)
                .to_string();
            s.store.pairing_client_id = Some(id.clone());
            self.save(&s.store)?;
            s.connecting = true;
            id
        };
        let result = pair_manually(host, port, code, Some(&id))
            .map_err(|e| e.to_string())
            .and_then(|r| {
                // A signed receipt alone is a saved pairing, not proof of reachability.
                // Re-use only an already verified route to this very same phone.
                let prior = self
                    .state
                    .lock()
                    .unwrap()
                    .store
                    .pairing
                    .clone()
                    .filter(|p| p.agent_id == r.agent_id && p.host == host.trim());
                let (control_port, pcm_port) = r
                    .endpoint
                    .map(|e| (e.control_port, e.pcm_port))
                    .or_else(|| prior.map(|p| (p.control_port, p.pcm_port)))
                    .unwrap_or_default();
                self.replace_pairing(Some(StoredPairing {
                    agent_id: r.agent_id,
                    device_name: r.device_name,
                    host: host.trim().into(),
                    control_port,
                    pcm_port,
                    secret: r.credential.encoded(),
                    clock_offset: r.credential.clock_offset,
                    phone_number: None,
                }))
            });
        let mut s = self.state.lock().unwrap();
        s.connecting = false;
        if let Err(e) = &result {
            s.error = e.clone();
        }
        result
    }

    pub fn unpair(&self) -> Result<(), String> {
        let _guard = self.command.try_lock().map_err(|_| "正在执行其他操作")?;
        let _sms = self.sms_send.try_lock().map_err(|_| "正在发送短信")?;
        if self.state.lock().unwrap().call.is_some() {
            return Err("请在通话结束后解除配对".into());
        }
        self.replace_pairing(None)
    }

    fn reconnect(&self) {
        let (pair, epoch) = {
            let mut s = self.state.lock().unwrap();
            let Some(p) = s.store.pairing.clone() else {
                return;
            };
            if s.connecting || s.client.is_some() {
                return;
            }
            if s.call.is_some() && !self.audio.running() {
                self.reset_call(&mut s);
            }
            if p.control_port == 0 || p.pcm_port == 0 {
                s.status = "密钥已保存，网关就绪后请重新手动配对".into();
                return;
            }
            s.connecting = true;
            (p, s.epoch)
        };
        let result =
            Endpoint::parse(&pair.host, pair.control_port, pair.pcm_port).and_then(|endpoint| {
                let client = SignedClient::new(
                    endpoint,
                    Credential::from_encoded(&pair.secret, pair.clock_offset)?,
                );
                let health = client.health(&pair.agent_id)?;
                Ok((client, health))
            });
        let _guard = self.command.lock().unwrap();
        let mut s = self.state.lock().unwrap();
        if s.epoch != epoch {
            return;
        }
        s.connecting = false;
        match result {
            Ok((client, health)) => {
                if s.call.is_some()
                    && (s.scoped != health.scoped_pcm() || s.owned != health.owned_dial())
                {
                    self.reset_call(&mut s);
                }
                s.scoped = health.scoped_pcm();
                s.owned = health.owned_dial();
                s.sim_slots = health.sim_slots.unwrap_or_default();
                let p = s.store.pairing.as_mut().unwrap();
                if health.device_name.is_some() {
                    p.device_name = health.device_name;
                }
                if health.phone_number.is_some() {
                    p.phone_number = health.phone_number;
                }
                s.status = format!(
                    "VoWLAN 在线 · {}",
                    p.device_name.as_deref().unwrap_or("Android")
                );
                s.error.clear();
                s.revision = 0;
                s.client = Some(Arc::new(client));
                s.epoch += 1;
            }
            Err(e) => {
                s.status = "离线".into();
                s.error = e.to_string();
            }
        }
    }

    pub fn refresh(&self) {
        if self.mock {
            return;
        }
        self.reconnect();
        let (client, epoch, revision) = {
            let s = self.state.lock().unwrap();
            (s.client.clone(), s.epoch, s.revision)
        };
        let Some(client) = client else { return };
        if let Ok(status) = client.call_status() {
            let _guard = self.command.lock().unwrap();
            let mut s = self.state.lock().unwrap();
            // A long poll may already have consumed a newer call while this GET was in flight.
            if s.epoch != epoch || s.revision != revision {
                return;
            }
            s.epoch += 1;
            self.apply_status(&mut s, status);
        }
        self.fetch_sms(&client);
    }

    pub fn poll_once(&self) {
        if self.mock {
            std::thread::sleep(Duration::from_millis(400));
            return;
        }
        let (client, after, epoch, pending) = {
            let s = self.state.lock().unwrap();
            (s.client.clone(), s.revision, s.epoch, s.awaiting.is_some())
        };
        let Some(client) = client else {
            self.refresh();
            if self.state.lock().unwrap().client.is_none() {
                std::thread::sleep(Duration::from_secs(2));
            }
            return;
        };
        let reply = client.wait_events(after, if pending { 1000 } else { 8000 });
        let fetch = {
            let _guard = self.command.lock().unwrap();
            let mut s = self.state.lock().unwrap();
            if epoch != s.epoch {
                return;
            }
            match reply {
                Ok(events) => {
                    s.revision = events.revision;
                    if let Some(slots) = events.sim_slots {
                        s.sim_slots = slots;
                    }
                    self.apply_status(&mut s, events.call);
                    events.sms_pending > 0
                }
                Err(e) => {
                    s.client = None;
                    s.epoch += 1;
                    s.status = "离线".into();
                    s.error = e.to_string();
                    self.on_control_loss(&mut s);
                    false
                }
            }
        };
        if fetch {
            self.fetch_sms(&client);
        }
    }

    fn on_control_loss(&self, s: &mut State) {
        // A V1 stream has no call binding; never resume it after a loss.
        if !s.scoped || !self.audio.running() {
            // A transient network error is not a rejection. Allow a fresh authenticated
            // status to redisplay the same still-ringing call after reconnect.
            if !s.answered && s.call.as_ref().is_some_and(|c| c.is_ringing()) {
                s.call = None;
            }
            self.reset_call(s);
        }
    }

    fn fetch_sms(&self, client: &Arc<SignedClient>) {
        // AVF ACK can delete SIM storage. Never race a second fetch/ACK from manual refresh.
        let Ok(_fetch) = self.sms_fetch.try_lock() else {
            return;
        };
        let Ok(messages) = client.messages() else {
            return;
        };
        if messages.is_empty() {
            return;
        }
        let ids = {
            let mut s = self.state.lock().unwrap();
            if !s
                .client
                .as_ref()
                .is_some_and(|current| Arc::ptr_eq(current, client))
            {
                return;
            }
            let mut data = s.store.clone();
            let ids = data.merge_sms(messages);
            if let Err(e) = self.save(&data) {
                s.error = e;
                return;
            }
            s.store = data;
            ids
        };
        for batch in ids.chunks(64) {
            let current = self.state.lock().unwrap().client.clone();
            if !current.as_ref().is_some_and(|c| Arc::ptr_eq(c, client)) {
                break;
            }
            if client.ack_sms(batch).is_err() {
                let mut s = self.state.lock().unwrap();
                if s.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, client)) {
                    s.error = "短信已保存，安卓端收件确认待重试".into();
                }
                break;
            }
        }
    }

    pub fn send_sms(&self, number: &str, body: &str) -> Result<(), String> {
        self.send_sms_with_sim(number, body, None)
    }

    pub fn send_sms_with_sim(
        &self,
        number: &str,
        body: &str,
        sim_account: Option<&str>,
    ) -> Result<(), String> {
        let _sending = self.sms_send.try_lock().map_err(|_| "正在发送短信")?;
        let number = number.trim();
        let sim_account = sim_account.map(str::trim).filter(|v| !v.is_empty());
        if number.is_empty()
            || sanitize_number(number) != number
            || body.trim().is_empty()
            || body.chars().count() > 480
        {
            return Err("请检查收件号码和短信内容（最多 480 字）".into());
        }
        let (client, agent, chosen_slot) = {
            let s = self.state.lock().unwrap();
            let chosen = if let Some(id) = sim_account {
                let matches: Vec<&SimSlot> = s.sim_slots.iter().filter(|slot| slot.id == id).collect();
                if matches.len() != 1 {
                    return Err("发送卡已变化，请重新选择".into());
                }
                Some(matches[0].clone())
            } else {
                None
            };
            (
                s.client.clone(),
                s.store.pairing.as_ref().map(|p| p.agent_id.clone()),
                chosen,
            )
        };
        if !self.mock
            && !client
                .ok_or("尚未连接安卓")?
                .send_sms_with_sim(number, body, sim_account)
                .map_err(|e| e.to_string())?
        {
            return Err("安卓端未确认已发送，请勿重复发送".into());
        }
        let mut s = self.state.lock().unwrap();
        s.store.sms.insert(
            0,
            SmsMessage {
                sender: number.into(),
                content: body.into(),
                timestamp: store::now_iso(),
                delivery_id: Some(format!("local-{}", Uuid::new_v4())),
                direction: Some("outgoing".into()),
                sim_slot: chosen_slot
                    .as_ref()
                    .map(|slot| slot.slot_title().unwrap_or_else(|| slot.short_label())),
                sim_sub_id: chosen_slot
                    .as_ref()
                    .filter(|slot| (0..i32::MAX as i64).contains(&slot.sub_id))
                    .map(|slot| slot.sub_id),
                sim_number: chosen_slot
                    .as_ref()
                    .map(|slot| slot.number.trim().to_string())
                    .filter(|n| !n.is_empty()),
                sim_carrier: chosen_slot
                    .as_ref()
                    .map(|slot| slot.carrier_name.trim().to_string())
                    .filter(|c| !c.is_empty()),
                source_agent_id: agent,
            },
        );
        s.store.sms.truncate(400);
        if s.compose_number == number && s.compose_body == body {
            s.compose_body.clear();
        }
        if self.save(&s.store).is_err() {
            s.error = "短信已发出，但未能保存本机副本".into();
        }
        Ok(())
    }

    pub fn delete_sms(&self, identity: &str) -> Result<(), String> {
        let mut s = self.state.lock().unwrap();
        let mut data = s.store.clone();
        data.sms.retain(|m| m.identity() != identity);
        if data.sms.len() == s.store.sms.len() {
            return Ok(());
        }
        data.deleted_sms.push(identity.into());
        self.save(&data)?;
        s.store = data;
        Ok(())
    }

    pub fn set_tab(&self, tab: &str) {
        self.state.lock().unwrap().selected_tab = tab.into();
    }
    pub fn set_dial_number(&self, number: &str) {
        self.state.lock().unwrap().dial_number = sanitize_number(number);
    }
    pub fn set_compose(&self, number: Option<&str>, body: Option<&str>) {
        let mut s = self.state.lock().unwrap();
        if let Some(n) = number {
            s.compose_number = n.into();
        }
        if let Some(b) = body {
            s.compose_body = b.into();
        }
    }

    pub fn snapshot(&self) -> Value {
        let s = self.state.lock().unwrap();
        let pair = s.store.pairing.as_ref();
        let ready = s.pcm_ready && (self.mock || self.audio.running());
        json!({
            "online": s.client.is_some() || (self.mock && pair.is_some()), "connecting": s.connecting,
            "mock": self.mock, "status": s.status, "error": s.error,
            "deviceName": pair.and_then(|p| p.device_name.as_deref()), "phoneNumber": pair.and_then(|p| p.phone_number.as_deref()),
            "agentId": pair.map(|p| &p.agent_id), "paired": pair.is_some(), "host": pair.map(|p| &p.host),
            "controlPort": pair.map(|p| p.control_port), "pcmPort": pair.map(|p| p.pcm_port),
            "dialNumber": s.dial_number, "composeNumber": s.compose_number, "composeBody": s.compose_body,
            "selectedTab": s.selected_tab, "call": s.call.as_ref().map(store::call_json),
            "callAudioActive": ready, "callMuted": s.muted, "pcmReady": ready,
            "captureOk": self.audio.capture_ok(), "playbackOk": self.audio.playback_ok(), "audioError": self.audio.last_error(),
            "recents": s.store.recents.iter().map(store::call_json).collect::<Vec<_>>(),
            "sms": s.store.sms.iter().map(store::sms_json).collect::<Vec<_>>(),
            "simSlots": s.sim_slots.iter().map(store::sim_slot_json).collect::<Vec<_>>(),
            "conversations": store::group_sms(
                &s.store.sms,
                pair.map(|p| p.agent_id.as_str()),
                &s.sim_slots
            ),
            "smsDraftSender": "",
        })
    }
}

fn sanitize_number(value: &str) -> String {
    value
        .chars()
        .enumerate()
        .filter_map(|(i, c)| {
            (c.is_ascii_digit() || c == '*' || c == '#' || (i == 0 && c == '+')).then_some(c)
        })
        .take(64)
        .collect()
}

#[cfg(test)]
mod tests;
